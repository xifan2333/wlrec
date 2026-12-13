const std = @import("std");
const c = @import("c");
const common = @import("../common/lib.zig");
const dmabuf_mod = @import("dmabuf.zig");
const toplevel_mod = @import("toplevel.zig");

pub const CaptureError = error{
    OutOfMemory,
    DisplayConnectFailed,
    RegistryFailed,
    MissingGlobals,
    SourceCreationFailed,
    SessionCreationFailed,
    DispatchFailed,
    SessionStopped,
    BufferConstraints,
    CaptureFailed,
    Interrupted,
    Timeout,
};

pub const FormatModifierPair = common.FormatModifierPair;

pub const WaylandOutputInfo = struct {
    name: common.BoundedString(64) = .{},
    description: common.BoundedString(128) = .{},
    width: u32 = 0,
    height: u32 = 0,

    pub fn nameSlice(self: *const WaylandOutputInfo) []const u8 {
        return self.name.slice();
    }

    pub fn descriptionSlice(self: *const WaylandOutputInfo) []const u8 {
        return self.description.slice();
    }
};

const max_outputs: usize = 16;

const OutputProbeSlot = struct {
    proxy: ?*c.wl_output = null,
    info: WaylandOutputInfo = .{},
};

const OutputEnumState = struct {
    slots: [max_outputs]OutputProbeSlot = @splat(.{}),
    count: usize = 0,
};

fn outputGeometry(_: ?*anyopaque, _: ?*c.wl_output, _: i32, _: i32, _: i32, _: i32, _: i32, _: [*c]const u8, _: [*c]const u8, _: i32) callconv(.c) void {}
fn outputDone(_: ?*anyopaque, _: ?*c.wl_output) callconv(.c) void {}
fn outputScale(_: ?*anyopaque, _: ?*c.wl_output, _: i32) callconv(.c) void {}

fn outputMode(data: ?*anyopaque, _: ?*c.wl_output, flags: u32, w: i32, h: i32, _: i32) callconv(.c) void {
    const slot: *OutputProbeSlot = @ptrCast(@alignCast(data orelse return));
    if ((flags & c.WL_OUTPUT_MODE_CURRENT) != 0 and w > 0 and h > 0) {
        slot.info.width = @intCast(w);
        slot.info.height = @intCast(h);
    }
}

fn outputName(data: ?*anyopaque, _: ?*c.wl_output, name: [*c]const u8) callconv(.c) void {
    const slot: *OutputProbeSlot = @ptrCast(@alignCast(data orelse return));
    slot.info.name.setFromCStr(name);
}

fn outputDescription(data: ?*anyopaque, _: ?*c.wl_output, desc: [*c]const u8) callconv(.c) void {
    const slot: *OutputProbeSlot = @ptrCast(@alignCast(data orelse return));
    slot.info.description.setFromCStr(desc);
}

const output_probe_listener = c.wl_output_listener{
    .geometry = outputGeometry,
    .mode = outputMode,
    .done = outputDone,
    .scale = outputScale,
    .name = outputName,
    .description = outputDescription,
};

fn bindOutputSlot(st: *OutputEnumState, reg: ?*c.wl_registry, name: u32, ver: u32) void {
    if (st.count >= max_outputs) return;
    const proxy: *c.wl_output = @ptrCast(c.wl_registry_bind(reg, name, &c.wl_output_interface, @min(ver, 4)) orelse return);
    const slot = &st.slots[st.count];
    slot.proxy = proxy;
    st.count += 1;
    _ = c.wl_output_add_listener(proxy, &output_probe_listener, slot);
}

fn listOutputsRegistryGlobal(data: ?*anyopaque, reg: ?*c.wl_registry, name: u32, iface: [*c]const u8, ver: u32) callconv(.c) void {
    const st: *OutputEnumState = @ptrCast(@alignCast(data orelse return));
    if (!std.mem.eql(u8, std.mem.span(iface), "wl_output")) return;
    bindOutputSlot(st, reg, name, ver);
}

const list_outputs_registry_listener = c.wl_registry_listener{
    .global = listOutputsRegistryGlobal,
    .global_remove = registryGlobalRemove,
};

/// Enumerate Wayland `wl_output` instances with their names, descriptions, and current modes.
pub fn listWaylandOutputs(allocator: std.mem.Allocator, wayland_display: ?[*:0]const u8) CaptureError![]WaylandOutputInfo {
    const dpy = c.wl_display_connect(wayland_display) orelse return CaptureError.DisplayConnectFailed;
    defer c.wl_display_disconnect(dpy);

    const reg = c.wl_display_get_registry(dpy) orelse return CaptureError.RegistryFailed;
    defer c.wl_registry_destroy(reg);

    var st = OutputEnumState{};
    defer for (st.slots[0..st.count]) |slot| {
        if (slot.proxy) |p| c.wl_output_destroy(p);
    };

    _ = c.wl_registry_add_listener(reg, &list_outputs_registry_listener, &st);
    if (c.wl_display_roundtrip(dpy) < 0) return CaptureError.DispatchFailed;
    if (c.wl_display_roundtrip(dpy) < 0) return CaptureError.DispatchFailed;

    const out = allocator.alloc(WaylandOutputInfo, st.count) catch return CaptureError.OutOfMemory;
    for (st.slots[0..st.count], 0..) |slot, i| {
        out[i] = slot.info;
    }
    return out;
}

pub const WaylandCapabilities = struct {
    wayland_ok: bool = false,
    copy_capture_ok: bool = false,
    source_mgr_ok: bool = false,
    dmabuf_ok: bool = false,
    toplevel_list_ok: bool = false,
    toplevel_source_mgr_ok: bool = false,

    pub fn windowCaptureOk(self: *const WaylandCapabilities) bool {
        return self.toplevel_list_ok and self.toplevel_source_mgr_ok;
    }
};

