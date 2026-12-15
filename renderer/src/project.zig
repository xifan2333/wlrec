const std = @import("std");

pub const schema_version = "wlrec.project/v1";

pub const ProjectError = error{
    OutOfMemory,
    InvalidJson,
    UnsupportedVersion,
    InvalidDimensions,
    InvalidFps,
    MissingScreenSource,
    InvalidColor,
    InvalidRange,
    InvalidClip,
    InvalidMotion,
    InvalidFx,
    InvalidEnum,
};

pub const RgbColor = struct {
    r: f32,
    g: f32,
    b: f32,

    pub fn parseHex(hex: []const u8) ProjectError!RgbColor {
        if (hex.len != 7 or hex[0] != '#') return ProjectError.InvalidColor;
        const r = std.fmt.parseInt(u8, hex[1..3], 16) catch return ProjectError.InvalidColor;
        const g = std.fmt.parseInt(u8, hex[3..5], 16) catch return ProjectError.InvalidColor;
        const b = std.fmt.parseInt(u8, hex[5..7], 16) catch return ProjectError.InvalidColor;
        return .{
            .r = @as(f32, @floatFromInt(r)) / 255.0,
            .g = @as(f32, @floatFromInt(g)) / 255.0,
            .b = @as(f32, @floatFromInt(b)) / 255.0,
        };
    }

    pub fn toHex(self: RgbColor) [7]u8 {
        const r: u8 = @intFromFloat(@round(std.math.clamp(self.r, 0.0, 1.0) * 255.0));
        const g: u8 = @intFromFloat(@round(std.math.clamp(self.g, 0.0, 1.0) * 255.0));
        const b: u8 = @intFromFloat(@round(std.math.clamp(self.b, 0.0, 1.0) * 255.0));
        var buf: [7]u8 = undefined;
        _ = std.fmt.bufPrint(&buf, "#{x:0>2}{x:0>2}{x:0>2}", .{ r, g, b }) catch unreachable;
        return buf;
    }
};

pub const OutputSpec = struct {
    width: u32,
    height: u32,
    fps: u32,
};

pub const SourcesSpec = struct {
    screen: []const u8,
    camera: ?[]const u8 = null,
    track: ?[]const u8 = null,
};

pub const BackgroundMode = enum {
    gradient,
    solid,
    image,
    none,

    pub fn parse(raw: []const u8) ProjectError!BackgroundMode {
        const map = std.StaticStringMap(BackgroundMode).initComptime(.{
            .{ "gradient", .gradient },
            .{ "solid", .solid },
            .{ "image", .image },
            .{ "none", .none },
        });
        return map.get(raw) orelse ProjectError.InvalidEnum;
    }

    pub fn toString(self: BackgroundMode) []const u8 {
        return switch (self) {
            .gradient => "gradient",
            .solid => "solid",
            .image => "image",
            .none => "none",
        };
    }
};

pub const BackgroundSpec = struct {
    mode: BackgroundMode = .gradient,
    color_start: RgbColor = .{ .r = 49.0 / 255.0, .g = 46.0 / 255.0, .b = 129.0 / 255.0 },
    color_end: RgbColor = .{ .r = 15.0 / 255.0, .g = 23.0 / 255.0, .b = 42.0 / 255.0 },
    angle_deg: f32 = 135.0,
    image: ?[]const u8 = null,
    blur_px: f32 = 0.0,
};

pub const FrameSpec = struct {
    radius: f32 = 18.0,
    shadow: f32 = 0.85,
    rect: ?[4]f32 = null,
};

pub const Clip = struct {
    start_ms: f64,
    end_ms: f64,
    speed: f32 = 1.0,
};

pub const EaseKind = enum {
    spring,
    smooth,
    snap,
    linear,

    pub fn parse(raw: []const u8) ProjectError!EaseKind {
        const map = std.StaticStringMap(EaseKind).initComptime(.{
            .{ "spring", .spring },
            .{ "smooth", .smooth },
            .{ "snap", .snap },
            .{ "linear", .linear },
        });
        return map.get(raw) orelse ProjectError.InvalidEnum;
    }

    pub fn toString(self: EaseKind) []const u8 {
        return switch (self) {
            .spring => "spring",
            .smooth => "smooth",
            .snap => "snap",
            .linear => "linear",
        };
    }
};

pub const Motion = struct {
    start_ms: f64,
    end_ms: f64,
    transition_ms: f64 = 300.0,
    scale: f32 = 1.0,
    tilt_deg: f32 = 0.0,
    x: ?f32 = null,
    y: ?f32 = null,
    ease: EaseKind = .spring,
    auto: bool = false,
    screen_rect: ?[4]f32 = null,
    cam_rect: ?[4]f32 = null,
    cam_behind: ?bool = null,
    cam_alpha: ?f32 = null,
    screen_alpha: ?f32 = null,
};

