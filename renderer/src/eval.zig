const std = @import("std");
const project = @import("project.zig");
const callout_raster = @import("callout_raster.zig");

pub const max_gpu_fx: usize = 8;
pub const max_callouts: usize = 8;

pub const GpuFxSlot = struct {
    rect: [4]f32 = .{ 0, 0, 0, 0 },
    meta: [4]f32 = .{ 0, 0, 0, 0 }, // kind (0=spotlight, 1=blur), strength, alpha, 0
};

pub const MotionState = struct {
    layout: project.LayoutKind = .pip,
    scale: f32 = 1.0,
    tilt_deg: f32 = 0.0,
    x: f32 = 0.5,
    y: f32 = 0.5,
    fullcam: f32 = 0.0,
    split: f32 = 0.0,
    cam_alpha: f32 = 1.0,
    custom_screen_rect: ?[4]f32 = null,
    custom_screen_blend: f32 = 0.0,
    custom_cam_rect: ?[4]f32 = null,
    custom_cam_blend: f32 = 0.0,
    cam_behind: ?bool = null,
};

pub const FrameUniforms = struct {
    t_src_ms: f64,
    motion: MotionState,
    screen_rect: [4]f32,
    screen_alpha: f32,
    screen_aspect: f32 = 16.0 / 9.0,
    tilt_rad: f32,
    cam_rect: [4]f32,
    cam_radius: f32,
    cam_alpha: f32,
    cam_aspect: f32,
    cam_behind: bool = false,
    zoom: [3]f32,
    cursor: [4]f32, // x, y, scale_mult (<=0 off), style (0=arrow, 1=dot)
    gpu_fx: [max_gpu_fx]GpuFxSlot = @splat(.{}),
    gpu_fx_count: usize = 0,
    callouts: [max_callouts]callout_raster.CalloutDraw = undefined,
    callout_count: usize = 0,
};

fn clipOutputDurationMs(cl: project.Clip) f64 {
    if (cl.end_ms <= cl.start_ms) return 0.0;
    const speed: f64 = @max(0.5, @as(f64, cl.speed));
    return (cl.end_ms - cl.start_ms) / speed;
}

/// Compute total output duration in milliseconds across `clips` (respecting per-clip speed).
pub fn totalOutputDurationMs(clips: []const project.Clip, source_duration_ms: f64) f64 {
    if (clips.len == 0) return @max(0.0, source_duration_ms);
    var total: f64 = 0.0;
    for (clips) |cl| {
        total += clipOutputDurationMs(cl);
    }
    return total;
}

/// Map output timeline timestamp `t_out_ms` into source media timestamp `t_src_ms`.
pub fn mapOutputToSourceMs(clips: []const project.Clip, source_duration_ms: f64, t_out_ms: f64) ?f64 {
    if (t_out_ms < 0.0) return null;
    if (clips.len == 0) {
        if (source_duration_ms <= 0.0 or t_out_ms > source_duration_ms + 0.001) return null;
        return @min(t_out_ms, source_duration_ms);
    }
    var acc: f64 = 0.0;
    for (clips) |cl| {
        const out_len = clipOutputDurationMs(cl);
        if (out_len <= 0.0) continue;
        if (t_out_ms < acc + out_len) {
            const speed: f64 = @max(0.5, @as(f64, cl.speed));
            return @min(cl.end_ms, cl.start_ms + (t_out_ms - acc) * speed);
        }
        acc += out_len;
    }
    if (acc > 0.0 and t_out_ms <= acc + 0.001) {
        return clips[clips.len - 1].end_ms;
    }
    return null;
}

/// Map source media timestamp `t_src_ms` into output timeline timestamp `t_out_ms`
/// (clamped to the nearest clip seam if `t_src_ms` falls in a cut gap).
pub fn mapSourceToOutputMs(clips: []const project.Clip, source_duration_ms: f64, t_src_ms: f64) f64 {
    if (clips.len == 0) return std.math.clamp(t_src_ms, 0.0, @max(0.0, source_duration_ms));
    var acc: f64 = 0.0;
    for (clips) |cl| {
        const out_len = clipOutputDurationMs(cl);
        if (out_len <= 0.0) continue;
        if (t_src_ms <= cl.start_ms) return acc;
        if (t_src_ms <= cl.end_ms) {
            const speed: f64 = @max(0.5, @as(f64, cl.speed));
            return acc + (t_src_ms - cl.start_ms) / speed;
        }
        acc += out_len;
    }
    return acc;
}

