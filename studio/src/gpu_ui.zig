const std = @import("std");
const c = @import("c");
const engine = @import("engine");
const theme = @import("theme.zig");
const font_atlas = @import("font_atlas.zig");

pub const Color = theme.Color;
pub const Rect = theme.Rect;

pub const UiError = error{
    OutOfMemory,
    ShaderCompileFailed,
    ProgramLinkFailed,
} || font_atlas.FontError;

pub const FillMode = enum(u8) {
    solid = 0,
    gradient = 1,
    hsv_sv = 2,
    hsv_hue = 3,
    checker = 4,
};

// 20 floats (80 bytes) per instanced SDF UI primitive:
// solid / linear-gradient / 2D HSV-SV / HSV-Hue / checkerboard + drop shadow + hairline border.
pub const RectInstance = extern struct {
    rect: [4]f32, // x, y, w, h (top-left px)
    fill: [4]f32, // primary RGBA (or fill[0]=hue_deg for hsv_sv)
    fill2: [4]f32, // secondary RGBA for linear gradient
    border: [4]f32, // border RGBA
    params: [4]f32, // radius, border_w, shadow_blur, mode_f
};

pub const GlyphInstance = extern struct {
    rect: [4]f32, // x, y, w, h (px)
    uv: [4]f32, // u0, v0, u1, v1
    color: [4]f32, // r, g, b, a
};

const quad_corner_glsl =
    "  vec2 c = vec2(float(gl_VertexID == 1 || gl_VertexID == 3 || gl_VertexID == 4), float(gl_VertexID >= 2 && gl_VertexID != 3));\n";

const rect_vert_src: [:0]const u8 =
    "#version 300 es\n" ++
    "layout(location = 0) in vec4 a_rect;\n" ++
    "layout(location = 1) in vec4 a_fill;\n" ++
    "layout(location = 2) in vec4 a_fill2;\n" ++
    "layout(location = 3) in vec4 a_border;\n" ++
    "layout(location = 4) in vec4 a_params;\n" ++
    "uniform vec2 u_viewport;\n" ++
    "out vec2 v_local;\n" ++
    "out vec2 v_uv;\n" ++
    "out vec2 v_size;\n" ++
    "out vec4 v_fill;\n" ++
    "out vec4 v_fill2;\n" ++
    "out vec4 v_border;\n" ++
    "out vec4 v_params;\n" ++
    "void main() {\n" ++
    quad_corner_glsl ++
    "  float pad = a_params.z * 2.0 + 2.0;\n" ++
    "  vec2 box_size = a_rect.zw + vec2(pad * 2.0);\n" ++
    "  vec2 px = (a_rect.xy - vec2(pad)) + c * box_size;\n" ++
    "  vec2 ndc = vec2((px.x / u_viewport.x) * 2.0 - 1.0, 1.0 - (px.y / u_viewport.y) * 2.0);\n" ++
    "  gl_Position = vec4(ndc, 0.0, 1.0);\n" ++
    "  v_local = px - (a_rect.xy + a_rect.zw * 0.5);\n" ++
    "  v_uv = (px - a_rect.xy) / max(a_rect.zw, vec2(1.0));\n" ++
    "  v_size = a_rect.zw;\n" ++
    "  v_fill = a_fill;\n" ++
    "  v_fill2 = a_fill2;\n" ++
    "  v_border = a_border;\n" ++
    "  v_params = a_params;\n" ++
    "}\n";

