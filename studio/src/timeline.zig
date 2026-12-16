const std = @import("std");
const engine = @import("engine");
const theme = @import("theme.zig");
const layout = @import("layout.zig");
const gpu_ui = @import("gpu_ui.zig");
const icons = @import("icons.zig");
const widgets = @import("widgets.zig");
const inspector = @import("inspector.zig");
const media_engine = @import("media_engine.zig");

const Rect = theme.Rect;
const GpuUi = gpu_ui.GpuUi;
const UiInput = widgets.UiInput;
const Project = engine.project.Project;

pub const DragMode = enum {
    none,
    scrub,
    clip_l,
    clip_r,
    motion_move,
    motion_l,
    motion_r,
    fx_move,
    fx_l,
    fx_r,
    draft_move,
    draft_l,
    draft_r,
};

pub const ToolMode = enum {
    select,
    blade,
};

pub const TrackMenuTarget = enum {
    none,
    clips,
    motion,
    fx,
    audio,
};

pub const TimelineAction = enum {
    none,
    materialize_clip,
    split_clip,
    split_clip_at,
    add_motion,
    add_motion_at,
    auto_motions,
    add_fx_spotlight,
    add_fx_blur,
    add_fx_callout,
    import_media,
};

pub const TimelineState = struct {
    tool: ToolMode = .select,
    zoom: f32 = 1.0,
    scroll_x: f32 = 0.0,
    snap_enabled: bool = true,
    fx_menu_open: bool = false,
    drag_mode: DragMode = .none,
    drag_track_idx: usize = 0,
    drag_idx: usize = 0,
    drag_origin_x: f32 = 0.0,
    drag_orig_start: f64 = 0.0,
    drag_orig_end: f64 = 0.0,
    insert_ms: f64 = 0.0,
    blade_split_out_ms: f64 = 0.0,
};

pub const TimelineResult = struct {
    action: TimelineAction = .none,
    mutated: bool = false,
    drag_finished: bool = false,
    sought: bool = false,
    right_clicked: inspector.Selection = .none,
    track_menu: TrackMenuTarget = .none,
    track_menu_out_ms: f64 = 0.0,
    track_menu_src_ms: f64 = 0.0,
};

fn fmtBuf(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch "";
}

fn pickColor(cond: bool, a: theme.Color, b: theme.Color) theme.Color {
    return if (cond) a else b;
}

fn isSelected(cur: inspector.Selection, target: inspector.Selection) bool {
    return std.meta.eql(cur, target);
}

fn fxShortLabel(kind: engine.project.FxKind) []const u8 {
    return switch (kind) {
        .spotlight => "聚光灯",
        .blur => "模糊",
        .callout => "标注",
    };
}

fn formatMotionLabel(buf: []u8, m: engine.project.Motion) []const u8 {
    if (m.screen_alpha != null and m.screen_alpha.? < 0.05) return "全屏人像";
    if (m.cam_alpha != null and m.cam_alpha.? < 0.05) return "纯屏";
    if (m.screen_rect != null and m.cam_rect != null and m.scale <= 1.05) return "自定义布局";
    if (@abs(m.tilt_deg) >= 1.0) {
        if (m.tilt_deg > 0.0) return fmtBuf(buf, "{d:.1}× +{d:.0}°", .{ m.scale, m.tilt_deg });
        return fmtBuf(buf, "{d:.1}× {d:.0}°", .{ m.scale, m.tilt_deg });
    }
    return fmtBuf(buf, "{d:.1}×", .{m.scale});
}

fn msToX(lane: Rect, zoom: f32, scroll_x: f32, ms: f64, total_ms: f64) f32 {
    const content_w = lane.w * zoom;
    const frac: f32 = @floatCast(std.math.clamp(ms / @max(1.0, total_ms), 0.0, 1.0));
    return lane.x - scroll_x + frac * content_w;
}

fn xToMs(lane: Rect, zoom: f32, scroll_x: f32, px: f32, total_ms: f64) f64 {
    const content_w = @max(1.0, lane.w * zoom);
    const frac = std.math.clamp((px - (lane.x - scroll_x)) / content_w, 0.0, 1.0);
    return @as(f64, frac) * @max(1.0, total_ms);
}

fn snapMs(val: f64, playhead_src_ms: f64, snap_enabled: bool) f64 {
    if (snap_enabled and @abs(val - playhead_src_ms) < 140.0) return playhead_src_ms;
    return val;
}