pub const FxKind = enum {
    spotlight,
    blur,
    callout,

    pub fn parse(raw: []const u8) ProjectError!FxKind {
        const map = std.StaticStringMap(FxKind).initComptime(.{
            .{ "spotlight", .spotlight },
            .{ "blur", .blur },
            .{ "callout", .callout },
        });
        return map.get(raw) orelse ProjectError.InvalidEnum;
    }

    pub fn toString(self: FxKind) []const u8 {
        return switch (self) {
            .spotlight => "spotlight",
            .blur => "blur",
            .callout => "callout",
        };
    }
};

pub const CalloutBgStyle = enum(u8) {
    dark = 0,
    light = 1,
    none = 2,

    pub fn parse(raw: []const u8) ProjectError!CalloutBgStyle {
        const map = std.StaticStringMap(CalloutBgStyle).initComptime(.{
            .{ "dark", .dark },
            .{ "light", .light },
            .{ "none", .none },
        });
        return map.get(raw) orelse ProjectError.InvalidEnum;
    }

    pub fn toString(self: CalloutBgStyle) []const u8 {
        return switch (self) {
            .dark => "dark",
            .light => "light",
            .none => "none",
        };
    }
};

pub const FontFamily = enum(u8) {
    sans = 0,
    mono = 1,
    serif = 2,

    pub fn parse(raw: []const u8) ProjectError!FontFamily {
        const map = std.StaticStringMap(FontFamily).initComptime(.{
            .{ "sans", .sans },
            .{ "mono", .mono },
            .{ "serif", .serif },
        });
        return map.get(raw) orelse ProjectError.InvalidEnum;
    }

    pub fn toString(self: FontFamily) []const u8 {
        return switch (self) {
            .sans => "sans",
            .mono => "mono",
            .serif => "serif",
        };
    }
};

pub const FxItem = struct {
    kind: FxKind,
    start_ms: f64,
    end_ms: f64,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    strength: f32 = 0.75,
    fade_ms: f64 = 60.0,
    text: []const u8 = "",
    font_size: f32 = 32.0,
    text_color: RgbColor = .{ .r = 0.98, .g = 0.98, .b = 0.98 },
    bg_style: CalloutBgStyle = .dark,
    font_family: FontFamily = .sans,
};

pub const CameraShape = enum {
    circle,
    square,
    rect,

    pub fn parse(raw: []const u8) ProjectError!CameraShape {
        const map = std.StaticStringMap(CameraShape).initComptime(.{
            .{ "circle", .circle },
            .{ "square", .square },
            .{ "rect", .rect },
        });
        return map.get(raw) orelse ProjectError.InvalidEnum;
    }

    pub fn toString(self: CameraShape) []const u8 {
        return switch (self) {
            .circle => "circle",
            .square => "square",
            .rect => "rect",
        };
    }
};

pub const CameraSpec = struct {
    enabled: bool = true,
    shape: CameraShape = .rect,
    radius: f32 = 20.0,
    mirror: bool = true,
    rect: ?[4]f32 = null,
    behind: bool = false,
};

pub const CursorStyle = enum {
    arrow,
    dot,

    pub fn parse(raw: []const u8) ProjectError!CursorStyle {
        const map = std.StaticStringMap(CursorStyle).initComptime(.{
            .{ "arrow", .arrow },
            .{ "dot", .dot },
        });
        return map.get(raw) orelse ProjectError.InvalidEnum;
    }

    pub fn toString(self: CursorStyle) []const u8 {
        return switch (self) {
            .arrow => "arrow",
            .dot => "dot",
        };
    }
};

pub const CursorSpec = struct {
    enabled: bool = true,
    style: CursorStyle = .arrow,
    size: f32 = 1.4,
    smooth_ms: f64 = 60.0,
};

pub const AudioTrackGain = struct {
    muted: bool = false,
    gain_db: f32 = 0.0,
};

pub const AudioSpec = struct {
    system: AudioTrackGain = .{},
    mic: AudioTrackGain = .{},
};

pub const Project = struct {
    arena: std.heap.ArenaAllocator,
    output: OutputSpec,
    sources: SourcesSpec,
    background: BackgroundSpec = .{},
    frame: FrameSpec = .{},
    clips: []Clip = &.{},
    motions: []Motion = &.{},
    fx: []FxItem = &.{},
    camera: CameraSpec = .{},
    cursor: CursorSpec = .{},
    audio: AudioSpec = .{},

    pub fn deinit(self: *Project) void {
        self.arena.deinit();
    }
};

const RawAudioTrack = struct {
    muted: ?bool = null,
    gain_db: ?f32 = null,
};

