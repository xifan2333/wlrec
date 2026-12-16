//! Unified "Everything is a Track" NLE Draft model aligned with JianYing / CapCut
//! `draft_content.json` conventions (`canvas_config`, `materials`, `tracks[].segments[]`,
//! integer microsecond `Timerange`).

const std = @import("std");
const project = @import("project.zig");

pub const draft_version = "wlrec.draft/v1";

pub const DraftError = error{
    OutOfMemory,
    InvalidJson,
    UnsupportedVersion,
    InvalidTimerange,
    InvalidDimensions,
};

/// Integer microsecond time range on either the output timeline or inside a source media file.
pub const Timerange = struct {
    start: i64,
    duration: i64,

    pub fn end(self: Timerange) i64 {
        return self.start + self.duration;
    }

    pub fn fromMs(start_ms: f64, end_ms: f64) Timerange {
        const s: i64 = @intFromFloat(@round(@max(0.0, start_ms) * 1000.0));
        const e: i64 = @intFromFloat(@round(@max(start_ms, end_ms) * 1000.0));
        return .{ .start = s, .duration = @max(0, e - s) };
    }
};

pub const CanvasConfig = struct {
    width: u32 = 1920,
    height: u32 = 1080,
    fps: u32 = 30,
};

pub const VideoMaterialKind = enum { video, photo };

pub const VideoMaterial = struct {
    id: []const u8,
    kind: VideoMaterialKind = .video,
    path: []const u8,
    duration: i64 = 0,
    cursor_track: ?[]const u8 = null,
};

pub const AudioMaterial = struct {
    id: []const u8,
    path: []const u8,
    duration: i64 = 0,
};

pub const ColorMaterialKind = enum { solid, gradient };

pub const ColorMaterial = struct {
    id: []const u8,
    kind: ColorMaterialKind = .gradient,
    color_start: [7]u8 = "#312e81".*,
    color_end: [7]u8 = "#0f172a".*,
    angle_deg: f32 = 135.0,
};

pub const TextMaterialKind = enum { callout, subtitle };

pub const TextMaterial = struct {
    id: []const u8,
    kind: TextMaterialKind = .callout,
    text: []const u8 = "",
    font_size: f32 = 32.0,
    text_color: [7]u8 = "#fafafa".*,
    bg_style: project.CalloutBgStyle = .dark,
    font_family: project.FontFamily = .sans,
};

pub const EffectKind = enum { spotlight, blur, motion };

pub const EffectMaterial = struct {
    id: []const u8,
    kind: EffectKind,
    strength: f32 = 0.75,
    fade_us: i64 = 60_000,
    scale: f32 = 1.0,
    tilt_deg: f32 = 0.0,
    focus_x: ?f32 = null,
    focus_y: ?f32 = null,
    ease: project.EaseKind = .spring,
};

pub const MaterialPool = struct {
    videos: std.ArrayList(VideoMaterial) = .empty,
    audios: std.ArrayList(AudioMaterial) = .empty,
    colors: std.ArrayList(ColorMaterial) = .empty,
    texts: std.ArrayList(TextMaterial) = .empty,
    effects: std.ArrayList(EffectMaterial) = .empty,

    pub fn deinit(self: *MaterialPool, allocator: std.mem.Allocator) void {
        self.videos.deinit(allocator);
        self.audios.deinit(allocator);
        self.colors.deinit(allocator);
        self.texts.deinit(allocator);
        self.effects.deinit(allocator);
    }
};

pub const TrackKind = enum {
    background,
    video,
    cursor,
    motion,
    fx,
    text,
    audio,
};

pub const Segment = struct {
    id: []const u8,
    material_id: []const u8,
    target_timerange: Timerange,
    source_timerange: ?Timerange = null,
    speed: f32 = 1.0,
    volume: f32 = 1.0,
    rect: [4]f32 = .{ 0.0, 0.0, 1.0, 1.0 },
    radius: f32 = 0.0,
    alpha: f32 = 1.0,
    mirror: bool = false,
    visible: bool = true,
};