pub const CursorEventKind = enum {
    enter,
    leave,
    move,
    hotspot,
};

/// Protocol-native cursor trajectory event emitted by `ext_image_copy_capture_cursor_session_v1`.
pub const CursorEvent = struct {
    kind: CursorEventKind,
    time_ns: u64,
    x: i32 = 0,
    y: i32 = 0,
};

/// Non-owning callback sink receiving cursor events on the capture dispatch thread.
pub const CursorSink = struct {
    ctx: ?*anyopaque = null,
    on_event: *const fn (ctx: ?*anyopaque, event: CursorEvent) void,
};

const supported_drm_formats = [_]u32{
    c.DRM_FORMAT_ARGB8888,
    c.DRM_FORMAT_XRGB8888,
    c.DRM_FORMAT_ABGR8888,
    c.DRM_FORMAT_XBGR8888,
};

pub fn isSupportedRgbDrmFormat(format: u32) bool {
    for (supported_drm_formats) |supported| {
        if (format == supported) return true;
    }
    return false;
}

pub fn isSupportedDmabufVersion(ver: u32) bool {
    return ver >= 2;
}

pub const SessionOptions = struct {
    target: toplevel_mod.CaptureTarget = .default_output,
    output_name: ?[]const u8 = null,
    paint_cursors: bool = true,
};

pub fn sessionOptionsBitmask(paint_cursors: bool) u32 {
    return if (paint_cursors) c.EXT_IMAGE_COPY_CAPTURE_MANAGER_V1_OPTIONS_PAINT_CURSORS else 0;
}