const RawProject = struct {
    version: []const u8,
    output: struct {
        width: u32,
        height: u32,
        fps: u32,
    },
    sources: struct {
        screen: []const u8,
        camera: ?[]const u8 = null,
        track: ?[]const u8 = null,
    },
    background: ?struct {
        mode: ?[]const u8 = null,
        color_start: ?[]const u8 = null,
        color_end: ?[]const u8 = null,
        angle_deg: ?f32 = null,
        image: ?[]const u8 = null,
        blur_px: ?f32 = null,
    } = null,
    frame: ?struct {
        radius: ?f32 = null,
        shadow: ?f32 = null,
        rect: ?[4]f32 = null,
    } = null,
    clips: ?[]const struct {
        start_ms: f64,
        end_ms: f64,
        speed: ?f32 = null,
    } = null,
    motions: ?[]const struct {
        start_ms: f64,
        end_ms: f64,
        transition_ms: ?f64 = null,
        scale: ?f32 = null,
        tilt_deg: ?f32 = null,
        x: ?f32 = null,
        y: ?f32 = null,
        ease: ?[]const u8 = null,
        auto: ?bool = null,
        screen_rect: ?[4]f32 = null,
        cam_rect: ?[4]f32 = null,
        cam_behind: ?bool = null,
        cam_alpha: ?f32 = null,
        screen_alpha: ?f32 = null,
    } = null,
    fx: ?[]const struct {
        type: []const u8,
        start_ms: f64,
        end_ms: f64,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        strength: ?f32 = null,
        fade_ms: ?f64 = null,
        text: ?[]const u8 = null,
        font_size: ?f32 = null,
        text_color: ?[]const u8 = null,
        bg_style: ?[]const u8 = null,
        font_family: ?[]const u8 = null,
    } = null,
    camera: ?struct {
        enabled: ?bool = null,
        shape: ?[]const u8 = null,
        radius: ?f32 = null,
        mirror: ?bool = null,
        rect: ?[4]f32 = null,
        behind: ?bool = null,
    } = null,
    cursor: ?struct {
        enabled: ?bool = null,
        style: ?[]const u8 = null,
        size: ?f32 = null,
        smooth_ms: ?f64 = null,
    } = null,
    audio: ?struct {
        system: ?RawAudioTrack = null,
        mic: ?RawAudioTrack = null,
    } = null,
};

fn validateRange(val: f32, min_v: f32, max_v: f32) ProjectError!f32 {
    if (std.math.isNan(val) or val < min_v or val > max_v) return ProjectError.InvalidRange;
    return val;
}

fn validateRangeF64(val: f64, min_v: f64, max_v: f64) ProjectError!f64 {
    if (std.math.isNan(val) or val < min_v or val > max_v) return ProjectError.InvalidRange;
    return val;
}

fn validateOptRange(maybe: ?f32, min_v: f32, max_v: f32, default_v: f32) ProjectError!f32 {
    const v = maybe orelse return default_v;
    return try validateRange(v, min_v, max_v);
}

fn validateTimeSpan(start_ms: f64, end_ms: f64, err: ProjectError) ProjectError!void {
    if (std.math.isNan(start_ms) or std.math.isNan(end_ms) or start_ms < 0.0 or end_ms <= start_ms) {
        return err;
    }
}

fn resolveSourcePath(allocator: std.mem.Allocator, base_dir: ?[]const u8, rel: []const u8) ProjectError![]const u8 {
    if (rel.len == 0) return ProjectError.MissingScreenSource;
    if (std.fs.path.isAbsolute(rel) or base_dir == null) {
        return allocator.dupe(u8, rel) catch return ProjectError.OutOfMemory;
    }
    return std.fs.path.join(allocator, &.{ base_dir.?, rel }) catch return ProjectError.OutOfMemory;
}

fn resolveOptionalPath(allocator: std.mem.Allocator, base_dir: ?[]const u8, maybe_rel: ?[]const u8) ProjectError!?[]const u8 {
    const rel = maybe_rel orelse return null;
    if (rel.len == 0) return ProjectError.InvalidRange;
    return try resolveSourcePath(allocator, base_dir, rel);
}

fn validateOutputSpec(w: u32, h: u32, fps: u32) ProjectError!OutputSpec {
    if (w < 16 or w > 7680 or h < 16 or h > 4320) return ProjectError.InvalidDimensions;
    if (fps < 1 or fps > 240) return ProjectError.InvalidFps;
    return .{ .width = w, .height = h, .fps = fps };
}

fn parseBackground(allocator: std.mem.Allocator, base_dir: ?[]const u8, raw: RawProject) ProjectError!BackgroundSpec {
    var bg = BackgroundSpec{};
    const b = raw.background orelse return bg;
    if (b.mode) |m| bg.mode = try BackgroundMode.parse(m);
    if (b.color_start) |hex| bg.color_start = try RgbColor.parseHex(hex);
    if (b.color_end) |hex| bg.color_end = try RgbColor.parseHex(hex);
    if (b.angle_deg) |v| bg.angle_deg = try validateRange(v, 0.0, 360.0);
    bg.image = try resolveOptionalPath(allocator, base_dir, b.image);
    if (b.blur_px) |v| bg.blur_px = try validateRange(v, 0.0, 64.0);
    return bg;
}

fn parseOptionalRect(maybe: ?[4]f32) ProjectError!?[4]f32 {
    const r = maybe orelse return null;
    return .{
        try validateRange(r[0], -1.5, 1.5),
        try validateRange(r[1], -1.5, 1.5),
        try validateRange(r[2], 0.02, 4.0),
        try validateRange(r[3], 0.02, 4.0),
    };
}

fn parseFrame(raw: RawProject) ProjectError!FrameSpec {
    var frame = FrameSpec{};
    const f = raw.frame orelse return frame;
    if (f.radius) |v| frame.radius = try validateRange(v, 0.0, 128.0);
    if (f.shadow) |v| frame.shadow = try validateRange(v, 0.0, 1.0);
    frame.rect = try parseOptionalRect(f.rect);
    return frame;
}