const rect_frag_src: [:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 v_local;
    \\in vec2 v_uv;
    \\in vec2 v_size;
    \\in vec4 v_fill;
    \\in vec4 v_fill2;
    \\in vec4 v_border;
    \\in vec4 v_params;
    \\out vec4 fragColor;
    \\float sdRoundBox(vec2 p, vec2 b, float r) {
    \\  vec2 q = abs(p) - b + vec2(r);
    \\  return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
    \\}
    \\vec3 hsv2rgb(vec3 c) {
    \\  vec3 p = abs(fract(c.xxx + vec3(0.0, 2.0/3.0, 1.0/3.0)) * 6.0 - 3.0);
    \\  return c.z * mix(vec3(1.0), clamp(p - 1.0, 0.0, 1.0), c.y);
    \\}
    \\vec4 evalFill() {
    \\  int mode = int(v_params.w + 0.5);
    \\  vec2 u = clamp(v_uv, vec2(0.0), vec2(1.0));
    \\  if (mode == 1) {
    \\    float t = clamp((u.x + u.y) * 0.5, 0.0, 1.0);
    \\    return mix(v_fill, v_fill2, t);
    \\  }
    \\  if (mode == 2) {
    \\    return vec4(hsv2rgb(vec3(v_fill.x / 360.0, u.x, 1.0 - u.y)), 1.0);
    \\  }
    \\  if (mode == 3) {
    \\    return vec4(hsv2rgb(vec3(u.x, 1.0, 1.0)), 1.0);
    \\  }
    \\  if (mode == 4) {
    \\    vec2 cell = floor(u * v_size / 8.0);
    \\    float odd = mod(cell.x + cell.y, 2.0);
    \\    return mix(v_fill, v_fill2, odd);
    \\  }
    \\  return v_fill;
    \\}
    \\void main() {
    \\  vec2 half_sz = v_size * 0.5;
    \\  float r = clamp(v_params.x, 0.0, min(half_sz.x, half_sz.y));
    \\  float bw = v_params.y;
    \\  float blur = v_params.z;
    \\  float d = sdRoundBox(v_local, half_sz, r);
    \\  vec4 col = vec4(0.0);
    \\  if (blur > 0.0) {
    \\    float ds = sdRoundBox(v_local - vec2(0.0, blur * 0.35), half_sz, r);
    \\    float sh = exp(-max(ds, 0.0) / max(blur * 0.5, 1.0)) * 0.42;
    \\    col = vec4(0.0, 0.0, 0.0, sh * smoothstep(-1.0, 1.0, d));
    \\  }
    \\  float fill_a = 1.0 - smoothstep(-0.6, 0.6, d);
    \\  vec4 inner = evalFill();
    \\  if (bw > 0.0 && v_border.a > 0.0) {
    \\    float border_a = smoothstep(-bw - 0.6, -bw + 0.6, d) * v_border.a;
    \\    inner.rgb = mix(inner.rgb, v_border.rgb, border_a);
    \\    inner.a = max(inner.a, border_a);
    \\  }
    \\  vec4 fg = vec4(inner.rgb, inner.a * fill_a);
    \\  float out_a = fg.a + col.a * (1.0 - fg.a);
    \\  if (out_a < 0.002) discard;
    \\  vec3 out_rgb = (fg.rgb * fg.a + col.rgb * col.a * (1.0 - fg.a)) / out_a;
    \\  fragColor = vec4(out_rgb, out_a);
    \\}
    \\
;

const glyph_vert_src: [:0]const u8 =
    "#version 300 es\n" ++
    "layout(location = 0) in vec4 a_rect;\n" ++
    "layout(location = 1) in vec4 a_uv;\n" ++
    "layout(location = 2) in vec4 a_color;\n" ++
    "uniform vec2 u_viewport;\n" ++
    "out vec2 v_uv;\n" ++
    "out vec4 v_color;\n" ++
    "void main() {\n" ++
    quad_corner_glsl ++
    "  vec2 px = a_rect.xy + c * a_rect.zw;\n" ++
    "  vec2 ndc = vec2((px.x / u_viewport.x) * 2.0 - 1.0, 1.0 - (px.y / u_viewport.y) * 2.0);\n" ++
    "  gl_Position = vec4(ndc, 0.0, 1.0);\n" ++
    "  v_uv = mix(a_uv.xy, a_uv.zw, c);\n" ++
    "  v_color = a_color;\n" ++
    "}\n";

const glyph_frag_src: [:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 v_uv;
    \\in vec4 v_color;
    \\uniform sampler2D u_atlas;
    \\out vec4 fragColor;
    \\void main() {
    \\  float a = texture(u_atlas, v_uv).r * v_color.a;
    \\  if (a < 0.004) discard;
    \\  fragColor = vec4(v_color.rgb, a);
    \\}
    \\
;

const tex_frag_src: [:0]const u8 =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 v_uv;
    \\in vec4 v_color;
    \\uniform sampler2D u_atlas;
    \\out vec4 fragColor;
    \\void main() {
    \\  vec4 tex = texture(u_atlas, v_uv);
    \\  fragColor = vec4(tex.rgb * v_color.rgb, tex.a * v_color.a);
    \\}
    \\
;

const max_rects: usize = 8192;
const max_glyphs: usize = 16384;

fn compileShader(stype: c.GLenum, src: [:0]const u8) UiError!c.GLuint {
    const s = c.glCreateShader(stype);
    if (s == 0) return UiError.ShaderCompileFailed;
    errdefer c.glDeleteShader(s);

    const ptrs = [_][*c]const u8{src.ptr};
    c.glShaderSource(s, 1, &ptrs, null);
    c.glCompileShader(s);
    var ok: c.GLint = 0;
    c.glGetShaderiv(s, c.GL_COMPILE_STATUS, &ok);
    if (ok == 0) {
        var log_buf: [512]u8 = undefined;
        var len: c.GLsizei = 0;
        c.glGetShaderInfoLog(s, log_buf.len, &len, &log_buf);
        const msg = log_buf[0..@min(@as(usize, @intCast(@max(0, len))), log_buf.len)];
        std.log.err("studio ui shader compile failed: {s}", .{msg});
        return UiError.ShaderCompileFailed;
    }
    return s;
}

fn linkProgram(vsrc: [:0]const u8, fsrc: [:0]const u8) UiError!c.GLuint {
    const vs = try compileShader(c.GL_VERTEX_SHADER, vsrc);
    defer c.glDeleteShader(vs);
    const fs = try compileShader(c.GL_FRAGMENT_SHADER, fsrc);
    defer c.glDeleteShader(fs);

    const prog = c.glCreateProgram();
    if (prog == 0) return UiError.ProgramLinkFailed;
    errdefer c.glDeleteProgram(prog);
    c.glAttachShader(prog, vs);
    c.glAttachShader(prog, fs);
    c.glLinkProgram(prog);
    var ok: c.GLint = 0;
    c.glGetProgramiv(prog, c.GL_LINK_STATUS, &ok);
    if (ok == 0) return UiError.ProgramLinkFailed;
    return prog;
}

fn createInstancedVao(comptime T: type, count: usize, attrs: usize) struct { vao: c.GLuint, vbo: c.GLuint } {
    var vao: c.GLuint = 0;
    var vbo: c.GLuint = 0;
    c.glGenVertexArrays(1, &vao);
    c.glGenBuffers(1, &vbo);
    c.glBindVertexArray(vao);
    c.glBindBuffer(c.GL_ARRAY_BUFFER, vbo);
    c.glBufferData(c.GL_ARRAY_BUFFER, @intCast(count * @sizeOf(T)), null, c.GL_STREAM_DRAW);
    for (0..attrs) |loc| {
        c.glEnableVertexAttribArray(@intCast(loc));
        c.glVertexAttribPointer(@intCast(loc), 4, c.GL_FLOAT, c.GL_FALSE, @sizeOf(T), @ptrFromInt(loc * 16));
        c.glVertexAttribDivisor(@intCast(loc), 1);
    }
    return .{ .vao = vao, .vbo = vbo };
}

/// Self-drawn GPUI-style instanced SDF GLES 3.0 UI renderer + FreeType UTF-8 glyph batcher.
pub const GpuUi = struct {
    allocator: std.mem.Allocator,
    gl_ready: bool,
    rect_prog: c.GLuint = 0,
    rect_vao: c.GLuint = 0,
    rect_vbo: c.GLuint = 0,
    rect_u_vp: c.GLint = -1,
    rects: std.ArrayList(RectInstance) = .empty,

    glyph_prog: c.GLuint = 0,
    glyph_vao: c.GLuint = 0,
    glyph_vbo: c.GLuint = 0,
    glyph_u_vp: c.GLint = -1,
    glyph_u_atlas: c.GLint = -1,
    glyphs: std.ArrayList(GlyphInstance) = .empty,
    font: font_atlas.FontAtlas,

    tex_prog: c.GLuint = 0,
    tex_u_vp: c.GLint = -1,
    tex_u_atlas: c.GLint = -1,
    filmstrip_tex: c.GLuint = 0,
    has_filmstrip: bool = false,

    vp_w: f32 = 1280.0,
    vp_h: f32 = 720.0,
    draw_calls: u32 = 0,
    total_rects: usize = 0,
    total_glyphs: usize = 0,

    pub fn init(allocator: std.mem.Allocator) UiError!GpuUi {
        const rect_prog = try linkProgram(rect_vert_src, rect_frag_src);
        errdefer c.glDeleteProgram(rect_prog);
        const glyph_prog = try linkProgram(glyph_vert_src, glyph_frag_src);
        errdefer c.glDeleteProgram(glyph_prog);
        const tex_prog = try linkProgram(glyph_vert_src, tex_frag_src);
        errdefer c.glDeleteProgram(tex_prog);

        var font = try font_atlas.FontAtlas.init(allocator, true);
        errdefer font.deinit();

        const rv = createInstancedVao(RectInstance, max_rects, 5);
        const gv = createInstancedVao(GlyphInstance, max_glyphs, 3);
        var film_tex: c.GLuint = 0;
        c.glGenTextures(1, &film_tex);
        c.glBindTexture(c.GL_TEXTURE_2D, film_tex);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);

        return .{
            .allocator = allocator,
            .gl_ready = true,
            .rect_prog = rect_prog,
            .rect_vao = rv.vao,
            .rect_vbo = rv.vbo,
            .rect_u_vp = c.glGetUniformLocation(rect_prog, "u_viewport"),
            .glyph_prog = glyph_prog,
            .glyph_vao = gv.vao,
            .glyph_vbo = gv.vbo,
            .glyph_u_vp = c.glGetUniformLocation(glyph_prog, "u_viewport"),
            .glyph_u_atlas = c.glGetUniformLocation(glyph_prog, "u_atlas"),
            .font = font,
            .tex_prog = tex_prog,
            .tex_u_vp = c.glGetUniformLocation(tex_prog, "u_viewport"),
            .tex_u_atlas = c.glGetUniformLocation(tex_prog, "u_atlas"),
            .filmstrip_tex = film_tex,
        };
    }

    pub fn initHeadless(allocator: std.mem.Allocator) UiError!GpuUi {
        return .{
            .allocator = allocator,
            .gl_ready = false,
            .font = try font_atlas.FontAtlas.init(allocator, false),
        };
    }

    pub fn deinit(self: *GpuUi) void {
        self.rects.deinit(self.allocator);
        self.glyphs.deinit(self.allocator);
        self.font.deinit();
        if (!self.gl_ready) return;
        c.glDeleteVertexArrays(1, &self.rect_vao);
        c.glDeleteBuffers(1, &self.rect_vbo);
        c.glDeleteProgram(self.rect_prog);
        c.glDeleteVertexArrays(1, &self.glyph_vao);
        c.glDeleteBuffers(1, &self.glyph_vbo);
        c.glDeleteProgram(self.glyph_prog);
        c.glDeleteProgram(self.tex_prog);
        if (self.filmstrip_tex != 0) c.glDeleteTextures(1, &self.filmstrip_tex);
    }

    pub fn uploadFilmstrip(self: *GpuUi, width: u32, height: u32, pixels: []const u8) void {
        self.has_filmstrip = width > 0 and height > 0;
        if (!self.gl_ready or !self.has_filmstrip) return;
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, self.filmstrip_tex);
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, @intCast(width), @intCast(height), 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, pixels.ptr);
    }

    pub fn drawFilmstrip(self: *GpuUi, box: Rect, uv_start: f32, uv_end: f32, alpha: f32) void {
        if (!self.has_filmstrip) return;
        self.flushBatches();
        if (!self.gl_ready) return;
        const quad = GlyphInstance{
            .rect = .{ box.x, box.y, box.w, box.h },
            .uv = .{ std.math.clamp(uv_start, 0.0, 1.0), 0.0, std.math.clamp(uv_end, 0.0, 1.0), 1.0 },
            .color = .{ 1.0, 1.0, 1.0, alpha },
        };
        c.glUseProgram(self.tex_prog);
        c.glUniform2f(self.tex_u_vp, self.vp_w, self.vp_h);
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, self.filmstrip_tex);
        c.glUniform1i(self.tex_u_atlas, 0);
        c.glBindVertexArray(self.glyph_vao);
        c.glBindBuffer(c.GL_ARRAY_BUFFER, self.glyph_vbo);
        c.glBufferSubData(c.GL_ARRAY_BUFFER, 0, @sizeOf(GlyphInstance), &quad);
        c.glDrawArraysInstanced(c.GL_TRIANGLES, 0, 6, 1);
        self.draw_calls += 1;
    }

    pub fn beginFrame(self: *GpuUi, w: f32, h: f32) void {
        self.vp_w = w;
        self.vp_h = h;
        self.rects.clearRetainingCapacity();
        self.glyphs.clearRetainingCapacity();
        self.draw_calls = 0;
        self.total_rects = 0;
        self.total_glyphs = 0;
        if (!self.gl_ready) return;
        c.glViewport(0, 0, @intFromFloat(w), @intFromFloat(h));
        c.glDisable(c.GL_SCISSOR_TEST);
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_SRC_ALPHA, c.GL_ONE_MINUS_SRC_ALPHA);
        const bg = theme.palette.bg;
        c.glClearColor(bg[0], bg[1], bg[2], 1.0);
        c.glClear(c.GL_COLOR_BUFFER_BIT);
    }

    fn pushRect(self: *GpuUi, inst: RectInstance) void {
        if (self.rects.items.len >= max_rects) return;
        self.rects.append(self.allocator, inst) catch |err| {
            std.log.warn("gpu_ui: rect append failed: {s}", .{@errorName(err)});
        };
    }

    pub fn rect(self: *GpuUi, r: Rect, fill: Color, radius: f32, border: Color, border_w: f32, shadow_blur: f32) void {
        self.pushRect(.{
            .rect = .{ r.x, r.y, r.w, r.h },
            .fill = fill,
            .fill2 = fill,
            .border = border,
            .params = .{ radius, border_w, shadow_blur, @floatFromInt(@backingInt(FillMode.solid)) },
        });
    }

    pub fn gradientRect(self: *GpuUi, r: Rect, c0: Color, c1: Color, radius: f32, border: Color, border_w: f32) void {
        self.pushRect(.{
            .rect = .{ r.x, r.y, r.w, r.h },
            .fill = c0,
            .fill2 = c1,
            .border = border,
            .params = .{ radius, border_w, 0.0, @floatFromInt(@backingInt(FillMode.gradient)) },
        });
    }

    pub fn hsvSvBox(self: *GpuUi, r: Rect, hue_deg: f32, radius: f32) void {
        self.pushRect(.{
            .rect = .{ r.x, r.y, r.w, r.h },
            .fill = .{ hue_deg, 0, 0, 1 },
            .fill2 = .{ 0, 0, 0, 1 },
            .border = theme.palette.white_hairline,
            .params = .{ radius, 1.0, 0.0, @floatFromInt(@backingInt(FillMode.hsv_sv)) },
        });
    }

    pub fn hsvHueBar(self: *GpuUi, r: Rect) void {
        self.pushRect(.{
            .rect = .{ r.x, r.y, r.w, r.h },
            .fill = .{ 0, 0, 0, 1 },
            .fill2 = .{ 0, 0, 0, 1 },
            .border = theme.palette.white_hairline,
            .params = .{ r.h * 0.5, 1.0, 0.0, @floatFromInt(@backingInt(FillMode.hsv_hue)) },
        });
    }

    pub fn checkerRect(self: *GpuUi, r: Rect, radius: f32) void {
        self.pushRect(.{
            .rect = .{ r.x, r.y, r.w, r.h },
            .fill = theme.hex("141418", 1.0),
            .fill2 = theme.hex("1e1e24", 1.0),
            .border = theme.palette.white_hairline,
            .params = .{ radius, 1.0, 28.0, @floatFromInt(@backingInt(FillMode.checker)) },
        });
    }

    pub fn text(self: *GpuUi, x: f32, y_top: f32, px: u16, str: []const u8, color: Color) void {
        const view = std.unicode.Utf8View.init(str) catch return;
        var it = view.iterator();
        var pen_x = x;
        const baseline = y_top + @as(f32, @floatFromInt(px)) * 0.82;
        while (it.nextCodepoint()) |cp| {
            const g = self.font.getGlyph(cp, px);
            if (g.w > 0.0 and g.h > 0.0 and self.glyphs.items.len < max_glyphs) {
                self.glyphs.append(self.allocator, .{
                    .rect = .{ @round(pen_x + g.bearing_x), @round(baseline - g.bearing_y), g.w, g.h },
                    .uv = .{ g.u0, g.v0, g.u1, g.v1 },
                    .color = color,
                }) catch |err| {
                    std.log.warn("gpu_ui: glyph append failed: {s}", .{@errorName(err)});
                };
            }
            pen_x += g.advance;
        }
    }

    pub fn textCentered(self: *GpuUi, box: Rect, px: u16, str: []const u8, color: Color) void {
        const tw = self.font.measureWidth(str, px);
        const tx = @round(box.x + (box.w - tw) * 0.5);
        const ty = @round(box.y + (box.h - @as(f32, @floatFromInt(px))) * 0.5);
        self.text(tx, ty, px, str, color);
    }

    pub fn icon(self: *GpuUi, x: f32, y_top: f32, px: u16, cp: u21, color: Color) void {
        const g = self.font.getIconGlyph(cp, px);
        if (g.w <= 0.0 or g.h <= 0.0 or self.glyphs.items.len >= max_glyphs) return;
        const gx = @round(x + (@as(f32, @floatFromInt(px)) - g.w) * 0.5);
        const gy = @round(y_top + (@as(f32, @floatFromInt(px)) - g.h) * 0.5);
        self.glyphs.append(self.allocator, .{
            .rect = .{ gx, gy, g.w, g.h },
            .uv = .{ g.u0, g.v0, g.u1, g.v1 },
            .color = color,
        }) catch |err| {
            std.log.warn("gpu_ui: icon append failed: {s}", .{@errorName(err)});
        };
    }

    pub fn iconCentered(self: *GpuUi, box: Rect, px: u16, cp: u21, color: Color) void {
        const pf: f32 = @floatFromInt(px);
        self.icon(box.x + (box.w - pf) * 0.5, box.y + (box.h - pf) * 0.5, px, cp, color);
    }

    pub fn setScissor(self: *GpuUi, maybe_clip: ?Rect) void {
        self.flushBatches();
        if (!self.gl_ready) return;
        if (maybe_clip) |r| {
            const gl_y: c.GLint = @intFromFloat(@round(self.vp_h - (r.y + r.h)));
            c.glEnable(c.GL_SCISSOR_TEST);
            c.glScissor(
                @intFromFloat(@max(0.0, @round(r.x))),
                @max(0, gl_y),
                @intFromFloat(@max(0.0, @round(r.w))),
                @intFromFloat(@max(0.0, @round(r.h))),
            );
        } else {
            c.glDisable(c.GL_SCISSOR_TEST);
        }
    }

    pub fn flushBatches(self: *GpuUi) void {
        self.total_rects += self.rects.items.len;
        self.total_glyphs += self.glyphs.items.len;
        if (!self.gl_ready) {
            self.rects.clearRetainingCapacity();
            self.glyphs.clearRetainingCapacity();
            return;
        }

        c.glViewport(0, 0, @intFromFloat(self.vp_w), @intFromFloat(self.vp_h));
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_SRC_ALPHA, c.GL_ONE_MINUS_SRC_ALPHA);

        if (self.rects.items.len > 0) {
            c.glUseProgram(self.rect_prog);
            c.glUniform2f(self.rect_u_vp, self.vp_w, self.vp_h);
            c.glBindVertexArray(self.rect_vao);
            c.glBindBuffer(c.GL_ARRAY_BUFFER, self.rect_vbo);
            c.glBufferSubData(
                c.GL_ARRAY_BUFFER,
                0,
                @intCast(self.rects.items.len * @sizeOf(RectInstance)),
                self.rects.items.ptr,
            );
            c.glDrawArraysInstanced(c.GL_TRIANGLES, 0, 6, @intCast(self.rects.items.len));
            self.draw_calls += 1;
            self.rects.clearRetainingCapacity();
        }
        if (self.glyphs.items.len > 0) {
            c.glUseProgram(self.glyph_prog);
            c.glUniform2f(self.glyph_u_vp, self.vp_w, self.vp_h);
            c.glActiveTexture(c.GL_TEXTURE0);
            c.glBindTexture(c.GL_TEXTURE_2D, self.font.tex);
            c.glUniform1i(self.glyph_u_atlas, 0);
            c.glBindVertexArray(self.glyph_vao);
            c.glBindBuffer(c.GL_ARRAY_BUFFER, self.glyph_vbo);
            c.glBufferSubData(
                c.GL_ARRAY_BUFFER,
                0,
                @intCast(self.glyphs.items.len * @sizeOf(GlyphInstance)),
                self.glyphs.items.ptr,
            );
            c.glDrawArraysInstanced(c.GL_TRIANGLES, 0, 6, @intCast(self.glyphs.items.len));
            self.draw_calls += 1;
            self.glyphs.clearRetainingCapacity();
        }
    }

    /// Composite the live Screen Studio stage directly into `box` using the shared `ComposePipeline`.
    pub fn drawStage(
        self: *GpuUi,
        box: Rect,
        pipeline: *const engine.gl_compositor.ComposePipeline,
        proj: *const engine.project.Project,
        uniforms: *const engine.eval.FrameUniforms,
    ) void {
        self.flushBatches();
        if (!self.gl_ready) return;
        const gl_x: i32 = @intFromFloat(@round(box.x));
        const gl_y: i32 = @intFromFloat(@round(self.vp_h - (box.y + box.h)));
        const gl_w: u32 = @intFromFloat(@max(1.0, @round(box.w)));
        const gl_h: u32 = @intFromFloat(@max(1.0, @round(box.h)));

        c.glDisable(c.GL_BLEND);
        pipeline.draw(0, gl_x, gl_y, gl_w, gl_h, proj, uniforms);
        self.draw_calls += 1;
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_SRC_ALPHA, c.GL_ONE_MINUS_SRC_ALPHA);
        c.glViewport(0, 0, @intFromFloat(self.vp_w), @intFromFloat(self.vp_h));
    }
};

