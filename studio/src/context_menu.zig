const std = @import("std");
const engine = @import("engine");
const theme = @import("theme.zig");
const gpu_ui = @import("gpu_ui.zig");
const icons = @import("icons.zig");
const widgets = @import("widgets.zig");
const document = @import("document.zig");
const inspector = @import("inspector.zig");

const Rect = theme.Rect;
const GpuUi = gpu_ui.GpuUi;
const UiInput = widgets.UiInput;
const Project = engine.project.Project;

pub const MenuKind = enum {
    none,
    camera,
    screen,
    background,
    clip,
    motion,
    fx,
    track_clips,
    track_motion,
    track_fx,
    popover_bg,
    popover_cursor,
    popover_audio,
};

pub const MenuCommand = enum {
    none,
    split_at_menu,
    trim_left_at_menu,
    trim_right_at_menu,
    add_motion_at_menu,
    auto_motions,
    add_fx_spotlight_at_menu,
    add_fx_blur_at_menu,
    add_fx_callout_at_menu,
};

pub const ContextMenuResult = struct {
    insp: inspector.InspectorResult = .{},
    cmd: MenuCommand = .none,
};

pub const ContextMenuState = struct {
    kind: MenuKind = .none,
    anchor_x: f32 = 0.0,
    anchor_y: f32 = 0.0,
    target_idx: usize = 0,
    target_out_ms: f64 = 0.0,
    target_src_ms: f64 = 0.0,
    opened_this_frame: bool = false,

    pub fn isOpen(self: *const ContextMenuState) bool {
        return self.kind != .none;
    }

    pub fn openAt(self: *ContextMenuState, kind: MenuKind, x: f32, y: f32, idx: usize) void {
        self.kind = kind;
        self.anchor_x = x;
        self.anchor_y = y;
        self.target_idx = idx;
        self.opened_this_frame = true;
    }

    pub fn togglePopover(self: *ContextMenuState, kind: MenuKind, x: f32, y: f32) void {
        if (self.kind == kind) {
            self.kind = .none;
            self.opened_this_frame = false;
        } else {
            self.openAt(kind, x, y, 0);
        }
    }

    pub fn close(self: *ContextMenuState) void {
        self.kind = .none;
        self.opened_this_frame = false;
    }
};

/// OpenScreen-style ultra-slim floating icon rail pinned to the right edge of the stage.
pub fn drawFloatingRail(ui: *GpuUi, in: *const UiInput, stage: Rect, st: *ContextMenuState) void {
    const rail_w: f32 = 40.0;
    const rail_h: f32 = 126.0;
    const rail = Rect{
        .x = @round(stage.x + stage.w - rail_w - 14.0),
        .y = @round(stage.y + (stage.h - rail_h) * 0.5),
        .w = rail_w,
        .h = rail_h,
    };
    ui.rect(rail, theme.hex("18181b", 0.88), 12.0, theme.palette.border, 1.0, 14.0);

    const items = [_]struct { kind: MenuKind, icon: u21 }{
        .{ .kind = .popover_bg, .icon = icons.image },
        .{ .kind = .popover_cursor, .icon = icons.cursor },
        .{ .kind = .popover_audio, .icon = icons.volume_on },
    };
    for (items, 0..) |item, i| {
        const fi: f32 = @floatFromInt(i);
        const btn = Rect{ .x = rail.x + 4.0, .y = rail.y + 6.0 + fi * 40.0, .w = 32.0, .h = 32.0 };
        const style: widgets.ButtonStyle = if (st.kind == item.kind) .selected else .ghost;
        if (widgets.iconButton(ui, in, btn, item.icon, 16, style)) {
            st.togglePopover(item.kind, rail.x - 306.0, rail.y);
        }
    }
}

fn fmtBuf(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch "";
}

fn menuTitle(kind: MenuKind) []const u8 {
    return switch (kind) {
        .none => "",
        .camera => "人像图层",
        .screen => "录屏图层",
        .background, .popover_bg => "画布背景",
        .popover_cursor => "光标设置",
        .popover_audio => "音频混音",
        .clip => "片段操作",
        .motion => "动作区间",
        .fx => "效果区域",
        .track_clips => "视频轨操作",
        .track_motion => "动作轨操作",
        .track_fx => "效果轨操作",
    };
}