fn parseCamera(raw: RawProject) ProjectError!CameraSpec {
    var cam = CameraSpec{};
    const c_raw = raw.camera orelse return cam;
    if (c_raw.enabled) |v| cam.enabled = v;
    if (c_raw.shape) |v| cam.shape = try CameraShape.parse(v);
    if (c_raw.radius) |v| cam.radius = try validateRange(v, 0.0, 512.0);
    if (c_raw.mirror) |v| cam.mirror = v;
    cam.rect = try parseOptionalRect(c_raw.rect);
    if (c_raw.behind) |v| cam.behind = v;
    return cam;
}

fn parseCursor(raw: RawProject) ProjectError!CursorSpec {
    var cur = CursorSpec{};
    const c_raw = raw.cursor orelse return cur;
    if (c_raw.enabled) |v| cur.enabled = v;
    if (c_raw.style) |v| cur.style = try CursorStyle.parse(v);
    if (c_raw.size) |v| cur.size = try validateRange(v, 0.5, 4.0);
    if (c_raw.smooth_ms) |v| cur.smooth_ms = try validateRangeF64(v, 0.0, 500.0);
    return cur;
}

fn parseAudioTrack(maybe: ?RawAudioTrack) ProjectError!AudioTrackGain {
    var tr = AudioTrackGain{};
    const raw = maybe orelse return tr;
    if (raw.muted) |v| tr.muted = v;
    if (raw.gain_db) |v| tr.gain_db = try validateRange(v, -48.0, 24.0);
    return tr;
}

fn parseAudio(raw: RawProject) ProjectError!AudioSpec {
    const a = raw.audio orelse return .{};
    return .{
        .system = try parseAudioTrack(a.system),
        .mic = try parseAudioTrack(a.mic),
    };
}

fn parseClips(allocator: std.mem.Allocator, raw: RawProject) ProjectError![]Clip {
    const src = raw.clips orelse return &.{};
    const out = allocator.alloc(Clip, src.len) catch return ProjectError.OutOfMemory;
    for (src, 0..) |cl, i| {
        if (std.math.isNan(cl.start_ms) or std.math.isNan(cl.end_ms) or cl.start_ms < 0.0 or cl.end_ms <= cl.start_ms) {
            return ProjectError.InvalidClip;
        }
        const spd = if (cl.speed) |s| try validateRange(s, 0.5, 4.0) else 1.0;
        out[i] = .{ .start_ms = cl.start_ms, .end_ms = cl.end_ms, .speed = spd };
    }
    return out;
}

fn parseOptionalCoord(val: ?f32) ProjectError!?f32 {
    if (val) |v| return try validateRange(v, 0.0, 1.0);
    return null;
}

fn parseOneMotion(m: anytype) ProjectError!Motion {
    try validateTimeSpan(m.start_ms, m.end_ms, ProjectError.InvalidMotion);
    const ease = if (m.ease) |e| try EaseKind.parse(e) else .spring;
    return .{
        .start_ms = m.start_ms,
        .end_ms = m.end_ms,
        .transition_ms = if (m.transition_ms) |v| try validateRangeF64(v, 0.0, 2000.0) else 300.0,
        .scale = try validateOptRange(m.scale, 1.0, 6.0, 1.0),
        .tilt_deg = try validateOptRange(m.tilt_deg, -25.0, 25.0, 0.0),
        .x = try parseOptionalCoord(m.x),
        .y = try parseOptionalCoord(m.y),
        .ease = ease,
        .auto = m.auto orelse false,
        .screen_rect = try parseOptionalRect(m.screen_rect),
        .cam_rect = try parseOptionalRect(m.cam_rect),
        .cam_behind = m.cam_behind,
        .cam_alpha = try parseOptionalCoord(m.cam_alpha),
        .screen_alpha = try parseOptionalCoord(m.screen_alpha),
    };
}

fn parseMotions(allocator: std.mem.Allocator, raw: RawProject) ProjectError![]Motion {
    const src = raw.motions orelse return &.{};
    const out = allocator.alloc(Motion, src.len) catch return ProjectError.OutOfMemory;
    for (src, 0..) |m, i| {
        out[i] = try parseOneMotion(m);
    }
    return out;
}

fn validatePositiveUnit(val: f32) ProjectError!f32 {
    if (std.math.isNan(val) or val <= 0.0 or val > 1.0) return ProjectError.InvalidFx;
    return val;
}

