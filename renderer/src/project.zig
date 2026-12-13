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
    InvalidZoom,
    InvalidCameraCorner,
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

pub const StyleSpec = struct {
    bg_top: RgbColor = .{ .r = 30.0 / 255.0, .g = 41.0 / 255.0, .b = 59.0 / 255.0 },
    bg_bottom: RgbColor = .{ .r = 15.0 / 255.0, .g = 23.0 / 255.0, .b = 42.0 / 255.0 },
    padding: f32 = 0.06,
    radius: f32 = 18.0,
    shadow: f32 = 0.85,
};

pub const Clip = struct {
    start_ms: f64,
    end_ms: f64,
};

pub const Zoom = struct {
    start_ms: f64,
    end_ms: f64,
    scale: f32,
    x: ?f32 = null,
    y: ?f32 = null,
    transition_ms: f64 = 320.0,
};

pub const CameraCorner = enum {
    bottom_right,
    bottom_left,
    top_right,
    top_left,

    pub fn parse(raw: []const u8) ProjectError!CameraCorner {
        const map = std.StaticStringMap(CameraCorner).initComptime(.{
            .{ "bottom-right", .bottom_right },
            .{ "bottom-left", .bottom_left },
            .{ "top-right", .top_right },
            .{ "top-left", .top_left },
        });
        return map.get(raw) orelse ProjectError.InvalidCameraCorner;
    }
};

pub const CameraSpec = struct {
    enabled: bool = true,
    corner: CameraCorner = .bottom_right,
    size: f32 = 0.2,
    radius: f32 = 20.0,
    margin: f32 = 0.035,
};

pub const CursorSpec = struct {
    enabled: bool = true,
    size: f32 = 10.0,
    smooth_ms: f64 = 60.0,
};

pub const Project = struct {
    arena: std.heap.ArenaAllocator,
    output: OutputSpec,
    sources: SourcesSpec,
    style: StyleSpec = .{},
    clips: []Clip = &.{},
    zooms: []Zoom = &.{},
    camera: CameraSpec = .{},
    cursor: CursorSpec = .{},

    pub fn deinit(self: *Project) void {
        self.arena.deinit();
    }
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
    style: ?struct {
        bg_top: ?[]const u8 = null,
        bg_bottom: ?[]const u8 = null,
        padding: ?f32 = null,
        radius: ?f32 = null,
        shadow: ?f32 = null,
    } = null,
    clips: ?[]const Clip = null,
    zooms: ?[]const struct {
        start_ms: f64,
        end_ms: f64,
        scale: f32,
        x: ?f32 = null,
        y: ?f32 = null,
        transition_ms: ?f64 = null,
    } = null,
    camera: ?struct {
        enabled: ?bool = null,
        corner: ?[]const u8 = null,
        size: ?f32 = null,
        radius: ?f32 = null,
        margin: ?f32 = null,
    } = null,
    cursor: ?struct {
        enabled: ?bool = null,
        size: ?f32 = null,
        smooth_ms: ?f64 = null,
    } = null,
};

fn validateUnitRange(val: f32, min_v: f32, max_v: f32) ProjectError!f32 {
    if (std.math.isNan(val) or val < min_v or val > max_v) return ProjectError.InvalidRange;
    return val;
}

fn resolveSourcePath(allocator: std.mem.Allocator, base_dir: ?[]const u8, rel: []const u8) ProjectError![]const u8 {
    if (rel.len == 0) return ProjectError.MissingScreenSource;
    if (std.fs.path.isAbsolute(rel) or base_dir == null) {
        return allocator.dupe(u8, rel) catch return ProjectError.OutOfMemory;
    }
    return std.fs.path.join(allocator, &.{ base_dir.?, rel }) catch return ProjectError.OutOfMemory;
}

fn parseStyle(raw: RawProject) ProjectError!StyleSpec {
    var style = StyleSpec{};
    const s = raw.style orelse return style;
    if (s.bg_top) |hex| style.bg_top = try RgbColor.parseHex(hex);
    if (s.bg_bottom) |hex| style.bg_bottom = try RgbColor.parseHex(hex);
    if (s.padding) |v| style.padding = try validateUnitRange(v, 0.0, 0.4);
    if (s.radius) |v| style.radius = try validateUnitRange(v, 0.0, 128.0);
    if (s.shadow) |v| style.shadow = try validateUnitRange(v, 0.0, 1.0);
    return style;
}

fn parseCamera(raw: RawProject) ProjectError!CameraSpec {
    var cam = CameraSpec{};
    const c_raw = raw.camera orelse return cam;
    if (c_raw.enabled) |v| cam.enabled = v;
    if (c_raw.corner) |v| cam.corner = try CameraCorner.parse(v);
    if (c_raw.size) |v| cam.size = try validateUnitRange(v, 0.05, 0.5);
    if (c_raw.radius) |v| cam.radius = try validateUnitRange(v, 0.0, 512.0);
    if (c_raw.margin) |v| cam.margin = try validateUnitRange(v, 0.0, 0.2);
    return cam;
}