/// Active Wayland zero-copy screen capture session.
pub const CopyCaptureSession = struct {
    allocator: ?std.mem.Allocator = null,
    display: ?*c.wl_display = null,
    output: ?*c.wl_output = null,
    capture_mgr: ?*c.ext_image_copy_capture_manager_v1 = null,
    source_mgr: ?*c.ext_output_image_capture_source_manager_v1 = null,
    toplevel_src_mgr: ?*c.ext_foreign_toplevel_image_capture_source_manager_v1 = null,
    toplevel_handle: ?*c.ext_foreign_toplevel_handle_v1 = null,
    dmabuf: ?*c.zwp_linux_dmabuf_v1 = null,
    seat: ?*c.wl_seat = null,
    pointer: ?*c.wl_pointer = null,
    seat_capabilities_seen: bool = false,
    seat_has_pointer: bool = false,

    source: ?*c.ext_image_capture_source_v1 = null,
    session: ?*c.ext_image_copy_capture_session_v1 = null,
    cursor_session: ?*c.ext_image_copy_capture_cursor_session_v1 = null,
    cursor_sink: ?CursorSink = null,

    width: u32 = 0,
    height: u32 = 0,
    device_major: u32 = 0,
    device_minor: u32 = 0,
    formats: std.ArrayList(FormatModifierPair) = .empty,
    constraint_alloc_failed: bool = false,
    session_done: bool = false,
    session_stopped: bool = false,

    // Per-frame state
    frame_ready: bool = false,
    frame_failed: bool = false,
    frame_failure_reason: u32 = 0,
    frame_transform: u32 = c.WL_OUTPUT_TRANSFORM_NORMAL,
    pts_sec_hi: u32 = 0,
    pts_sec_lo: u32 = 0,
    pts_nsec: u32 = 0,

    fn remainingTimeoutMs(deadline_ms: ?u64) CaptureError!i32 {
        const dl = deadline_ms orelse return -1;
        const now = common.clock.monotonicMs();
        if (now >= dl) return CaptureError.Timeout;
        return @intCast(@min(dl - now, @as(u64, std.math.maxInt(i32))));
    }

    /// Initialize the capture session on the default Wayland output with default options.
    pub fn init(self: *CopyCaptureSession, allocator: std.mem.Allocator, wayland_display: ?[*:0]const u8) CaptureError!void {
        return self.initWithOptions(allocator, wayland_display, .{});
    }

    fn pickOutput(outputs: *OutputEnumState, target_name: ?[]const u8) CaptureError!*c.wl_output {
        var matched: ?*c.wl_output = null;
        for (outputs.slots[0..outputs.count]) |*slot| {
            const proxy = slot.proxy orelse continue;
            slot.proxy = null;
            const is_match = if (target_name) |wanted|
                std.mem.eql(u8, slot.info.nameSlice(), wanted)
            else
                true;
            if (matched == null and is_match) {
                // Detach listener userdata before stack-local OutputEnumState leaves scope.
                c.wl_proxy_set_user_data(@ptrCast(proxy), null);
                matched = proxy;
            } else {
                c.wl_output_destroy(proxy);
            }
        }
        return matched orelse if (target_name != null) CaptureError.SourceCreationFailed else CaptureError.MissingGlobals;
    }

    fn createCaptureSource(self: *const CopyCaptureSession) CaptureError!*c.ext_image_capture_source_v1 {
        if (self.toplevel_handle) |h| {
            const mgr = self.toplevel_src_mgr orelse return CaptureError.MissingGlobals;
            return c.ext_foreign_toplevel_image_capture_source_manager_v1_create_source(mgr, h) orelse
                CaptureError.SourceCreationFailed;
        }
        const mgr = self.source_mgr orelse return CaptureError.MissingGlobals;
        const out = self.output orelse return CaptureError.MissingGlobals;
        return c.ext_output_image_capture_source_manager_v1_create_source(mgr, out) orelse
            CaptureError.SourceCreationFailed;
    }

    fn startCaptureSession(self: *CopyCaptureSession, dpy: *c.wl_display, paint_cursors: bool) CaptureError!void {
        const src = try self.createCaptureSource();
        self.source = src;

        const flags = sessionOptionsBitmask(paint_cursors);
        const sess = c.ext_image_copy_capture_manager_v1_create_session(self.capture_mgr.?, src, flags) orelse {
            return CaptureError.SessionCreationFailed;
        };
        self.session = sess;

        _ = c.ext_image_copy_capture_session_v1_add_listener(sess, &session_listener, self);

        while (!self.session_done and !self.session_stopped) {
            if (c.wl_display_dispatch(dpy) < 0) return CaptureError.DispatchFailed;
        }

        if (self.session_stopped) return CaptureError.SessionStopped;
        if (self.constraint_alloc_failed) return CaptureError.OutOfMemory;
    }

    fn resolveCaptureTarget(
        self: *CopyCaptureSession,
        dpy: *c.wl_display,
        bind_ctx: *RegistryBindCtx,
        target: toplevel_mod.CaptureTarget,
    ) CaptureError!void {
        switch (target) {
            .default_output => {
                self.output = try pickOutput(&bind_ctx.outputs, null);
                if (self.source_mgr == null) return CaptureError.MissingGlobals;
            },
            .output => |name| {
                if (c.wl_display_roundtrip(dpy) < 0) return CaptureError.DispatchFailed;
                self.output = try pickOutput(&bind_ctx.outputs, name);
                if (self.source_mgr == null) return CaptureError.MissingGlobals;
            },
            .window => |window_id| {
                if (bind_ctx.toplevels.list == null or self.toplevel_src_mgr == null) {
                    return CaptureError.MissingGlobals;
                }
                if (c.wl_display_roundtrip(dpy) < 0) return CaptureError.DispatchFailed;
                if (c.wl_display_roundtrip(dpy) < 0) return CaptureError.DispatchFailed;
                self.toplevel_handle = bind_ctx.toplevels.takeMatching(window_id) orelse
                    return CaptureError.SourceCreationFailed;
            },
        }
    }

    /// Initialize the capture session in caller-owned storage in a single `wl_registry` pass.
    pub fn initWithOptions(
        self: *CopyCaptureSession,
        allocator: std.mem.Allocator,
        wayland_display: ?[*:0]const u8,
        options: SessionOptions,
    ) CaptureError!void {
        self.* = .{ .allocator = allocator };
        errdefer self.deinit();

        const target: toplevel_mod.CaptureTarget = if (options.output_name) |name|
            .{ .output = name }
        else
            options.target;

        const dpy = c.wl_display_connect(wayland_display) orelse return CaptureError.DisplayConnectFailed;
        self.display = dpy;

        const reg = c.wl_display_get_registry(dpy) orelse return CaptureError.RegistryFailed;
        defer c.wl_registry_destroy(reg);

        var bind_ctx = RegistryBindCtx{ .session = self, .want_window = (target == .window) };
        defer {
            for (bind_ctx.outputs.slots[0..bind_ctx.outputs.count]) |slot| {
                if (slot.proxy) |p| c.wl_output_destroy(p);
            }
            bind_ctx.toplevels.deinitUnused();
        }

        _ = c.wl_registry_add_listener(reg, &registry_listener, &bind_ctx);
        if (c.wl_display_roundtrip(dpy) < 0) return CaptureError.DispatchFailed;
        if (self.capture_mgr == null or self.dmabuf == null) return CaptureError.MissingGlobals;

        try self.resolveCaptureTarget(dpy, &bind_ctx, target);
        try self.startCaptureSession(dpy, options.paint_cursors);
    }

    /// Import an exported DRM DMA-BUF surface into a Wayland `wl_buffer` using this session's dmabuf global.
    pub fn importDmabuf(
        self: *const CopyCaptureSession,
        drm_format: u32,
        planes: []const dmabuf_mod.DmaPlane,
    ) dmabuf_mod.DmabufError!dmabuf_mod.DmabufBuffer {
        const dmabuf = self.dmabuf orelse return dmabuf_mod.DmabufError.BufferCreationFailed;
        return dmabuf_mod.DmabufBuffer.import(dmabuf, self.width, self.height, drm_format, planes);
    }

    /// Attach an optional `ext_image_copy_capture_cursor_session_v1` to emit protocol-native
    /// cursor trajectory events. Returns `true` when the seat exposes a pointer and the cursor
    /// session is created; returns `false` (non-fatal) otherwise.
    pub fn attachCursorSink(self: *CopyCaptureSession, sink: CursorSink) bool {
        const dpy = self.display orelse return false;
        const seat = self.seat orelse return false;
        const mgr = self.capture_mgr orelse return false;
        const src = self.source orelse return false;

        self.detachCursorSink();
        if (!self.seat_capabilities_seen) {
            if (c.wl_display_roundtrip(dpy) < 0) return false;
        }
        if (!self.seat_has_pointer) return false;

        const ptr = c.wl_seat_get_pointer(seat) orelse return false;
        const cs = c.ext_image_copy_capture_manager_v1_create_pointer_cursor_session(mgr, src, ptr) orelse {
            c.wl_pointer_destroy(ptr);
            return false;
        };

        self.pointer = ptr;
        self.cursor_session = cs;
        self.cursor_sink = sink;
        _ = c.ext_image_copy_capture_cursor_session_v1_add_listener(cs, &cursor_session_listener, self);
        _ = c.wl_display_flush(dpy);
        return true;
    }

    pub fn detachCursorSink(self: *CopyCaptureSession) void {
        self.cursor_sink = null;
        if (self.cursor_session) |cs| {
            c.ext_image_copy_capture_cursor_session_v1_destroy(cs);
            self.cursor_session = null;
        }
        if (self.pointer) |ptr| {
            c.wl_pointer_destroy(ptr);
            self.pointer = null;
        }
    }

    fn emitCursorEvent(self: *const CopyCaptureSession, ev: CursorEvent) void {
        if (self.cursor_sink) |sink| sink.on_event(sink.ctx, ev);
    }

    fn destroyTargetObjects(self: *CopyCaptureSession) void {
        if (self.toplevel_handle) |h| c.ext_foreign_toplevel_handle_v1_destroy(h);
        if (self.toplevel_src_mgr) |tm| c.ext_foreign_toplevel_image_capture_source_manager_v1_destroy(tm);
        if (self.source_mgr) |sm| c.ext_output_image_capture_source_manager_v1_destroy(sm);
        if (self.output) |o| c.wl_output_destroy(o);
    }

    pub fn deinit(self: *CopyCaptureSession) void {
        self.detachCursorSink();
        if (self.session) |s| c.ext_image_copy_capture_session_v1_destroy(s);
        if (self.source) |src| c.ext_image_capture_source_v1_destroy(src);
        self.destroyTargetObjects();
        if (self.seat) |st| c.wl_seat_destroy(st);
        if (self.dmabuf) |d| c.zwp_linux_dmabuf_v1_destroy(d);
        if (self.capture_mgr) |cm| c.ext_image_copy_capture_manager_v1_destroy(cm);
        if (self.display) |d| c.wl_display_disconnect(d);
        if (self.allocator) |alloc| self.formats.deinit(alloc);
        self.* = .{};
    }

    pub fn advertisedFormats(self: *const CopyCaptureSession) []const FormatModifierPair {
        return self.formats.items;
    }

    pub fn beginConstraintBatch(self: *CopyCaptureSession) void {
        if (self.session_done) {
            self.session_done = false;
            self.formats.clearRetainingCapacity();
            self.constraint_alloc_failed = false;
        }
    }

    pub fn recordBufferSize(self: *CopyCaptureSession, width: u32, height: u32) void {
        self.beginConstraintBatch();
        self.width = width;
        self.height = height;
    }

    pub fn recordShmFormat(self: *CopyCaptureSession) void {
        self.beginConstraintBatch();
    }

    pub fn recordDmabufDevice(self: *CopyCaptureSession, major: u32, minor: u32) void {
        self.beginConstraintBatch();
        self.device_major = major;
        self.device_minor = minor;
    }

    fn appendUniqueFormatPair(self: *CopyCaptureSession, format: u32, modifier: u64) void {
        if (self.constraint_alloc_failed) return;
        for (self.formats.items) |existing| {
            if (existing.format == format and existing.modifier == modifier) return;
        }
        const alloc = self.allocator orelse {
            self.constraint_alloc_failed = true;
            return;
        };
        self.formats.append(alloc, .{ .format = format, .modifier = modifier }) catch |err| {
            std.log.err("failed to retain dmabuf format pair: {s}", .{@errorName(err)});
            self.constraint_alloc_failed = true;
        };
    }

    pub fn recordDmabufFormat(self: *CopyCaptureSession, format: u32, modifiers: []const u64) void {
        self.beginConstraintBatch();
        if (!isSupportedRgbDrmFormat(format)) return;

        if (modifiers.len == 0) {
            self.appendUniqueFormatPair(format, common.drm_mod_invalid);
            return;
        }
        for (modifiers) |mod| {
            self.appendUniqueFormatPair(format, mod);
        }
    }

    pub fn markSessionDone(self: *CopyCaptureSession) void {
        self.session_done = true;
    }

    pub fn markSessionStopped(self: *CopyCaptureSession) void {
        self.session_stopped = true;
    }

    pub fn validateBufferDimensions(self: *const CopyCaptureSession, width: u32, height: u32) CaptureError!void {
        if (width != self.width or height != self.height) {
            return CaptureError.BufferConstraints;
        }
    }

    /// Perform one bounded poll step against the Wayland display and optional stop_fd.
    fn pollDispatchStep(self: *CopyCaptureSession, stop_fd: ?std.posix.fd_t, deadline_ms: ?u64) CaptureError!void {
        const dpy = self.display orelse return CaptureError.SessionStopped;
        if (c.wl_display_prepare_read(dpy) != 0) {
            if (c.wl_display_dispatch_pending(dpy) < 0) return CaptureError.DispatchFailed;
            return;
        }

        const timeout_ms = remainingTimeoutMs(deadline_ms) catch |err| {
            c.wl_display_cancel_read(dpy);
            return err;
        };

        var pfd_list = [_]std.posix.pollfd{
            .{ .fd = c.wl_display_get_fd(dpy), .events = std.posix.POLL.IN, .revents = 0 },
            .{
                .fd = stop_fd orelse -1,
                .events = if (stop_fd != null) std.posix.POLL.IN else 0,
                .revents = 0,
            },
        };

        const poll_count: usize = if (stop_fd != null) 2 else 1;
        const ret = std.posix.poll(pfd_list[0..poll_count], timeout_ms) catch |err| {
            c.wl_display_cancel_read(dpy);
            std.log.err("poll failed in capture loop: {s}", .{@errorName(err)});
            return CaptureError.DispatchFailed;
        };

        if (ret == 0) {
            c.wl_display_cancel_read(dpy);
            return CaptureError.Timeout;
        }

        if (stop_fd != null and (pfd_list[1].revents & std.posix.POLL.IN) != 0) {
            c.wl_display_cancel_read(dpy);
            return CaptureError.Interrupted;
        }

        if (c.wl_display_read_events(dpy) < 0) return CaptureError.DispatchFailed;
        if (c.wl_display_dispatch_pending(dpy) < 0) return CaptureError.DispatchFailed;
    }

    pub fn waitConstraints(self: *CopyCaptureSession, stop_fd: ?std.posix.fd_t, deadline_ms: ?u64) CaptureError!void {
        while (!self.session_done and !self.session_stopped) {
            try self.pollDispatchStep(stop_fd, deadline_ms);
        }
        if (self.session_stopped) return CaptureError.SessionStopped;
        if (self.constraint_alloc_failed) return CaptureError.OutOfMemory;
    }

    fn mapFailureReason(reason: u32) CaptureError {
        if (reason == c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_STOPPED) return CaptureError.SessionStopped;
        if (reason == c.EXT_IMAGE_COPY_CAPTURE_FRAME_V1_FAILURE_REASON_BUFFER_CONSTRAINTS) return CaptureError.BufferConstraints;
        return CaptureError.CaptureFailed;
    }

    /// Request a frame capture into the provided DMA-BUF Wayland buffer.
    pub fn captureFrame(
        self: *CopyCaptureSession,
        dmabuf_buf: *const dmabuf_mod.DmabufBuffer,
        stop_fd: ?std.posix.fd_t,
        deadline_ms: ?u64,
    ) CaptureError!u64 {
        const dpy = self.display orelse return CaptureError.SessionStopped;
        const sess = self.session orelse return CaptureError.SessionStopped;

        try self.waitConstraints(stop_fd, deadline_ms);
        try self.validateBufferDimensions(dmabuf_buf.width, dmabuf_buf.height);
        _ = try remainingTimeoutMs(deadline_ms);

        self.frame_ready = false;
        self.frame_failed = false;
        self.frame_transform = c.WL_OUTPUT_TRANSFORM_NORMAL;

        const frame = c.ext_image_copy_capture_session_v1_create_frame(sess) orelse {
            return CaptureError.CaptureFailed;
        };
        defer {
            c.ext_image_copy_capture_frame_v1_destroy(frame);
            _ = c.wl_display_flush(dpy);
        }

        _ = c.ext_image_copy_capture_frame_v1_add_listener(frame, &frame_listener, self);
        c.ext_image_copy_capture_frame_v1_attach_buffer(frame, dmabuf_buf.buffer);
        c.ext_image_copy_capture_frame_v1_damage_buffer(frame, 0, 0, @intCast(dmabuf_buf.width), @intCast(dmabuf_buf.height));
        c.ext_image_copy_capture_frame_v1_capture(frame);

        if (c.wl_display_flush(dpy) < 0) return CaptureError.DispatchFailed;

        while (!self.frame_ready and !self.frame_failed and !self.session_stopped) {
            try self.pollDispatchStep(stop_fd, deadline_ms);
        }

        if (self.session_stopped) return CaptureError.SessionStopped;
        if (self.frame_failed) return mapFailureReason(self.frame_failure_reason);

        return common.VfrClock.parseWaylandTimestamp(self.pts_sec_hi, self.pts_sec_lo, self.pts_nsec);
    }
};