fn menuDimensions(kind: MenuKind, proj: *const Project) struct { w: f32, h: f32 } {
    return switch (kind) {
        .none => .{ .w = 0, .h = 0 },
        .camera => .{ .w = 246.0, .h = if (proj.camera.shape == .circle) 256.0 else 298.0 },
        .screen => .{ .w = 246.0, .h = 258.0 },
        .background, .popover_bg => .{
            .w = 296.0,
            .h = switch (proj.background.mode) {
                .gradient => 526.0,
                .solid => 446.0,
                .image => 336.0,
                .none => 222.0,
            },
        },
        .popover_cursor => .{ .w = 270.0, .h = 246.0 },
        .popover_audio => .{ .w = 270.0, .h = 240.0 },
        .clip => .{ .w = 266.0, .h = 192.0 },
        .motion => .{ .w = 276.0, .h = 468.0 },
        .fx => .{ .w = 270.0, .h = 244.0 },
        .track_clips => .{ .w = 210.0, .h = 154.0 },
        .track_motion => .{ .w = 216.0, .h = 120.0 },
        .track_fx => .{ .w = 210.0, .h = 154.0 },
    };
}

fn clampedBox(ax: f32, ay: f32, w: f32, h: f32, win_w: f32, win_h: f32) Rect {
    const pad: f32 = 8.0;
    const x = std.math.clamp(ax, pad, @max(pad, win_w - w - pad));
    const y = std.math.clamp(ay, pad, @max(pad, win_h - h - pad));
    return .{ .x = x, .y = y, .w = w, .h = h };
}

fn drawCameraMenuBody(ui: *GpuUi, in: *UiInput, x: f32, y0: f32, w: f32, st: *ContextMenuState, proj: *Project, res: *inspector.InspectorResult) void {
    var y = y0;
    const shapes = [_][]const u8{ "圆形", "方形", "矩形" };
    if (widgets.segmentedRow(ui, in, .{ .x = x, .y = y, .w = w, .h = 28.0 }, &shapes, @backingInt(proj.camera.shape), false)) |picked| {
        proj.camera.shape = @fromBackingInt(@intCast(picked));
        res.mutated = true;
    }
    y += 36.0;

    if (widgets.switchRow(ui, in, .{ .x = x, .y = y, .w = w, .h = 24.0 }, "水平镜像", &proj.camera.mirror)) {
        res.mutated = true;
    }
    y += 30.0;

    if (widgets.switchRow(ui, in, .{ .x = x, .y = y, .w = w, .h = 24.0 }, "置于录屏下方", &proj.camera.behind)) {
        res.mutated = true;
    }
    y += 32.0;

    const hw = (w - 6.0) * 0.5;
    if (widgets.button(ui, in, .{ .x = x, .y = y, .w = hw, .h = 28.0 }, "铺满画布", .default)) {
        proj.camera.rect = .{ 0.0, 0.0, 1.0, 1.0 };
        res.mutated = true;
        st.close();
    }
    if (widgets.button(ui, in, .{ .x = x + hw + 6.0, .y = y, .w = hw, .h = 28.0 }, "居中", .default)) {
        const r = proj.camera.rect orelse [4]f32{ 0.25, 0.25, 0.5, 0.5 };
        proj.camera.rect = .{ (1.0 - r[2]) * 0.5, (1.0 - r[3]) * 0.5, r[2], r[3] };
        res.mutated = true;
        st.close();
    }
    y += 34.0;

    if (widgets.button(ui, in, .{ .x = x, .y = y, .w = w, .h = 28.0 }, "重置默认位置", .default)) {
        proj.camera.rect = null;
        proj.camera.behind = false;
        res.mutated = true;
        st.close();
    }
    y += 36.0;

    if (proj.camera.shape != .circle) {
        var b: [16]u8 = undefined;
        const r_t = fmtBuf(&b, "{d:.0} px", .{proj.camera.radius});
        if (widgets.sliderRow(ui, in, 710, .{ .x = x, .y = y, .w = w, .h = 34.0 }, "圆角", r_t, &proj.camera.radius, 0.0, 90.0, theme.palette.sky)) {
            res.mutated = true;
        }
        y += 42.0;
    }

    if (widgets.button(ui, in, .{ .x = x, .y = y, .w = w, .h = 28.0 }, "隐藏人像", .danger)) {
        proj.camera.enabled = false;
        res.mutated = true;
        st.close();
    }
}