fn parseOneFx(allocator: std.mem.Allocator, f: anytype) ProjectError!FxItem {
    try validateTimeSpan(f.start_ms, f.end_ms, ProjectError.InvalidFx);
    const w = try validatePositiveUnit(f.w);
    const h = try validatePositiveUnit(f.h);
    const raw_text = f.text orelse "";
    if (raw_text.len > 256) return ProjectError.InvalidFx;
    const fade_ms = if (f.fade_ms) |fd| try validateRangeF64(fd, 0.0, 2000.0) else 60.0;
    const text = allocator.dupe(u8, raw_text) catch return ProjectError.OutOfMemory;
    return .{
        .kind = try FxKind.parse(f.type),
        .start_ms = f.start_ms,
        .end_ms = f.end_ms,
        .x = try validateRange(f.x, 0.0, 1.0),
        .y = try validateRange(f.y, 0.0, 1.0),
        .w = w,
        .h = h,
        .strength = try validateOptRange(f.strength, 0.0, 1.0, 0.75),
        .fade_ms = fade_ms,
        .text = text,
        .font_size = try validateOptRange(f.font_size, 12.0, 120.0, 32.0),
        .text_color = if (f.text_color) |hex| try RgbColor.parseHex(hex) else .{ .r = 0.98, .g = 0.98, .b = 0.98 },
        .bg_style = if (f.bg_style) |s| try CalloutBgStyle.parse(s) else .dark,
        .font_family = if (f.font_family) |s| try FontFamily.parse(s) else .sans,
    };
}

fn parseFx(allocator: std.mem.Allocator, raw: RawProject) ProjectError![]FxItem {
    const src = raw.fx orelse return &.{};
    const out = allocator.alloc(FxItem, src.len) catch return ProjectError.OutOfMemory;
    for (src, 0..) |f, i| {
        out[i] = try parseOneFx(allocator, f);
    }
    return out;
}

/// Parse and validate a `wlrec.project/v1` JSON document, resolving relative source paths against `base_dir`.
pub fn parseProjectJson(
    backing_allocator: std.mem.Allocator,
    json_bytes: []const u8,
    base_dir: ?[]const u8,
) ProjectError!Project {
    var arena = std.heap.ArenaAllocator.init(backing_allocator);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    const parsed = std.json.parseFromSlice(RawProject, alloc, json_bytes, .{
        .ignore_unknown_fields = false,
    }) catch return ProjectError.InvalidJson;
    const raw = parsed.value;

    if (!std.mem.eql(u8, raw.version, schema_version)) return ProjectError.UnsupportedVersion;
    const output = try validateOutputSpec(raw.output.width, raw.output.height, raw.output.fps);
    const sources = SourcesSpec{
        .screen = try resolveSourcePath(alloc, base_dir, raw.sources.screen),
        .camera = try resolveOptionalPath(alloc, base_dir, raw.sources.camera),
        .track = try resolveOptionalPath(alloc, base_dir, raw.sources.track),
    };

    const background = try parseBackground(alloc, base_dir, raw);
    const frame = try parseFrame(raw);
    const clips = try parseClips(alloc, raw);
    const motions = try parseMotions(alloc, raw);
    const fx = try parseFx(alloc, raw);
    const camera = try parseCamera(raw);
    const cursor = try parseCursor(raw);
    const audio = try parseAudio(raw);

    return .{
        .arena = arena,
        .output = output,
        .sources = sources,
        .background = background,
        .frame = frame,
        .clips = clips,
        .motions = motions,
        .fx = fx,
        .camera = camera,
        .cursor = cursor,
        .audio = audio,
    };
}

fn writeEscapedJsonByte(writer: anytype, ch: u8) !void {
    switch (ch) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f => try writer.print("\\u{x:0>4}", .{ch}),
        else => try writer.writeByte(ch),
    }
}

fn writeJsonString(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |ch| try writeEscapedJsonByte(writer, ch);
    try writer.writeByte('"');
}

fn writeOptionalJsonString(writer: anytype, maybe: ?[]const u8) !void {
    if (maybe) |s| {
        try writeJsonString(writer, s);
    } else {
        try writer.writeAll("null");
    }
}

fn writeOptionalF32(writer: anytype, maybe: ?f32) !void {
    if (maybe) |v| {
        try writer.print("{d:.4}", .{v});
    } else {
        try writer.writeAll("null");
    }
}

fn writeOptionalRect(writer: anytype, maybe: ?[4]f32) !void {
    if (maybe) |r| {
        try writer.print("[{d:.4}, {d:.4}, {d:.4}, {d:.4}]", .{ r[0], r[1], r[2], r[3] });
    } else {
        try writer.writeAll("null");
    }
}

fn writeOptionalBool(writer: anytype, maybe: ?bool) !void {
    if (maybe) |v| {
        try writer.print("{}", .{v});
    } else {
        try writer.writeAll("null");
    }
}

fn writeClipsJson(writer: anytype, clips: []const Clip) !void {
    try writer.writeAll("  \"clips\": [");
    for (clips, 0..) |cl, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.print("\n    {{\"start_ms\": {d:.2}, \"end_ms\": {d:.2}, \"speed\": {d:.3}}}", .{
            cl.start_ms,
            cl.end_ms,
            cl.speed,
        });
    }
    if (clips.len > 0) try writer.writeAll("\n  ");
    try writer.writeAll("],\n");
}