pub const Track = struct {
    id: []const u8,
    kind: TrackKind,
    name: []const u8,
    muted: bool = false,
    locked: bool = false,
    hidden: bool = false,
    segments: std.ArrayList(Segment) = .empty,

    pub fn deinit(self: *Track, allocator: std.mem.Allocator) void {
        self.segments.deinit(allocator);
    }
};

pub const Draft = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    canvas_config: CanvasConfig = .{},
    materials: MaterialPool = .{},
    /// Ordered bottom-to-top: array index defines compositor Z-order.
    tracks: std.ArrayList(Track) = .empty,
    next_id: u64 = 1,

    pub fn init(allocator: std.mem.Allocator, canvas: CanvasConfig) Draft {
        return .{
            .allocator = allocator,
            .arena = std.heap.ArenaAllocator.init(allocator),
            .canvas_config = canvas,
        };
    }

    pub fn deinit(self: *Draft) void {
        for (self.tracks.items) |*tr| tr.deinit(self.allocator);
        self.tracks.deinit(self.allocator);
        self.materials.deinit(self.allocator);
        self.arena.deinit();
    }

    pub fn allocId(self: *Draft, prefix: []const u8) ![]const u8 {
        const id = self.next_id;
        self.next_id += 1;
        return std.fmt.allocPrint(self.arena.allocator(), "{s}_{d}", .{ prefix, id });
    }

    pub fn addTrack(self: *Draft, kind: TrackKind, name: []const u8) !usize {
        const id = try self.allocId("trk");
        const dup_name = try self.arena.allocator().dupe(u8, name);
        try self.tracks.append(self.allocator, .{ .id = id, .kind = kind, .name = dup_name });
        return self.tracks.items.len - 1;
    }

    pub fn totalDurationUs(self: *const Draft) i64 {
        var max_end: i64 = 0;
        for (self.tracks.items) |tr| {
            for (tr.segments.items) |seg| {
                if (seg.target_timerange.end() > max_end) max_end = seg.target_timerange.end();
            }
        }
        return max_end;
    }

    /// Split any segment on `track_idx` covering output timestamp `at_us` into two segments.
    /// Works identically across video, audio, text, motion, fx, cursor, and background tracks.
    pub fn splitSegment(self: *Draft, track_idx: usize, at_us: i64) !?usize {
        if (track_idx >= self.tracks.items.len) return null;
        const tr = &self.tracks.items[track_idx];
        const min_part_us: i64 = 50_000;

        for (tr.segments.items, 0..) |seg, i| {
            const tr_s = seg.target_timerange.start;
            const tr_e = seg.target_timerange.end();
            if (at_us <= tr_s + min_part_us or at_us >= tr_e - min_part_us) continue;

            const left_dur = at_us - tr_s;
            const right_dur = tr_e - at_us;
            var right = seg;
            right.id = try self.allocId("seg");
            right.target_timerange = .{ .start = at_us, .duration = right_dur };

            if (seg.source_timerange) |src| {
                const spd: f64 = @max(0.25, @as(f64, seg.speed));
                const left_src_dur: i64 = @intFromFloat(@round(@as(f64, @floatFromInt(left_dur)) * spd));
                tr.segments.items[i].source_timerange = .{ .start = src.start, .duration = left_src_dur };
                right.source_timerange = .{ .start = src.start + left_src_dur, .duration = @max(0, src.duration - left_src_dur) };
            }
            tr.segments.items[i].target_timerange.duration = left_dur;
            try tr.segments.insert(self.allocator, i + 1, right);
            return i + 1;
        }
        return null;
    }

    /// Delete `seg_idx` from `track_idx`. When `ripple` is true (magnetic main track),
    /// downstream segments shift left to close the gap.
    pub fn deleteSegment(self: *Draft, track_idx: usize, seg_idx: usize, ripple: bool) bool {
        if (track_idx >= self.tracks.items.len) return false;
        const tr = &self.tracks.items[track_idx];
        if (seg_idx >= tr.segments.items.len) return false;
        const removed = tr.segments.orderedRemove(seg_idx);
        if (ripple) {
            const shift = removed.target_timerange.duration;
            for (tr.segments.items[seg_idx..]) |*s| {
                s.target_timerange.start = @max(0, s.target_timerange.start - shift);
            }
        }
        return true;
    }

    /// Convert a legacy `Project` into an "Everything is a Track" `Draft` ordered bottom-to-top:
    /// Background -> Screen Video -> Camera Video -> Cursor -> Motion -> FX -> Text -> Audio.
    pub fn fromProject(allocator: std.mem.Allocator, proj: *const project.Project, src_dur_ms: f64) !Draft {
        var d = Draft.init(allocator, .{
            .width = proj.output.width,
            .height = proj.output.height,
            .fps = proj.output.fps,
        });
        errdefer d.deinit();

        const total_us: i64 = @intFromFloat(@round(@max(1000.0, src_dur_ms) * 1000.0));
        const aa = d.arena.allocator();

        // 1. Background track (bottom-most layer)
        if (proj.background.mode != .none) {
            const bg_trk = try d.addTrack(.background, "背景");
            const mat_id = try d.allocId("bg");
            if (proj.background.mode == .image and proj.background.image != null) {
                try d.materials.videos.append(allocator, .{
                    .id = mat_id,
                    .kind = .photo,
                    .path = try aa.dupe(u8, proj.background.image.?),
                    .duration = total_us,
                });
            } else {
                try d.materials.colors.append(allocator, .{
                    .id = mat_id,
                    .kind = if (proj.background.mode == .solid) .solid else .gradient,
                    .color_start = proj.background.color_start.toHex(),
                    .color_end = proj.background.color_end.toHex(),
                    .angle_deg = proj.background.angle_deg,
                });
            }
            try d.tracks.items[bg_trk].segments.append(allocator, .{
                .id = try d.allocId("seg"),
                .material_id = mat_id,
                .target_timerange = .{ .start = 0, .duration = total_us },
            });
        }

        // 2. Screen video track
        const scr_trk = try d.addTrack(.video, "录屏");
        const scr_mat = try d.allocId("vid");
        try d.materials.videos.append(allocator, .{
            .id = scr_mat,
            .kind = .video,
            .path = try aa.dupe(u8, proj.sources.screen),
            .duration = total_us,
            .cursor_track = if (proj.sources.track) |tp| try aa.dupe(u8, tp) else null,
        });
        const scr_rect = proj.frame.rect orelse [4]f32{ 0.06, 0.06, 0.88, 0.88 };
        if (proj.clips.len == 0) {
            try d.tracks.items[scr_trk].segments.append(allocator, .{
                .id = try d.allocId("seg"),
                .material_id = scr_mat,
                .target_timerange = .{ .start = 0, .duration = total_us },
                .source_timerange = .{ .start = 0, .duration = total_us },
                .rect = scr_rect,
                .radius = proj.frame.radius,
            });
        } else {
            var acc_us: i64 = 0;
            for (proj.clips) |cl| {
                const src_r = Timerange.fromMs(cl.start_ms, cl.end_ms);
                const out_dur: i64 = @intFromFloat(@round(@as(f64, @floatFromInt(src_r.duration)) / @max(0.5, @as(f64, cl.speed))));
                try d.tracks.items[scr_trk].segments.append(allocator, .{
                    .id = try d.allocId("seg"),
                    .material_id = scr_mat,
                    .target_timerange = .{ .start = acc_us, .duration = out_dur },
                    .source_timerange = src_r,
                    .speed = cl.speed,
                    .rect = scr_rect,
                    .radius = proj.frame.radius,
                });
                acc_us += out_dur;
            }
        }

        // 3. Camera video track (independent track; Z-order controlled by track position)
        if (proj.camera.enabled and proj.sources.camera != null) {
            const cam_trk = try d.addTrack(.video, "人像");
            const cam_mat = try d.allocId("cam");
            try d.materials.videos.append(allocator, .{
                .id = cam_mat,
                .kind = .video,
                .path = try aa.dupe(u8, proj.sources.camera.?),
                .duration = total_us,
            });
            try d.tracks.items[cam_trk].segments.append(allocator, .{
                .id = try d.allocId("seg"),
                .material_id = cam_mat,
                .target_timerange = .{ .start = 0, .duration = d.totalDurationUs() },
                .source_timerange = .{ .start = 0, .duration = total_us },
                .rect = proj.camera.rect orelse [4]f32{ 0.72, 0.68, 0.24, 0.28 },
                .radius = proj.camera.radius,
                .mirror = proj.camera.mirror,
            });
        }

        // 4. Cursor track (dedicated track when cursor trajectory exists)
        if (proj.cursor.enabled and proj.sources.track != null) {
            const cur_trk = try d.addTrack(.cursor, "光标");
            try d.tracks.items[cur_trk].segments.append(allocator, .{
                .id = try d.allocId("seg"),
                .material_id = scr_mat,
                .target_timerange = .{ .start = 0, .duration = d.totalDurationUs() },
            });
        }

        return d;
    }

    pub fn moveTrackUp(self: *Draft, idx: usize) bool {
        if (idx + 1 >= self.tracks.items.len) return false;
        std.mem.swap(Track, &self.tracks.items[idx], &self.tracks.items[idx + 1]);
        return true;
    }

    pub fn moveTrackDown(self: *Draft, idx: usize) bool {
        if (idx == 0 or idx >= self.tracks.items.len) return false;
        std.mem.swap(Track, &self.tracks.items[idx - 1], &self.tracks.items[idx]);
        return true;
    }

    pub fn findColorMaterial(self: *const Draft, id: []const u8) ?ColorMaterial {
        for (self.materials.colors.items) |m| {
            if (std.mem.eql(u8, m.id, id)) return m;
        }
        return null;
    }

    pub fn findVideoMaterial(self: *const Draft, id: []const u8) ?VideoMaterial {
        for (self.materials.videos.items) |m| {
            if (std.mem.eql(u8, m.id, id)) return m;
        }
        return null;
    }

    pub fn findOrCreateTrack(self: *Draft, kind: TrackKind, default_name: []const u8) !usize {
        for (self.tracks.items, 0..) |tr, i| {
            if (tr.kind == kind) return i;
        }
        return self.addTrack(kind, default_name);
    }

    pub fn importVideo(self: *Draft, path: []const u8, duration_us: i64, at_us: i64) !usize {
        const dur = @max(@as(i64, 1_000_000), duration_us);
        const mat_id = try self.allocId("vid");
        try self.materials.videos.append(self.allocator, .{
            .id = mat_id,
            .kind = .video,
            .path = try self.arena.allocator().dupe(u8, path),
            .duration = dur,
        });
        const trk_idx = try self.addTrack(.video, "视频");
        try self.tracks.items[trk_idx].segments.append(self.allocator, .{
            .id = try self.allocId("seg"),
            .material_id = mat_id,
            .target_timerange = .{ .start = @max(0, at_us), .duration = dur },
            .source_timerange = .{ .start = 0, .duration = dur },
            .rect = .{ 0.16, 0.14, 0.68, 0.68 },
            .radius = 12.0,
        });
        return self.tracks.items[trk_idx].segments.items.len - 1;
    }

    pub fn importImage(self: *Draft, path: []const u8, duration_us: i64, at_us: i64) !usize {
        const dur = @max(@as(i64, 1_000_000), duration_us);
        const mat_id = try self.allocId("img");
        try self.materials.videos.append(self.allocator, .{
            .id = mat_id,
            .kind = .photo,
            .path = try self.arena.allocator().dupe(u8, path),
            .duration = dur,
        });
        const trk_idx = try self.addTrack(.video, "图片");
        try self.tracks.items[trk_idx].segments.append(self.allocator, .{
            .id = try self.allocId("seg"),
            .material_id = mat_id,
            .target_timerange = .{ .start = @max(0, at_us), .duration = dur },
            .rect = .{ 0.24, 0.20, 0.52, 0.56 },
            .radius = 12.0,
        });
        return self.tracks.items[trk_idx].segments.items.len - 1;
    }

    pub fn importAudio(self: *Draft, path: []const u8, duration_us: i64, at_us: i64) !usize {
        const dur = @max(@as(i64, 1_000_000), duration_us);
        const mat_id = try self.allocId("aud");
        try self.materials.audios.append(self.allocator, .{
            .id = mat_id,
            .path = try self.arena.allocator().dupe(u8, path),
            .duration = dur,
        });
        const trk_idx = try self.findOrCreateTrack(.audio, "音频");
        try self.tracks.items[trk_idx].segments.append(self.allocator, .{
            .id = try self.allocId("seg"),
            .material_id = mat_id,
            .target_timerange = .{ .start = @max(0, at_us), .duration = dur },
            .source_timerange = .{ .start = 0, .duration = dur },
        });
        return self.tracks.items[trk_idx].segments.items.len - 1;
    }

    pub const LayerContent = union(enum) {
        color: ColorMaterial,
        video: struct { material: VideoMaterial, source_us: i64 },
        photo: VideoMaterial,
    };

    pub const ActiveLayer = struct {
        track_idx: usize,
        seg_idx: usize,
        rect: [4]f32,
        radius: f32,
        alpha: f32,
        mirror: bool,
        content: LayerContent,
    };

    /// Phase 1 (pure): plan all visible visual layers at output timestamp `t_us`, ordered bottom-to-top.
    pub fn planFrame(self: *const Draft, t_us: i64, out: []ActiveLayer) []ActiveLayer {
        var count: usize = 0;
        for (self.tracks.items, 0..) |tr, ti| {
            if (tr.hidden) continue;
            if (tr.kind != .background and tr.kind != .video) continue;
            for (tr.segments.items, 0..) |seg, si| {
                if (count >= out.len) return out[0..count];
                if (!seg.visible or seg.alpha <= 0.001) continue;
                const s = seg.target_timerange.start;
                const e = seg.target_timerange.end();
                if (t_us < s or t_us >= e) continue;

                const content: LayerContent = if (self.findColorMaterial(seg.material_id)) |cm|
                    .{ .color = cm }
                else if (self.findVideoMaterial(seg.material_id)) |vm| blk: {
                    if (vm.kind == .photo) break :blk .{ .photo = vm };
                    const local_us = t_us - s;
                    const src_base: i64 = if (seg.source_timerange) |sr| sr.start else 0;
                    const src_off: i64 = @intFromFloat(@round(@as(f64, @floatFromInt(local_us)) * @max(0.25, @as(f64, seg.speed))));
                    break :blk .{ .video = .{ .material = vm, .source_us = src_base + src_off } };
                } else continue;

                out[count] = .{
                    .track_idx = ti,
                    .seg_idx = si,
                    .rect = seg.rect,
                    .radius = seg.radius,
                    .alpha = seg.alpha,
                    .mirror = seg.mirror,
                    .content = content,
                };
                count += 1;
            }
        }
        return out[0..count];
    }

    pub fn parseJson(allocator: std.mem.Allocator, json_bytes: []const u8) DraftError!Draft {
        const RawTrack = struct {
            id: []const u8,
            type: TrackKind,
            name: []const u8 = "",
            muted: bool = false,
            locked: bool = false,
            hidden: bool = false,
            segments: []const Segment = &.{},
        };
        const RawMaterials = struct {
            videos: []const VideoMaterial = &.{},
            audios: []const AudioMaterial = &.{},
            colors: []const ColorMaterial = &.{},
            texts: []const TextMaterial = &.{},
            effects: []const EffectMaterial = &.{},
        };
        const RawDraft = struct {
            version: []const u8,
            duration: i64 = 0,
            canvas_config: CanvasConfig = .{},
            materials: RawMaterials = .{},
            tracks: []const RawTrack = &.{},
        };

        const parsed = std.json.parseFromSlice(RawDraft, allocator, json_bytes, .{
            .ignore_unknown_fields = true,
        }) catch return DraftError.InvalidJson;
        defer parsed.deinit();

        const raw = parsed.value;
        if (!std.mem.eql(u8, raw.version, draft_version)) return DraftError.UnsupportedVersion;
        if (raw.canvas_config.width == 0 or raw.canvas_config.height == 0) return DraftError.InvalidDimensions;

        var d = Draft.init(allocator, raw.canvas_config);
        errdefer d.deinit();
        const aa = d.arena.allocator();

        for (raw.materials.videos) |v| {
            d.materials.videos.append(allocator, .{
                .id = aa.dupe(u8, v.id) catch return DraftError.OutOfMemory,
                .kind = v.kind,
                .path = aa.dupe(u8, v.path) catch return DraftError.OutOfMemory,
                .duration = v.duration,
                .cursor_track = if (v.cursor_track) |ct| (aa.dupe(u8, ct) catch return DraftError.OutOfMemory) else null,
            }) catch return DraftError.OutOfMemory;
        }
        for (raw.materials.audios) |a| {
            d.materials.audios.append(allocator, .{
                .id = aa.dupe(u8, a.id) catch return DraftError.OutOfMemory,
                .path = aa.dupe(u8, a.path) catch return DraftError.OutOfMemory,
                .duration = a.duration,
            }) catch return DraftError.OutOfMemory;
        }
        for (raw.materials.colors) |col| {
            d.materials.colors.append(allocator, .{
                .id = aa.dupe(u8, col.id) catch return DraftError.OutOfMemory,
                .kind = col.kind,
                .color_start = col.color_start,
                .color_end = col.color_end,
                .angle_deg = col.angle_deg,
            }) catch return DraftError.OutOfMemory;
        }
        for (raw.materials.texts) |tx| {
            d.materials.texts.append(allocator, .{
                .id = aa.dupe(u8, tx.id) catch return DraftError.OutOfMemory,
                .kind = tx.kind,
                .text = aa.dupe(u8, tx.text) catch return DraftError.OutOfMemory,
                .font_size = tx.font_size,
                .text_color = tx.text_color,
                .bg_style = tx.bg_style,
                .font_family = tx.font_family,
            }) catch return DraftError.OutOfMemory;
        }
        for (raw.materials.effects) |ef| {
            d.materials.effects.append(allocator, .{
                .id = aa.dupe(u8, ef.id) catch return DraftError.OutOfMemory,
                .kind = ef.kind,
                .strength = ef.strength,
                .fade_us = ef.fade_us,
                .scale = ef.scale,
                .tilt_deg = ef.tilt_deg,
                .focus_x = ef.focus_x,
                .focus_y = ef.focus_y,
                .ease = ef.ease,
            }) catch return DraftError.OutOfMemory;
        }
        for (raw.tracks) |tr| {
            var nt = Track{
                .id = aa.dupe(u8, tr.id) catch return DraftError.OutOfMemory,
                .kind = tr.type,
                .name = aa.dupe(u8, tr.name) catch return DraftError.OutOfMemory,
                .muted = tr.muted,
                .locked = tr.locked,
                .hidden = tr.hidden,
            };
            errdefer nt.deinit(allocator);
            for (tr.segments) |seg| {
                var ns = seg;
                ns.id = aa.dupe(u8, seg.id) catch return DraftError.OutOfMemory;
                ns.material_id = aa.dupe(u8, seg.material_id) catch return DraftError.OutOfMemory;
                nt.segments.append(allocator, ns) catch return DraftError.OutOfMemory;
            }
            d.tracks.append(allocator, nt) catch return DraftError.OutOfMemory;
        }
        d.next_id = @intCast(d.tracks.items.len + d.materials.videos.items.len + d.materials.audios.items.len + 10);
        return d;
    }

    pub fn writeJson(self: *const Draft, writer: anytype) !void {
        const JsonTrack = struct {
            id: []const u8,
            type: TrackKind,
            name: []const u8,
            muted: bool,
            locked: bool,
            hidden: bool,
            segments: []const Segment,
        };
        const JsonMaterials = struct {
            videos: []const VideoMaterial,
            audios: []const AudioMaterial,
            colors: []const ColorMaterial,
            texts: []const TextMaterial,
            effects: []const EffectMaterial,
        };
        const JsonDraft = struct {
            version: []const u8,
            duration: i64,
            canvas_config: CanvasConfig,
            materials: JsonMaterials,
            tracks: []const JsonTrack,
        };

        const tracks_view = try self.allocator.alloc(JsonTrack, self.tracks.items.len);
        defer self.allocator.free(tracks_view);
        for (self.tracks.items, 0..) |tr, i| {
            tracks_view[i] = .{
                .id = tr.id,
                .type = tr.kind,
                .name = tr.name,
                .muted = tr.muted,
                .locked = tr.locked,
                .hidden = tr.hidden,
                .segments = tr.segments.items,
            };
        }

        const payload = JsonDraft{
            .version = draft_version,
            .duration = self.totalDurationUs(),
            .canvas_config = self.canvas_config,
            .materials = .{
                .videos = self.materials.videos.items,
                .audios = self.materials.audios.items,
                .colors = self.materials.colors.items,
                .texts = self.materials.texts.items,
                .effects = self.materials.effects.items,
            },
            .tracks = tracks_view,
        };
        try std.json.Stringify.value(payload, .{ .whitespace = .indent_2 }, writer);
        try writer.writeByte('\n');
    }
};