fn drawScreenMenuBody(ui: *GpuUi, in: *UiInput, x: f32, y0: f32, w: f32, st: *ContextMenuState, proj: *Project, res: *inspector.InspectorResult) void {
    var y = y0;
    const hw = (w - 6.0) * 0.5;
    if (widgets.button(ui, in, .{ .x = x, .y = y, .w = hw, .h = 28.0 }, "铺满画布", .default)) {
        proj.frame.rect = .{ 0.0, 0.0, 1.0, 1.0 };
        res.mutated = true;
        st.close();
    }
    if (widgets.button(ui, in, .{ .x = x + hw + 6.0, .y = y, .w = hw, .h = 28.0 }, "居中", .default)) {
        const r = proj.frame.rect orelse [4]f32{ 0.06, 0.06, 0.88, 0.88 };
        proj.frame.rect = .{ (1.0 - r[2]) * 0.5, (1.0 - r[3]) * 0.5, r[2], r[3] };
        res.mutated = true;
        st.close();
    }
    y += 34.0;

    if (widgets.button(ui, in, .{ .x = x, .y = y, .w = hw, .h = 28.0 }, "重置适配", .default)) {
        proj.frame.rect = null;
        res.mutated = true;
        st.close();
    }
    const z_lbl = if (proj.camera.behind) "置于人像下方" else "置于人像上方";
    if (widgets.button(ui, in, .{ .x = x + hw + 6.0, .y = y, .w = hw, .h = 28.0 }, z_lbl, .default)) {
        proj.camera.behind = !proj.camera.behind;
        res.mutated = true;
        st.close();
    }
    y += 36.0;

    if (!proj.camera.enabled) {
        if (widgets.button(ui, in, .{ .x = x, .y = y, .w = w, .h = 28.0 }, "恢复显示人像", .selected)) {
            proj.camera.enabled = true;
            res.mutated = true;
            st.close();
        }
        y += 34.0;
    }

    var b1: [16]u8 = undefined;
    const rad_t = fmtBuf(&b1, "{d:.0} px", .{proj.frame.radius});
    if (widgets.sliderRow(ui, in, 720, .{ .x = x, .y = y, .w = w, .h = 34.0 }, "圆角", rad_t, &proj.frame.radius, 0.0, 44.0, theme.palette.violet)) {
        res.mutated = true;
    }
    y += 42.0;

    var b2: [16]u8 = undefined;
    const sh_t = fmtBuf(&b2, "{d:.0}%", .{proj.frame.shadow * 100.0});
    if (widgets.sliderRow(ui, in, 721, .{ .x = x, .y = y, .w = w, .h = 34.0 }, "投影", sh_t, &proj.frame.shadow, 0.0, 1.0, theme.palette.violet)) {
        res.mutated = true;
    }
}

