const std = @import("std");
const c = @import("c");

pub const FontError = error{
    OutOfMemory,
    FreeTypeInitFailed,
    FontLoadFailed,
};

pub const atlas_size: usize = 1024;
const max_faces: usize = 4;
const lucide_ttf = @embedFile("lucide_ttf");

pub const GlyphKey = struct {
    cp: u21,
    px: u16,
    is_icon: bool = false,
};

pub const GlyphMetric = struct {
    u0: f32 = 0.0,
    v0: f32 = 0.0,
    u1: f32 = 0.0,
    v1: f32 = 0.0,
    w: f32 = 0.0,
    h: f32 = 0.0,
    bearing_x: f32 = 0.0,
    bearing_y: f32 = 0.0,
    advance: f32 = 0.0,
};

pub const PackSlot = struct {
    x: usize,
    y: usize,
};

/// Simple deterministic row-shelf packer for `atlas_size x atlas_size` glyph pages.
pub const ShelfPacker = struct {
    width: usize,
    height: usize,
    pen_x: usize = 2,
    pen_y: usize = 2,
    row_h: usize = 0,

    pub fn alloc(self: *ShelfPacker, w: usize, h: usize) ?PackSlot {
        if (w == 0 or h == 0 or w + 4 > self.width or h + 4 > self.height) return null;
        if (self.pen_x + w + 2 >= self.width) {
            self.pen_x = 2;
            self.pen_y += self.row_h + 2;
            self.row_h = 0;
        }
        if (self.pen_y + h + 2 >= self.height) return null;
        const slot = PackSlot{ .x = self.pen_x, .y = self.pen_y };
        self.pen_x += w + 2;
        self.row_h = @max(self.row_h, h);
        return slot;
    }
};

fn openFaceFromPattern(ft: c.FT_Library, pat: *c.FcPattern) ?c.FT_Face {
    var file_ptr: [*c]c.FcChar8 = null;
    if (c.FcPatternGetString(pat, c.FC_FILE, 0, &file_ptr) != c.FcResultMatch or file_ptr == null) {
        return null;
    }
    var face_index: c_int = 0;
    _ = c.FcPatternGetInteger(pat, c.FC_INDEX, 0, &face_index);
    var face: c.FT_Face = null;
    if (c.FT_New_Face(ft, @ptrCast(file_ptr), face_index, &face) != 0) return null;
    return face;
}

fn loadSystemFaces(ft: c.FT_Library, faces: *[max_faces]c.FT_Face) usize {
    const cfg = c.FcInitLoadConfigAndFonts() orelse return 0;
    defer c.FcConfigDestroy(cfg);

    const pat = c.FcNameParse("sans-serif:weight=medium:lang=zh-cn") orelse return 0;
    defer c.FcPatternDestroy(pat);

    _ = c.FcConfigSubstitute(cfg, pat, c.FcMatchPattern);
    c.FcDefaultSubstitute(pat);

    var res: c.FcResult = c.FcResultNoMatch;
    const set = c.FcFontSort(cfg, pat, c.FcTrue, null, &res) orelse return 0;
    defer c.FcFontSetDestroy(set);

    var count: usize = 0;
    const total: usize = @intCast(@max(@as(c_int, 0), set.*.nfont));
    for (0..total) |i| {
        if (count >= max_faces) break;
        const cand = set.*.fonts[i] orelse continue;
        if (openFaceFromPattern(ft, cand)) |face| {
            faces[count] = face;
            count += 1;
        }
    }
    return count;
}

fn createEmptyAtlasTexture(allocator: std.mem.Allocator) FontError!c.GLuint {
    const zeros = allocator.alloc(u8, atlas_size * atlas_size) catch return FontError.OutOfMemory;
    defer allocator.free(zeros);
    @memset(zeros, 0);

    var tex: c.GLuint = 0;
    c.glGenTextures(1, &tex);
    c.glBindTexture(c.GL_TEXTURE_2D, tex);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
    c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
    c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
    c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_R8, atlas_size, atlas_size, 0, c.GL_RED, c.GL_UNSIGNED_BYTE, zeros.ptr);
    return tex;
}