const RegistryBindCtx = struct {
    session: *CopyCaptureSession,
    want_window: bool = false,
    outputs: OutputEnumState = .{},
    toplevels: toplevel_mod.ToplevelEnumState = .{},
};

fn bindTargetGlobal(bind_ctx: *RegistryBindCtx, reg: ?*c.wl_registry, name: u32, span: []const u8, ver: u32) bool {
    const self = bind_ctx.session;
    if (!bind_ctx.want_window and std.mem.eql(u8, span, "wl_output")) {
        bindOutputSlot(&bind_ctx.outputs, reg, name, ver);
        return true;
    }
    if (std.mem.eql(u8, span, "ext_output_image_capture_source_manager_v1")) {
        self.source_mgr = @ptrCast(c.wl_registry_bind(reg, name, &c.ext_output_image_capture_source_manager_v1_interface, 1));
        return true;
    }
    if (bind_ctx.want_window and std.mem.eql(u8, span, "ext_foreign_toplevel_list_v1")) {
        toplevel_mod.bindToplevelList(&bind_ctx.toplevels, reg, name);
        return true;
    }
    if (bind_ctx.want_window and std.mem.eql(u8, span, "ext_foreign_toplevel_image_capture_source_manager_v1")) {
        self.toplevel_src_mgr = @ptrCast(c.wl_registry_bind(
            reg,
            name,
            &c.ext_foreign_toplevel_image_capture_source_manager_v1_interface,
            1,
        ));
        return true;
    }
    return false;
}

