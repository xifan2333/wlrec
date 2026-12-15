const std = @import("std");
const engine = @import("engine");
const theme = @import("theme.zig");
const layout = @import("layout.zig");
const gpu_ui = @import("gpu_ui.zig");
const icons = @import("icons.zig");
const widgets = @import("widgets.zig");
const inspector = @import("inspector.zig");
const timeline = @import("timeline.zig");
const canvas_overlay = @import("canvas_overlay.zig");
const context_menu = @import("context_menu.zig");

const Rect = theme.Rect;
const GpuUi = gpu_ui.GpuUi;
const UiInput = widgets.UiInput;
const Project = engine.project.Project;

pub const TopBarAction = enum {
    none,
    aspect_changed,
    toggle_bg,
    toggle_cursor,
    toggle_audio,
    undo,
    redo,
    save,
    open_export,
};

pub const ShellState = struct {
    project_name: []const u8 = "project.json",
    t_out_ms: f64 = 0.0,
    playing: bool = true,
    dirty: bool = false,
    inspector: inspector.InspectorState = .{},
    timeline: timeline.TimelineState = .{},
    canvas: canvas_overlay.CanvasOverlayState = .{},
    menu: context_menu.ContextMenuState = .{},
};

fn fmtBuf(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch "";
}

fn fmtTimecode(buf: []u8, ms: f64) []const u8 {
    const s = @max(0.0, ms) / 1000.0;
    const mins: u32 = @intFromFloat(@floor(s / 60.0));
    const secs = s - @as(f64, @floatFromInt(mins)) * 60.0;
    return fmtBuf(buf, "{d:0>2}:{d:0>5.2}", .{ mins, secs });
}

fn layoutShortLabel(kind: engine.project.LayoutKind) []const u8 {
    return switch (kind) {
        .pip => "画中画",
        .fullcam => "全屏",
        .split => "分屏",
        .screen => "纯屏",
    };
}

