const std = @import("std");
const c = @import("c");
const common = @import("../common/lib.zig");

pub const max_toplevels: usize = 64;

/// Declarative capture target selecting a Wayland output or foreign toplevel window.
pub const CaptureTarget = union(enum) {
    default_output,
    output: []const u8,
    window: []const u8,
};

pub const WaylandToplevelInfo = struct {
    identifier: common.BoundedString(64) = .{},
    app_id: common.BoundedString(128) = .{},
    title: common.BoundedString(256) = .{},

    pub fn idSlice(self: *const WaylandToplevelInfo) []const u8 {
        return self.identifier.slice();
    }

    pub fn appIdSlice(self: *const WaylandToplevelInfo) []const u8 {
        return self.app_id.slice();
    }

    pub fn titleSlice(self: *const WaylandToplevelInfo) []const u8 {
        return self.title.slice();
    }
};

pub const ToplevelSlot = struct {
    proxy: ?*c.ext_foreign_toplevel_handle_v1 = null,
    info: WaylandToplevelInfo = .{},
};

pub const ToplevelEnumState = struct {
    list: ?*c.ext_foreign_toplevel_list_v1 = null,
    slots: [max_toplevels]ToplevelSlot = @splat(.{}),
    count: usize = 0,

    pub fn deinitUnused(self: *ToplevelEnumState) void {
        for (self.slots[0..self.count]) |*slot| {
            if (slot.proxy) |p| {
                c.wl_proxy_set_user_data(@ptrCast(p), null);
                c.ext_foreign_toplevel_handle_v1_destroy(p);
                slot.proxy = null;
            }
        }
        if (self.list) |l| {
            c.ext_foreign_toplevel_list_v1_destroy(l);
            self.list = null;
        }
    }

    /// Take ownership of the handle matching `wanted_id`, detaching listener userdata and
    /// destroying all non-matching handles.
    pub fn takeMatching(self: *ToplevelEnumState, wanted_id: []const u8) ?*c.ext_foreign_toplevel_handle_v1 {
        var matched: ?*c.ext_foreign_toplevel_handle_v1 = null;
        for (self.slots[0..self.count]) |*slot| {
            const proxy = slot.proxy orelse continue;
            slot.proxy = null;
            c.wl_proxy_set_user_data(@ptrCast(proxy), null);
            if (matched == null and std.mem.eql(u8, slot.info.idSlice(), wanted_id)) {
                matched = proxy;
            } else {
                c.ext_foreign_toplevel_handle_v1_destroy(proxy);
            }
        }
        return matched;
    }

    pub fn toOwnedInfos(self: *const ToplevelEnumState, allocator: std.mem.Allocator) ToplevelListError![]WaylandToplevelInfo {
        var valid_count: usize = 0;
        for (self.slots[0..self.count]) |*slot| {
            if (slot.info.idSlice().len > 0) valid_count += 1;
        }
        const out = allocator.alloc(WaylandToplevelInfo, valid_count) catch return ToplevelListError.OutOfMemory;
        var idx: usize = 0;
        for (self.slots[0..self.count]) |*slot| {
            if (slot.info.idSlice().len == 0) continue;
            out[idx] = slot.info;
            idx += 1;
        }
        return out;
    }
};

fn handleClosed(data: ?*anyopaque, handle: ?*c.ext_foreign_toplevel_handle_v1) callconv(.c) void {
    _ = data;
    _ = handle;
}

fn handleDone(data: ?*anyopaque, handle: ?*c.ext_foreign_toplevel_handle_v1) callconv(.c) void {
    _ = data;
    _ = handle;
}

fn handleTitle(data: ?*anyopaque, handle: ?*c.ext_foreign_toplevel_handle_v1, title: [*c]const u8) callconv(.c) void {
    _ = handle;
    const raw = data orelse return;
    if (title == null) return;
    const slot: *ToplevelSlot = @ptrCast(@alignCast(raw));
    slot.info.title.set(std.mem.span(title));
}

fn handleAppId(data: ?*anyopaque, handle: ?*c.ext_foreign_toplevel_handle_v1, app_id: [*c]const u8) callconv(.c) void {
    _ = handle;
    const raw = data orelse return;
    if (app_id == null) return;
    const slot: *ToplevelSlot = @ptrCast(@alignCast(raw));
    slot.info.app_id.set(std.mem.span(app_id));
}

fn handleIdentifier(data: ?*anyopaque, handle: ?*c.ext_foreign_toplevel_handle_v1, ident: [*c]const u8) callconv(.c) void {
    _ = handle;
    const raw = data orelse return;
    if (ident == null) return;
    const slot: *ToplevelSlot = @ptrCast(@alignCast(raw));
    slot.info.identifier.set(std.mem.span(ident));
}

const handle_listener = c.ext_foreign_toplevel_handle_v1_listener{
    .closed = handleClosed,
    .done = handleDone,
    .title = handleTitle,
    .app_id = handleAppId,
    .identifier = handleIdentifier,
};