// C Trampolines
fn registryGlobal(data: ?*anyopaque, reg: ?*c.wl_registry, name: u32, iface: [*c]const u8, ver: u32) callconv(.c) void {
    const bind_ctx: *RegistryBindCtx = @ptrCast(@alignCast(data));
    const self = bind_ctx.session;
    const span = std.mem.span(iface);

    if (bindTargetGlobal(bind_ctx, reg, name, span, ver)) return;
    if (std.mem.eql(u8, span, "ext_image_copy_capture_manager_v1")) {
        self.capture_mgr = @ptrCast(c.wl_registry_bind(reg, name, &c.ext_image_copy_capture_manager_v1_interface, 1));
        return;
    }
    if (std.mem.eql(u8, span, "zwp_linux_dmabuf_v1")) {
        if (isSupportedDmabufVersion(ver)) {
            self.dmabuf = @ptrCast(c.wl_registry_bind(reg, name, &c.zwp_linux_dmabuf_v1_interface, @min(ver, 4)));
        }
        return;
    }
    if (std.mem.eql(u8, span, "wl_seat") and self.seat == null) {
        if (c.wl_registry_bind(reg, name, &c.wl_seat_interface, 1)) |raw_seat| {
            const seat: *c.wl_seat = @ptrCast(raw_seat);
            self.seat = seat;
            _ = c.wl_seat_add_listener(seat, &seat_listener, self);
        }
        return;
    }
}

