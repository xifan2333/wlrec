const std = @import("std");
const engine = @import("engine");

pub const Color = [4]f32;

fn hexNibble(ch: u8) u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => 0,
    };
}

pub fn hex(comptime s: *const [6]u8, alpha: f32) Color {
    const r = comptime (hexNibble(s[0]) << 4) | hexNibble(s[1]);
    const g = comptime (hexNibble(s[2]) << 4) | hexNibble(s[3]);
    const b = comptime (hexNibble(s[4]) << 4) | hexNibble(s[5]);
    return .{
        @as(f32, @floatFromInt(r)) / 255.0,
        @as(f32, @floatFromInt(g)) / 255.0,
        @as(f32, @floatFromInt(b)) / 255.0,
        alpha,
    };
}

pub fn fromRgb(rgb: engine.project.RgbColor, alpha: f32) Color {
    return .{ rgb.r, rgb.g, rgb.b, alpha };
}

pub fn toRgb(col: Color) engine.project.RgbColor {
    return .{ .r = col[0], .g = col[1], .b = col[2] };
}

pub const Hsv = struct {
    h: f32, // [0..360)
    s: f32, // [0..1]
    v: f32, // [0..1]
};

pub fn rgbToHsv(rgb: engine.project.RgbColor) Hsv {
    const r = std.math.clamp(rgb.r, 0.0, 1.0);
    const g = std.math.clamp(rgb.g, 0.0, 1.0);
    const b = std.math.clamp(rgb.b, 0.0, 1.0);
    const max_v = @max(r, @max(g, b));
    const min_v = @min(r, @min(g, b));
    const d = max_v - min_v;

    var h: f32 = 0.0;
    if (d > 1e-6) {
        if (max_v == r) {
            h = 60.0 * ((g - b) / d + (if (g < b) @as(f32, 6.0) else @as(f32, 0.0)));
        } else if (max_v == g) {
            h = 60.0 * ((b - r) / d + 2.0);
        } else {
            h = 60.0 * ((r - g) / d + 4.0);
        }
    }
    return .{
        .h = @mod(h, 360.0),
        .s = if (max_v > 1e-6) d / max_v else 0.0,
        .v = max_v,
    };
}

pub fn hsvToRgb(hsv: Hsv) engine.project.RgbColor {
    const h = @mod(hsv.h, 360.0);
    const s = std.math.clamp(hsv.s, 0.0, 1.0);
    const v = std.math.clamp(hsv.v, 0.0, 1.0);
    const c_v = v * s;
    const x = c_v * (1.0 - @abs(@mod(h / 60.0, 2.0) - 1.0));
    const m = v - c_v;

    const sector: u32 = @intFromFloat(@floor(h / 60.0));
    const tri: [3]f32 = switch (sector) {
        0 => .{ c_v, x, 0.0 },
        1 => .{ x, c_v, 0.0 },
        2 => .{ 0.0, c_v, x },
        3 => .{ 0.0, x, c_v },
        4 => .{ x, 0.0, c_v },
        else => .{ c_v, 0.0, x },
    };
    return .{ .r = tri[0] + m, .g = tri[1] + m, .b = tri[2] + m };
}

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(self: Rect, px: f32, py: f32) bool {
        return px >= self.x and px <= self.x + self.w and py >= self.y and py <= self.y + self.h;
    }

    pub fn inset(self: Rect, pad_x: f32, pad_y: f32) Rect {
        return .{
            .x = self.x + pad_x,
            .y = self.y + pad_y,
            .w = @max(0.0, self.w - pad_x * 2.0),
            .h = @max(0.0, self.h - pad_y * 2.0),
        };
    }

    pub fn fitAspect(self: Rect, aspect_w: f32, aspect_h: f32) Rect {
        if (self.w <= 0.0 or self.h <= 0.0 or aspect_w <= 0.0 or aspect_h <= 0.0) {
            return .{ .x = self.x, .y = self.y, .w = 0.0, .h = 0.0 };
        }
        const target = aspect_w / aspect_h;
        const cur = self.w / self.h;
        const w = if (cur > target) self.h * target else self.w;
        const h = w / target;
        return .{
            .x = @round(self.x + (self.w - w) * 0.5),
            .y = @round(self.y + (self.h - h) * 0.5),
            .w = @round(w),
            .h = @round(h),
        };
    }
};