test "GpuUi headless batching emits SDF solid, gradient, HSV, and UTF-8 glyph instances cleanly" {
    var ui = try GpuUi.initHeadless(std.testing.allocator);
    defer ui.deinit();

    ui.beginFrame(1280, 720);
    ui.rect(.{ .x = 0, .y = 0, .w = 320, .h = 600 }, theme.palette.card, 8, theme.palette.border, 1, 0);
    ui.gradientRect(.{ .x = 12, .y = 12, .w = 40, .h = 24 }, theme.palette.violet, theme.palette.sky, 6, theme.palette.white_hairline, 1);
    ui.hsvSvBox(.{ .x = 12, .y = 48, .w = 240, .h = 110 }, 240.0, 6);
    ui.hsvHueBar(.{ .x = 12, .y = 166, .w = 240, .h = 12 });
    ui.checkerRect(.{ .x = 340, .y = 40, .w = 640, .h = 360 }, 10);
    ui.textCentered(.{ .x = 12, .y = 190, .w = 200, .h = 28 }, 13, "背景 摄像头", theme.palette.fg);

    try std.testing.expectEqual(@as(usize, 5), ui.rects.items.len);
    try std.testing.expect(ui.glyphs.items.len >= 4);
    ui.flushBatches();
    try std.testing.expectEqual(@as(usize, 5), ui.total_rects);
    try std.testing.expectEqual(@as(usize, 0), ui.rects.items.len);
}