pub const CursorSample = struct {
    x: f32 = 0.5,
    y: f32 = 0.5,
    visible: bool = false,
};

fn smoothStepToward(pos: *f32, target: f32, dt_ms: f64, smooth_ms: f64) void {
    if (smooth_ms <= 0.0 or dt_ms <= 0.0) {
        pos.* = target;
        return;
    }
    const alpha: f32 = @floatCast(1.0 - @exp(-dt_ms / smooth_ms));
    pos.* += (target - pos.*) * alpha;
}

/// Evaluate causally smoothed cursor position and visibility at `t_src_ms`.
pub fn sampleCursor(events: []const project.TrackEvent, smooth_ms: f64, t_src_ms: f64) CursorSample {
    var visible = false;
    var has_pos = false;
    var pos_x: f32 = 0.5;
    var pos_y: f32 = 0.5;
    var last_x: f32 = 0.5;
    var last_y: f32 = 0.5;
    var last_t_ms: f64 = 0.0;

    for (events) |ev| {
        if (ev.t_ms > t_src_ms) break;
        switch (ev.kind) {
            .enter => visible = true,
            .leave => visible = false,
            .move => {
                visible = true;
                if (!has_pos or smooth_ms <= 0.0) {
                    pos_x = ev.x;
                    pos_y = ev.y;
                    has_pos = true;
                } else {
                    const dt = @max(0.0, ev.t_ms - last_t_ms);
                    smoothStepToward(&pos_x, ev.x, dt, smooth_ms);
                    smoothStepToward(&pos_y, ev.y, dt, smooth_ms);
                }
                last_x = ev.x;
                last_y = ev.y;
                last_t_ms = ev.t_ms;
            },
        }
    }

    if (!has_pos or !visible) return .{ .visible = false };

    if (smooth_ms > 0.0 and t_src_ms > last_t_ms) {
        const dt_tail = t_src_ms - last_t_ms;
        smoothStepToward(&pos_x, last_x, dt_tail, smooth_ms);
        smoothStepToward(&pos_y, last_y, dt_tail, smooth_ms);
    }
    return .{ .x = pos_x, .y = pos_y, .visible = true };
}

pub fn applyEase(p: f64, kind: project.EaseKind) f32 {
    const t = std.math.clamp(p, 0.0, 1.0);
    const val: f64 = switch (kind) {
        .linear => t,
        .smooth => t * t * (3.0 - 2.0 * t),
        .snap => 1.0 - std.math.pow(f64, 1.0 - t, 4.0),
        .spring => if (t == 0.0 or t == 1.0)
            t
        else
            1.0 - @exp(-6.5 * t) * @cos(10.5 * t) * (1.0 - t * 0.5),
    };
    return @floatCast(val);
}

fn lerp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

const LayoutWeights = struct {
    fullcam: f32,
    split: f32,
    cam_alpha: f32,
};

fn layoutWeights(kind: project.LayoutKind) LayoutWeights {
    return switch (kind) {
        .pip => .{ .fullcam = 0.0, .split = 0.0, .cam_alpha = 1.0 },
        .fullcam => .{ .fullcam = 1.0, .split = 0.0, .cam_alpha = 1.0 },
        .split => .{ .fullcam = 0.0, .split = 1.0, .cam_alpha = 1.0 },
        .screen => .{ .fullcam = 0.0, .split = 0.0, .cam_alpha = 0.0 },
    };
}

fn nextMotionIndex(motions: []const project.Motion, last_start: f64, last_idx: usize) ?usize {
    var best_idx: ?usize = null;
    var best_start: f64 = std.math.inf(f64);
    for (motions, 0..) |m, idx| {
        const after_prev = (m.start_ms > last_start) or (m.start_ms == last_start and idx > last_idx);
        if (!after_prev) continue;
        if (m.start_ms < best_start) {
            best_start = m.start_ms;
            best_idx = idx;
        }
    }
    return best_idx;
}