pub fn drawTopBar(
    ui: *GpuUi,
    in: *const UiInput,
    sh: layout.ShellLayout,
    st: *ShellState,
    proj: *Project,
    can_undo: bool,
    can_redo: bool,
) TopBarAction {
    const bar = sh.top_bar;
    ui.rect(bar, theme.palette.card, 0.0, theme.palette.transparent, 0.0, 0.0);
    ui.rect(.{ .x = 0, .y = bar.h - 1.0, .w = bar.w, .h = 1.0 }, theme.palette.border, 0.0, theme.palette.transparent, 0.0, 0.0);

    // Brand badge + filename
    const brand_box = Rect{ .x = 14.0, .y = 10.0, .w = 24.0, .h = 24.0 };
    ui.rect(brand_box, theme.palette.primary_bg, 6.0, theme.palette.transparent, 0.0, 0.0);
    ui.iconCentered(brand_box, 14, icons.circle_dot, theme.palette.bg);
    ui.text(46.0, 15.0, 13, "wlrec studio", theme.palette.fg);
    const brand_w = ui.font.measureWidth("wlrec studio", 13);
    ui.text(46.0 + brand_w + 8.0, 15.0, 13, "/", theme.palette.dim);
    ui.text(46.0 + brand_w + 22.0, 16.0, 12, st.project_name, theme.palette.muted);
    if (st.dirty) {
        const name_w = ui.font.measureWidth(st.project_name, 12);
        ui.rect(.{ .x = 46.0 + brand_w + 30.0 + name_w, .y = 19.0, .w = 6.0, .h = 6.0 }, theme.palette.amber, 3.0, theme.palette.transparent, 0.0, 0.0);
    }

    // Center Aspect Ratio selector
    const aspect_w: f32 = 184.0;
    const aspect_r = Rect{ .x = @round((bar.w - aspect_w) * 0.5), .y = 8.0, .w = aspect_w, .h = 28.0 };
    const aspects = [_]layout.AspectPreset{ .r16_9, .r9_16, .r1_1, .r4_3 };
    const aspect_labels = [_][]const u8{ "16:9", "9:16", "1:1", "4:3" };
    const cur_aspect = layout.AspectPreset.fromOutput(proj.output.width, proj.output.height);
    var action: TopBarAction = .none;
    if (widgets.segmentedRow(ui, in, aspect_r, &aspect_labels, @backingInt(cur_aspect), true)) |picked| {
        const dims = aspects[picked].dimensions();
        proj.output.width = dims.w;
        proj.output.height = dims.h;
        st.dirty = true;
        action = .aspect_changed;
    }

    // On-demand global popovers (Background / Cursor / Audio)
    const pop_x = aspect_r.x + aspect_r.w + 14.0;
    const bg_btn = Rect{ .x = pop_x, .y = 8.0, .w = 48.0, .h = 28.0 };
    const cur_btn = Rect{ .x = pop_x + 52.0, .y = 8.0, .w = 48.0, .h = 28.0 };
    const aud_btn = Rect{ .x = pop_x + 104.0, .y = 8.0, .w = 48.0, .h = 28.0 };
    if (widgets.button(ui, in, bg_btn, "背景", if (st.menu.kind == .popover_bg) .selected else .ghost)) action = .toggle_bg;
    if (widgets.button(ui, in, cur_btn, "光标", if (st.menu.kind == .popover_cursor) .selected else .ghost)) action = .toggle_cursor;
    if (widgets.button(ui, in, aud_btn, "音频", if (st.menu.kind == .popover_audio) .selected else .ghost)) action = .toggle_audio;

    // Right actions: Undo/Redo + Save + Export
    const exp_r = Rect{ .x = bar.w - 82.0, .y = 8.0, .w = 68.0, .h = 28.0 };
    const save_r = Rect{ .x = exp_r.x - 74.0, .y = 8.0, .w = 66.0, .h = 28.0 };
    const redo_r = Rect{ .x = save_r.x - 38.0, .y = 8.0, .w = 28.0, .h = 28.0 };
    const undo_r = Rect{ .x = redo_r.x - 32.0, .y = 8.0, .w = 28.0, .h = 28.0 };

    if (widgets.iconButton(ui, in, undo_r, icons.undo, 14, if (can_undo) .default else .ghost) and can_undo) action = .undo;
    if (widgets.iconButton(ui, in, redo_r, icons.redo, 14, if (can_redo) .default else .ghost) and can_redo) action = .redo;
    ui.rect(.{ .x = save_r.x - 6.0, .y = 14.0, .w = 1.0, .h = 16.0 }, theme.palette.border, 0.0, theme.palette.transparent, 0.0, 0.0);
    if (widgets.iconTextButton(ui, in, save_r, icons.save, theme.palette.muted, "保存", .default)) action = .save;
    if (widgets.iconTextButton(ui, in, exp_r, icons.export_up, theme.palette.primary_fg, "导出", .primary)) action = .open_export;
    return action;
}

pub fn drawStageBackdrop(
    ui: *GpuUi,
    sh: layout.ShellLayout,
    uniforms: *const engine.eval.FrameUniforms,
    bg_mode: engine.project.BackgroundMode,
) void {
    ui.rect(sh.stage, theme.palette.stage_bg, 0.0, theme.palette.transparent, 0.0, 0.0);

    var pill_buf: [48]u8 = undefined;
    const m = uniforms.motion;
    const pill_text = if (@abs(m.tilt_deg) >= 0.5)
        fmtBuf(&pill_buf, "{s} · {d:.1}× · {d:.0}°", .{ layoutShortLabel(m.layout), m.scale, m.tilt_deg })
    else
        fmtBuf(&pill_buf, "{s} · {d:.1}×", .{ layoutShortLabel(m.layout), m.scale });

    const pill_w = ui.font.measureWidth(pill_text, 11) + 18.0;
    const pill_r = Rect{ .x = sh.state_pill_pos.x, .y = sh.state_pill_pos.y, .w = pill_w, .h = 22.0 };
    ui.rect(pill_r, theme.palette.surface, 6.0, theme.palette.border, 1.0, 0.0);
    ui.textCentered(pill_r, 11, pill_text, theme.palette.fg_secondary);

    if (bg_mode == .none) {
        ui.checkerRect(sh.canvas, 10.0);
    } else {
        ui.rect(sh.canvas, theme.palette.bg, 10.0, theme.palette.white_hairline, 1.0, 24.0);
    }
}