fn drawToolbar(ui: *GpuUi, in: *UiInput, tb: Rect, st: *TimelineState, res: *TimelineResult) void {
    ui.rect(tb, theme.palette.card, 0.0, theme.palette.transparent, 0.0, 0.0);
    ui.rect(.{ .x = tb.x, .y = tb.y + tb.h - 1.0, .w = tb.w, .h = 1.0 }, theme.palette.border_subtle, 0.0, theme.palette.transparent, 0.0, 0.0);

    var x = tb.x + 12.0;
    const by = tb.y + 6.0;
    const bh: f32 = 24.0;

    // Cross-track tool mode switcher: Select (A) vs Blade (B)
    if (widgets.iconTextButton(ui, in, .{ .x = x, .y = by, .w = 60.0, .h = bh }, icons.cursor, theme.palette.fg, "拖拽", if (st.tool == .select) .selected else .ghost)) {
        st.tool = .select;
    }
    x += 64.0;
    if (widgets.iconTextButton(ui, in, .{ .x = x, .y = by, .w = 60.0, .h = bh }, icons.scissors, theme.palette.rose, "剪辑", if (st.tool == .blade) .danger else .ghost)) {
        st.tool = .blade;
    }
    x += 68.0;
    if (widgets.iconTextButton(ui, in, .{ .x = x, .y = by, .w = 60.0, .h = bh }, icons.film, theme.palette.sky, "导入", .default)) {
        res.action = .import_media;
    }

    const fit_r = Rect{ .x = tb.x + tb.w - 62.0, .y = by, .w = 50.0, .h = bh };
    const zoom_r = Rect{ .x = fit_r.x - 94.0, .y = tb.y + 2.0, .w = 84.0, .h = 28.0 };
    const snap_r = Rect{ .x = zoom_r.x - 36.0, .y = by, .w = 28.0, .h = bh };

    if (widgets.iconButton(ui, in, snap_r, icons.magnet, 13, if (st.snap_enabled) .primary else .default)) {
        st.snap_enabled = !st.snap_enabled;
    }
    var zbuf: [12]u8 = undefined;
    _ = widgets.sliderRow(ui, in, 905, zoom_r, "", fmtBuf(&zbuf, "{d:.1}×", .{st.zoom}), &st.zoom, 1.0, 5.0, theme.palette.fg);
    if (widgets.button(ui, in, fit_r, "适配", .default)) {
        st.zoom = 1.0;
        st.scroll_x = 0.0;
    }
}

fn drawTrackHeaders(
    ui: *GpuUi,
    in: *const UiInput,
    tl: layout.TimelineLayout,
    proj: *Project,
    res: *TimelineResult,
) void {
    ui.rect(tl.headers_col, theme.hex("09090b", 0.8), 0.0, theme.palette.transparent, 0.0, 0.0);
    ui.rect(.{ .x = tl.headers_col.x + tl.headers_col.w - 1.0, .y = tl.headers_col.y, .w = 1.0, .h = tl.headers_col.h }, theme.palette.border, 0.0, theme.palette.transparent, 0.0, 0.0);

    const rows = [_]struct { r: Rect, icon_cp: u21, lbl: []const u8, col: theme.Color, kind: TrackMenuTarget }{
        .{ .r = tl.lane_clips, .icon_cp = icons.film, .lbl = "视频", .col = theme.palette.sky, .kind = .clips },
        .{ .r = tl.lane_motion, .icon_cp = icons.motion, .lbl = "动作", .col = theme.palette.violet, .kind = .motion },
        .{ .r = tl.lane_fx, .icon_cp = icons.fx, .lbl = "效果", .col = theme.palette.amber, .kind = .fx },
        .{ .r = tl.lane_audio, .icon_cp = icons.waveform, .lbl = "音频", .col = theme.palette.emerald, .kind = .audio },
    };
    for (rows) |row| {
        const hdr = Rect{ .x = tl.headers_col.x, .y = row.r.y, .w = tl.headers_col.w - 1.0, .h = row.r.h };
        const cy = row.r.y + row.r.h * 0.5;
        ui.icon(8.0, cy - 6.0, 12, row.icon_cp, row.col);
        ui.text(24.0, cy - 5.5, 11, row.lbl, theme.palette.fg_secondary);
        ui.rect(.{ .x = 0, .y = row.r.y, .w = tl.headers_col.w + tl.tracks_area.w, .h = 1.0 }, theme.palette.border_subtle, 0.0, theme.palette.transparent, 0.0, 0.0);

        const btn = Rect{ .x = hdr.x + hdr.w - 22.0, .y = cy - 9.0, .w = 18.0, .h = 18.0 };
        switch (row.kind) {
            .motion => if (widgets.button(ui, in, btn, "+", .ghost)) {
                res.action = .add_motion;
            },
            .fx => if (widgets.button(ui, in, btn, "+", .ghost)) {
                res.track_menu = .fx;
            },
            .audio => {
                const muted = proj.audio.mic.muted and proj.audio.system.muted;
                if (widgets.iconButton(ui, in, btn, if (muted) icons.volume_off else icons.volume_on, 11, if (muted) .danger else .ghost)) {
                    const next = !muted;
                    proj.audio.mic.muted = next;
                    proj.audio.system.muted = next;
                    res.mutated = true;
                }
            },
            .clips, .none => {},
        }
        if (in.rightClicked(hdr)) res.track_menu = row.kind;
    }
}

fn rulerStepSeconds(zoom: f32, total_s: f64) f64 {
    if (zoom >= 2.5) return 0.5;
    if (total_s > 20.0) return 5.0;
    if (total_s > 8.0) return 2.0;
    return 1.0;
}

