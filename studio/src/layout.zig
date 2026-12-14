const std = @import("std");
const theme = @import("theme.zig");

pub const Rect = theme.Rect;

pub const AspectPreset = enum {
    r16_9,
    r9_16,
    r1_1,
    r4_3,

    pub fn label(self: AspectPreset) []const u8 {
        return switch (self) {
            .r16_9 => "16:9",
            .r9_16 => "9:16",
            .r1_1 => "1:1",
            .r4_3 => "4:3",
        };
    }

    pub fn dimensions(self: AspectPreset) struct { w: u32, h: u32 } {
        return switch (self) {
            .r16_9 => .{ .w = 1920, .h = 1080 },
            .r9_16 => .{ .w = 1080, .h = 1920 },
            .r1_1 => .{ .w = 1080, .h = 1080 },
            .r4_3 => .{ .w = 1440, .h = 1080 },
        };
    }

    pub fn fromOutput(w: u32, h: u32) AspectPreset {
        if (w == h) return .r1_1;
        if (h > w) return .r9_16;
        const ratio = @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(@max(h, 1)));
        return if (ratio < 1.5) .r4_3 else .r16_9;
    }
};

pub const TimelineLayout = struct {
    toolbar: Rect,
    headers_col: Rect,
    tracks_area: Rect,
    ruler: Rect,
    lane_clips: Rect,
    lane_motion: Rect,
    lane_fx: Rect,
    lane_audio: Rect,
};

pub const ShellLayout = struct {
    top_bar: Rect,
    stage: Rect,
    state_pill_pos: struct { x: f32, y: f32 },
    canvas: Rect,
    transport: Rect,
    inspector: Rect,
    inspector_header: Rect,
    inspector_body: Rect,
    timeline: Rect,
    tl: TimelineLayout,
};

pub const top_bar_h: f32 = 44.0;
pub const inspector_w: f32 = 320.0;
pub const timeline_h: f32 = 234.0;
pub const tl_toolbar_h: f32 = 36.0;
pub const tl_header_w: f32 = 80.0;
pub const tl_ruler_h: f32 = 24.0;
pub const tl_clips_h: f32 = 40.0;
pub const tl_motion_h: f32 = 44.0;
pub const tl_fx_h: f32 = 40.0;