test "Draft models background, screen, camera, cursor as tracks and supports multi-split & ripple delete" {
    const json =
        \\{
        \\  "version": "wlrec.project/v1",
        \\  "output": { "width": 1920, "height": 1080, "fps": 30 },
        \\  "sources": { "screen": "screen.mp4", "camera": "cam.mp4", "track": "track.jsonl" },
        \\  "camera": { "enabled": true, "shape": "rect" }
        \\}
    ;
    var proj = try project.parseProjectJson(std.testing.allocator, json, null);
    defer proj.deinit();

    var d = try Draft.fromProject(std.testing.allocator, &proj, 4000.0);
    defer d.deinit();

    // 4 tracks: background, screen video, camera video, cursor
    try std.testing.expectEqual(@as(usize, 4), d.tracks.items.len);
    try std.testing.expectEqual(TrackKind.background, d.tracks.items[0].kind);
    try std.testing.expectEqual(TrackKind.video, d.tracks.items[1].kind);
    try std.testing.expectEqual(TrackKind.video, d.tracks.items[2].kind);
    try std.testing.expectEqual(TrackKind.cursor, d.tracks.items[3].kind);

    // Split screen video track twice -> 3 segments
    const s1 = (try d.splitSegment(1, 1_000_000)).?;
    try std.testing.expectEqual(@as(usize, 1), s1);
    const s2 = (try d.splitSegment(1, 2_500_000)).?;
    try std.testing.expectEqual(@as(usize, 2), s2);
    try std.testing.expectEqual(@as(usize, 3), d.tracks.items[1].segments.items.len);

    // Ripple-delete middle segment (1.0s..2.5s) -> 3rd segment shifts left to 1.0s
    try std.testing.expect(d.deleteSegment(1, 1, true));
    try std.testing.expectEqual(@as(usize, 2), d.tracks.items[1].segments.items.len);
    try std.testing.expectEqual(@as(i64, 1_000_000), d.tracks.items[1].segments.items[1].target_timerange.start);

    // Import additional B-roll video (new visual track), image (new visual track), and BGM audio
    _ = try d.importVideo("/tmp/intro.mp4", 2_000_000, 2_500_000);
    _ = try d.importImage("/tmp/overlay.png", 3_000_000, 0);
    _ = try d.importAudio("/tmp/bgm.mp3", 5_000_000, 0);
    try std.testing.expectEqual(@as(usize, 7), d.tracks.items.len);

    // planFrame collects active layers bottom-to-top at t = 500ms
    var buf: [16]Draft.ActiveLayer = undefined;
    const layers = d.planFrame(500_000, &buf);
    try std.testing.expectEqual(@as(usize, 4), layers.len); // color bg, screen, camera, overlay photo
    try std.testing.expect(layers[0].content == .color);
    try std.testing.expect(layers[3].content == .photo);

    // Move track 1 (screen) up above track 2 (camera) and verify Z-order swaps
    try std.testing.expect(d.moveTrackUp(1));
    const swapped = d.planFrame(500_000, &buf);
    try std.testing.expectEqualStrings("cam.mp4", swapped[1].content.video.material.path);
    try std.testing.expectEqualStrings("screen.mp4", swapped[2].content.video.material.path);

    // Serialize -> parseJson round-trip
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try d.writeJson(&out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\"target_timerange\"") != null);

    var d2 = try Draft.parseJson(std.testing.allocator, out.written());
    defer d2.deinit();
    try std.testing.expectEqual(d.tracks.items.len, d2.tracks.items.len);
    try std.testing.expectEqual(d.materials.videos.items.len, d2.materials.videos.items.len);
    try std.testing.expectEqual(d.materials.audios.items.len, d2.materials.audios.items.len);
    try std.testing.expectEqualStrings("/tmp/bgm.mp3", d2.materials.audios.items[0].path);
}