fn drawRuler(
    ui: *GpuUi,
    in: *UiInput,
    ruler: Rect,
    st: *TimelineState,
    t_out_ms: *f64,
    total_out_ms: f64,
    res: *TimelineResult,
) void {
    ui.rect(ruler, theme.palette.bg, 0.0, theme.palette.transparent, 0.0, 0.0);
    const total_s = @max(1.0, total_out_ms / 1000.0);
    const step_s = rulerStepSeconds(st.zoom, total_s);

    var t_s: f64 = 0.0;
    while (t_s <= total_s + 0.01) : (t_s += step_s) {
        const tx = msToX(ruler, st.zoom, st.scroll_x, t_s * 1000.0, total_out_ms);
        if (tx < ruler.x - 30.0 or tx > ruler.x + ruler.w + 30.0) continue;
        ui.rect(.{ .x = tx, .y = ruler.y, .w = 1.0, .h = ruler.h }, theme.palette.border, 0.0, theme.palette.transparent, 0.0, 0.0);
        var buf: [16]u8 = undefined;
        const lbl = if (step_s < 1.0) fmtBuf(&buf, "{d:.1}s", .{t_s}) else fmtBuf(&buf, "{d:.0}s", .{t_s});
        ui.text(tx + 4.0, ruler.y + 6.0, 10, lbl, theme.palette.dim);
    }

    if (in.active_id == 0 and in.mouse_pressed and ruler.contains(in.mouse_x, in.mouse_y)) {
        in.active_id = 900;
        st.drag_mode = .scrub;
    }
    if (st.drag_mode == .scrub and in.active_id == 900 and in.mouse_down) {
        t_out_ms.* = xToMs(ruler, st.zoom, st.scroll_x, in.mouse_x, total_out_ms);
        res.sought = true;
    }
}

fn startSegmentDrag(
    in: *UiInput,
    st: *TimelineState,
    mode: DragMode,
    idx: usize,
    orig_s: f64,
    orig_e: f64,
) void {
    in.active_id = 901;
    st.drag_mode = mode;
    st.drag_idx = idx;
    st.drag_origin_x = in.mouse_x;
    st.drag_orig_start = orig_s;
    st.drag_orig_end = orig_e;
}

fn dragSpanMove(start_out: *f64, end_out: *f64, orig_s: f64, orig_e: f64, dm: f64, max_ms: f64, snap_to: ?f64) void {
    const len = orig_e - orig_s;
    var ns = std.math.clamp(orig_s + dm, 0.0, @max(0.0, max_ms - len));
    if (snap_to) |sp| ns = snapMs(ns, sp, true);
    start_out.* = ns;
    end_out.* = ns + len;
}

fn dragSpanLeft(start_out: *f64, orig_s: f64, orig_e: f64, dm: f64, min_len: f64, snap_to: ?f64) void {
    var ns = std.math.clamp(orig_s + dm, 0.0, orig_e - min_len);
    if (snap_to) |sp| ns = snapMs(ns, sp, true);
    start_out.* = ns;
}

fn dragSpanRight(end_out: *f64, orig_s: f64, orig_e: f64, dm: f64, min_len: f64, max_ms: f64, snap_to: ?f64) void {
    var ne = std.math.clamp(orig_e + dm, orig_s + min_len, max_ms);
    if (snap_to) |sp| ne = snapMs(ne, sp, true);
    end_out.* = ne;
}

const DragOp = enum { left, right, move };

const DragSpanTarget = struct {
    start: *f64,
    end: *f64,
    min_len: f64,
    snap: ?f64,
    op: DragOp,
};

fn clipDragTarget(clips: []engine.project.Clip, i: usize, op: DragOp, snap: ?f64) ?DragSpanTarget {
    if (i >= clips.len) return null;
    return .{ .start = &clips[i].start_ms, .end = &clips[i].end_ms, .min_len = 250.0, .snap = snap, .op = op };
}

fn motionDragTarget(motions: []engine.project.Motion, i: usize, op: DragOp, snap: ?f64) ?DragSpanTarget {
    if (i >= motions.len) return null;
    return .{ .start = &motions[i].start_ms, .end = &motions[i].end_ms, .min_len = 120.0, .snap = snap, .op = op };
}

fn fxDragTarget(fx: []engine.project.FxItem, i: usize, op: DragOp, snap: ?f64) ?DragSpanTarget {
    if (i >= fx.len) return null;
    return .{ .start = &fx[i].start_ms, .end = &fx[i].end_ms, .min_len = 200.0, .snap = snap, .op = op };
}

fn resolveDragTarget(st: *const TimelineState, proj: *Project, snap_target: ?f64) ?DragSpanTarget {
    return switch (st.drag_mode) {
        .clip_l => clipDragTarget(proj.clips, st.drag_idx, .left, snap_target),
        .clip_r => clipDragTarget(proj.clips, st.drag_idx, .right, snap_target),
        .motion_move => motionDragTarget(proj.motions, st.drag_idx, .move, snap_target),
        .motion_l => motionDragTarget(proj.motions, st.drag_idx, .left, snap_target),
        .motion_r => motionDragTarget(proj.motions, st.drag_idx, .right, snap_target),
        .fx_move => fxDragTarget(proj.fx, st.drag_idx, .move, snap_target),
        .fx_l => fxDragTarget(proj.fx, st.drag_idx, .left, snap_target),
        .fx_r => fxDragTarget(proj.fx, st.drag_idx, .right, snap_target),
        .none, .scrub, .draft_move, .draft_l, .draft_r => null,
    };
}