fn seatCapabilities(data: ?*anyopaque, seat: ?*c.wl_seat, caps: u32) callconv(.c) void {
    _ = seat;
    const self: *CopyCaptureSession = @ptrCast(@alignCast(data));
    self.seat_capabilities_seen = true;
    self.seat_has_pointer = (caps & c.WL_SEAT_CAPABILITY_POINTER) != 0;
}

fn seatName(data: ?*anyopaque, seat: ?*c.wl_seat, name: [*c]const u8) callconv(.c) void {
    _ = data;
    _ = seat;
    _ = name;
}

const seat_listener = c.wl_seat_listener{
    .capabilities = seatCapabilities,
    .name = seatName,
};

fn cursorEnter(data: ?*anyopaque, cs: ?*c.ext_image_copy_capture_cursor_session_v1) callconv(.c) void {
    _ = cs;
    const self: *CopyCaptureSession = @ptrCast(@alignCast(data));
    self.emitCursorEvent(.{ .kind = .enter, .time_ns = common.clock.monotonicNs() });
}

fn cursorLeave(data: ?*anyopaque, cs: ?*c.ext_image_copy_capture_cursor_session_v1) callconv(.c) void {
    _ = cs;
    const self: *CopyCaptureSession = @ptrCast(@alignCast(data));
    self.emitCursorEvent(.{ .kind = .leave, .time_ns = common.clock.monotonicNs() });
}

fn cursorPosition(data: ?*anyopaque, cs: ?*c.ext_image_copy_capture_cursor_session_v1, x: i32, y: i32) callconv(.c) void {
    _ = cs;
    const self: *CopyCaptureSession = @ptrCast(@alignCast(data));
    self.emitCursorEvent(.{ .kind = .move, .time_ns = common.clock.monotonicNs(), .x = x, .y = y });
}

fn cursorHotspot(data: ?*anyopaque, cs: ?*c.ext_image_copy_capture_cursor_session_v1, x: i32, y: i32) callconv(.c) void {
    _ = cs;
    const self: *CopyCaptureSession = @ptrCast(@alignCast(data));
    self.emitCursorEvent(.{ .kind = .hotspot, .time_ns = common.clock.monotonicNs(), .x = x, .y = y });
}

const cursor_session_listener = c.ext_image_copy_capture_cursor_session_v1_listener{
    .enter = cursorEnter,
    .leave = cursorLeave,
    .position = cursorPosition,
    .hotspot = cursorHotspot,
};

fn registryGlobalRemove(data: ?*anyopaque, reg: ?*c.wl_registry, name: u32) callconv(.c) void {
    _ = data;
    _ = reg;
    _ = name;
}

const registry_listener = c.wl_registry_listener{
    .global = registryGlobal,
    .global_remove = registryGlobalRemove,
};

fn probeRegistryGlobal(data: ?*anyopaque, reg: ?*c.wl_registry, name: u32, iface: [*c]const u8, ver: u32) callconv(.c) void {
    _ = reg;
    _ = name;
    const caps: *WaylandCapabilities = @ptrCast(@alignCast(data));
    const span = std.mem.span(iface);
    if (std.mem.eql(u8, span, "ext_image_copy_capture_manager_v1")) caps.copy_capture_ok = true;
    if (std.mem.eql(u8, span, "ext_output_image_capture_source_manager_v1")) caps.source_mgr_ok = true;
    if (std.mem.eql(u8, span, "zwp_linux_dmabuf_v1") and isSupportedDmabufVersion(ver)) caps.dmabuf_ok = true;
    if (std.mem.eql(u8, span, "ext_foreign_toplevel_list_v1")) caps.toplevel_list_ok = true;
    if (std.mem.eql(u8, span, "ext_foreign_toplevel_image_capture_source_manager_v1")) caps.toplevel_source_mgr_ok = true;
}

const probe_registry_listener = c.wl_registry_listener{
    .global = probeRegistryGlobal,
    .global_remove = registryGlobalRemove,
};

/// Probe Wayland display connectivity and required capture/dmabuf globals.
pub fn probeWaylandCapabilities(wayland_display: ?[*:0]const u8) WaylandCapabilities {
    var caps = WaylandCapabilities{};
    const dpy = c.wl_display_connect(wayland_display) orelse return caps;
    defer c.wl_display_disconnect(dpy);
    caps.wayland_ok = true;

    const reg = c.wl_display_get_registry(dpy) orelse return caps;
    defer c.wl_registry_destroy(reg);

    _ = c.wl_registry_add_listener(reg, &probe_registry_listener, &caps);
    _ = c.wl_display_roundtrip(dpy);
    return caps;
}

fn sessionBufferSize(data: ?*anyopaque, sess: ?*c.ext_image_copy_capture_session_v1, w: u32, h: u32) callconv(.c) void {
    _ = sess;
    const self: *CopyCaptureSession = @ptrCast(@alignCast(data));
    self.recordBufferSize(w, h);
}

fn sessionShmFormat(data: ?*anyopaque, sess: ?*c.ext_image_copy_capture_session_v1, format: u32) callconv(.c) void {
    _ = sess;
    _ = format;
    const self: *CopyCaptureSession = @ptrCast(@alignCast(data));
    self.recordShmFormat();
}

fn sessionDmabufDevice(data: ?*anyopaque, sess: ?*c.ext_image_copy_capture_session_v1, dev_array: [*c]c.wl_array) callconv(.c) void {
    _ = sess;
    const self: *CopyCaptureSession = @ptrCast(@alignCast(data));
    if (dev_array == null or dev_array.*.size < @sizeOf(c.dev_t) or dev_array.*.data == null) {
        self.recordShmFormat();
        return;
    }

    var dev: c.dev_t = 0;
    const src: [*]const u8 = @ptrCast(dev_array.*.data);
    @memcpy(std.mem.asBytes(&dev), src[0..@sizeOf(c.dev_t)]);
    const major: u32 = @intCast(((dev >> 8) & 0xfff) | ((dev >> 32) & ~@as(c.dev_t, 0xfff)));
    const minor: u32 = @intCast((dev & 0xff) | ((dev >> 12) & ~@as(c.dev_t, 0xff)));
    self.recordDmabufDevice(major, minor);
}