fn blendCustomRect(
    prev_rect: ?[4]f32,
    prev_blend: f32,
    target_rect: ?[4]f32,
    p: f32,
) struct { rect: ?[4]f32, blend: f32 } {
    if (target_rect) |tr| {
        if (prev_rect) |pr| {
            return .{ .rect = lerpRect(pr, tr, p), .blend = std.math.clamp(lerp(prev_blend, 1.0, p), 0.0, 1.0) };
        }
        return .{ .rect = tr, .blend = std.math.clamp(p, 0.0, 1.0) };
    }
    if (prev_rect != null and prev_blend > 0.001) {
        const next_b = std.math.clamp(lerp(prev_blend, 0.0, p), 0.0, 1.0);
        return .{ .rect = if (next_b > 0.001) prev_rect else null, .blend = next_b };
    }
    return .{ .rect = null, .blend = 0.0 };
}

fn stepMotionState(st: MotionState, m: project.Motion, cur_x: f32, cur_y: f32, t_src_ms: f64) MotionState {
    const dur = @max(1.0, m.end_ms - m.start_ms);
    const p: f32 = if (t_src_ms >= m.end_ms) 1.0 else applyEase((t_src_ms - m.start_ms) / dur, m.ease);
    const has_manual = m.x != null and m.y != null;
    const tx = if (has_manual) m.x.? else cur_x;
    const ty = if (has_manual) m.y.? else cur_y;
    const tw = layoutWeights(m.layout);
    const scr_c = blendCustomRect(st.custom_screen_rect, st.custom_screen_blend, m.screen_rect, p);
    const cam_c = blendCustomRect(st.custom_cam_rect, st.custom_cam_blend, m.cam_rect, p);
    const next_behind = if (m.cam_behind) |b| (if (p > 0.5) b else st.cam_behind) else st.cam_behind;
    return .{
        .layout = if (p > 0.5) m.layout else st.layout,
        .scale = @max(1.0, lerp(st.scale, m.scale, p)),
        .tilt_deg = lerp(st.tilt_deg, m.tilt_deg, p),
        .x = lerp(st.x, tx, p),
        .y = lerp(st.y, ty, p),
        .fullcam = std.math.clamp(lerp(st.fullcam, tw.fullcam, p), 0.0, 1.0),
        .split = std.math.clamp(lerp(st.split, tw.split, p), 0.0, 1.0),
        .cam_alpha = std.math.clamp(lerp(st.cam_alpha, tw.cam_alpha, p), 0.0, 1.0),
        .custom_screen_rect = scr_c.rect,
        .custom_screen_blend = scr_c.blend,
        .custom_cam_rect = cam_c.rect,
        .custom_cam_blend = cam_c.blend,
        .cam_behind = next_behind,
    };
}

/// Evaluate the ordered chain of Motion Actions `○━━▶` at `t_src_ms`.
/// Handles unsorted `motions` safely without heap allocation via selection order scan.
pub fn evalMotionChain(motions: []const project.Motion, cursor: CursorSample, t_src_ms: f64) MotionState {
    const cur_x = if (cursor.visible) cursor.x else 0.5;
    const cur_y = if (cursor.visible) cursor.y else 0.5;
    var st = MotionState{ .x = cur_x, .y = cur_y };

    var last_start: f64 = -1.0;
    var last_idx: usize = 0;
    for (0..motions.len) |_| {
        const bi = nextMotionIndex(motions, last_start, last_idx) orelse break;
        const m = motions[bi];
        last_start = m.start_ms;
        last_idx = bi;
        if (t_src_ms <= m.start_ms) break;
        st = stepMotionState(st, m, cur_x, cur_y, t_src_ms);
    }
    return st;
}

/// Fit source aspect inside `(1 - 2*padding)` of output canvas, centered, top-left normalized `[0..1]`.
pub fn computeBaseScreenRect(out_w: u32, out_h: u32, src_w: u32, src_h: u32, padding: f32) [4]f32 {
    if (out_w == 0 or out_h == 0 or src_w == 0 or src_h == 0) return .{ 0, 0, 0, 0 };
    const ow: f32 = @floatFromInt(out_w);
    const oh: f32 = @floatFromInt(out_h);
    const sw: f32 = @floatFromInt(src_w);
    const sh: f32 = @floatFromInt(src_h);

    const pad_px = @min(ow, oh) * padding;
    const avail_w = @max(1.0, ow - pad_px * 2.0);
    const avail_h = @max(1.0, oh - pad_px * 2.0);
    const fit = @min(avail_w / sw, avail_h / sh);
    const card_w = sw * fit;
    const card_h = sh * fit;
    return .{
        (ow - card_w) * 0.5 / ow,
        (oh - card_h) * 0.5 / oh,
        card_w / ow,
        card_h / oh,
    };
}