fn writeMotionsJson(writer: anytype, motions: []const Motion) !void {
    try writer.writeAll("  \"motions\": [");
    for (motions, 0..) |m, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.print(
            "\n    {{\"start_ms\": {d:.2}, \"end_ms\": {d:.2}, \"transition_ms\": {d:.1}, \"scale\": {d:.3}, \"tilt_deg\": {d:.2}, \"x\": ",
            .{ m.start_ms, m.end_ms, m.transition_ms, m.scale, m.tilt_deg },
        );
        try writeOptionalF32(writer, m.x);
        try writer.writeAll(", \"y\": ");
        try writeOptionalF32(writer, m.y);
        try writer.print(", \"ease\": \"{s}\", \"auto\": {}, \"screen_rect\": ", .{ m.ease.toString(), m.auto });
        try writeOptionalRect(writer, m.screen_rect);
        try writer.writeAll(", \"cam_rect\": ");
        try writeOptionalRect(writer, m.cam_rect);
        try writer.writeAll(", \"cam_behind\": ");
        try writeOptionalBool(writer, m.cam_behind);
        try writer.writeAll(", \"cam_alpha\": ");
        try writeOptionalF32(writer, m.cam_alpha);
        try writer.writeAll(", \"screen_alpha\": ");
        try writeOptionalF32(writer, m.screen_alpha);
        try writer.writeByte('}');
    }
    if (motions.len > 0) try writer.writeAll("\n  ");
    try writer.writeAll("],\n");
}

fn writeFxJson(writer: anytype, fx: []const FxItem) !void {
    try writer.writeAll("  \"fx\": [");
    for (fx, 0..) |f, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.print(
            "\n    {{\"type\": \"{s}\", \"start_ms\": {d:.2}, \"end_ms\": {d:.2}, \"x\": {d:.4}, \"y\": {d:.4}, \"w\": {d:.4}, \"h\": {d:.4}, \"strength\": {d:.3}, \"fade_ms\": {d:.1}, \"text\": ",
            .{ f.kind.toString(), f.start_ms, f.end_ms, f.x, f.y, f.w, f.h, f.strength, f.fade_ms },
        );
        try writeJsonString(writer, f.text);
        const tc = f.text_color.toHex();
        try writer.print(", \"font_size\": {d:.1}, \"text_color\": \"{s}\", \"bg_style\": \"{s}\", \"font_family\": \"{s}\"}}", .{
            f.font_size,
            tc,
            f.bg_style.toString(),
            f.font_family.toString(),
        });
    }
    if (fx.len > 0) try writer.writeAll("\n  ");
    try writer.writeAll("],\n");
}

fn writeProjectSourcesJson(writer: anytype, proj: *const Project) !void {
    try writer.print("{{\n  \"version\": \"{s}\",\n", .{schema_version});
    try writer.print("  \"output\": {{\"width\": {}, \"height\": {}, \"fps\": {}}},\n", .{
        proj.output.width,
        proj.output.height,
        proj.output.fps,
    });
    try writer.writeAll("  \"sources\": {\"screen\": ");
    try writeJsonString(writer, proj.sources.screen);
    try writer.writeAll(", \"camera\": ");
    try writeOptionalJsonString(writer, proj.sources.camera);
    try writer.writeAll(", \"track\": ");
    try writeOptionalJsonString(writer, proj.sources.track);
    try writer.writeAll("},\n");
}

fn writeProjectAppearanceJson(writer: anytype, proj: *const Project) !void {
    const c0 = proj.background.color_start.toHex();
    const c1 = proj.background.color_end.toHex();
    try writer.print(
        "  \"background\": {{\"mode\": \"{s}\", \"color_start\": \"{s}\", \"color_end\": \"{s}\", \"angle_deg\": {d:.2}, \"image\": ",
        .{ proj.background.mode.toString(), c0, c1, proj.background.angle_deg },
    );
    try writeOptionalJsonString(writer, proj.background.image);
    try writer.print(", \"blur_px\": {d:.2}}},\n", .{proj.background.blur_px});
    try writer.print(
        "  \"frame\": {{\"radius\": {d:.2}, \"shadow\": {d:.3}, \"rect\": ",
        .{ proj.frame.radius, proj.frame.shadow },
    );
    try writeOptionalRect(writer, proj.frame.rect);
    try writer.writeAll("},\n");
}

fn writeProjectControlsJson(writer: anytype, proj: *const Project) !void {
    try writer.print(
        "  \"camera\": {{\"enabled\": {}, \"shape\": \"{s}\", \"radius\": {d:.2}, \"mirror\": {}, \"rect\": ",
        .{
            proj.camera.enabled,
            proj.camera.shape.toString(),
            proj.camera.radius,
            proj.camera.mirror,
        },
    );
    try writeOptionalRect(writer, proj.camera.rect);
    try writer.print(", \"behind\": {}}},\n", .{proj.camera.behind});
    try writer.print(
        "  \"cursor\": {{\"enabled\": {}, \"style\": \"{s}\", \"size\": {d:.3}, \"smooth_ms\": {d:.2}}},\n",
        .{ proj.cursor.enabled, proj.cursor.style.toString(), proj.cursor.size, proj.cursor.smooth_ms },
    );
    try writer.print(
        "  \"audio\": {{\"system\": {{\"muted\": {}, \"gain_db\": {d:.2}}}, \"mic\": {{\"muted\": {}, \"gain_db\": {d:.2}}}}}\n}}\n",
        .{
            proj.audio.system.muted,
            proj.audio.system.gain_db,
            proj.audio.mic.muted,
            proj.audio.mic.gain_db,
        },
    );
}