fn parseCursor(raw: RawProject) ProjectError!CursorSpec {
    var cur = CursorSpec{};
    const c_raw = raw.cursor orelse return cur;
    if (c_raw.enabled) |v| cur.enabled = v;
    if (c_raw.size) |v| cur.size = try validateUnitRange(v, 2.0, 64.0);
    if (c_raw.smooth_ms) |v| {
        if (std.math.isNan(v) or v < 0.0 or v > 500.0) return ProjectError.InvalidRange;
        cur.smooth_ms = v;
    }
    return cur;
}

fn parseClips(allocator: std.mem.Allocator, raw: RawProject) ProjectError![]Clip {
    const src = raw.clips orelse return &.{};
    const out = allocator.alloc(Clip, src.len) catch return ProjectError.OutOfMemory;
    for (src, 0..) |cl, i| {
        if (std.math.isNan(cl.start_ms) or std.math.isNan(cl.end_ms) or cl.start_ms < 0.0 or cl.end_ms <= cl.start_ms) {
            return ProjectError.InvalidClip;
        }
        out[i] = cl;
    }
    return out;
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

fn parseOptionalCoord(val: ?f32) ProjectError!?f32 {
    if (val) |v| return try validateUnitRange(v, 0.0, 1.0);
    return null;
}

fn parseOneZoom(z: anytype) ProjectError!Zoom {
    if (std.math.isNan(z.start_ms) or std.math.isNan(z.end_ms) or z.start_ms < 0.0 or z.end_ms <= z.start_ms) {
        return ProjectError.InvalidZoom;
    }
    const tr = z.transition_ms orelse 320.0;
    if (std.math.isNan(tr) or tr < 0.0 or tr > 2000.0) return ProjectError.InvalidZoom;
    return .{
        .start_ms = z.start_ms,
        .end_ms = z.end_ms,
        .scale = try validateUnitRange(z.scale, 1.0, 6.0),
        .x = try parseOptionalCoord(z.x),
        .y = try parseOptionalCoord(z.y),
        .transition_ms = tr,
    };
}

fn parseZooms(allocator: std.mem.Allocator, raw: RawProject) ProjectError![]Zoom {
    const src = raw.zooms orelse return &.{};
    const out = allocator.alloc(Zoom, src.len) catch return ProjectError.OutOfMemory;
    for (src, 0..) |z, i| {
        out[i] = try parseOneZoom(z);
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

    return .{
        .arena = arena,
        .output = output,
        .sources = sources,
        .style = try parseStyle(raw),
        .clips = try parseClips(alloc, raw),
        .zooms = try parseZooms(alloc, raw),
        .camera = try parseCamera(raw),
        .cursor = try parseCursor(raw),
    };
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

test "parseProjectJson validates schema, defaults, path resolution, and rejects invalid fields" {
    const valid =
        \\{
        \\  "version": "wlrec.project/v1",
        \\  "output": { "width": 1920, "height": 1080, "fps": 60 },
        \\  "sources": { "screen": "screen.mp4", "camera": "cam.mp4", "track": "track.jsonl" },
        \\  "style": { "bg_top": "#ff0080", "padding": 0.08 },
        \\  "clips": [{ "start_ms": 100, "end_ms": 5000 }],
        \\  "zooms": [{ "start_ms": 500, "end_ms": 2000, "scale": 2.0, "x": 0.4, "y": 0.6 }],
        \\  "camera": { "corner": "top-left", "size": 0.25 }
        \\}
    ;
    var proj = try parseProjectJson(std.testing.allocator, valid, "/tmp/demo");
    defer proj.deinit();

    try std.testing.expectEqual(@as(u32, 1920), proj.output.width);
    try std.testing.expectEqualStrings("/tmp/demo/screen.mp4", proj.sources.screen);
    try std.testing.expectEqualStrings("/tmp/demo/cam.mp4", proj.sources.camera.?);
    try std.testing.expectEqualStrings("/tmp/demo/track.jsonl", proj.sources.track.?);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), proj.style.bg_top.r, 1e-4);
    try std.testing.expectEqual(CameraCorner.top_left, proj.camera.corner);
    try std.testing.expectEqual(@as(usize, 1), proj.clips.len);
    try std.testing.expectEqual(@as(usize, 1), proj.zooms.len);

    // Reject unknown field (strict additionalProperties: false)
    const extra_field =
        \\{"version":"wlrec.project/v1","output":{"width":640,"height":360,"fps":30},"sources":{"screen":"a.mp4"},"unknown":1}
    ;
    try std.testing.expectError(ProjectError.InvalidJson, parseProjectJson(std.testing.allocator, extra_field, null));

    // Reject inverted clip
    const bad_clip =
        \\{"version":"wlrec.project/v1","output":{"width":640,"height":360,"fps":30},"sources":{"screen":"a.mp4"},"clips":[{"start_ms":500,"end_ms":500}]}
    ;
    try std.testing.expectError(ProjectError.InvalidClip, parseProjectJson(std.testing.allocator, bad_clip, null));

    // Reject bad color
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