const LayoutGeom = struct {
    screen_rect: [4]f32,
    cam_rect: [4]f32,
    cam_radius: f32,
    cam_alpha: f32,
    cam_aspect: f32,
};

fn computePipRectPx(
    ow: f32,
    oh: f32,
    cam_aspect: f32,
    spec: project.CameraSpec,
    scale: f32,
) struct { rect: [4]f32, radius: f32 } {
    if (spec.rect) |cr| {
        const cw = cr[2] * ow;
        const ch = cr[3] * oh;
        const r_px: f32 = if (spec.shape == .circle) @min(cw, ch) * 0.5 else spec.radius;
        return .{ .rect = .{ cr[0] * ow, cr[1] * oh, cw, ch }, .radius = r_px };
    }
    const shrink: f32 = if (spec.shrink_on_zoom and scale > 1.05) 0.72 else 1.0;
    const pip_w = ow * spec.size * shrink;
    const pip_h = switch (spec.shape) {
        .circle, .square => pip_w,
        .rect => pip_w / @max(cam_aspect, 0.1),
    };
    const inset = @min(ow, oh) * spec.margin;
    const col = spec.pos % 3;
    const row = spec.pos / 3;
    const x_px: f32 = switch (col) {
        0 => inset,
        1 => (ow - pip_w) * 0.5,
        else => @max(0.0, ow - inset - pip_w),
    };
    const y_px: f32 = switch (row) {
        0 => inset,
        1 => (oh - pip_h) * 0.5,
        else => @max(0.0, oh - inset - pip_h),
    };
    const r_px: f32 = if (spec.shape == .circle) pip_w * 0.5 else spec.radius;
    return .{ .rect = .{ x_px, y_px, pip_w, pip_h }, .radius = r_px };
}

fn lerpRect(a: [4]f32, b: [4]f32, t: f32) [4]f32 {
    return .{
        lerp(a[0], b[0], t),
        lerp(a[1], b[1], t),
        lerp(a[2], b[2], t),
        lerp(a[3], b[3], t),
    };
}

fn computeMorphedLayout(
    proj: *const project.Project,
    src_w: u32,
    src_h: u32,
    cam_w: u32,
    cam_h: u32,
    motion: MotionState,
) LayoutGeom {
    const ow: f32 = @floatFromInt(proj.output.width);
    const oh: f32 = @floatFromInt(proj.output.height);
    const base_norm = proj.frame.rect orelse computeBaseScreenRect(proj.output.width, proj.output.height, src_w, src_h, proj.frame.padding);
    const base_px = [4]f32{ base_norm[0] * ow, base_norm[1] * oh, base_norm[2] * ow, base_norm[3] * oh };

    const pad_px = @min(ow, oh) * proj.frame.padding;
    const avail_w = @max(1.0, ow - pad_px * 2.0);
    const avail_h = @max(1.0, oh - pad_px * 2.0);
    const split_gap = @max(12.0, @min(ow, oh) * 0.015);
    const src_aspect = if (src_h > 0) @as(f32, @floatFromInt(src_w)) / @as(f32, @floatFromInt(src_h)) else 16.0 / 9.0;
    const is_portrait = oh > ow;

    const split_scr_px: [4]f32 = if (is_portrait) blk: {
        const sh = @max(1.0, @min(avail_h * 0.48, avail_w / @max(src_aspect, 0.1)));
        break :blk .{ pad_px, pad_px, avail_w, sh };
    } else blk: {
        const sw = @max(1.0, avail_w * 0.64 - split_gap * 0.5);
        const sh = @min(avail_h, sw / @max(src_aspect, 0.1));
        const sy = (oh - sh) * 0.5;
        break :blk .{ pad_px, sy, sw, sh };
    };

    const scr_px = lerpRect(base_px, split_scr_px, motion.split);
    var scr_norm = [4]f32{ scr_px[0] / ow, scr_px[1] / oh, scr_px[2] / ow, scr_px[3] / oh };
    if (motion.custom_screen_rect) |cr| {
        if (motion.custom_screen_blend > 0.0) {
            scr_norm = lerpRect(scr_norm, cr, motion.custom_screen_blend);
        }
    }

    if (!proj.camera.enabled or cam_w == 0 or cam_h == 0) {
        return .{
            .screen_rect = scr_norm,
            .cam_rect = .{ 0, 0, 0, 0 },
            .cam_radius = 0.0,
            .cam_alpha = 0.0,
            .cam_aspect = 1.0,
        };
    }

    const cam_aspect = @as(f32, @floatFromInt(cam_w)) / @as(f32, @floatFromInt(cam_h));
    const pip = computePipRectPx(ow, oh, cam_aspect, proj.camera, motion.scale);
    const split_cam_px: [4]f32 = if (is_portrait) .{
        pad_px,
        pad_px + split_scr_px[3] + split_gap,
        avail_w,
        @max(1.0, avail_h - split_scr_px[3] - split_gap),
    } else .{
        pad_px + split_scr_px[2] + split_gap,
        split_scr_px[1],
        @max(1.0, avail_w * 0.36 - split_gap * 0.5),
        split_scr_px[3],
    };

    const cam_px = lerpRect(lerpRect(pip.rect, split_cam_px, motion.split), base_px, motion.fullcam);
    var cam_norm = [4]f32{ cam_px[0] / ow, cam_px[1] / oh, cam_px[2] / ow, cam_px[3] / oh };
    if (motion.custom_cam_rect) |cr| {
        if (motion.custom_cam_blend > 0.0) {
            cam_norm = lerpRect(cam_norm, cr, motion.custom_cam_blend);
        }
    }
    const cam_rad = lerp(lerp(pip.radius, proj.frame.radius, motion.split), proj.frame.radius, motion.fullcam);
    return .{
        .screen_rect = scr_norm,
        .cam_rect = cam_norm,
        .cam_radius = cam_rad,
        .cam_alpha = motion.cam_alpha,
        .cam_aspect = cam_aspect,
    };
}