pub fn drawTransportBar(
    ui: *GpuUi,
    in: *const UiInput,
    sh: layout.ShellLayout,
    st: *ShellState,
    fps: u32,
    total_out_ms: f64,
) bool {
    const tr = sh.transport;
    ui.rect(tr, theme.palette.card, 8.0, theme.palette.border, 1.0, 12.0);

    var sought = false;
    const step_ms = 1000.0 / @as(f64, @floatFromInt(@max(fps, 1)));
    const b_prev = Rect{ .x = tr.x + 6.0, .y = tr.y + 4.0, .w = 28.0, .h = 28.0 };
    const b_play = Rect{ .x = tr.x + 38.0, .y = tr.y + 4.0, .w = 28.0, .h = 28.0 };
    const b_next = Rect{ .x = tr.x + 70.0, .y = tr.y + 4.0, .w = 28.0, .h = 28.0 };

    if (widgets.iconButton(ui, in, b_prev, icons.skip_back, 14, .ghost)) {
        st.playing = false;
        st.t_out_ms = @max(0.0, st.t_out_ms - step_ms);
        sought = true;
    }
    if (widgets.iconButton(ui, in, b_play, if (st.playing) icons.pause else icons.play, 14, .primary)) {
        st.playing = !st.playing;
    }
    if (widgets.iconButton(ui, in, b_next, icons.skip_forward, 14, .ghost)) {
        st.playing = false;
        st.t_out_ms = @min(total_out_ms, st.t_out_ms + step_ms);
        sought = true;
    }

    ui.rect(.{ .x = tr.x + 104.0, .y = tr.y + 10.0, .w = 1.0, .h = 16.0 }, theme.palette.border, 0.0, theme.palette.transparent, 0.0, 0.0);

    var c_buf: [16]u8 = undefined;
    var t_buf: [16]u8 = undefined;
    var full_buf: [40]u8 = undefined;
    const tc = fmtBuf(&full_buf, "{s} / {s}", .{
        fmtTimecode(&c_buf, st.t_out_ms),
        fmtTimecode(&t_buf, total_out_ms),
    });
    ui.text(tr.x + 114.0, tr.y + 12.0, 12, tc, theme.palette.fg);
    return sought;
}

test "shell_ui renders top bar, stage backdrop, and transport controls headlessly" {
    const json =
        \\{"version":"wlrec.project/v1","output":{"width":1280,"height":720,"fps":30},"sources":{"screen":"screen.mp4"}}
    ;
    var proj = try engine.project.parseProjectJson(std.testing.allocator, json, null);
    defer proj.deinit();

    var ui = try GpuUi.initHeadless(std.testing.allocator);
    defer ui.deinit();

    const sh = layout.computeShell(1280, 720, proj.output.width, proj.output.height);
    const uniforms = engine.eval.evalFrame(&proj, &.{}, 3000.0, 1280, 720, 0, 0, 800.0).?;
    var st = ShellState{ .project_name = "demo.json", .t_out_ms = 800.0 };
    var in = UiInput{};

    ui.beginFrame(1280, 720);
    _ = drawTopBar(&ui, &in, sh, &st, &proj, true, false);
    drawStageBackdrop(&ui, sh, &uniforms, proj.background.mode);
    _ = drawTransportBar(&ui, &in, sh, &st, proj.output.fps, 3000.0);
    ui.flushBatches();
    try std.testing.expect(ui.total_rects > 12);
    try std.testing.expect(ui.total_glyphs > 20);
}