fn updateDraftDrag(
    in: *const UiInput,
    tracks: Rect,
    st: *TimelineState,
    draft: *engine.draft.Draft,
    total_out_ms: f64,
    res: *TimelineResult,
) void {
    if (!in.mouse_down) {
        st.drag_mode = .none;
        res.drag_finished = true;
        return;
    }
    if (st.drag_track_idx >= draft.tracks.items.len) return;
    const tr = &draft.tracks.items[st.drag_track_idx];
    if (st.drag_idx >= tr.segments.items.len) return;
    const seg = &tr.segments.items[st.drag_idx];

    const dm = @as(f64, (in.mouse_x - st.drag_origin_x) / @max(1.0, tracks.w * st.zoom)) * @max(1.0, total_out_ms);
    var s_ms = st.drag_orig_start;
    var e_ms = st.drag_orig_end;
    const min_ms: f64 = 150.0;
    switch (st.drag_mode) {
        .draft_move => {
            const len = e_ms - s_ms;
            s_ms = std.math.clamp(s_ms + dm, 0.0, @max(0.0, total_out_ms - len));
            e_ms = s_ms + len;
        },
        .draft_l => s_ms = std.math.clamp(s_ms + dm, 0.0, e_ms - min_ms),
        .draft_r => e_ms = std.math.clamp(e_ms + dm, s_ms + min_ms, @max(total_out_ms, e_ms + dm)),
        else => return,
    }
    seg.target_timerange = engine.draft.Timerange.fromMs(s_ms, e_ms);
    res.mutated = true;
}

fn drawImportedDraftTracks(
    ui: *GpuUi,
    in: *UiInput,
    headers_col: Rect,
    tracks_area: Rect,
    y0: f32,
    row_h: f32,
    st: *TimelineState,
    draft: *engine.draft.Draft,
    base_count: usize,
    total_out_ms: f64,
    res: *TimelineResult,
) void {
    var i: usize = base_count;
    var row_idx: usize = 0;
    while (i < draft.tracks.items.len) : (row_idx += 1) {
        const tr = &draft.tracks.items[i];
        const ry = y0 + @as(f32, @floatFromInt(row_idx)) * row_h;
        const hdr = Rect{ .x = headers_col.x, .y = ry, .w = headers_col.w - 1.0, .h = row_h };
        const lane = Rect{ .x = tracks_area.x, .y = ry, .w = tracks_area.w, .h = row_h };
        const cy = ry + row_h * 0.5;

        const accent = switch (tr.kind) {
            .audio => theme.palette.emerald,
            else => theme.palette.rose,
        };
        const icon_cp: u21 = switch (tr.kind) {
            .audio => icons.waveform,
            else => icons.image,
        };
        ui.icon(8.0, cy - 6.0, 12, icon_cp, accent);
        ui.text(24.0, cy - 5.5, 11, tr.name, if (tr.hidden) theme.palette.dim else theme.palette.fg);
        ui.rect(.{ .x = 0, .y = ry, .w = headers_col.w + tracks_area.w, .h = 1.0 }, theme.palette.border_subtle, 0.0, theme.palette.transparent, 0.0, 0.0);

        const del_btn = Rect{ .x = hdr.x + hdr.w - 20.0, .y = cy - 8.0, .w = 16.0, .h = 16.0 };
        if (widgets.iconButton(ui, in, del_btn, icons.trash, 10, .ghost)) {
            var removed = draft.tracks.orderedRemove(i);
            removed.deinit(draft.allocator);
            res.mutated = true;
            continue;
        }

        ui.setScissor(lane);
        for (tr.segments.items, 0..) |seg, si| {
            const s_ms: f64 = @as(f64, @floatFromInt(seg.target_timerange.start)) / 1000.0;
            const e_ms: f64 = @as(f64, @floatFromInt(seg.target_timerange.end())) / 1000.0;
            const sx = msToX(lane, st.zoom, st.scroll_x, s_ms, total_out_ms);
            const ex = msToX(lane, st.zoom, st.scroll_x, e_ms, total_out_ms);
            const r = Rect{ .x = sx, .y = lane.y + 3.0, .w = @max(22.0, ex - sx), .h = @max(8.0, lane.h - 6.0) };
            ui.rect(r, theme.hex("f43f5e", if (tr.hidden) 0.12 else 0.30), 5.0, accent, 1.0, 0.0);
            ui.text(r.x + 6.0, r.y + (r.h - 10.0) * 0.5, 10, tr.name, theme.palette.fg);

            if (in.clicked(r)) {
                st.drag_track_idx = i;
                const mode: DragMode = if (in.mouse_x <= r.x + 8.0) .draft_l else if (in.mouse_x >= r.x + r.w - 8.0) .draft_r else .draft_move;
                startSegmentDrag(in, st, mode, si, s_ms, e_ms);
            }
        }
        ui.setScissor(null);
        i += 1;
    }
}

fn clipOutputOffsetMs(clips: []const engine.project.Clip, idx: usize, at_end: bool) f64 {
    var acc: f64 = 0.0;
    for (clips, 0..) |cl, i| {
        const len = @max(0.0, cl.end_ms - cl.start_ms) / @max(0.5, @as(f64, cl.speed));
        if (i == idx) return if (at_end) @max(acc, acc + len - 1.0) else acc;
        acc += len;
    }
    return acc;
}