fn sessionDmabufFormat(data: ?*anyopaque, sess: ?*c.ext_image_copy_capture_session_v1, format: u32, modifiers: [*c]c.wl_array) callconv(.c) void {
    _ = sess;
    const self: *CopyCaptureSession = @ptrCast(@alignCast(data));

    if (modifiers == null or modifiers.*.data == null or modifiers.*.size < @sizeOf(u64)) {
        self.recordDmabufFormat(format, &.{});
        return;
    }

    const total = modifiers.*.size / @sizeOf(u64);
    const bytes: [*]const u8 = @ptrCast(modifiers.*.data);
    var chunk: [64]u64 = undefined;
    var offset: usize = 0;
    while (offset < total) {
        const chunk_len = @min(total - offset, chunk.len);
        for (0..chunk_len) |i| {
            const byte_off = (offset + i) * @sizeOf(u64);
            @memcpy(std.mem.asBytes(&chunk[i]), bytes[byte_off .. byte_off + @sizeOf(u64)]);
        }
        self.recordDmabufFormat(format, chunk[0..chunk_len]);
        offset += chunk_len;
    }
}

fn sessionDone(data: ?*anyopaque, sess: ?*c.ext_image_copy_capture_session_v1) callconv(.c) void {
    _ = sess;
    const self: *CopyCaptureSession = @ptrCast(@alignCast(data));
    self.markSessionDone();
}

fn sessionStopped(data: ?*anyopaque, sess: ?*c.ext_image_copy_capture_session_v1) callconv(.c) void {
    _ = sess;
    const self: *CopyCaptureSession = @ptrCast(@alignCast(data));
    self.markSessionStopped();
}

const session_listener = c.ext_image_copy_capture_session_v1_listener{
    .buffer_size = sessionBufferSize,
    .shm_format = sessionShmFormat,
    .dmabuf_device = sessionDmabufDevice,
    .dmabuf_format = sessionDmabufFormat,
    .done = sessionDone,
    .stopped = sessionStopped,
};

fn frameTransform(data: ?*anyopaque, frame: ?*c.ext_image_copy_capture_frame_v1, transform: u32) callconv(.c) void {
    _ = frame;
    const self: *CopyCaptureSession = @ptrCast(@alignCast(data));
    self.frame_transform = transform;
}

fn frameDamage(data: ?*anyopaque, frame: ?*c.ext_image_copy_capture_frame_v1, x: i32, y: i32, w: i32, h: i32) callconv(.c) void {
    _ = data;
    _ = frame;
    _ = x;
    _ = y;
    _ = w;
    _ = h;
}

fn framePresentationTime(data: ?*anyopaque, frame: ?*c.ext_image_copy_capture_frame_v1, hi: u32, lo: u32, ns: u32) callconv(.c) void {
    _ = frame;
    const self: *CopyCaptureSession = @ptrCast(@alignCast(data));
    self.pts_sec_hi = hi;
    self.pts_sec_lo = lo;
    self.pts_nsec = ns;
}

fn frameReady(data: ?*anyopaque, frame: ?*c.ext_image_copy_capture_frame_v1) callconv(.c) void {
    _ = frame;
    const self: *CopyCaptureSession = @ptrCast(@alignCast(data));
    self.frame_ready = true;
}

fn frameFailed(data: ?*anyopaque, frame: ?*c.ext_image_copy_capture_frame_v1, reason: u32) callconv(.c) void {
    _ = frame;
    const self: *CopyCaptureSession = @ptrCast(@alignCast(data));
    self.frame_failed = true;
    self.frame_failure_reason = reason;
}

const frame_listener = c.ext_image_copy_capture_frame_v1_listener{
    .transform = frameTransform,
    .damage = frameDamage,
    .presentation_time = framePresentationTime,
    .ready = frameReady,
    .failed = frameFailed,
};

test "sessionOptionsBitmask maps paint_cursors to protocol PAINT_CURSORS bit" {
    try std.testing.expectEqual(@as(u32, c.EXT_IMAGE_COPY_CAPTURE_MANAGER_V1_OPTIONS_PAINT_CURSORS), sessionOptionsBitmask(true));
    try std.testing.expectEqual(@as(u32, 0), sessionOptionsBitmask(false));
    const defaults = SessionOptions{};
    try std.testing.expect(defaults.paint_cursors);
    try std.testing.expect(defaults.output_name == null);
}

test "cursor session trampolines forward enter, move, hotspot, leave and respect seat capability" {
    const Log = struct {
        events: [4]CursorEvent = undefined,
        count: usize = 0,
        fn onEvent(ctx: ?*anyopaque, ev: CursorEvent) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.events[self.count] = ev;
            self.count += 1;
        }
    };

    var sess = CopyCaptureSession{};
    // Safe no-op without attached sink
    cursorEnter(&sess, null);
    cursorPosition(&sess, null, 10, 20);
    try std.testing.expect(!sess.attachCursorSink(.{ .ctx = null, .on_event = Log.onEvent }));

    seatCapabilities(&sess, null, c.WL_SEAT_CAPABILITY_KEYBOARD);
    try std.testing.expect(sess.seat_capabilities_seen);
    try std.testing.expect(!sess.seat_has_pointer);
    seatCapabilities(&sess, null, c.WL_SEAT_CAPABILITY_POINTER);
    try std.testing.expect(sess.seat_has_pointer);

    var log = Log{};
    sess.cursor_sink = .{ .ctx = &log, .on_event = Log.onEvent };
    cursorEnter(&sess, null);
    cursorPosition(&sess, null, 640, 360);
    cursorHotspot(&sess, null, 4, 8);
    cursorLeave(&sess, null);

    try std.testing.expectEqual(@as(usize, 4), log.count);
    try std.testing.expectEqual(CursorEventKind.enter, log.events[0].kind);
    try std.testing.expectEqual(CursorEventKind.move, log.events[1].kind);
    try std.testing.expectEqual(@as(i32, 640), log.events[1].x);
    try std.testing.expectEqual(@as(i32, 360), log.events[1].y);
    try std.testing.expect(log.events[1].time_ns > 0);
    try std.testing.expectEqual(CursorEventKind.hotspot, log.events[2].kind);
    try std.testing.expectEqual(@as(i32, 4), log.events[2].x);
    try std.testing.expectEqual(@as(i32, 8), log.events[2].y);
    try std.testing.expectEqual(CursorEventKind.leave, log.events[3].kind);
}