fn fxEnvelopeAlpha(f: project.FxItem, t_src_ms: f64) f32 {
    if (t_src_ms < f.start_ms or t_src_ms > f.end_ms) return 0.0;
    const half_dur = (f.end_ms - f.start_ms) * 0.5;
    const fade = @min(f.fade_ms, half_dur);
    if (fade <= 0.0) return 1.0;
    const enter = std.math.clamp((t_src_ms - f.start_ms) / fade, 0.0, 1.0);
    const exit = std.math.clamp((f.end_ms - t_src_ms) / fade, 0.0, 1.0);
    return @floatCast(@min(enter, exit));
}

pub fn evalActiveFx(fx_list: []const project.FxItem, t_src_ms: f64, out: *FrameUniforms) void {
    for (fx_list) |item| {
        const env = fxEnvelopeAlpha(item, t_src_ms);
        if (env <= 0.001) continue;
        switch (item.kind) {
            .spotlight, .blur => {
                if (out.gpu_fx_count >= max_gpu_fx) continue;
                out.gpu_fx[out.gpu_fx_count] = .{
                    .rect = .{ item.x, item.y, item.w, item.h },
                    .meta = .{
                        if (item.kind == .blur) 1.0 else 0.0,
                        item.strength,
                        env,
                        0.0,
                    },
                };
                out.gpu_fx_count += 1;
            },
            .callout => {
                if (out.callout_count >= max_callouts) continue;
                out.callouts[out.callout_count] = .{
                    .x = item.x,
                    .y = item.y,
                    .w = item.w,
                    .h = item.h,
                    .alpha = env * item.strength,
                    .text = item.text,
                };
                out.callout_count += 1;
            },
        }
    }
}