fn updateActiveDrag(
    in: *const UiInput,
    tracks: Rect,
    st: *TimelineState,
    proj: *Project,
    src_dur_ms: f64,
    total_out_ms: f64,
    playhead_src_ms: f64,
    t_out_ms: *f64,
    res: *TimelineResult,
) void {
    if (st.drag_mode == .none or st.drag_mode == .scrub) return;
    if (!in.mouse_down) {
        st.drag_mode = .none;
        res.drag_finished = true;
        return;
    }
    const dm = @as(f64, (in.mouse_x - st.drag_origin_x) / @max(1.0, tracks.w * st.zoom)) * @max(1.0, total_out_ms);
    const snap_target: ?f64 = if (st.snap_enabled) playhead_src_ms else null;
    const target = resolveDragTarget(st, proj, snap_target) orelse return;
    switch (target.op) {
        .move => dragSpanMove(target.start, target.end, st.drag_orig_start, st.drag_orig_end, dm, src_dur_ms, target.snap),
        .left => dragSpanLeft(target.start, st.drag_orig_start, st.drag_orig_end, dm, target.min_len, target.snap),
        .right => dragSpanRight(target.end, st.drag_orig_start, st.drag_orig_end, dm, target.min_len, src_dur_ms, target.snap),
    }
    if (st.drag_mode == .clip_l or st.drag_mode == .clip_r) {
        t_out_ms.* = clipOutputOffsetMs(proj.clips, st.drag_idx, st.drag_mode == .clip_r);
        res.sought = true;
    }
    res.mutated = true;
}

fn drawClipsLane(
    ui: *GpuUi,
    in: *UiInput,
    lane: Rect,
    st: *TimelineState,
    sel: *inspector.Selection,
    proj: *const Project,
    src_dur_ms: f64,
    total_out_ms: f64,
    res: *TimelineResult,
) void {
    // Blade mode: hover cut-preview line + click-anywhere split on clip lane
    if (st.tool == .blade and in.isHovered(lane)) {
        ui.rect(.{ .x = in.mouse_x - 0.75, .y = lane.y, .w = 1.5, .h = lane.h }, theme.palette.rose, 0.0, theme.palette.transparent, 0.0, 0.0);
        ui.rect(.{ .x = in.mouse_x - 3.5, .y = lane.y - 1.0, .w = 7.0, .h = 7.0 }, theme.palette.rose, 3.5, theme.palette.bg, 1.0, 0.0);
        if (in.clicked(lane)) {
            st.blade_split_out_ms = xToMs(lane, st.zoom, st.scroll_x, in.mouse_x, total_out_ms);
            res.action = .split_clip_at;
            return;
        }
    }

    if (proj.clips.len == 0) {
        const full = lane.inset(2.0, 4.0);
        ui.drawFilmstrip(full, 0.0, 1.0, 0.35);
        ui.rect(full, theme.palette.sky_soft, 6.0, theme.palette.sky_border, 1.0, 0.0);
        ui.text(full.x + 8.0, full.y + (full.h - 11.0) * 0.5, 11, "完整片段", theme.palette.sky_text);
        if (in.clicked(full)) res.action = .materialize_clip;
        return;
    }

    var acc: f64 = 0.0;
    var hit_any = false;
    const dur_safe = @max(1.0, src_dur_ms);
    for (proj.clips, 0..) |cl, idx| {
        const out_len = @max(1.0, (cl.end_ms - cl.start_ms) / @max(0.5, @as(f64, cl.speed)));
        const sx = msToX(lane, st.zoom, st.scroll_x, acc, total_out_ms);
        const ex = msToX(lane, st.zoom, st.scroll_x, acc + out_len, total_out_ms);
        const r = Rect{ .x = sx, .y = lane.y + 4.0, .w = @max(16.0, ex - sx - 2.0), .h = @max(8.0, lane.h - 8.0) };
        const is_sel = isSelected(sel.*, .{ .clip = idx });
        ui.drawFilmstrip(r, @floatCast(cl.start_ms / dur_safe), @floatCast(cl.end_ms / dur_safe), 0.38);
        ui.rect(r, pickColor(is_sel, theme.hex("0ea5e9", 0.30), theme.palette.sky_soft), 6.0, pickColor(is_sel, theme.palette.fg, theme.palette.sky_border), 1.0, 0.0);
        var buf: [32]u8 = undefined;
        const lbl = if (@abs(cl.speed - 1.0) > 0.05)
            fmtBuf(&buf, "{d:.1}s–{d:.1}s · {d:.1}×", .{ cl.start_ms / 1000.0, cl.end_ms / 1000.0, cl.speed })
        else
            fmtBuf(&buf, "{d:.1}s–{d:.1}s", .{ cl.start_ms / 1000.0, cl.end_ms / 1000.0 });
        ui.text(r.x + 8.0, r.y + (r.h - 11.0) * 0.5, 11, lbl, pickColor(is_sel, theme.palette.fg, theme.palette.sky_text));

        if (in.clicked(r)) {
            hit_any = true;
            sel.* = .{ .clip = idx };
            if (in.mouse_x <= r.x + 9.0) {
                startSegmentDrag(in, st, .clip_l, idx, cl.start_ms, cl.end_ms);
            } else if (in.mouse_x >= r.x + r.w - 9.0) {
                startSegmentDrag(in, st, .clip_r, idx, cl.start_ms, cl.end_ms);
            }
        } else if (in.rightClicked(r)) {
            hit_any = true;
            sel.* = .{ .clip = idx };
            res.right_clicked = .{ .clip = idx };
            res.track_menu_out_ms = xToMs(lane, st.zoom, st.scroll_x, in.mouse_x, total_out_ms);
        }
        acc += out_len;
    }
    if (!hit_any and in.clicked(lane)) sel.* = .none;
}