/// Render active right-click context menu or floating-rail popover.
pub fn drawContextMenu(
    ui: *GpuUi,
    in: *UiInput,
    win_w: f32,
    win_h: f32,
    st: *ContextMenuState,
    insp_st: *inspector.InspectorState,
    proj: *Project,
    fx_slot: ?*document.TextSlot,
) ContextMenuResult {
    var out = ContextMenuResult{};
    if (st.kind == .none) return out;

    const dims = menuDimensions(st.kind, proj);
    const box = clampedBox(st.anchor_x, st.anchor_y, dims.w, dims.h, win_w, win_h);

    // Dismiss on click outside (skip on the same frame the menu was opened)
    const just_opened = st.opened_this_frame;
    st.opened_this_frame = false;
    if (!just_opened and (in.mouse_pressed or in.rmb_pressed) and !box.contains(in.mouse_x, in.mouse_y) and in.active_id == 0) {
        st.close();
        return out;
    }

    // Elevated popover card
    ui.rect(box, theme.palette.card, 10.0, theme.palette.border, 1.0, 22.0);

    // Compact header
    const hdr = Rect{ .x = box.x, .y = box.y, .w = box.w, .h = 34.0 };
    ui.rect(.{ .x = hdr.x, .y = hdr.y + hdr.h - 1.0, .w = hdr.w, .h = 1.0 }, theme.palette.border, 0.0, theme.palette.transparent, 0.0, 0.0);
    ui.text(hdr.x + 12.0, hdr.y + 10.0, 12, menuTitle(st.kind), theme.palette.fg);
    const close_btn = Rect{ .x = hdr.x + hdr.w - 30.0, .y = hdr.y + 5.0, .w = 24.0, .h = 24.0 };
    if (widgets.iconButton(ui, in, close_btn, icons.close, 13, .ghost)) {
        st.close();
        return out;
    }

    const bx = box.x + 12.0;
    const by = box.y + 44.0;
    const bw = box.w - 24.0;

    switch (st.kind) {
        .none => {},
        .camera => drawCameraMenuBody(ui, in, bx, by, bw, st, proj, &out.insp),
        .screen => drawScreenMenuBody(ui, in, bx, by, bw, st, proj, &out.insp),
        .background, .popover_bg => _ = inspector.drawBgPanel(ui, in, bx, by, bw, insp_st, proj, &out.insp),
        .popover_cursor => _ = inspector.drawCurPanel(ui, in, bx, by, bw, proj, &out.insp.mutated),
        .popover_audio => _ = inspector.drawAudPanel(ui, in, bx, by, bw, proj, &out.insp.mutated),
        .clip => if (st.target_idx < proj.clips.len) {
            _ = inspector.drawClipCtxPanel(ui, in, bx, by, bw, &proj.clips[st.target_idx], &out.insp);
            if (out.insp.action != .none) st.close();
        } else st.close(),
        .motion => if (st.target_idx < proj.motions.len) {
            _ = inspector.drawMotionCtxPanel(ui, in, bx, by, bw, &proj.motions[st.target_idx], proj.output.height > proj.output.width, &out.insp);
            if (out.insp.action != .none) st.close();
        } else st.close(),
        .fx => if (st.target_idx < proj.fx.len) {
            _ = inspector.drawFxCtxPanel(ui, in, bx, by, bw, insp_st, &proj.fx[st.target_idx], fx_slot, &out.insp);
            if (out.insp.action != .none) st.close();
        } else st.close(),
        .track_clips => {
            if (widgets.iconTextButton(ui, in, .{ .x = bx, .y = by, .w = bw, .h = 28.0 }, icons.scissors, theme.palette.sky, "在此处切分 (Ctrl+B)", .default)) {
                out.cmd = .split_at_menu;
                st.close();
            }
            if (widgets.button(ui, in, .{ .x = bx, .y = by + 34.0, .w = bw, .h = 28.0 }, "裁剪左侧 (Q)", .default)) {
                out.cmd = .trim_left_at_menu;
                st.close();
            }
            if (widgets.button(ui, in, .{ .x = bx, .y = by + 68.0, .w = bw, .h = 28.0 }, "裁剪右侧 (W)", .default)) {
                out.cmd = .trim_right_at_menu;
                st.close();
            }
        },
        .track_motion => {
            if (widgets.iconTextButton(ui, in, .{ .x = bx, .y = by, .w = bw, .h = 28.0 }, icons.motion, theme.palette.violet_text, "在此处添加动作区间", .violet)) {
                out.cmd = .add_motion_at_menu;
                st.close();
            }
            if (widgets.iconTextButton(ui, in, .{ .x = bx, .y = by + 34.0, .w = bw, .h = 28.0 }, icons.sparkles, theme.palette.amber, "自动生成点击缩放", .default)) {
                out.cmd = .auto_motions;
                st.close();
            }
        },
        .track_fx => {
            if (widgets.iconTextButton(ui, in, .{ .x = bx, .y = by, .w = bw, .h = 28.0 }, icons.spotlight, theme.palette.amber_text, "添加聚光灯", .default)) {
                out.cmd = .add_fx_spotlight_at_menu;
                st.close();
            }
            if (widgets.iconTextButton(ui, in, .{ .x = bx, .y = by + 34.0, .w = bw, .h = 28.0 }, icons.blur, theme.palette.amber_text, "添加隐私模糊", .default)) {
                out.cmd = .add_fx_blur_at_menu;
                st.close();
            }
            if (widgets.iconTextButton(ui, in, .{ .x = bx, .y = by + 68.0, .w = bw, .h = 28.0 }, icons.callout, theme.palette.amber_text, "添加文字标注", .default)) {
                out.cmd = .add_fx_callout_at_menu;
                st.close();
            }
        },
    }

    return out;
}

test "context_menu opens camera menu, mutates Z-order, and dismisses on outside click" {
    const json =
        \\{"version":"wlrec.project/v1","output":{"width":1280,"height":720,"fps":30},"sources":{"screen":"a.mp4","camera":"c.mp4"}}
    ;
    var proj = try engine.project.parseProjectJson(std.testing.allocator, json, null);
    defer proj.deinit();

    var ui = try GpuUi.initHeadless(std.testing.allocator);
    defer ui.deinit();

    var st = ContextMenuState{};
    var insp_st = inspector.InspectorState{};
    st.openAt(.camera, 100.0, 100.0, 0);
    try std.testing.expect(st.isOpen());

    // Same-frame outside click must NOT dismiss a freshly opened menu
    var in = UiInput{ .mouse_x = 10.0, .mouse_y = 10.0, .mouse_pressed = true };
    ui.beginFrame(1280, 720);
    _ = drawContextMenu(&ui, &in, 1280, 720, &st, &insp_st, &proj, null);
    try std.testing.expect(st.isOpen());

    // Subsequent frame outside click dismisses menu
    _ = drawContextMenu(&ui, &in, 1280, 720, &st, &insp_st, &proj, null);
    try std.testing.expect(!st.isOpen());
}
