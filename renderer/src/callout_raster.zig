const std = @import("std");
const c = @import("c");

pub const RasterError = error{
    OutOfMemory,
    FreeTypeInitFailed,
    FontLoadFailed,
};

pub const CalloutDraw = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    alpha: f32,
    text: []const u8,
    font_size: f32 = 32.0,
    text_color: [3]f32 = .{ 0.98, 0.98, 0.98 },
    bg_style: u8 = 0, // 0=dark, 1=light, 2=none
    font_family: u8 = 0, // 0=sans, 1=mono, 2=serif
};

const max_faces: usize = 4;
const num_families: usize = 3;

const FontSet = struct {
    faces: [max_faces]c.FT_Face = @splat(null),
    count: usize = 0,

    fn deinit(self: *FontSet) void {
        for (0..self.count) |i| {
            if (self.faces[i] != null) {
                _ = c.FT_Done_Face(self.faces[i]);
                self.faces[i] = null;
            }
        }
        self.count = 0;
    }
};

fn sdRoundBox(px: f32, py: f32, hx: f32, hy: f32, r: f32) f32 {
    const qx = @abs(px) - hx + r;
    const qy = @abs(py) - hy + r;
    const ox = @max(qx, 0.0);
    const oy = @max(qy, 0.0);
    return @min(@max(qx, qy), 0.0) + @sqrt(ox * ox + oy * oy) - r;
}