fn drawMotionLane(
    ui: *GpuUi,
    in: *UiInput,
    lane: Rect,
    st: *TimelineState,
    sel: *inspector.Selection,
    proj: *const Project,
    src_dur_ms: f64,
    t_out_ms: *f64,
    total_out_ms: f64,
    res: *TimelineResult,
) void {
    var hit_any = false;
    for (proj.motions, 0..) |m, idx| {
        const out_s = engine.eval.mapSourceToOutputMs(proj.clips, src_dur_ms, m.start_ms);
        const out_e = engine.eval.mapSourceToOutputMs(proj.clips, src_dur_ms, m.end_ms);
        const sx = msToX(lane, st.zoom, st.scroll_x, out_s, total_out_ms);
        const ex = msToX(lane, st.zoom, st.scroll_x, out_e, total_out_ms);
        const r = Rect{ .x = sx, .y = lane.y + 6.0, .w = @max(62.0, ex - sx), .h = @max(10.0, lane.h - 12.0) };
        const is_sel = isSelected(sel.*, .{ .motion = idx });
        const glow: f32 = if (is_sel) 8.0 else 0.0;
        ui.rect(r, pickColor(is_sel, theme.hex("8b5cf6", 0.42), theme.palette.violet_soft), r.h * 0.5, pickColor(is_sel, theme.palette.fg, theme.palette.violet_border), 1.0, glow);
        ui.rect(.{ .x = r.x + 6.0, .y = r.y + r.h * 0.5 - 4.0, .w = 8.0, .h = 8.0 }, theme.palette.violet_text, 4.0, theme.palette.bg, 1.0, 0.0);
        ui.text(r.x + r.w - 13.0, r.y + (r.h - 11.0) * 0.5, 11, "▶", theme.palette.violet_text);

        var buf: [32]u8 = undefined;
        ui.textCentered(.{ .x = r.x + 14.0, .y = r.y, .w = @max(10.0, r.w - 28.0), .h = r.h }, 11, formatMotionLabel(&buf, m), pickColor(is_sel, theme.palette.fg, theme.palette.violet_text));
        if (in.clicked(r)) {
            hit_any = true;
            sel.* = .{ .motion = idx };
            t_out_ms.* = @min(total_out_ms, out_e);
            res.sought = true;
            const mode: DragMode = if (in.mouse_x <= r.x + 14.0) .motion_l else if (in.mouse_x >= r.x + r.w - 14.0) .motion_r else .motion_move;
            startSegmentDrag(in, st, mode, idx, m.start_ms, m.end_ms);
        } else if (in.rightClicked(r)) {
            hit_any = true;
            sel.* = .{ .motion = idx };
            t_out_ms.* = @min(total_out_ms, out_e);
            res.sought = true;
            res.right_clicked = .{ .motion = idx };
        }
    }
    if (!hit_any and in.clicked(lane)) {
        const click_out = xToMs(lane, st.zoom, st.scroll_x, in.mouse_x, total_out_ms);
        st.insert_ms = engine.eval.mapOutputToSourceMs(proj.clips, src_dur_ms, click_out) orelse click_out;
        res.action = .add_motion_at;
    }
}

fn drawFxLane(
    ui: *GpuUi,
    in: *UiInput,
    lane: Rect,
    st: *TimelineState,
    sel: *inspector.Selection,
    proj: *const Project,
    src_dur_ms: f64,
    total_out_ms: f64,
    res: *TimelineResult,
) void {
    var hit_any = false;
    for (proj.fx, 0..) |f, idx| {
        const out_s = engine.eval.mapSourceToOutputMs(proj.clips, src_dur_ms, f.start_ms);
        const out_e = engine.eval.mapSourceToOutputMs(proj.clips, src_dur_ms, f.end_ms);
        const sx = msToX(lane, st.zoom, st.scroll_x, out_s, total_out_ms);
        const ex = msToX(lane, st.zoom, st.scroll_x, out_e, total_out_ms);
        const r = Rect{ .x = sx, .y = lane.y + 4.0, .w = @max(44.0, ex - sx), .h = @max(8.0, lane.h - 8.0) };
        const is_sel = isSelected(sel.*, .{ .fx = idx });
        ui.rect(r, pickColor(is_sel, theme.hex("f59e0b", 0.36), theme.palette.amber_soft), 6.0, pickColor(is_sel, theme.palette.fg, theme.palette.amber_border), 1.0, 0.0);
        ui.textCentered(r, 11, fxShortLabel(f.kind), pickColor(is_sel, theme.palette.fg, theme.palette.amber_text));
        if (in.clicked(r)) {
            hit_any = true;
            sel.* = .{ .fx = idx };
            const mode: DragMode = if (in.mouse_x <= r.x + 9.0) .fx_l else if (in.mouse_x >= r.x + r.w - 9.0) .fx_r else .fx_move;
            startSegmentDrag(in, st, mode, idx, f.start_ms, f.end_ms);
        } else if (in.rightClicked(r)) {
            hit_any = true;
            sel.* = .{ .fx = idx };
            res.right_clicked = .{ .fx = idx };
        }
    }
    if (!hit_any and in.clicked(lane)) sel.* = .none;
}