/// Evaluate all shader uniforms and active callout overlays for output time `t_out_ms`.
pub fn evalFrame(
    proj: *const project.Project,
    track: []const project.TrackEvent,
    src_duration_ms: f64,
    src_w: u32,
    src_h: u32,
    cam_w: u32,
    cam_h: u32,
    t_out_ms: f64,
) ?FrameUniforms {
    const t_src_ms = mapOutputToSourceMs(proj.clips, src_duration_ms, t_out_ms) orelse return null;
    const cursor_sample = sampleCursor(track, proj.cursor.smooth_ms, t_src_ms);
    const motion = evalMotionChain(proj.motions, cursor_sample, t_src_ms);
    const geom = computeMorphedLayout(proj, src_w, src_h, cam_w, cam_h, motion);

    const style_f: f32 = switch (proj.cursor.style) {
        .arrow => 0.0,
        .dot => 1.0,
    };
    const cursor_uniform: [4]f32 = if (proj.cursor.enabled and cursor_sample.visible)
        .{ cursor_sample.x, cursor_sample.y, proj.cursor.size, style_f }
    else
        .{ 0.0, 0.0, 0.0, style_f };

    const src_aspect: f32 = if (src_h > 0) @as(f32, @floatFromInt(src_w)) / @as(f32, @floatFromInt(src_h)) else 16.0 / 9.0;
    var res = FrameUniforms{
        .t_src_ms = t_src_ms,
        .motion = motion,
        .screen_rect = geom.screen_rect,
        .screen_alpha = std.math.clamp(1.0 - motion.fullcam, 0.0, 1.0),
        .screen_aspect = src_aspect,
        .tilt_rad = motion.tilt_deg * (std.math.pi / 180.0),
        .cam_rect = geom.cam_rect,
        .cam_radius = geom.cam_radius,
        .cam_alpha = geom.cam_alpha,
        .cam_aspect = geom.cam_aspect,
        .cam_behind = motion.cam_behind orelse proj.camera.behind,
        .zoom = .{ motion.scale, motion.x, motion.y },
        .cursor = cursor_uniform,
    };
    evalActiveFx(proj.fx, t_src_ms, &res);
    return res;
}

/// Deterministically generate an editable `○━━▶` Motion Action chain from cursor dwell clusters
/// (or a clean fallback showcase pair when no cursor track exists).
pub fn generateAutoMotions(
    allocator: std.mem.Allocator,
    events: []const project.TrackEvent,
    duration_ms: f64,
) error{OutOfMemory}![]project.Motion {
    var list: std.ArrayList(project.Motion) = .empty;
    errdefer list.deinit(allocator);
    if (duration_ms < 1200.0) return try list.toOwnedSlice(allocator);

    var anchor_t: f64 = -1.0;
    var anchor_x: f32 = 0.5;
    var anchor_y: f32 = 0.5;
    var last_emit_end: f64 = -2000.0;
    var tilt_sign: f32 = -1.0;

    for (events) |ev| {
        if (ev.kind != .move) continue;
        if (anchor_t < 0.0) {
            anchor_t = ev.t_ms;
            anchor_x = ev.x;
            anchor_y = ev.y;
            continue;
        }
        const dist = std.math.hypot(ev.x - anchor_x, ev.y - anchor_y);
        if (dist <= 0.14) continue;

        const dwell = ev.t_ms - anchor_t;
        if (dwell >= 850.0 and anchor_t >= last_emit_end + 900.0 and anchor_t + 500.0 < duration_ms) {
            const z_start = @max(0.0, anchor_t);
            const z_end = @min(duration_ms, z_start + 450.0);
            try list.append(allocator, .{
                .start_ms = z_start,
                .end_ms = z_end,
                .layout = .pip,
                .scale = 1.85,
                .tilt_deg = 5.0 * tilt_sign,
                .x = anchor_x,
                .y = anchor_y,
                .ease = .spring,
                .auto = true,
            });
            tilt_sign = -tilt_sign;
            const r_start = @min(duration_ms - 350.0, ev.t_ms);
            if (r_start > z_end + 250.0) {
                try list.append(allocator, .{
                    .start_ms = r_start,
                    .end_ms = @min(duration_ms, r_start + 420.0),
                    .layout = .pip,
                    .scale = 1.0,
                    .tilt_deg = 0.0,
                    .ease = .smooth,
                    .auto = true,
                });
                last_emit_end = r_start + 420.0;
            } else {
                last_emit_end = z_end;
            }
        }
        anchor_t = ev.t_ms;
        anchor_x = ev.x;
        anchor_y = ev.y;
    }

    if (list.items.len == 0 and duration_ms >= 2200.0) {
        const t1 = duration_ms * 0.22;
        const t2 = duration_ms * 0.72;
        try list.append(allocator, .{
            .start_ms = t1,
            .end_ms = @min(duration_ms, t1 + 450.0),
            .layout = .pip,
            .scale = 1.65,
            .tilt_deg = -4.0,
            .ease = .spring,
            .auto = true,
        });
        try list.append(allocator, .{
            .start_ms = t2,
            .end_ms = @min(duration_ms, t2 + 420.0),
            .layout = .pip,
            .scale = 1.0,
            .tilt_deg = 0.0,
            .ease = .smooth,
            .auto = true,
        });
    }
    return try list.toOwnedSlice(allocator);
}