fn smoothstep(edge0: f32, edge1: f32, x: f32) f32 {
    const t = std.math.clamp((x - edge0) / (edge1 - edge0), 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

fn blendPixel(dst: *[4]u8, sr: f32, sg: f32, sb: f32, sa: f32) void {
    const a = std.math.clamp(sa, 0.0, 1.0);
    if (a <= 0.001) return;
    const da = @as(f32, @floatFromInt(dst[3])) / 255.0;
    const out_a = a + da * (1.0 - a);
    if (out_a <= 0.0001) return;

    const dr = @as(f32, @floatFromInt(dst[0])) / 255.0;
    const dg = @as(f32, @floatFromInt(dst[1])) / 255.0;
    const db = @as(f32, @floatFromInt(dst[2])) / 255.0;

    const or_v = (sr * a + dr * da * (1.0 - a)) / out_a;
    const og_v = (sg * a + dg * da * (1.0 - a)) / out_a;
    const ob_v = (sb * a + db * da * (1.0 - a)) / out_a;

    dst[0] = @intFromFloat(@round(std.math.clamp(or_v, 0.0, 1.0) * 255.0));
    dst[1] = @intFromFloat(@round(std.math.clamp(og_v, 0.0, 1.0) * 255.0));
    dst[2] = @intFromFloat(@round(std.math.clamp(ob_v, 0.0, 1.0) * 255.0));
    dst[3] = @intFromFloat(@round(std.math.clamp(out_a, 0.0, 1.0) * 255.0));
}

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

fn loadSystemFaces(ft: c.FT_Library, pattern: [:0]const u8, faces: *[max_faces]c.FT_Face) usize {
    const cfg = c.FcInitLoadConfigAndFonts() orelse return 0;
    defer c.FcConfigDestroy(cfg);

    const pat = c.FcNameParse(pattern.ptr) orelse return 0;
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

fn hashCallouts(width: u32, height: u32, items: []const CalloutDraw) u64 {
    var h = std.hash.Wyhash.init(0x574c_5245_4301);
    h.update(std.mem.asBytes(&width));
    h.update(std.mem.asBytes(&height));
    for (items) |it| {
        const qx: i32 = @intFromFloat(@round(it.x * 10_000.0));
        const qy: i32 = @intFromFloat(@round(it.y * 10_000.0));
        const qw: i32 = @intFromFloat(@round(it.w * 10_000.0));
        const qh: i32 = @intFromFloat(@round(it.h * 10_000.0));
        const qa: i32 = @intFromFloat(@round(it.alpha * 1_000.0));
        const qfs: i32 = @intFromFloat(@round(it.font_size * 10.0));
        const qcr: i32 = @intFromFloat(@round(it.text_color[0] * 255.0));
        const qcg: i32 = @intFromFloat(@round(it.text_color[1] * 255.0));
        const qcb: i32 = @intFromFloat(@round(it.text_color[2] * 255.0));
        h.update(std.mem.asBytes(&qx));
        h.update(std.mem.asBytes(&qy));
        h.update(std.mem.asBytes(&qw));
        h.update(std.mem.asBytes(&qh));
        h.update(std.mem.asBytes(&qa));
        h.update(std.mem.asBytes(&qfs));
        h.update(std.mem.asBytes(&qcr));
        h.update(std.mem.asBytes(&qcg));
        h.update(std.mem.asBytes(&qcb));
        h.update(std.mem.asBytes(&it.bg_style));
        h.update(std.mem.asBytes(&it.font_family));
        h.update(it.text);
    }
    return h.final();
}

/// CPU SDF pill + FreeType/Fontconfig UTF-8 callout rasterizer feeding `u_overlay_tex`.
pub const CalloutRasterizer = struct {
    allocator: std.mem.Allocator,
    ft: c.FT_Library,
    families: [num_families]FontSet = @splat(.{}),
    pixels: []u8 = &.{},
    width: u32 = 0,
    height: u32 = 0,
    last_hash: u64 = 0,
    has_content: bool = false,
    seq: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) RasterError!CalloutRasterizer {
        var ft: c.FT_Library = null;
        if (c.FT_Init_FreeType(&ft) != 0 or ft == null) return RasterError.FreeTypeInitFailed;
        errdefer _ = c.FT_Done_FreeType(ft);

        const patterns = [num_families][:0]const u8{
            "sans-serif:weight=semibold:lang=zh-cn",
            "monospace:weight=semibold:lang=zh-cn",
            "serif:weight=semibold:lang=zh-cn",
        };
        var families: [num_families]FontSet = @splat(.{});
        for (patterns, 0..) |pat, i| {
            families[i].count = loadSystemFaces(ft, pat, &families[i].faces);
        }
        if (families[0].count == 0) return RasterError.FontLoadFailed;

        return .{
            .allocator = allocator,
            .ft = ft,
            .families = families,
        };
    }

    pub fn deinit(self: *CalloutRasterizer) void {
        if (self.pixels.len > 0) {
            self.allocator.free(self.pixels);
            self.pixels = &.{};
        }
        for (&self.families) |*fam| fam.deinit();
        if (self.ft != null) {
            _ = c.FT_Done_FreeType(self.ft);
            self.ft = null;
        }
    }

    fn activeFontSet(self: *const CalloutRasterizer, family_idx: u8) *const FontSet {
        const idx: usize = @min(@as(usize, family_idx), num_families - 1);
        if (self.families[idx].count > 0) return &self.families[idx];
        return &self.families[0];
    }

    fn ensureSurface(self: *CalloutRasterizer, width: u32, height: u32) RasterError!void {
        const bytes = @as(usize, width) * @as(usize, height) * 4;
        if (self.width == width and self.height == height and self.pixels.len == bytes) {
            return;
        }
        const next = self.allocator.alloc(u8, bytes) catch return RasterError.OutOfMemory;
        if (self.pixels.len > 0) self.allocator.free(self.pixels);
        self.pixels = next;
        self.width = width;
        self.height = height;
    }

    fn selectFaceForCodepoint(fs: *const FontSet, cp: u21) struct { face: c.FT_Face, glyph_idx: c.FT_UInt } {
        for (0..fs.count) |i| {
            const idx = c.FT_Get_Char_Index(fs.faces[i], cp);
            if (idx != 0) return .{ .face = fs.faces[i], .glyph_idx = idx };
        }
        return .{ .face = fs.faces[0], .glyph_idx = 0 };
    }

    fn setPixelSizeAll(fs: *const FontSet, px: u32) void {
        for (0..fs.count) |i| {
            _ = c.FT_Set_Pixel_Sizes(fs.faces[i], 0, px);
        }
    }

    fn measureTextWidth(fs: *const FontSet, text: []const u8) i32 {
        const view = std.unicode.Utf8View.init(text) catch return 0;
        var it = view.iterator();
        var pen_x: i32 = 0;
        while (it.nextCodepoint()) |cp| {
            const sel = selectFaceForCodepoint(fs, cp);
            if (c.FT_Load_Glyph(sel.face, sel.glyph_idx, c.FT_LOAD_DEFAULT) != 0) continue;
            pen_x += @intCast(sel.face.*.glyph.*.advance.x >> 6);
        }
        return pen_x;
    }

    fn drawPill(self: *CalloutRasterizer, rx: f32, ry: f32, rw: f32, rh: f32, bg_style: u8, alpha: f32) void {
        if (bg_style == 2) return; // none = transparent text-only
        const is_light = bg_style == 1;
        const pad: f32 = 24.0;
        const x0: usize = @intFromFloat(@max(0.0, @floor(rx - pad)));
        const y0: usize = @intFromFloat(@max(0.0, @floor(ry - pad)));
        const x1: usize = @min(@as(usize, self.width), @as(usize, @intFromFloat(@ceil(rx + rw + pad))));
        const y1: usize = @min(@as(usize, self.height), @as(usize, @intFromFloat(@ceil(ry + rh + pad))));

        const cx = rx + rw * 0.5;
        const cy = ry + rh * 0.5;
        const hx = rw * 0.5;
        const hy = rh * 0.5;
        const r = @min(hx, hy);

        for (y0..y1) |py_u| {
            const py: f32 = @as(f32, @floatFromInt(py_u)) + 0.5;
            for (x0..x1) |px_u| {
                const px: f32 = @as(f32, @floatFromInt(px_u)) + 0.5;
                const d = sdRoundBox(px - cx, py - cy, hx, hy, r);
                const off = (py_u * @as(usize, self.width) + px_u) * 4;
                const dst: *[4]u8 = @ptrCast(self.pixels[off .. off + 4].ptr);

                if (d > -0.75) {
                    const ds = sdRoundBox(px - cx, py - (cy + 6.0), hx, hy, r);
                    const sh = @exp(-@max(ds, 0.0) * 0.14) * 0.48 * alpha;
                    blendPixel(dst, 0.0, 0.0, 0.0, sh);
                }
                if (d < 1.0) {
                    const cov = 1.0 - smoothstep(-0.75, 0.75, d);
                    const border = smoothstep(-2.0, -0.5, d) * (1.0 - smoothstep(-0.5, 0.75, d));
                    const base_r: f32 = if (is_light) 0.96 else 0.035;
                    const base_g: f32 = if (is_light) 0.96 else 0.035;
                    const base_b: f32 = if (is_light) 0.97 else 0.043;
                    const edge_t: f32 = if (is_light) 0.12 else 0.24;
                    const edge_c: f32 = if (is_light) 0.0 else 1.0;
                    const br = base_r + (edge_c - base_r) * border * edge_t;
                    const bg = base_g + (edge_c - base_g) * border * edge_t;
                    const bb = base_b + (edge_c - base_b) * border * edge_t;
                    blendPixel(dst, br, bg, bb, cov * 0.90 * alpha);
                }
            }
        }
    }

    fn blitGlyph(
        self: *CalloutRasterizer,
        bmp: *const c.FT_Bitmap,
        gx: i32,
        gy: i32,
        clip_x0: i32,
        clip_x1: i32,
        col_rgb: [3]f32,
        alpha: f32,
    ) void {
        const bw: usize = @intCast(bmp.*.width);
        const bh: usize = @intCast(bmp.*.rows);
        const pitch: i32 = bmp.*.pitch;
        if (bw == 0 or bh == 0 or pitch <= 0 or bmp.*.buffer == null) return;
        const w_i: i32 = @intCast(self.width);
        const h_i: i32 = @intCast(self.height);

        for (0..bh) |row| {
            const dy = gy + @as(i32, @intCast(row));
            if (dy < 0 or dy >= h_i) continue;
            const row_off: usize = @intCast(@as(i32, @intCast(row)) * pitch);
            for (0..bw) |col| {
                const dx = gx + @as(i32, @intCast(col));
                if (dx < clip_x0 or dx >= clip_x1 or dx < 0 or dx >= w_i) continue;
                const cov = @as(f32, @floatFromInt(bmp.*.buffer[row_off + col])) / 255.0;
                if (cov <= 0.004) continue;
                const off = (@as(usize, @intCast(dy)) * @as(usize, self.width) + @as(usize, @intCast(dx))) * 4;
                const dst: *[4]u8 = @ptrCast(self.pixels[off .. off + 4].ptr);
                blendPixel(dst, col_rgb[0], col_rgb[1], col_rgb[2], cov * alpha);
            }
        }
    }

    fn drawCenteredText(self: *CalloutRasterizer, rx: f32, ry: f32, rw: f32, rh: f32, it: CalloutDraw) void {
        const fs = self.activeFontSet(it.font_family);
        const scale = @as(f32, @floatFromInt(self.height)) / 720.0;
        const font_px: u32 = @intFromFloat(std.math.clamp(@round(it.font_size * scale), 10.0, 180.0));
        setPixelSizeAll(fs, font_px);

        const label = if (it.text.len > 0) it.text else "标注";
        const tw = measureTextWidth(fs, label);
        var pen_x: i32 = @intFromFloat(@round(rx + (rw - @as(f32, @floatFromInt(tw))) * 0.5));
        const baseline_y: i32 = @intFromFloat(@round(ry + rh * 0.5 + @as(f32, @floatFromInt(font_px)) * 0.34));
        const clip_x0: i32 = @intFromFloat(@ceil(rx + 6.0));
        const clip_x1: i32 = @intFromFloat(@floor(rx + rw - 6.0));

        const view = std.unicode.Utf8View.init(label) catch return;
        var iter = view.iterator();
        while (iter.nextCodepoint()) |cp| {
            const sel = selectFaceForCodepoint(fs, cp);
            if (c.FT_Load_Glyph(sel.face, sel.glyph_idx, c.FT_LOAD_RENDER) != 0) continue;
            const slot = sel.face.*.glyph;
            self.blitGlyph(&slot.*.bitmap, pen_x + slot.*.bitmap_left, baseline_y - slot.*.bitmap_top, clip_x0, clip_x1, it.text_color, it.alpha);
            pen_x += @intCast(slot.*.advance.x >> 6);
        }
    }

    /// Rasterize all active callout pills into the RGBA overlay surface if content changed.
    /// Returns `true` when non-empty callouts are present in `self.pixels`.
    pub fn render(self: *CalloutRasterizer, width: u32, height: u32, items: []const CalloutDraw) RasterError!bool {
        if (items.len == 0 or width == 0 or height == 0) {
            self.has_content = false;
            return false;
        }
        const h = hashCallouts(width, height, items);
        if (self.has_content and self.width == width and self.height == height and self.last_hash == h) {
            return true;
        }

        try self.ensureSurface(width, height);
        @memset(self.pixels, 0);

        const wf: f32 = @floatFromInt(width);
        const hf: f32 = @floatFromInt(height);
        for (items) |it| {
            if (it.alpha <= 0.005 or it.w <= 0.0 or it.h <= 0.0) continue;
            const rx = it.x * wf;
            const ry = it.y * hf;
            const rw = it.w * wf;
            const rh = it.h * hf;
            self.drawPill(rx, ry, rw, rh, it.bg_style, it.alpha);
            self.drawCenteredText(rx, ry, rw, rh, it);
        }

        self.last_hash = h;
        self.has_content = true;
        self.seq += 1;
        return true;
    }
};

test "CalloutRasterizer renders non-empty RGBA pill and UTF-8 glyphs and caches identical frames" {
    var r = try CalloutRasterizer.init(std.testing.allocator);
    defer r.deinit();

    try std.testing.expect(!try r.render(320, 180, &.{}));

    const items = [_]CalloutDraw{
        .{ .x = 0.1, .y = 0.3, .w = 0.8, .h = 0.25, .alpha = 0.9, .text = "VA-API 74.7 fps 标注" },
    };
    try std.testing.expect(try r.render(320, 180, &items));
    const seq1 = r.seq;

    var opaque_pixels: usize = 0;
    var bright_pixels: usize = 0;
    var i: usize = 0;
    while (i + 3 < r.pixels.len) : (i += 4) {
        if (r.pixels[i + 3] > 180) opaque_pixels += 1;
        if (r.pixels[i] > 200 and r.pixels[i + 3] > 180) bright_pixels += 1;
    }
    try std.testing.expect(opaque_pixels > 500);
    try std.testing.expect(bright_pixels > 20);

    // Repeating identical callouts hits the hash cache without incrementing seq
    try std.testing.expect(try r.render(320, 180, &items));
    try std.testing.expectEqual(seq1, r.seq);
}