fn drawWaveformLane(
    ui: *GpuUi,
    lane: Rect,
    st: *const TimelineState,
    audio: engine.project.AudioSpec,
    cache: ?*const media_engine.AudioCache,
) void {
    const content_w = lane.w * st.zoom;
    const bw = content_w / @as(f32, @floatFromInt(media_engine.waveform_buckets));
    const mic_col = pickColor(audio.mic.muted, theme.hex("71717a", 0.22), theme.hex("34d399", 0.78));
    const sys_col = pickColor(audio.system.muted, theme.hex("71717a", 0.22), theme.hex("38bdf8", 0.65));
    const mic_mid = lane.y + lane.h * 0.30;
    const sys_mid = lane.y + lane.h * 0.74;
    const has_real = if (cache) |c_ptr| c_ptr.isReady() else false;

    for (0..media_engine.waveform_buckets) |i| {
        const bx = lane.x - st.scroll_x + @as(f32, @floatFromInt(i)) * bw + 0.5;
        if (bx + bw < lane.x or bx > lane.x + lane.w) continue;
        const amp_m: f32 = if (has_real and cache.?.has_mic) cache.?.mic_peaks[i] else 0.06;
        const amp_s: f32 = if (has_real and cache.?.has_sys) cache.?.sys_peaks[i] else 0.06;
        const hm = @max(2.0, amp_m * lane.h * 0.42);
        const hs = @max(2.0, amp_s * lane.h * 0.36);
        const bar_w = @max(1.2, bw - 1.5);
        ui.rect(.{ .x = bx, .y = mic_mid - hm * 0.5, .w = bar_w, .h = hm }, mic_col, 1.0, theme.palette.transparent, 0.0, 0.0);
        ui.rect(.{ .x = bx, .y = sys_mid - hs * 0.5, .w = bar_w, .h = hs }, sys_col, 1.0, theme.palette.transparent, 0.0, 0.0);
    }
}

/// Render and drive full 4-track interactive timeline editing.
pub fn drawTimeline(
    ui: *GpuUi,
    in: *UiInput,
    sh: layout.ShellLayout,
    st: *TimelineState,
    sel: *inspector.Selection,
    proj: *Project,
    draft_opt: ?*engine.draft.Draft,
    base_track_count: usize,
    audio_cache: ?*const media_engine.AudioCache,
    src_dur_ms: f64,
    t_out_ms: *f64,
    total_out_ms: f64,
) TimelineResult {
    var res = TimelineResult{};
    const tl = sh.tl;

    if (in.isHovered(tl.tracks_area) and @abs(in.wheel_y) > 0.01) {
        const max_scroll = @max(0.0, tl.tracks_area.w * (st.zoom - 1.0));
        st.scroll_x = std.math.clamp(st.scroll_x - in.wheel_y * 44.0, 0.0, max_scroll);
    } else {
        const max_scroll = @max(0.0, tl.tracks_area.w * (st.zoom - 1.0));
        st.scroll_x = std.math.clamp(st.scroll_x, 0.0, max_scroll);
    }

    ui.rect(sh.timeline, theme.palette.card, 0.0, theme.palette.transparent, 0.0, 0.0);
    ui.rect(.{ .x = 0, .y = sh.timeline.y, .w = sh.timeline.w, .h = 1.0 }, theme.palette.border, 0.0, theme.palette.transparent, 0.0, 0.0);

    const extra_count: usize = if (draft_opt) |d| (if (d.tracks.items.len > base_track_count) d.tracks.items.len - base_track_count else 0) else 0;
    const extra_row_h: f32 = if (extra_count > 0) @min(26.0, @floor((tl.tracks_area.h - layout.tl_ruler_h) * 0.42 / @as(f32, @floatFromInt(extra_count)))) else 0.0;
    const extra_total_h: f32 = extra_row_h * @as(f32, @floatFromInt(extra_count));

    var eff_tl = tl;
    if (extra_total_h > 0.0) {
        const rem_h = @max(40.0, (tl.tracks_area.h - layout.tl_ruler_h) - extra_total_h);
        const y0 = tl.ruler.y + tl.ruler.h + extra_total_h;
        const ch = @floor(rem_h * 0.28);
        const mh = @floor(rem_h * 0.26);
        const fh = @floor(rem_h * 0.24);
        eff_tl.lane_clips = .{ .x = tl.tracks_area.x, .y = y0, .w = tl.tracks_area.w, .h = ch };
        eff_tl.lane_motion = .{ .x = tl.tracks_area.x, .y = y0 + ch, .w = tl.tracks_area.w, .h = mh };
        eff_tl.lane_fx = .{ .x = tl.tracks_area.x, .y = y0 + ch + mh, .w = tl.tracks_area.w, .h = fh };
        eff_tl.lane_audio = .{ .x = tl.tracks_area.x, .y = y0 + ch + mh + fh, .w = tl.tracks_area.w, .h = @max(8.0, rem_h - ch - mh - fh) };
    }

    drawToolbar(ui, in, tl.toolbar, st, &res);
    drawTrackHeaders(ui, in, eff_tl, proj, &res);

    ui.setScissor(tl.tracks_area);
    ui.rect(tl.tracks_area, theme.palette.bg, 0.0, theme.palette.transparent, 0.0, 0.0);
    drawRuler(ui, in, tl.ruler, st, t_out_ms, total_out_ms, &res);

    const playhead_src_ms = engine.eval.mapOutputToSourceMs(proj.clips, src_dur_ms, t_out_ms.*) orelse 0.0;
    if (st.drag_mode == .draft_move or st.drag_mode == .draft_l or st.drag_mode == .draft_r) {
        if (draft_opt) |d| updateDraftDrag(in, tl.tracks_area, st, d, total_out_ms, &res);
    } else {
        updateActiveDrag(in, tl.tracks_area, st, proj, src_dur_ms, total_out_ms, playhead_src_ms, t_out_ms, &res);
    }

    drawClipsLane(ui, in, eff_tl.lane_clips, st, sel, proj, src_dur_ms, total_out_ms, &res);
    drawMotionLane(ui, in, eff_tl.lane_motion, st, sel, proj, src_dur_ms, t_out_ms, total_out_ms, &res);
    drawFxLane(ui, in, eff_tl.lane_fx, st, sel, proj, src_dur_ms, total_out_ms, &res);
    drawWaveformLane(ui, eff_tl.lane_audio, st, proj.audio, audio_cache);
    ui.setScissor(null);

    if (extra_count > 0) {
        if (draft_opt) |d| {
            drawImportedDraftTracks(ui, in, tl.headers_col, tl.tracks_area, tl.ruler.y + tl.ruler.h, extra_row_h, st, d, base_track_count, total_out_ms, &res);
        }
    }

    ui.setScissor(tl.tracks_area);
    // Empty-lane right-click opens that track's own context menu at the cursor timestamp
    if (res.right_clicked == .none and res.track_menu == .none and in.rightClicked(tl.tracks_area)) {
        const out_ms = xToMs(tl.tracks_area, st.zoom, st.scroll_x, in.mouse_x, total_out_ms);
        res.track_menu_out_ms = out_ms;
        res.track_menu_src_ms = engine.eval.mapOutputToSourceMs(proj.clips, src_dur_ms, out_ms) orelse out_ms;
        if (eff_tl.lane_clips.contains(in.mouse_x, in.mouse_y)) {
            res.track_menu = .clips;
        } else if (eff_tl.lane_motion.contains(in.mouse_x, in.mouse_y)) {
            res.track_menu = .motion;
        } else if (eff_tl.lane_fx.contains(in.mouse_x, in.mouse_y)) {
            res.track_menu = .fx;
        } else if (eff_tl.lane_audio.contains(in.mouse_x, in.mouse_y)) {
            res.track_menu = .audio;
        }
    }

    const ph_x = msToX(tl.tracks_area, st.zoom, st.scroll_x, t_out_ms.*, total_out_ms);
    ui.rect(.{ .x = ph_x - 1.0, .y = tl.tracks_area.y, .w = 2.0, .h = tl.tracks_area.h }, theme.palette.rose, 0.0, theme.palette.transparent, 0.0, 0.0);
    ui.rect(.{ .x = ph_x - 6.0, .y = tl.tracks_area.y, .w = 12.0, .h = 12.0 }, theme.palette.rose, 3.0, theme.palette.bg, 1.0, 4.0);
    ui.setScissor(null);
    return res;
}