/// Serialize a `Project` into strict schema-conformant `wlrec.project/v1` JSON.
pub fn writeProjectJson(writer: anytype, proj: *const Project) !void {
    try writeProjectSourcesJson(writer, proj);
    try writeProjectAppearanceJson(writer, proj);
    try writeClipsJson(writer, proj.clips);
    try writeMotionsJson(writer, proj.motions);
    try writeFxJson(writer, proj.fx);
    try writeProjectControlsJson(writer, proj);
}

pub const TrackEventKind = enum {
    enter,
    leave,
    move,
};

pub const TrackEvent = struct {
    kind: TrackEventKind,
    t_ms: f64,
    x: f32 = 0.0,
    y: f32 = 0.0,
};

pub const TrackData = struct {
    allocator: std.mem.Allocator,
    events: []TrackEvent,

    pub fn empty(allocator: std.mem.Allocator) TrackData {
        return .{ .allocator = allocator, .events = &.{} };
    }

    pub fn deinit(self: *TrackData) void {
        if (self.events.len > 0) {
            self.allocator.free(self.events);
            self.events = &.{};
        }
    }
};

const RawTrackLine = struct {
    kind: []const u8,
    t_ms: ?f64 = null,
    x: ?f32 = null,
    y: ?f32 = null,
};

const track_kind_map = std.StaticStringMap(TrackEventKind).initComptime(.{
    .{ "enter", .enter },
    .{ "leave", .leave },
    .{ "move", .move },
});

fn parseTrackLine(allocator: std.mem.Allocator, line: []const u8) ?TrackEvent {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return null;
    const parsed = std.json.parseFromSlice(RawTrackLine, allocator, trimmed, .{
        .ignore_unknown_fields = true,
    }) catch return null;
    defer parsed.deinit();

    const v = parsed.value;
    const t_ms = v.t_ms orelse return null;
    const kind = track_kind_map.get(v.kind) orelse return null;
    return switch (kind) {
        .enter => .{ .kind = .enter, .t_ms = t_ms },
        .leave => .{ .kind = .leave, .t_ms = t_ms },
        .move => .{ .kind = .move, .t_ms = t_ms, .x = v.x orelse return null, .y = v.y orelse return null },
    };
}

/// Parse a `wlrec --track` JSONL sidecar buffer into ordered cursor visibility and move events.
pub fn parseTrackJsonl(allocator: std.mem.Allocator, content: []const u8) error{OutOfMemory}!TrackData {
    var list: std.ArrayList(TrackEvent) = .empty;
    errdefer list.deinit(allocator);

    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| {
        if (parseTrackLine(allocator, line)) |ev| {
            try list.append(allocator, ev);
        }
    }
    return .{
        .allocator = allocator,
        .events = try list.toOwnedSlice(allocator),
    };
}