test "probeRegistryGlobal classifies capture, dmabuf, and toplevel globals" {
    var caps = WaylandCapabilities{};

    probeRegistryGlobal(&caps, null, 0, "ext_image_copy_capture_manager_v1", 1);
    probeRegistryGlobal(&caps, null, 0, "ext_output_image_capture_source_manager_v1", 1);
    probeRegistryGlobal(&caps, null, 0, "ext_foreign_toplevel_list_v1", 1);
    try std.testing.expect(caps.copy_capture_ok and caps.source_mgr_ok and caps.toplevel_list_ok);
    try std.testing.expect(!caps.windowCaptureOk());
    probeRegistryGlobal(&caps, null, 0, "ext_foreign_toplevel_image_capture_source_manager_v1", 1);
    try std.testing.expect(caps.windowCaptureOk());
    try std.testing.expect(!caps.dmabuf_ok);

    // dmabuf only counts at a supported version; toplevel does not depend on version.
    probeRegistryGlobal(&caps, null, 0, "zwp_linux_dmabuf_v1", 1);
    try std.testing.expect(!caps.dmabuf_ok);
    probeRegistryGlobal(&caps, null, 0, "zwp_linux_dmabuf_v1", 4);
    try std.testing.expect(caps.dmabuf_ok);
}

test "CopyCaptureSession struct initialization and deadline math" {
    var sess = CopyCaptureSession{};
    try std.testing.expectEqual(@as(usize, 0), sess.advertisedFormats().len);
    try std.testing.expectEqual(@as(i32, -1), try CopyCaptureSession.remainingTimeoutMs(null));
    try std.testing.expectError(CaptureError.Timeout, CopyCaptureSession.remainingTimeoutMs(0));
    try std.testing.expect(!isSupportedDmabufVersion(1));
    try std.testing.expect(isSupportedDmabufVersion(2));
}

test "CopyCaptureSession constraint retention filters non-RGB formats and resets batches" {
    var sess = CopyCaptureSession{ .allocator = std.testing.allocator };
    defer sess.deinit();
    sess.recordBufferSize(1920, 1080);

    var nv12_mods: [150]u64 = undefined;
    for (&nv12_mods, 0..) |*m, idx| m.* = @intCast(idx + 1);
    sess.recordDmabufFormat(c.DRM_FORMAT_NV12, &nv12_mods);
    sess.recordDmabufFormat(c.DRM_FORMAT_XRGB8888, &.{ common.drm_mod_linear, common.drm_mod_linear });
    sess.markSessionDone();

    try std.testing.expectEqual(@as(usize, 1), sess.advertisedFormats().len);
    try std.testing.expectEqual(c.DRM_FORMAT_XRGB8888, sess.advertisedFormats()[0].format);
    try std.testing.expectEqual(common.drm_mod_linear, sess.advertisedFormats()[0].modifier);
    try sess.validateBufferDimensions(1920, 1080);

    // Constraint update after session_done clears previous formats and invalidates old buffer dimensions
    sess.recordBufferSize(1280, 720);
    try std.testing.expectEqual(@as(usize, 0), sess.advertisedFormats().len);
    try std.testing.expectError(CaptureError.BufferConstraints, sess.validateBufferDimensions(1920, 1080));

    sess.recordDmabufFormat(c.DRM_FORMAT_ARGB8888, &.{});
    sess.markSessionDone();
    try std.testing.expectEqual(@as(usize, 1), sess.advertisedFormats().len);
    try std.testing.expectEqual(c.DRM_FORMAT_ARGB8888, sess.advertisedFormats()[0].format);
    try std.testing.expectEqual(common.drm_mod_invalid, sess.advertisedFormats()[0].modifier);
    try std.testing.expect(!sess.constraint_alloc_failed);
}

test "CopyCaptureSession retains arbitrary modifier counts across formats without truncation" {
    var sess = CopyCaptureSession{ .allocator = std.testing.allocator };
    defer sess.deinit();
    sess.recordBufferSize(1920, 1080);

    var argb_mods: [300]u64 = undefined;
    for (&argb_mods, 0..) |*m, idx| m.* = @intCast(idx + 1);
    sess.recordDmabufFormat(c.DRM_FORMAT_ARGB8888, &argb_mods);
    sess.recordDmabufFormat(c.DRM_FORMAT_XRGB8888, &.{common.drm_mod_linear});
    sess.markSessionDone();

    try std.testing.expect(!sess.constraint_alloc_failed);
    try std.testing.expectEqual(@as(usize, 301), sess.advertisedFormats().len);
    const last = sess.advertisedFormats()[sess.advertisedFormats().len - 1];
    try std.testing.expectEqual(c.DRM_FORMAT_XRGB8888, last.format);
    try std.testing.expectEqual(common.drm_mod_linear, last.modifier);
}