test "timeline handles ruler scrubbing, motion click-insert, and drag-move with snap headlessly" {
    const json =
        \\{"version":"wlrec.project/v1","output":{"width":1280,"height":720,"fps":30},"sources":{"screen":"a.mp4"},"motions":[{"start_ms":1000,"end_ms":2000,"scale":1.8}]}
    ;
    var proj = try engine.project.parseProjectJson(std.testing.allocator, json, null);
    defer proj.deinit();

    var ui = try GpuUi.initHeadless(std.testing.allocator);
    defer ui.deinit();
    const sh = layout.computeShell(1280, 720, 1280, 720);
    var tl_st = TimelineState{ .snap_enabled = false };
    var sel: inspector.Selection = .none;
    var t_out: f64 = 0.0;

    // 1. Scrub ruler midpoint -> 50% of 4000ms = 2000ms
    var in = UiInput{ .mouse_x = sh.tl.ruler.x + sh.tl.ruler.w * 0.5, .mouse_y = sh.tl.ruler.y + 10.0, .mouse_down = true, .mouse_pressed = true };
    ui.beginFrame(1280, 720);
    const r1 = drawTimeline(&ui, &in, sh, &tl_st, &sel, &proj, null, 0, null, 4000.0, &t_out, 4000.0);
    try std.testing.expect(r1.sought);
    try std.testing.expectApproxEqAbs(@as(f64, 2000.0), t_out, 5.0);

    // 2. Click empty Motion lane -> emits .add_motion_at with timestamp
    tl_st.drag_mode = .none;
    in = .{ .mouse_x = sh.tl.lane_motion.x + sh.tl.lane_motion.w * 0.75, .mouse_y = sh.tl.lane_motion.y + 20.0, .mouse_down = true, .mouse_pressed = true };
    ui.beginFrame(1280, 720);
    const r2 = drawTimeline(&ui, &in, sh, &tl_st, &sel, &proj, null, 0, null, 4000.0, &t_out, 4000.0);
    try std.testing.expectEqual(TimelineAction.add_motion_at, r2.action);
    try std.testing.expectApproxEqAbs(@as(f64, 3000.0), tl_st.insert_ms, 5.0);
}