test "clip speed mapping and totalOutputDurationMs compute accurate source timestamps" {
    try std.testing.expectApproxEqAbs(@as(f64, 5000.0), totalOutputDurationMs(&.{}, 5000.0), 1e-6);

    const clips = [_]project.Clip{
        .{ .start_ms = 0.0, .end_ms = 2000.0, .speed = 2.0 }, // 1000ms out
        .{ .start_ms = 5000.0, .end_ms = 7000.0, .speed = 0.5 }, // 4000ms out
    };
    try std.testing.expectApproxEqAbs(@as(f64, 5000.0), totalOutputDurationMs(&clips, 10000.0), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 1000.0), mapOutputToSourceMs(&clips, 10000.0, 500.0).?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 6000.0), mapOutputToSourceMs(&clips, 10000.0, 3000.0).?, 1e-6);
    try std.testing.expect(mapOutputToSourceMs(&clips, 10000.0, 6000.0) == null);
    try std.testing.expectApproxEqAbs(@as(f64, 500.0), mapSourceToOutputMs(&clips, 10000.0, 1000.0), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 3000.0), mapSourceToOutputMs(&clips, 10000.0, 6000.0), 1e-6);
}

test "evalMotionChain interpolates layout morphs, scale, tilt, and unsorted actions cleanly" {
    const motions = [_]project.Motion{
        // Deliberately out of order to verify chronological evaluation
        .{ .start_ms = 2000.0, .end_ms = 2500.0, .layout = .split, .scale = 1.0, .tilt_deg = 0.0, .ease = .linear },
        .{ .start_ms = 500.0, .end_ms = 1000.0, .layout = .pip, .scale = 2.0, .tilt_deg = -10.0, .x = 0.25, .y = 0.75, .ease = .linear },
    };
    const cur = CursorSample{ .x = 0.5, .y = 0.5, .visible = true };

    const mid1 = evalMotionChain(&motions, cur, 750.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), mid1.scale, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -5.0), mid1.tilt_deg, 1e-4);

    const held = evalMotionChain(&motions, cur, 1500.0);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), held.scale, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), held.x, 1e-4);

    const mid2 = evalMotionChain(&motions, cur, 2250.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), mid2.scale, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), mid2.split, 1e-4);
}

test "evalFrame evaluates 9-point camera morph, FX fade envelopes, and generateAutoMotions" {
    const json =
        \\{
        \\  "version": "wlrec.project/v1",
        \\  "output": { "width": 1280, "height": 720, "fps": 30 },
        \\  "sources": { "screen": "a.mp4", "camera": "c.mp4" },
        \\  "motions": [{ "start_ms": 0, "end_ms": 500, "layout": "fullcam", "ease": "linear" }],
        \\  "fx": [
        \\    { "type": "spotlight", "start_ms": 100, "end_ms": 900, "x": 0.2, "y": 0.2, "w": 0.4, "h": 0.4, "strength": 0.8, "fade_ms": 200 },
        \\    { "type": "callout", "start_ms": 100, "end_ms": 900, "x": 0.5, "y": 0.1, "w": 0.3, "h": 0.12, "strength": 1.0, "fade_ms": 200, "text": "Hi" }
        \\  ],
        \\  "camera": { "enabled": true, "shape": "circle", "pos": 0, "size": 0.2 }
        \\}
    ;
    var proj = try project.parseProjectJson(std.testing.allocator, json, null);
    defer proj.deinit();

    const f_mid = evalFrame(&proj, &.{}, 2000.0, 1280, 720, 1280, 720, 200.0).?;
    try std.testing.expectEqual(@as(usize, 1), f_mid.gpu_fx_count);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), f_mid.gpu_fx[0].meta[2], 1e-4);
    try std.testing.expectEqual(@as(usize, 1), f_mid.callout_count);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), f_mid.callouts[0].alpha, 1e-4);

    const f_full = evalFrame(&proj, &.{}, 2000.0, 1280, 720, 1280, 720, 600.0).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), f_full.screen_alpha, 1e-4);
    try std.testing.expectApproxEqAbs(f_full.screen_rect[2], f_full.cam_rect[2], 1e-4);

    const auto_fallback = try generateAutoMotions(std.testing.allocator, &.{}, 4000.0);
    defer std.testing.allocator.free(auto_fallback);
    try std.testing.expectEqual(@as(usize, 2), auto_fallback.len);
    try std.testing.expect(auto_fallback[0].scale > 1.5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), auto_fallback[1].scale, 1e-4);
}

