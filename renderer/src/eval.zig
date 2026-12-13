const std = @import("std");
const project = @import("project.zig");

pub const FrameUniforms = struct {
    t_src_ms: f64,
    screen_rect: [4]f32,
    cam_rect: [4]f32,
    zoom: [3]f32,
    cursor: [3]f32,
};

/// Compute total output duration in milliseconds across `clips` (or `source_duration_ms` when empty).
pub fn totalOutputDurationMs(clips: []const project.Clip, source_duration_ms: f64) f64 {
    if (clips.len == 0) return @max(0.0, source_duration_ms);
    var total: f64 = 0.0;
    for (clips) |cl| {
        if (cl.end_ms > cl.start_ms) {
            total += cl.end_ms - cl.start_ms;
        }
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
        const len = cl.end_ms - cl.start_ms;
        if (len <= 0.0) continue;
        if (t_out_ms < acc + len) {
            return cl.start_ms + (t_out_ms - acc);
        }
        acc += len;
    }
    if (acc > 0.0 and t_out_ms <= acc + 0.001) {
        return clips[clips.len - 1].end_ms;
    }
    return null;
}

/// Fit source aspect inside `(1 - 2*padding)` of output canvas, centered, top-left normalized `[0..1]`.
pub fn computeScreenRect(out_w: u32, out_h: u32, src_w: u32, src_h: u32, padding: f32) [4]f32 {
    if (out_w == 0 or out_h == 0 or src_w == 0 or src_h == 0) return .{ 0, 0, 0, 0 };
    const ow: f32 = @floatFromInt(out_w);
    const oh: f32 = @floatFromInt(out_h);
    const sw: f32 = @floatFromInt(src_w);
    const sh: f32 = @floatFromInt(src_h);

    const avail_w = ow * @max(0.0, 1.0 - 2.0 * padding);
    const avail_h = oh * @max(0.0, 1.0 - 2.0 * padding);
    const fit_scale = @min(avail_w / sw, avail_h / sh);
    const card_w = sw * fit_scale;
    const card_h = sh * fit_scale;
    return .{
        (ow - card_w) * 0.5 / ow,
        (oh - card_h) * 0.5 / oh,
        card_w / ow,
        card_h / oh,
    };
}

/// Compute normalized top-left PiP rectangle for the camera layer, or all-zeros when disabled.
pub fn computeCamRect(out_w: u32, out_h: u32, cam_w: u32, cam_h: u32, spec: project.CameraSpec) [4]f32 {
    if (!spec.enabled or out_w == 0 or out_h == 0 or cam_w == 0 or cam_h == 0) return .{ 0, 0, 0, 0 };
    const ow: f32 = @floatFromInt(out_w);
    const oh: f32 = @floatFromInt(out_h);
    const cw: f32 = @floatFromInt(cam_w);
    const ch: f32 = @floatFromInt(cam_h);

    const pip_w = ow * spec.size;
    const pip_h = pip_w * (ch / cw);
    const inset = @min(ow, oh) * spec.margin;

    const x_px: f32 = switch (spec.corner) {
        .top_left, .bottom_left => inset,
        .top_right, .bottom_right => @max(0.0, ow - inset - pip_w),
    };
    const y_px: f32 = switch (spec.corner) {
        .top_left, .top_right => inset,
        .bottom_left, .bottom_right => @max(0.0, oh - inset - pip_h),
    };
    return .{ x_px / ow, y_px / oh, pip_w / ow, pip_h / oh };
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

/// Evaluate causally smoothed cursor position and visibility at `t_src_ms` (docs/PROJECT_FORMAT.md §3.3).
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

    // Final settle step over tail time so stationary pointers converge despite deduplicated move events.
    if (smooth_ms > 0.0 and t_src_ms > last_t_ms) {
        const dt_tail = t_src_ms - last_t_ms;
        smoothStepToward(&pos_x, last_x, dt_tail, smooth_ms);
        smoothStepToward(&pos_y, last_y, dt_tail, smooth_ms);
    }
    return .{ .x = pos_x, .y = pos_y, .visible = true };
}

fn cubicSmoothstep(p: f64) f64 {
    const c = std.math.clamp(p, 0.0, 1.0);
    return c * c * (3.0 - 2.0 * c);
}

fn evalSingleZoomScale(z: project.Zoom, t_src_ms: f64) f32 {
    if (t_src_ms < z.start_ms or t_src_ms > z.end_ms) return 1.0;
    const tr = @min(z.transition_ms, (z.end_ms - z.start_ms) * 0.5);
    const p: f64 = if (tr <= 0.0)
        1.0
    else
        @min(
            std.math.clamp((t_src_ms - z.start_ms) / tr, 0.0, 1.0),
            std.math.clamp((z.end_ms - t_src_ms) / tr, 0.0, 1.0),
        );
    const e: f32 = @floatCast(cubicSmoothstep(p));
    return 1.0 + (z.scale - 1.0) * e;
}