fn listToplevel(
    data: ?*anyopaque,
    list: ?*c.ext_foreign_toplevel_list_v1,
    handle: ?*c.ext_foreign_toplevel_handle_v1,
) callconv(.c) void {
    _ = list;
    const h = handle orelse return;
    const raw = data orelse {
        c.ext_foreign_toplevel_handle_v1_destroy(h);
        return;
    };
    const st: *ToplevelEnumState = @ptrCast(@alignCast(raw));
    if (st.count >= max_toplevels) {
        c.ext_foreign_toplevel_handle_v1_destroy(h);
        return;
    }
    const slot = &st.slots[st.count];
    slot.* = .{ .proxy = h };
    st.count += 1;
    _ = c.ext_foreign_toplevel_handle_v1_add_listener(h, &handle_listener, slot);
}

fn listFinished(data: ?*anyopaque, list: ?*c.ext_foreign_toplevel_list_v1) callconv(.c) void {
    _ = data;
    _ = list;
}

pub const toplevel_list_listener = c.ext_foreign_toplevel_list_v1_listener{
    .toplevel = listToplevel,
    .finished = listFinished,
};

/// Bind `ext_foreign_toplevel_list_v1` into `st` and register its event listener.
pub fn bindToplevelList(st: *ToplevelEnumState, reg: ?*c.wl_registry, name: u32) void {
    if (st.list != null) return;
    const raw = c.wl_registry_bind(reg, name, &c.ext_foreign_toplevel_list_v1_interface, 1) orelse return;
    const list: *c.ext_foreign_toplevel_list_v1 = @ptrCast(raw);
    st.list = list;
    _ = c.ext_foreign_toplevel_list_v1_add_listener(list, &toplevel_list_listener, st);
}

const ListRegistryCtx = struct {
    state: *ToplevelEnumState,
    has_source_mgr: bool = false,
};

fn listRegistryGlobal(data: ?*anyopaque, reg: ?*c.wl_registry, name: u32, iface: [*c]const u8, ver: u32) callconv(.c) void {
    _ = ver;
    const ctx: *ListRegistryCtx = @ptrCast(@alignCast(data));
    const span = std.mem.span(iface);
    if (std.mem.eql(u8, span, "ext_foreign_toplevel_list_v1")) {
        bindToplevelList(ctx.state, reg, name);
    } else if (std.mem.eql(u8, span, "ext_foreign_toplevel_image_capture_source_manager_v1")) {
        ctx.has_source_mgr = true;
    }
}

fn listRegistryRemove(data: ?*anyopaque, reg: ?*c.wl_registry, name: u32) callconv(.c) void {
    _ = data;
    _ = reg;
    _ = name;
}

const list_registry_listener = c.wl_registry_listener{
    .global = listRegistryGlobal,
    .global_remove = listRegistryRemove,
};

pub const ToplevelListError = error{
    DisplayConnectFailed,
    RegistryFailed,
    DispatchFailed,
    OutOfMemory,
};

/// Enumerate capturable foreign toplevel windows on the Wayland display.
/// Returns an empty slice when the compositor does not expose toplevel capture globals.
pub fn listWaylandToplevels(
    allocator: std.mem.Allocator,
    wayland_display: ?[*:0]const u8,
) ToplevelListError![]WaylandToplevelInfo {
    const dpy = c.wl_display_connect(wayland_display) orelse return ToplevelListError.DisplayConnectFailed;
    defer c.wl_display_disconnect(dpy);

    const reg = c.wl_display_get_registry(dpy) orelse return ToplevelListError.RegistryFailed;
    defer c.wl_registry_destroy(reg);

    var st = ToplevelEnumState{};
    defer st.deinitUnused();
    var ctx = ListRegistryCtx{ .state = &st };

    _ = c.wl_registry_add_listener(reg, &list_registry_listener, &ctx);
    if (c.wl_display_roundtrip(dpy) < 0) return ToplevelListError.DispatchFailed;
    if (st.list == null or !ctx.has_source_mgr) {
        return allocator.alloc(WaylandToplevelInfo, 0) catch return ToplevelListError.OutOfMemory;
    }
    if (c.wl_display_roundtrip(dpy) < 0) return ToplevelListError.DispatchFailed;
    if (c.wl_display_roundtrip(dpy) < 0) return ToplevelListError.DispatchFailed;
    return st.toOwnedInfos(allocator);
}

test "ToplevelSlot callbacks populate identifier, app_id, title and ignore null userdata" {
    var slot = ToplevelSlot{};
    handleIdentifier(&slot, null, "deadbeef1234");
    handleAppId(&slot, null, "org.example.App");
    handleTitle(&slot, null, "My Window");

    try std.testing.expectEqualStrings("deadbeef1234", slot.info.idSlice());
    try std.testing.expectEqualStrings("org.example.App", slot.info.appIdSlice());
    try std.testing.expectEqualStrings("My Window", slot.info.titleSlice());

    // Detached handles pass null userdata; callbacks must be safe no-ops.
    handleIdentifier(null, null, "ignored");
    handleAppId(null, null, "ignored");
    handleTitle(null, null, "ignored");
}
