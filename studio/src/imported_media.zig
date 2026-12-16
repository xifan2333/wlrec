//! Runtime media decode & GL texture pool for imported images and videos
//! referenced by `Draft` segments (`material_id`).

const std = @import("std");
const c = @import("c");
const engine = @import("engine");
const media_engine = @import("media_engine.zig");

const TextureSlot = engine.gl_compositor.TextureSlot;

pub const ImportedEntry = struct {
    material_id: []const u8,
    kind: enum { photo, video },
    tex: TextureSlot,
    photo_img: ?engine.decoder.StillImage = null,
    video_track: ?*media_engine.AsyncVideoTrack = null,
    width: u32 = 1,
    height: u32 = 1,
    uploaded: bool = false,

    pub fn aspect(self: *const ImportedEntry) f32 {
        return @as(f32, @floatFromInt(@max(self.width, 1))) / @as(f32, @floatFromInt(@max(self.height, 1)));
    }

    pub fn deinit(self: *ImportedEntry) void {
        self.tex.deinit();
        if (self.photo_img) |*img| img.deinit();
        if (self.video_track) |vt| vt.deinit();
    }
};

pub const ImportedMediaPool = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(ImportedEntry) = .empty,

    pub fn init(allocator: std.mem.Allocator) ImportedMediaPool {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ImportedMediaPool) void {
        for (self.entries.items) |*e| e.deinit();
        self.entries.deinit(self.allocator);
    }

    pub fn addPhoto(self: *ImportedMediaPool, material_id: []const u8, path: []const u8) !void {
        const img = engine.decoder.StillImage.load(self.allocator, path) catch return error.DecodeFailed;
        errdefer {
            var tmp = img;
            tmp.deinit();
        }
        try self.entries.append(self.allocator, .{
            .material_id = material_id,
            .kind = .photo,
            .tex = TextureSlot.initDummy(true),
            .photo_img = img,
            .width = img.width,
            .height = img.height,
        });
    }

    pub fn addVideo(self: *ImportedMediaPool, material_id: []const u8, path: []const u8) !f64 {
        const vt = try media_engine.AsyncVideoTrack.init(self.allocator, path);
        errdefer vt.deinit();
        try self.entries.append(self.allocator, .{
            .material_id = material_id,
            .kind = .video,
            .tex = TextureSlot.initDummy(true),
            .video_track = vt,
            .width = vt.width,
            .height = vt.height,
        });
        return vt.duration_ms;
    }

    pub fn find(self: *ImportedMediaPool, material_id: []const u8) ?*ImportedEntry {
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.material_id, material_id)) return e;
        }
        return null;
    }

    /// Ensure the GL texture for `entry` is up-to-date for `source_us` and return its GL texture ID.
    pub fn prepareTexture(entry: *ImportedEntry, source_us: i64) c.GLuint {
        switch (entry.kind) {
            .photo => {
                if (!entry.uploaded) {
                    if (entry.photo_img) |img| {
                        entry.tex.upload(c.GL_TEXTURE0, img.width, img.height, img.pixels, 1);
                        entry.uploaded = true;
                    }
                }
            },
            .video => {
                if (entry.video_track) |vt| {
                    const src_ms: f64 = @as(f64, @floatFromInt(@max(0, source_us))) / 1000.0;
                    vt.requestTimeMs(src_ms);
                    if (vt.takeFreshFrame()) |f| {
                        entry.tex.upload(c.GL_TEXTURE0, f.width, f.height, f.pixels, f.seq);
                        entry.width = f.width;
                        entry.height = f.height;
                    }
                }
            },
        }
        return entry.tex.id;
    }
};