/// Evaluate active zoom `(scale, focus_x, focus_y)` at `t_src_ms` (docs/PROJECT_FORMAT.md §3.4).
pub fn evalZoom(zooms: []const project.Zoom, cursor: CursorSample, t_src_ms: f64) [3]f32 {
    var best_scale: f32 = 1.0;
    var best_x: f32 = if (cursor.visible) cursor.x else 0.5;
    var best_y: f32 = if (cursor.visible) cursor.y else 0.5;

    for (zooms) |z| {
        const s = evalSingleZoomScale(z, t_src_ms);
        if (s > 1.0 and s >= best_scale) {
            best_scale = s;
            if (z.x != null and z.y != null) {
                best_x = z.x.?;
                best_y = z.y.?;
            } else if (cursor.visible) {
                best_x = cursor.x;
                best_y = cursor.y;
            } else {
                best_x = 0.5;
                best_y = 0.5;
            }
        }
    }
    return .{ best_scale, best_x, best_y };
}

/// Evaluate all shader uniforms for output time `t_out_ms`.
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
    const cursor_uniform: [3]f32 = if (proj.cursor.enabled and cursor_sample.visible)
        .{ cursor_sample.x, cursor_sample.y, proj.cursor.size }
    else
        .{ 0.0, 0.0, 0.0 };

    return .{
        .t_src_ms = t_src_ms,
        .screen_rect = computeScreenRect(proj.output.width, proj.output.height, src_w, src_h, proj.style.padding),
        .cam_rect = computeCamRect(proj.output.width, proj.output.height, cam_w, cam_h, proj.camera),
        .zoom = evalZoom(proj.zooms, cursor_sample, t_src_ms),
        .cursor = cursor_uniform,
    };
}

test "mapOutputToSourceMs and totalOutputDurationMs handle empty and multi-clip timelines" {
    try std.testing.expectApproxEqAbs(@as(f64, 5000.0), totalOutputDurationMs(&.{}, 5000.0), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 1234.0), mapOutputToSourceMs(&.{}, 5000.0, 1234.0).?, 1e-6);

    const clips = [_]project.Clip{
        .{ .start_ms = 1000.0, .end_ms = 3000.0 },
        .{ .start_ms = 8000.0, .end_ms = 11000.0 },
    };
    try std.testing.expectApproxEqAbs(@as(f64, 5000.0), totalOutputDurationMs(&clips, 20000.0), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 1500.0), mapOutputToSourceMs(&clips, 20000.0, 500.0).?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 8500.0), mapOutputToSourceMs(&clips, 20000.0, 2500.0).?, 1e-6);
    try std.testing.expect(mapOutputToSourceMs(&clips, 20000.0, 6000.0) == null);
}

test "sampleCursor settles smoothly when pointer stops after deduplicated move" {
    const events = [_]project.TrackEvent{
        .{ .kind = .enter, .t_ms = 0.0 },
        .{ .kind = .move, .t_ms = 0.0, .x = 0.0, .y = 0.0 },
        .{ .kind = .move, .t_ms = 16.0, .x = 1.0, .y = 0.5 },
        .{ .kind = .leave, .t_ms = 1000.0 },
    };
    const at_move = sampleCursor(&events, 60.0, 16.0);
    try std.testing.expect(at_move.visible);
    try std.testing.expect(at_move.x > 0.1 and at_move.x < 0.4);

    // 400ms after last move, tail settle brings smoothed position close to 1.0
    const settled = sampleCursor(&events, 60.0, 416.0);
    try std.testing.expect(settled.visible);
    try std.testing.expect(settled.x > 0.99);

    const after_leave = sampleCursor(&events, 60.0, 1005.0);
    try std.testing.expect(!after_leave.visible);
}

test "evalZoom handles tr == 0, smoothstep ramps, cursor follow, and overlap tie-break" {
    const zooms = [_]project.Zoom{
        .{ .start_ms = 1000.0, .end_ms = 3000.0, .scale = 2.0, .transition_ms = 400.0 },
        .{ .start_ms = 2000.0, .end_ms = 2500.0, .scale = 2.5, .x = 0.8, .y = 0.2, .transition_ms = 0.0 },
    };
    const cur = CursorSample{ .x = 0.3, .y = 0.7, .visible = true };

    // Midpoint of ease-in for zoom 0 (t=1200 => p=0.5 => smoothstep=0.5 => scale=1.5), follows cursor
    const z_in = evalZoom(&zooms, cur, 1200.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), z_in[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), z_in[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), z_in[2], 1e-4);

    // Overlap at t=2100: zoom 1 has tr=0 => full scale 2.5 > 2.0, fixed focus (0.8, 0.2)
    const z_ov = evalZoom(&zooms, cur, 2100.0);
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), z_ov[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), z_ov[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), z_ov[2], 1e-4);
}

test "computeScreenRect and computeCamRect center and place corners accurately" {
    const sr = computeScreenRect(1920, 1080, 1920, 1080, 0.05);
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), sr[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.05), sr[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.90), sr[2], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.90), sr[3], 1e-4);

    const cr = computeCamRect(1920, 1080, 1280, 720, .{ .corner = .top_left, .size = 0.2, .margin = 0.05 });
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), cr[2], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), cr[3], 1e-4);
    try std.testing.expect(cr[0] > 0.0 and cr[1] > 0.0);

    const off = computeCamRect(1920, 1080, 1280, 720, .{ .enabled = false });
    try std.testing.expectEqual(@as(f32, 0.0), off[2]);
}