fn uploadGlyphBitmap(tex: c.GLuint, slot: PackSlot, bmp: *const c.FT_Bitmap, bw: usize, bh: usize) void {
    if (bmp.*.buffer == null or bmp.*.pixel_mode != c.FT_PIXEL_MODE_GRAY or bmp.*.pitch <= 0) return;
    const pitch: usize = @intCast(bmp.*.pitch);
    if (pitch < bw) return;
    c.glBindTexture(c.GL_TEXTURE_2D, tex);
    c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
    if (pitch == bw) {
        c.glTexSubImage2D(
            c.GL_TEXTURE_2D,
            0,
            @intCast(slot.x),
            @intCast(slot.y),
            @intCast(bw),
            @intCast(bh),
            c.GL_RED,
            c.GL_UNSIGNED_BYTE,
            bmp.*.buffer,
        );
        return;
    }
    for (0..bh) |ry| {
        c.glTexSubImage2D(
            c.GL_TEXTURE_2D,
            0,
            @intCast(slot.x),
            @intCast(slot.y + ry),
            @intCast(bw),
            1,
            c.GL_RED,
            c.GL_UNSIGNED_BYTE,
            bmp.*.buffer + ry * pitch,
        );
    }
}

/// Dynamic multi-face FreeType + Fontconfig UTF-8 glyph atlas (Latin + CJK fallback + embedded Lucide icons).
pub const FontAtlas = struct {
    allocator: std.mem.Allocator,
    ft_lib: c.FT_Library,
    faces: [max_faces]c.FT_Face = @splat(null),
    face_count: usize = 0,
    icon_face: c.FT_Face = null,
    tex: c.GLuint = 0,
    gl_enabled: bool,
    packer: ShelfPacker = .{ .width = atlas_size, .height = atlas_size },
    cache: std.AutoHashMap(GlyphKey, GlyphMetric),

    pub fn init(allocator: std.mem.Allocator, gl_enabled: bool) FontError!FontAtlas {
        var ft_lib: c.FT_Library = null;
        if (c.FT_Init_FreeType(&ft_lib) != 0 or ft_lib == null) return FontError.FreeTypeInitFailed;
        errdefer _ = c.FT_Done_FreeType(ft_lib);

        var faces: [max_faces]c.FT_Face = @splat(null);
        const count = loadSystemFaces(ft_lib, &faces);
        if (count == 0) return FontError.FontLoadFailed;
        errdefer {
            for (0..count) |i| {
                if (faces[i] != null) _ = c.FT_Done_Face(faces[i]);
            }
        }

        var icon_face: c.FT_Face = null;
        if (c.FT_New_Memory_Face(ft_lib, lucide_ttf.ptr, @intCast(lucide_ttf.len), 0, &icon_face) != 0) {
            return FontError.FontLoadFailed;
        }
        errdefer if (icon_face != null) {
            _ = c.FT_Done_Face(icon_face);
        };

        const tex: c.GLuint = if (gl_enabled) try createEmptyAtlasTexture(allocator) else 0;
        return .{
            .allocator = allocator,
            .ft_lib = ft_lib,
            .faces = faces,
            .face_count = count,
            .icon_face = icon_face,
            .tex = tex,
            .gl_enabled = gl_enabled,
            .cache = std.AutoHashMap(GlyphKey, GlyphMetric).init(allocator),
        };
    }

    pub fn deinit(self: *FontAtlas) void {
        self.cache.deinit();
        if (self.gl_enabled and self.tex != 0) {
            c.glDeleteTextures(1, &self.tex);
            self.tex = 0;
        }
        if (self.icon_face != null) {
            _ = c.FT_Done_Face(self.icon_face);
            self.icon_face = null;
        }
        for (0..self.face_count) |i| {
            if (self.faces[i] != null) {
                _ = c.FT_Done_Face(self.faces[i]);
                self.faces[i] = null;
            }
        }
        self.face_count = 0;
        if (self.ft_lib != null) {
            _ = c.FT_Done_FreeType(self.ft_lib);
            self.ft_lib = null;
        }
    }

    fn selectFace(self: *const FontAtlas, cp: u21) struct { face: c.FT_Face, glyph_idx: c.FT_UInt } {
        for (0..self.face_count) |i| {
            const idx = c.FT_Get_Char_Index(self.faces[i], cp);
            if (idx != 0) return .{ .face = self.faces[i], .glyph_idx = idx };
        }
        return .{ .face = self.faces[0], .glyph_idx = 0 };
    }

    fn rasterizeGlyph(self: *FontAtlas, key: GlyphKey, face: c.FT_Face, glyph_idx: c.FT_UInt) GlyphMetric {
        _ = c.FT_Set_Pixel_Sizes(face, 0, key.px);
        if (c.FT_Load_Glyph(face, glyph_idx, c.FT_LOAD_RENDER | c.FT_LOAD_NO_BITMAP) != 0) {
            return .{ .advance = @floatFromInt(key.px / 2) };
        }
        const slot = face.*.glyph;
        const bmp = slot.*.bitmap;
        const bw: usize = @intCast(bmp.width);
        const bh: usize = @intCast(bmp.rows);
        var metric = GlyphMetric{
            .w = @floatFromInt(bw),
            .h = @floatFromInt(bh),
            .bearing_x = @floatFromInt(slot.*.bitmap_left),
            .bearing_y = @floatFromInt(slot.*.bitmap_top),
            .advance = @as(f32, @floatFromInt(slot.*.advance.x)) / 64.0,
        };
        if (bw > 0 and bh > 0) {
            if (self.packer.alloc(bw, bh)) |pack| {
                if (self.gl_enabled) uploadGlyphBitmap(self.tex, pack, &bmp, bw, bh);
                const inv: f32 = 1.0 / @as(f32, @floatFromInt(atlas_size));
                metric.u0 = @as(f32, @floatFromInt(pack.x)) * inv;
                metric.v0 = @as(f32, @floatFromInt(pack.y)) * inv;
                metric.u1 = @as(f32, @floatFromInt(pack.x + bw)) * inv;
                metric.v1 = @as(f32, @floatFromInt(pack.y + bh)) * inv;
            }
        }
        self.cache.put(key, metric) catch |err| {
            std.log.warn("font_atlas: cache insert failed: {s}", .{@errorName(err)});
        };
        return metric;
    }

    pub fn getGlyph(self: *FontAtlas, cp: u21, px: u16) GlyphMetric {
        const key = GlyphKey{ .cp = cp, .px = px, .is_icon = false };
        if (self.cache.get(key)) |m| return m;
        const sel = self.selectFace(cp);
        return self.rasterizeGlyph(key, sel.face, sel.glyph_idx);
    }

    pub fn getIconGlyph(self: *FontAtlas, cp: u21, px: u16) GlyphMetric {
        const key = GlyphKey{ .cp = cp, .px = px, .is_icon = true };
        if (self.cache.get(key)) |m| return m;
        const idx = c.FT_Get_Char_Index(self.icon_face, cp);
        return self.rasterizeGlyph(key, self.icon_face, idx);
    }

    pub fn measureWidth(self: *FontAtlas, text: []const u8, px: u16) f32 {
        const view = std.unicode.Utf8View.init(text) catch return 0.0;
        var it = view.iterator();
        var w: f32 = 0.0;
        while (it.nextCodepoint()) |cp| {
            w += self.getGlyph(cp, px).advance;
        }
        return w;
    }
};

