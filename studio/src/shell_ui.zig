const std = @import("std");
const engine = @import("engine");
const theme = @import("theme.zig");
const layout = @import("layout.zig");
const gpu_ui = @import("gpu_ui.zig");
const icons = @import("icons.zig");
const widgets = @import("widgets.zig");
const inspector = @import("inspector.zig");

const Rect = theme.Rect;
const GpuUi = gpu_ui.GpuUi;
const UiInput = widgets.UiInput;
const Project = engine.project.Project;

pub const TopBarAction = enum {
    none,
    save,
};

pub const ShellState = struct {
    project_name: []const u8 = "project.json",
    t_out_ms: f64 = 0.0,
    playing: bool = true,
    dirty: bool = false,
    snap_enabled: bool = true,
    fx_menu_open: bool = false,
    export_modal_open: bool = false,
    inspector: inspector.InspectorState = .{},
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

fn formatMotionPillLabel(buf: []u8, m: engine.project.Motion) []const u8 {
    if (m.layout == .pip and m.scale <= 1.01 and @abs(m.tilt_deg) < 0.5) return "复位";
    if (m.layout != .pip and m.scale <= 1.01) return layoutShortLabel(m.layout);
    if (@abs(m.tilt_deg) >= 1.0) {
        if (m.tilt_deg > 0.0) return fmtBuf(buf, "{d:.1}× +{d:.0}°", .{ m.scale, m.tilt_deg });
        return fmtBuf(buf, "{d:.1}× {d:.0}°", .{ m.scale, m.tilt_deg });
    }
    return fmtBuf(buf, "{d:.1}×", .{m.scale});
}

pub fn drawTopBar(
    ui: *GpuUi,
    in: *const UiInput,
    sh: layout.ShellLayout,
    st: *ShellState,
    proj: *Project,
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
    if (widgets.segmentedRow(ui, in, aspect_r, &aspect_labels, @backingInt(cur_aspect), true)) |picked| {
        const dims = aspects[picked].dimensions();
        proj.output.width = dims.w;
        proj.output.height = dims.h;
        st.dirty = true;
    }

    // Right actions: Undo/Redo + Save + Export
    var action: TopBarAction = .none;
    const exp_r = Rect{ .x = bar.w - 82.0, .y = 8.0, .w = 68.0, .h = 28.0 };
    const save_r = Rect{ .x = exp_r.x - 74.0, .y = 8.0, .w = 66.0, .h = 28.0 };
    const redo_r = Rect{ .x = save_r.x - 38.0, .y = 8.0, .w = 28.0, .h = 28.0 };
    const undo_r = Rect{ .x = redo_r.x - 32.0, .y = 8.0, .w = 28.0, .h = 28.0 };
    _ = widgets.iconButton(ui, in, undo_r, icons.undo, 14, .default);
    _ = widgets.iconButton(ui, in, redo_r, icons.redo, 14, .default);
    ui.rect(.{ .x = save_r.x - 6.0, .y = 14.0, .w = 1.0, .h = 16.0 }, theme.palette.border, 0.0, theme.palette.transparent, 0.0, 0.0);
    if (widgets.iconTextButton(ui, in, save_r, icons.save, theme.palette.muted, "保存", .default)) action = .save;
    if (widgets.iconTextButton(ui, in, exp_r, icons.export_up, theme.palette.primary_fg, "导出", .primary)) st.export_modal_open = true;
    return action;
}

pub fn drawStageBackdrop(
    ui: *GpuUi,
    sh: layout.ShellLayout,
    uniforms: *const engine.eval.FrameUniforms,
    bg_mode: engine.project.BackgroundMode,
) void {
    ui.rect(sh.stage, theme.palette.stage_bg, 0.0, theme.palette.transparent, 0.0, 0.0);

    // State pill (top-left of stage)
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

    // Canvas backdrop (checkerboard for none mode, shadow shell otherwise)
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
) void {
    const tr = sh.transport;
    ui.rect(tr, theme.palette.card, 8.0, theme.palette.border, 1.0, 12.0);

    const step_ms = 1000.0 / @as(f64, @floatFromInt(@max(fps, 1)));
    const b_prev = Rect{ .x = tr.x + 6.0, .y = tr.y + 4.0, .w = 28.0, .h = 28.0 };
    const b_play = Rect{ .x = tr.x + 38.0, .y = tr.y + 4.0, .w = 28.0, .h = 28.0 };
    const b_next = Rect{ .x = tr.x + 70.0, .y = tr.y + 4.0, .w = 28.0, .h = 28.0 };

    if (widgets.iconButton(ui, in, b_prev, icons.skip_back, 14, .ghost)) {
        st.playing = false;
        st.t_out_ms = @max(0.0, st.t_out_ms - step_ms);
    }
    if (widgets.iconButton(ui, in, b_play, if (st.playing) icons.pause else icons.play, 14, .primary)) {
        st.playing = !st.playing;
    }
    if (widgets.iconButton(ui, in, b_next, icons.skip_forward, 14, .ghost)) {
        st.playing = false;
        st.t_out_ms = @min(total_out_ms, st.t_out_ms + step_ms);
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
}

fn drawTimelineToolbar(ui: *GpuUi, in: *const UiInput, tb: Rect, st: *ShellState) Rect {
    ui.rect(tb, theme.palette.card, 0.0, theme.palette.transparent, 0.0, 0.0);
    ui.rect(.{ .x = tb.x, .y = tb.y + tb.h - 1.0, .w = tb.w, .h = 1.0 }, theme.palette.border_subtle, 0.0, theme.palette.transparent, 0.0, 0.0);

    var x = tb.x + 12.0;
    const by = tb.y + 6.0;
    const bh: f32 = 24.0;

    _ = widgets.iconTextButton(ui, in, .{ .x = x, .y = by, .w = 60.0, .h = bh }, icons.scissors, theme.palette.sky, "切分", .default);
    x += 68.0;
    _ = widgets.iconTextButton(ui, in, .{ .x = x, .y = by, .w = 60.0, .h = bh }, icons.motion, theme.palette.violet_text, "动作", .violet);
    x += 66.0;
    _ = widgets.iconTextButton(ui, in, .{ .x = x, .y = by, .w = 60.0, .h = bh }, icons.reset, theme.palette.violet, "复位", .default);
    x += 66.0;
    _ = widgets.iconTextButton(ui, in, .{ .x = x, .y = by, .w = 60.0, .h = bh }, icons.sparkles, theme.palette.amber, "自动", .default);
    x += 68.0;

    const fx_anchor = Rect{ .x = x, .y = by, .w = 64.0, .h = bh };
    if (widgets.iconTextButton(ui, in, fx_anchor, icons.fx, theme.palette.amber_text, "效果", .amber)) {
        st.fx_menu_open = !st.fx_menu_open;
    }

    const fit_r = Rect{ .x = tb.x + tb.w - 64.0, .y = by, .w = 52.0, .h = bh };
    const snap_r = Rect{ .x = fit_r.x - 36.0, .y = by, .w = 28.0, .h = bh };
    if (widgets.iconButton(ui, in, snap_r, icons.magnet, 13, if (st.snap_enabled) .primary else .default)) {
        st.snap_enabled = !st.snap_enabled;
    }
    _ = widgets.button(ui, in, fit_r, "适配", .default);
    return fx_anchor;
}

fn drawTrackHeaders(ui: *GpuUi, tl: layout.TimelineLayout) void {
    ui.rect(tl.headers_col, theme.hex("09090b", 0.8), 0.0, theme.palette.transparent, 0.0, 0.0);
    ui.rect(.{ .x = tl.headers_col.x + tl.headers_col.w - 1.0, .y = tl.headers_col.y, .w = 1.0, .h = tl.headers_col.h }, theme.palette.border, 0.0, theme.palette.transparent, 0.0, 0.0);

    const rows = [_]struct { r: Rect, icon_cp: u21, lbl: []const u8, col: theme.Color }{
        .{ .r = tl.lane_clips, .icon_cp = icons.film, .lbl = "Clips", .col = theme.palette.sky },
        .{ .r = tl.lane_motion, .icon_cp = icons.motion, .lbl = "Motion", .col = theme.palette.violet },
        .{ .r = tl.lane_fx, .icon_cp = icons.fx, .lbl = "FX", .col = theme.palette.amber },
        .{ .r = tl.lane_audio, .icon_cp = icons.waveform, .lbl = "Audio", .col = theme.palette.emerald },
    };
    for (rows) |row| {
        const cy = row.r.y + row.r.h * 0.5;
        ui.icon(10.0, cy - 6.5, 13, row.icon_cp, row.col);
        ui.text(28.0, cy - 6.0, 11, row.lbl, theme.palette.fg_secondary);
        ui.rect(.{ .x = 0, .y = row.r.y, .w = tl.headers_col.w + tl.tracks_area.w, .h = 1.0 }, theme.palette.border_subtle, 0.0, theme.palette.transparent, 0.0, 0.0);
    }
}

fn drawRulerAndScrub(ui: *GpuUi, in: *UiInput, ruler: Rect, st: *ShellState, total_out_ms: f64) void {
    ui.rect(ruler, theme.palette.bg, 0.0, theme.palette.transparent, 0.0, 0.0);
    const total_s = @max(1.0, total_out_ms / 1000.0);
    const step_s: f64 = if (total_s > 20.0) 5.0 else if (total_s > 8.0) 2.0 else 1.0;

    var t_s: f64 = 0.0;
    while (t_s <= total_s + 0.01) : (t_s += step_s) {
        const frac: f32 = @floatCast(std.math.clamp(t_s / total_s, 0.0, 1.0));
        const tx = ruler.x + frac * ruler.w;
        ui.rect(.{ .x = tx, .y = ruler.y, .w = 1.0, .h = ruler.h }, theme.palette.border, 0.0, theme.palette.transparent, 0.0, 0.0);
        var buf: [16]u8 = undefined;
        ui.text(tx + 4.0, ruler.y + 6.0, 10, fmtBuf(&buf, "{d:.0}s", .{t_s}), theme.palette.dim);
    }

    const scrub_id: u32 = 900;
    if (in.active_id == 0 and in.mouse_pressed and ruler.contains(in.mouse_x, in.mouse_y)) {
        in.active_id = scrub_id;
    }
    if (in.active_id == scrub_id and in.mouse_down) {
        const frac = std.math.clamp((in.mouse_x - ruler.x) / @max(ruler.w, 1.0), 0.0, 1.0);
        st.t_out_ms = @as(f64, frac) * total_out_ms;
    }
}

fn isSelected(cur: inspector.Selection, expected: inspector.Selection) bool {
    return std.meta.eql(cur, expected);
}

fn fxShortLabel(kind: engine.project.FxKind) []const u8 {
    return switch (kind) {
        .spotlight => "聚光灯",
        .blur => "模糊",
        .callout => "标注",
    };
}

fn pickColor(cond: bool, a: theme.Color, b: theme.Color) theme.Color {
    return if (cond) a else b;
}

fn drawClipsLane(ui: *GpuUi, in: *const UiInput, lane: Rect, st: *ShellState, proj: *const Project, total_out_ms: f64) void {
    if (proj.clips.len == 0) {
        const full = lane.inset(2.0, 4.0);
        ui.rect(full, theme.palette.sky_soft, 6.0, theme.palette.sky_border, 1.0, 0.0);
        ui.text(full.x + 8.0, full.y + 10.0, 11, "完整片段", theme.palette.sky_text);
        return;
    }

    var acc: f64 = 0.0;
    const denom = @max(1.0, total_out_ms);
    for (proj.clips, 0..) |cl, idx| {
        const out_len = @max(1.0, (cl.end_ms - cl.start_ms) / @max(0.5, @as(f64, cl.speed)));
        const sx = lane.x + @as(f32, @floatCast(acc / denom)) * lane.w;
        const sw = @max(16.0, @as(f32, @floatCast(out_len / denom)) * lane.w - 2.0);
        const r = Rect{ .x = sx, .y = lane.y + 4.0, .w = sw, .h = lane.h - 8.0 };
        const is_sel = isSelected(st.inspector.selection, .{ .clip = idx });
        ui.rect(r, pickColor(is_sel, theme.hex("0ea5e9", 0.30), theme.palette.sky_soft), 6.0, pickColor(is_sel, theme.palette.fg, theme.palette.sky_border), 1.0, 0.0);
        var buf: [32]u8 = undefined;
        const lbl = if (@abs(cl.speed - 1.0) > 0.05)
            fmtBuf(&buf, "{d:.1}s–{d:.1}s · {d:.1}×", .{ cl.start_ms / 1000.0, cl.end_ms / 1000.0, cl.speed })
        else
            fmtBuf(&buf, "{d:.1}s–{d:.1}s", .{ cl.start_ms / 1000.0, cl.end_ms / 1000.0 });
        ui.text(r.x + 8.0, r.y + 10.0, 11, lbl, pickColor(is_sel, theme.palette.fg, theme.palette.sky_text));
        if (in.clicked(r)) st.inspector.selection = .{ .clip = idx };
        acc += out_len;
    }
}

fn drawMotionLane(ui: *GpuUi, in: *const UiInput, lane: Rect, st: *ShellState, proj: *const Project, src_dur_ms: f64, total_out_ms: f64) void {
    const denom = @max(1.0, src_dur_ms);
    for (proj.motions, 0..) |m, idx| {
        const sx = lane.x + @as(f32, @floatCast(std.math.clamp(m.start_ms / denom, 0.0, 1.0))) * lane.w;
        const raw_w = @as(f32, @floatCast(@max(0.0, (m.end_ms - m.start_ms) / denom))) * lane.w;
        const sw = @max(62.0, raw_w);
        const r = Rect{ .x = sx, .y = lane.y + 6.0, .w = sw, .h = lane.h - 12.0 };
        const is_sel = isSelected(st.inspector.selection, .{ .motion = idx });
        const glow: f32 = if (is_sel) 8.0 else 0.0;
        ui.rect(r, pickColor(is_sel, theme.hex("8b5cf6", 0.42), theme.palette.violet_soft), r.h * 0.5, pickColor(is_sel, theme.palette.fg, theme.palette.violet_border), 1.0, glow);
        ui.rect(.{ .x = r.x + 6.0, .y = r.y + r.h * 0.5 - 4.0, .w = 8.0, .h = 8.0 }, theme.palette.violet_text, 4.0, theme.palette.bg, 1.0, 0.0);
        ui.text(r.x + r.w - 13.0, r.y + 9.0, 11, "▶", theme.palette.violet_text);

        var buf: [32]u8 = undefined;
        const lbl = formatMotionPillLabel(&buf, m);
        ui.textCentered(.{ .x = r.x + 14.0, .y = r.y, .w = @max(10.0, r.w - 28.0), .h = r.h }, 11, lbl, pickColor(is_sel, theme.palette.fg, theme.palette.violet_text));
        if (in.clicked(r)) {
            st.inspector.selection = .{ .motion = idx };
            st.t_out_ms = @min(total_out_ms, m.end_ms);
        }
    }
}

fn drawFxLane(ui: *GpuUi, in: *const UiInput, lane: Rect, st: *ShellState, proj: *const Project, src_dur_ms: f64) void {
    const denom = @max(1.0, src_dur_ms);
    for (proj.fx, 0..) |f, idx| {
        const sx = lane.x + @as(f32, @floatCast(std.math.clamp(f.start_ms / denom, 0.0, 1.0))) * lane.w;
        const sw = @max(44.0, @as(f32, @floatCast(@max(0.0, (f.end_ms - f.start_ms) / denom))) * lane.w);
        const r = Rect{ .x = sx, .y = lane.y + 4.0, .w = sw, .h = lane.h - 8.0 };
        const is_sel = isSelected(st.inspector.selection, .{ .fx = idx });
        ui.rect(
            r,
            if (is_sel) theme.hex("f59e0b", 0.36) else theme.palette.amber_soft,
            6.0,
            if (is_sel) theme.palette.fg else theme.palette.amber_border,
            1.0,
            0.0,
        );
        ui.textCentered(r, 11, fxShortLabel(f.kind), if (is_sel) theme.palette.fg else theme.palette.amber_text);
        if (in.clicked(r)) st.inspector.selection = .{ .fx = idx };
    }
}

fn drawAudioPreviewBars(ui: *GpuUi, lane: Rect, audio: engine.project.AudioSpec) void {
    const bars: usize = 96;
    const bw = lane.w / @as(f32, @floatFromInt(bars));
    const mic_col = if (audio.mic.muted) theme.hex("71717a", 0.25) else theme.hex("34d399", 0.72);
    const sys_col = if (audio.system.muted) theme.hex("71717a", 0.25) else theme.hex("38bdf8", 0.60);
    const mic_mid = lane.y + lane.h * 0.30;
    const sys_mid = lane.y + lane.h * 0.74;

    for (0..bars) |i| {
        const fi: f32 = @floatFromInt(i);
        const amp_m = 0.18 + 0.72 * @abs(@sin(fi * 0.45 + 0.6) * @cos(fi * 0.13));
        const amp_s = 0.10 + 0.35 * @abs(@sin(fi * 0.19));
        const hm = @max(2.0, amp_m * lane.h * 0.36);
        const hs = @max(2.0, amp_s * lane.h * 0.28);
        const bx = lane.x + fi * bw + 1.0;
        const bar_w = @max(1.5, bw - 2.0);
        ui.rect(.{ .x = bx, .y = mic_mid - hm * 0.5, .w = bar_w, .h = hm }, mic_col, 1.0, theme.palette.transparent, 0.0, 0.0);
        ui.rect(.{ .x = bx, .y = sys_mid - hs * 0.5, .w = bar_w, .h = hs }, sys_col, 1.0, theme.palette.transparent, 0.0, 0.0);
    }
}

pub fn drawTimelineShell(
    ui: *GpuUi,
    in: *UiInput,
    sh: layout.ShellLayout,
    st: *ShellState,
    proj: *const Project,
    src_dur_ms: f64,
    total_out_ms: f64,
) void {
    ui.rect(sh.timeline, theme.palette.card, 0.0, theme.palette.transparent, 0.0, 0.0);
    ui.rect(.{ .x = 0, .y = sh.timeline.y, .w = sh.timeline.w, .h = 1.0 }, theme.palette.border, 0.0, theme.palette.transparent, 0.0, 0.0);

    const fx_anchor = drawTimelineToolbar(ui, in, sh.tl.toolbar, st);
    drawTrackHeaders(ui, sh.tl);

    ui.rect(sh.tl.tracks_area, theme.palette.bg, 0.0, theme.palette.transparent, 0.0, 0.0);
    drawRulerAndScrub(ui, in, sh.tl.ruler, st, total_out_ms);
    drawClipsLane(ui, in, sh.tl.lane_clips, st, proj, total_out_ms);
    drawMotionLane(ui, in, sh.tl.lane_motion, st, proj, src_dur_ms, total_out_ms);
    drawFxLane(ui, in, sh.tl.lane_fx, st, proj, src_dur_ms);
    drawAudioPreviewBars(ui, sh.tl.lane_audio, proj.audio);

    // Rose playhead + diamond handle
    const ph_frac: f32 = @floatCast(std.math.clamp(st.t_out_ms / @max(1.0, total_out_ms), 0.0, 1.0));
    const ph_x = sh.tl.tracks_area.x + ph_frac * sh.tl.tracks_area.w;
    ui.rect(.{ .x = ph_x - 1.0, .y = sh.tl.tracks_area.y, .w = 2.0, .h = sh.tl.tracks_area.h }, theme.palette.rose, 0.0, theme.palette.transparent, 0.0, 0.0);
    ui.rect(.{ .x = ph_x - 6.0, .y = sh.tl.tracks_area.y, .w = 12.0, .h = 12.0 }, theme.palette.rose, 3.0, theme.palette.bg, 1.0, 4.0);

    const fx_opts = [_][]const u8{ "聚光灯", "模糊", "标注" };
    _ = widgets.popoverMenu(ui, in, fx_anchor, &fx_opts, &st.fx_menu_open);
}

pub fn drawExportModal(ui: *GpuUi, in: *const UiInput, win_w: f32, win_h: f32, st: *ShellState, proj: *const Project) void {
    if (!st.export_modal_open) return;
    // Flush prior workspace batches so modal backdrop & card paint cleanly above all scene text.
    ui.flushBatches();
    ui.rect(.{ .x = 0, .y = 0, .w = win_w, .h = win_h }, theme.hex("000000", 0.68), 0.0, theme.palette.transparent, 0.0, 0.0);

    const mw: f32 = 340.0;
    const mh: f32 = 136.0;
    const box = Rect{ .x = @round((win_w - mw) * 0.5), .y = @round((win_h - mh) * 0.5), .w = mw, .h = mh };
    ui.rect(box, theme.palette.card, 12.0, theme.palette.border_strong, 1.0, 24.0);

    ui.text(box.x + 20.0, box.y + 18.0, 14, "导出", theme.palette.fg);
    var spec_buf: [64]u8 = undefined;
    const spec_t = fmtBuf(&spec_buf, "{}×{} · {} fps · VA-API", .{ proj.output.width, proj.output.height, proj.output.fps });
    ui.text(box.x + 20.0, box.y + 42.0, 12, spec_t, theme.palette.muted);

    const close_x = Rect{ .x = box.x + mw - 38.0, .y = box.y + 14.0, .w = 24.0, .h = 24.0 };
    const close_btn = Rect{ .x = box.x + mw - 78.0, .y = box.y + mh - 44.0, .w = 58.0, .h = 28.0 };
    if (widgets.iconButton(ui, in, close_x, icons.close, 14, .ghost) or widgets.button(ui, in, close_btn, "关闭", .default)) {
        st.export_modal_open = false;
    }
}

test "shell_ui renders top bar, stage chrome, transport, 4-track timeline, and export modal headlessly" {
    const json =
        \\{
        \\  "version": "wlrec.project/v1",
        \\  "output": { "width": 1280, "height": 720, "fps": 30 },
        \\  "sources": { "screen": "screen.mp4" },
        \\  "clips": [{ "start_ms": 0, "end_ms": 3000, "speed": 1.0 }],
        \\  "motions": [{ "start_ms": 500, "end_ms": 950, "layout": "pip", "scale": 1.85, "tilt_deg": -6 }],
        \\  "fx": [{ "type": "spotlight", "start_ms": 1000, "end_ms": 2000, "x": 0.2, "y": 0.2, "w": 0.4, "h": 0.4 }]
        \\}
    ;
    var proj = try engine.project.parseProjectJson(std.testing.allocator, json, null);
    defer proj.deinit();

    var ui = try GpuUi.initHeadless(std.testing.allocator);
    defer ui.deinit();

    const sh = layout.computeShell(1280, 720, proj.output.width, proj.output.height);
    const uniforms = engine.eval.evalFrame(&proj, &.{}, 3000.0, 1280, 720, 0, 0, 800.0).?;
    var st = ShellState{ .project_name = "demo.json", .t_out_ms = 800.0, .export_modal_open = true };
    var in = UiInput{};

    ui.beginFrame(1280, 720);
    _ = drawTopBar(&ui, &in, sh, &st, &proj);
    drawStageBackdrop(&ui, sh, &uniforms, proj.background.mode);
    drawTransportBar(&ui, &in, sh, &st, proj.output.fps, 3000.0);
    _ = inspector.drawInspector(&ui, &in, sh, &st.inspector, &proj);
    drawTimelineShell(&ui, &in, sh, &st, &proj, 3000.0, 3000.0);
    drawExportModal(&ui, &in, 1280, 720, &st, &proj);
    ui.flushBatches();

    try std.testing.expect(ui.total_rects > 120);
    try std.testing.expect(ui.total_glyphs > 40);
}