test "parseProjectJson and writeProjectJson round-trip Motion, FX, Background, Camera, Audio cleanly" {
    const valid =
        \\{
        \\  "version": "wlrec.project/v1",
        \\  "output": { "width": 1920, "height": 1080, "fps": 60 },
        \\  "sources": { "screen": "screen.mp4", "camera": "cam.mp4", "track": "track.jsonl" },
        \\  "background": { "mode": "gradient", "color_start": "#ff0080", "color_end": "#0f172a", "angle_deg": 120, "blur_px": 4 },
        \\  "frame": { "radius": 24, "shadow": 0.7 },
        \\  "clips": [{ "start_ms": 100, "end_ms": 5000, "speed": 1.5 }],
        \\  "motions": [
        \\    { "start_ms": 500, "end_ms": 2500, "scale": 2.0, "tilt_deg": -6, "x": 0.4, "y": 0.6, "ease": "spring", "auto": true }
        \\  ],
        \\  "fx": [
        \\    { "type": "spotlight", "start_ms": 1000, "end_ms": 2500, "x": 0.2, "y": 0.2, "w": 0.4, "h": 0.4, "strength": 0.7, "fade_ms": 200 },
        \\    { "type": "callout", "start_ms": 2600, "end_ms": 4000, "x": 0.5, "y": 0.1, "w": 0.3, "h": 0.12, "text": "VA-API \"Zero-Copy\"" }
        \\  ],
        \\  "camera": { "shape": "square", "mirror": false },
        \\  "cursor": { "style": "dot", "size": 1.8, "smooth_ms": 45 },
        \\  "audio": { "system": { "muted": true, "gain_db": -6 }, "mic": { "muted": false, "gain_db": 3 } }
        \\}
    ;
    var proj = try parseProjectJson(std.testing.allocator, valid, "/tmp/demo");
    defer proj.deinit();

    try std.testing.expectEqual(@as(u32, 1920), proj.output.width);
    try std.testing.expectEqualStrings("/tmp/demo/screen.mp4", proj.sources.screen);
    try std.testing.expectEqual(BackgroundMode.gradient, proj.background.mode);
    try std.testing.expectApproxEqAbs(@as(f32, 120.0), proj.background.angle_deg, 1e-4);
    try std.testing.expectEqual(@as(usize, 1), proj.clips.len);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), proj.clips[0].speed, 1e-4);
    try std.testing.expectEqual(EaseKind.spring, proj.motions[0].ease);
    try std.testing.expectEqual(FxKind.callout, proj.fx[1].kind);
    try std.testing.expectEqualStrings("VA-API \"Zero-Copy\"", proj.fx[1].text);
    try std.testing.expectEqual(CameraShape.square, proj.camera.shape);
    try std.testing.expect(!proj.camera.mirror);
    try std.testing.expect(proj.audio.system.muted);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), proj.audio.mic.gain_db, 1e-4);

    // Serialize -> re-parse round-trip
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeProjectJson(&out.writer, &proj);

    var proj2 = try parseProjectJson(std.testing.allocator, out.written(), null);
    defer proj2.deinit();
    try std.testing.expectEqualStrings(proj.sources.screen, proj2.sources.screen);
    try std.testing.expectEqualStrings(proj.fx[1].text, proj2.fx[1].text);
    try std.testing.expectEqual(proj.camera.shape, proj2.camera.shape);
    try std.testing.expectApproxEqAbs(proj.motions[0].tilt_deg, proj2.motions[0].tilt_deg, 1e-2);

    // Reject unknown/legacy field (strict additionalProperties: false)
    const legacy =
        \\{"version":"wlrec.project/v1","output":{"width":640,"height":360,"fps":30},"sources":{"screen":"a.mp4"},"zooms":[]}
    ;
    try std.testing.expectError(ProjectError.InvalidJson, parseProjectJson(std.testing.allocator, legacy, null));

    // Reject invalid clip / motion / fx / color
    const bad_clip =
        \\{"version":"wlrec.project/v1","output":{"width":640,"height":360,"fps":30},"sources":{"screen":"a.mp4"},"clips":[{"start_ms":500,"end_ms":500}]}
    ;
    try std.testing.expectError(ProjectError.InvalidClip, parseProjectJson(std.testing.allocator, bad_clip, null));
    try std.testing.expectError(ProjectError.InvalidColor, RgbColor.parseHex("123456"));
}

test "parseTrackJsonl extracts enter, move, and leave while ignoring meta/hotspot/stop" {
    const jsonl =
        \\{"kind":"meta","version":1,"width":1920,"height":1080,"fps":60}
        \\{"kind":"enter","t_ms":10.0}
        \\{"kind":"move","t_ms":20.0,"x":0.25,"y":0.5,"px":480,"py":540}
        \\{"kind":"hotspot","t_ms":21.0,"hx":3,"hy":4}
        \\{"kind":"leave","t_ms":100.0}
        \\{"kind":"stop","t_ms":120.0}
    ;
    var td = try parseTrackJsonl(std.testing.allocator, jsonl);
    defer td.deinit();

    try std.testing.expectEqual(@as(usize, 3), td.events.len);
    try std.testing.expectEqual(TrackEventKind.enter, td.events[0].kind);
    try std.testing.expectEqual(TrackEventKind.move, td.events[1].kind);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), td.events[1].x, 1e-6);
    try std.testing.expectEqual(TrackEventKind.leave, td.events[2].kind);
}

test "freeform frame/camera/motion rects and Z-order round-trip cleanly" {
    const json =
        \\{
        \\  "version": "wlrec.project/v1",
        \\  "output": { "width": 1080, "height": 1920, "fps": 30 },
        \\  "sources": { "screen": "a.mp4", "camera": "c.mp4" },
        \\  "frame": { "rect": [-0.1, 0.05, 1.2, 0.45] },
        \\  "camera": { "enabled": true, "rect": [0.0, 0.48, 1.0, 0.52], "behind": true },
        \\  "motions": [
        \\    { "start_ms": 100, "end_ms": 500, "screen_rect": [0.05, 0.05, 0.9, 0.4], "cam_rect": [0.1, 0.5, 0.8, 0.45], "cam_behind": false }
        \\  ]
        \\}
    ;
    var proj = try parseProjectJson(std.testing.allocator, json, null);
    defer proj.deinit();

    try std.testing.expect(proj.frame.rect != null);
    try std.testing.expectApproxEqAbs(@as(f32, -0.1), proj.frame.rect.?[0], 1e-4);
    try std.testing.expect(proj.camera.behind);
    try std.testing.expect(proj.motions[0].cam_behind == false);

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeProjectJson(&out.writer, &proj);

    var proj2 = try parseProjectJson(std.testing.allocator, out.written(), null);
    defer proj2.deinit();
    try std.testing.expectApproxEqAbs(proj.frame.rect.?[2], proj2.frame.rect.?[2], 1e-3);
    try std.testing.expectApproxEqAbs(proj.camera.rect.?[3], proj2.camera.rect.?[3], 1e-3);
    try std.testing.expect(proj2.camera.behind);
    try std.testing.expectEqual(@as(?bool, false), proj2.motions[0].cam_behind);
}