/// Compute exact pixel bounds for every region of the native workstation shell.
pub fn computeShell(win_w: f32, win_h: f32, out_w: u32, out_h: u32) ShellLayout {
    const w = @max(320.0, win_w);
    const h = @max(240.0, win_h);

    const top_bar = Rect{ .x = 0, .y = 0, .w = w, .h = top_bar_h };
    const actual_tl_h = @min(timeline_h, @max(110.0, (h - top_bar_h) * 0.36));
    const tl_y = h - actual_tl_h;
    const mid_h = @max(80.0, tl_y - top_bar_h);

    const insp_w = @min(inspector_w, w * 0.40);
    const stage_w = w - insp_w;
    const stage = Rect{ .x = 0, .y = top_bar_h, .w = stage_w, .h = mid_h };
    const inspector = Rect{ .x = stage_w, .y = top_bar_h, .w = insp_w, .h = mid_h };

    const insp_hdr_h: f32 = 54.0;
    const inspector_header = Rect{ .x = inspector.x, .y = inspector.y, .w = inspector.w, .h = insp_hdr_h };
    const inspector_body = Rect{
        .x = inspector.x,
        .y = inspector.y + insp_hdr_h,
        .w = inspector.w,
        .h = @max(0.0, inspector.h - insp_hdr_h),
    };

    const transport_w: f32 = 258.0;
    const transport_h: f32 = 36.0;
    const transport = Rect{
        .x = @round(stage.x + (stage.w - transport_w) * 0.5),
        .y = @round(stage.y + stage.h - transport_h - 10.0),
        .w = transport_w,
        .h = transport_h,
    };

    const pill_y = stage.y + 10.0;
    const canvas_pad_top: f32 = 38.0;
    const canvas_pad_bot: f32 = transport_h + 22.0;
    const canvas_avail = Rect{
        .x = stage.x + 18.0,
        .y = stage.y + canvas_pad_top,
        .w = @max(80.0, stage.w - 36.0),
        .h = @max(48.0, stage.h - canvas_pad_top - canvas_pad_bot),
    };
    const aw: f32 = @floatFromInt(@max(out_w, 1));
    const ah: f32 = @floatFromInt(@max(out_h, 1));
    const canvas = canvas_avail.fitAspect(aw, ah);

    const timeline = Rect{ .x = 0, .y = tl_y, .w = w, .h = actual_tl_h };
    const toolbar = Rect{ .x = 0, .y = tl_y, .w = w, .h = tl_toolbar_h };
    const tracks_y = tl_y + tl_toolbar_h;
    const tracks_h = @max(0.0, actual_tl_h - tl_toolbar_h);
    const headers_col = Rect{ .x = 0, .y = tracks_y, .w = tl_header_w, .h = tracks_h };
    const tracks_area = Rect{ .x = tl_header_w, .y = tracks_y, .w = @max(0.0, w - tl_header_w), .h = tracks_h };

    const lane_scale = @min(1.0, @max(0.35, (tracks_h - tl_ruler_h) / (tl_clips_h + tl_motion_h + tl_fx_h + 44.0)));
    const ch = @floor(tl_clips_h * lane_scale);
    const mh = @floor(tl_motion_h * lane_scale);
    const fh = @floor(tl_fx_h * lane_scale);
    const y_clips = tracks_y + tl_ruler_h;
    const y_motion = y_clips + ch;
    const y_fx = y_motion + mh;
    const y_audio = y_fx + fh;
    const audio_h = @max(1.0, tracks_y + tracks_h - y_audio);

    return .{
        .top_bar = top_bar,
        .stage = stage,
        .state_pill_pos = .{ .x = stage.x + 16.0, .y = pill_y },
        .canvas = canvas,
        .transport = transport,
        .inspector = inspector,
        .inspector_header = inspector_header,
        .inspector_body = inspector_body,
        .timeline = timeline,
        .tl = .{
            .toolbar = toolbar,
            .headers_col = headers_col,
            .tracks_area = tracks_area,
            .ruler = .{ .x = tracks_area.x, .y = tracks_y, .w = tracks_area.w, .h = tl_ruler_h },
            .lane_clips = .{ .x = tracks_area.x, .y = y_clips, .w = tracks_area.w, .h = ch },
            .lane_motion = .{ .x = tracks_area.x, .y = y_motion, .w = tracks_area.w, .h = mh },
            .lane_fx = .{ .x = tracks_area.x, .y = y_fx, .w = tracks_area.w, .h = fh },
            .lane_audio = .{ .x = tracks_area.x, .y = y_audio, .w = tracks_area.w, .h = audio_h },
        },
    };
}

test "computeShell tiles top bar, stage, inspector, and 4 timeline lanes without overlap" {
    const sh = computeShell(1280, 720, 1920, 1080);
    try std.testing.expectApproxEqAbs(@as(f32, 44.0), sh.top_bar.h, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 320.0), sh.inspector.w, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 960.0), sh.stage.w, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 234.0), sh.timeline.h, 1e-4);
    try std.testing.expect(sh.canvas.w > 400.0 and sh.canvas.h > 220.0);
    try std.testing.expect(sh.canvas.y + sh.canvas.h <= sh.transport.y);
    try std.testing.expect(sh.tl.lane_audio.h >= 30.0);

    // Short tiled Wayland pane keeps 4-track timeline inside viewport bounds
    const short_sh = computeShell(1280, 420, 1920, 1080);
    try std.testing.expect(short_sh.timeline.y + short_sh.timeline.h <= 420.5);
    try std.testing.expect(short_sh.tl.lane_audio.y + short_sh.tl.lane_audio.h <= 420.5);

    try std.testing.expectEqual(AspectPreset.r16_9, AspectPreset.fromOutput(1920, 1080));
    try std.testing.expectEqual(AspectPreset.r9_16, AspectPreset.fromOutput(1080, 1920));
    try std.testing.expectEqual(AspectPreset.r1_1, AspectPreset.fromOutput(1080, 1080));
    try std.testing.expectEqual(AspectPreset.r4_3, AspectPreset.fromOutput(1440, 1080));
}