test "ShelfPacker wraps shelves deterministically and FontAtlas measures Latin and UTF-8 CJK text headlessly" {
    var packer = ShelfPacker{ .width = 64, .height = 64 };
    const s1 = packer.alloc(28, 12).?;
    const s2 = packer.alloc(28, 16).?;
    try std.testing.expectEqual(@as(usize, 2), s1.y);
    try std.testing.expectEqual(@as(usize, 2), s2.y);
    const s3 = packer.alloc(28, 12).?;
    try std.testing.expectEqual(@as(usize, 2), s3.x);
    try std.testing.expectEqual(@as(usize, 20), s3.y);
    try std.testing.expect(packer.alloc(200, 10) == null);

    var atlas = try FontAtlas.init(std.testing.allocator, false);
    defer atlas.deinit();
    const w_en = atlas.measureWidth("wlrec studio", 14);
    const w_zh = atlas.measureWidth("背景 摄像头 光标 音频", 14);
    try std.testing.expect(w_en > 40.0);
    try std.testing.expect(w_zh > 60.0);

    // Embedded Lucide icon font rasterizes crisp vector icon glyphs offline
    const play_g = atlas.getIconGlyph(0xe140, 16);
    try std.testing.expect(play_g.w >= 8.0 and play_g.h >= 8.0);
}