/// shadcn/ui Zinc Dark design tokens matching the approved UX spec.
pub const palette = struct {
    pub const transparent: Color = .{ 0, 0, 0, 0 };
    pub const bg: Color = hex("09090b", 1.0);
    pub const stage_bg: Color = hex("070709", 1.0);
    pub const card: Color = hex("0f0f12", 1.0);
    pub const panel: Color = hex("141419", 1.0);
    pub const surface: Color = hex("18181b", 1.0);
    pub const surface_hover: Color = hex("27272a", 1.0);
    pub const input_bg: Color = hex("09090b", 1.0);

    pub const border: Color = hex("27272a", 0.85);
    pub const border_subtle: Color = hex("27272a", 0.55);
    pub const border_strong: Color = hex("52525b", 0.9);
    pub const white_hairline: Color = hex("ffffff", 0.12);

    pub const fg: Color = hex("fafafa", 1.0);
    pub const fg_secondary: Color = hex("d4d4d8", 1.0);
    pub const muted: Color = hex("a1a1aa", 1.0);
    pub const dim: Color = hex("71717a", 1.0);

    pub const primary_bg: Color = hex("fafafa", 1.0);
    pub const primary_hover: Color = hex("ffffff", 1.0);
    pub const primary_fg: Color = hex("09090b", 1.0);

    pub const violet: Color = hex("8b5cf6", 1.0);
    pub const violet_soft: Color = hex("8b5cf6", 0.22);
    pub const violet_border: Color = hex("a78bfa", 0.55);
    pub const violet_text: Color = hex("ddd6fe", 1.0);

    pub const amber: Color = hex("f59e0b", 1.0);
    pub const amber_soft: Color = hex("f59e0b", 0.20);
    pub const amber_border: Color = hex("fbbf24", 0.55);
    pub const amber_text: Color = hex("fde68a", 1.0);

    pub const sky: Color = hex("38bdf8", 1.0);
    pub const sky_soft: Color = hex("0ea5e9", 0.18);
    pub const sky_border: Color = hex("38bdf8", 0.45);
    pub const sky_text: Color = hex("bae6fd", 1.0);

    pub const emerald: Color = hex("34d399", 1.0);
    pub const rose: Color = hex("f43f5e", 1.0);
    pub const danger_bg: Color = hex("ef4444", 0.15);
    pub const danger_hover: Color = hex("ef4444", 0.25);
    pub const danger_border: Color = hex("ef4444", 0.35);
    pub const danger_text: Color = hex("fca5a5", 1.0);
};

pub const GradientPreset = struct {
    c0: engine.project.RgbColor,
    c1: engine.project.RgbColor,
};

pub const bg_presets = [_]GradientPreset{
    .{ .c0 = toRgb(hex("312e81", 1.0)), .c1 = toRgb(hex("0f172a", 1.0)) },
    .{ .c0 = toRgb(hex("0f766e", 1.0)), .c1 = toRgb(hex("042f2e", 1.0)) },
    .{ .c0 = toRgb(hex("7c2d12", 1.0)), .c1 = toRgb(hex("1c1917", 1.0)) },
    .{ .c0 = toRgb(hex("4c1d95", 1.0)), .c1 = toRgb(hex("09090b", 1.0)) },
    .{ .c0 = toRgb(hex("1e293b", 1.0)), .c1 = toRgb(hex("09090b", 1.0)) },
    .{ .c0 = toRgb(hex("be185d", 1.0)), .c1 = toRgb(hex("1e1b4b", 1.0)) },
};

test "RGB <-> HSV round-trips primaries and arbitrary UI colors accurately" {
    const samples = [_]engine.project.RgbColor{
        .{ .r = 1.0, .g = 0.0, .b = 0.0 },
        .{ .r = 0.0, .g = 1.0, .b = 0.0 },
        .{ .r = 0.0, .g = 0.0, .b = 1.0 },
        .{ .r = 0.192, .g = 0.180, .b = 0.506 },
        .{ .r = 0.5, .g = 0.5, .b = 0.5 },
    };
    for (samples) |rgb| {
        const hsv = rgbToHsv(rgb);
        const back = hsvToRgb(hsv);
        try std.testing.expectApproxEqAbs(rgb.r, back.r, 1e-4);
        try std.testing.expectApproxEqAbs(rgb.g, back.g, 1e-4);
        try std.testing.expectApproxEqAbs(rgb.b, back.b, 1e-4);
    }
}

test "Rect.fitAspect centers 16:9 and 9:16 boxes inside arbitrary stage bounds" {
    const stage = Rect{ .x = 0, .y = 0, .w = 900, .h = 500 };
    const wide = stage.fitAspect(16, 9);
    try std.testing.expectApproxEqAbs(@as(f32, 889.0), wide.w, 1.5);
    try std.testing.expectApproxEqAbs(@as(f32, 500.0), wide.h, 1.5);

    const tall = stage.fitAspect(9, 16);
    try std.testing.expectApproxEqAbs(@as(f32, 281.0), tall.w, 1.5);
    try std.testing.expectApproxEqAbs(@as(f32, 500.0), tall.h, 1.5);
    try std.testing.expect(tall.contains(450, 250));
}