test "split layout adapts between landscape left-right and portrait top-bottom" {
    const land_json =
        \\{
        \\  "version": "wlrec.project/v1",
        \\  "output": { "width": 1920, "height": 1080, "fps": 30 },
        \\  "sources": { "screen": "a.mp4", "camera": "c.mp4" },
        \\  "motions": [{ "start_ms": 0, "end_ms": 200, "layout": "split", "ease": "linear" }],
        \\  "camera": { "enabled": true, "shape": "rect", "pos": 8, "size": 0.2 }
        \\}
    ;
    var land = try project.parseProjectJson(std.testing.allocator, land_json, null);
    defer land.deinit();

    const fl = evalFrame(&land, &.{}, 2000.0, 1920, 1080, 1280, 720, 500.0).?;
    // Landscape: screen on left, camera on right, aligned vertically
    try std.testing.expect(fl.cam_rect[0] > fl.screen_rect[0] + fl.screen_rect[2]);
    try std.testing.expectApproxEqAbs(fl.screen_rect[1], fl.cam_rect[1], 1e-4);
    try std.testing.expectApproxEqAbs(fl.screen_rect[3], fl.cam_rect[3], 1e-4);

    const port_json =
        \\{
        \\  "version": "wlrec.project/v1",
        \\  "output": { "width": 1080, "height": 1920, "fps": 30 },
        \\  "sources": { "screen": "a.mp4", "camera": "c.mp4" },
        \\  "motions": [{ "start_ms": 0, "end_ms": 200, "layout": "split", "ease": "linear" }],
        \\  "camera": { "enabled": true, "shape": "rect", "pos": 8, "size": 0.2 }
        \\}
    ;
    var port = try project.parseProjectJson(std.testing.allocator, port_json, null);
    defer port.deinit();

    const fp = evalFrame(&port, &.{}, 2000.0, 1920, 1080, 1280, 720, 500.0).?;
    // Portrait: screen on top, camera on bottom, both spanning full available width
    try std.testing.expectApproxEqAbs(fp.screen_rect[0], fp.cam_rect[0], 1e-4);
    try std.testing.expectApproxEqAbs(fp.screen_rect[2], fp.cam_rect[2], 1e-4);
    try std.testing.expect(fp.cam_rect[1] > fp.screen_rect[1] + fp.screen_rect[3]);
    try std.testing.expect(fp.cam_rect[3] > 0.45);
}

test "freeform global and per-motion rects interpolate smoothly with Z-order" {
    const json =
        \\{
        \\  "version": "wlrec.project/v1",
        \\  "output": { "width": 1080, "height": 1920, "fps": 30 },
        \\  "sources": { "screen": "a.mp4", "camera": "c.mp4" },
        \\  "frame": { "rect": [0.0, 0.0, 1.0, 0.4] },
        \\  "camera": { "enabled": true, "rect": [0.0, 0.4, 1.0, 0.6], "behind": false },
        \\  "motions": [
        \\    { "start_ms": 200, "end_ms": 600, "layout": "pip", "ease": "linear", "screen_rect": [0.1, 0.1, 0.8, 0.3], "cam_rect": [0.0, 0.0, 1.0, 1.0], "cam_behind": true }
        \\  ]
        \\}
    ;
    var proj = try project.parseProjectJson(std.testing.allocator, json, null);
    defer proj.deinit();

    // Before motion: global freeform rects & default Z-order
    const f0 = evalFrame(&proj, &.{}, 2000.0, 1920, 1080, 1280, 720, 100.0).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), f0.screen_rect[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), f0.cam_rect[3], 1e-4);
    try std.testing.expect(!f0.cam_behind);

    // Mid-motion (t=400 -> p=0.5): halfway between global and motion rects
    const f_mid = evalFrame(&proj, &.{}, 2000.0, 1920, 1080, 1280, 720, 400.0).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), f_mid.screen_rect[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), f_mid.cam_rect[3], 1e-4);

    // After motion: target freeform rects & swapped Z-order
    const f1 = evalFrame(&proj, &.{}, 2000.0, 1920, 1080, 1280, 720, 800.0).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), f1.screen_rect[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), f1.cam_rect[3], 1e-4);
    try std.testing.expect(f1.cam_behind);
}
