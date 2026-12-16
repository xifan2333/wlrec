//! Generic per-layer GLES3 alpha-over compositor (`shaders/layer.frag`).
//! Renders arbitrary numbers of solid, gradient, video, image, and text layers
//! bottom-to-top in track Z-order without hardcoding screen/camera slots.

const std = @import("std");
const c = @import("c");
const project = @import("project.zig");
const draft = @import("draft.zig");
const gl_compositor = @import("gl_compositor.zig");

const layer_frag_source: [:0]const u8 = @embedFile("layer_frag");

fn vertexShaderSource(comptime flip_y: bool) [:0]const u8 {
    return "#version 300 es\n" ++
        "out vec2 v_uv;\n" ++
        "void main() {\n" ++
        "  vec2 pos = vec2((gl_VertexID == 1) ? 3.0 : -1.0, (gl_VertexID == 2) ? 3.0 : -1.0);\n" ++
        "  gl_Position = vec4(pos, 0.0, 1.0);\n" ++
        (if (flip_y)
            "  v_uv = vec2(pos.x * 0.5 + 0.5, 0.5 - pos.y * 0.5);\n"
        else
            "  v_uv = pos * 0.5 + 0.5;\n") ++
        "}\n";
}

const LayerUniforms = struct {
    resolution: c.GLint,
    mode: c.GLint,
    rect: c.GLint,
    style: c.GLint,
    color0: c.GLint,
    color1: c.GLint,
    grad_dir: c.GLint,
    tex: c.GLint,
};

fn compileShader(shader_type: c.GLenum, src: [:0]const u8) gl_compositor.GlError!c.GLuint {
    const sh = c.glCreateShader(shader_type);
    if (sh == 0) return gl_compositor.GlError.ShaderCompileFailed;
    errdefer c.glDeleteShader(sh);
    const ptrs = [_][*c]const u8{src.ptr};
    c.glShaderSource(sh, 1, &ptrs, null);
    c.glCompileShader(sh);
    var ok: c.GLint = 0;
    c.glGetShaderiv(sh, c.GL_COMPILE_STATUS, &ok);
    if (ok == 0) return gl_compositor.GlError.ShaderCompileFailed;
    return sh;
}

pub const LayerCompositor = struct {
    program: c.GLuint,
    vao: c.GLuint,
    locs: LayerUniforms,

    pub fn init(comptime flip_y: bool) gl_compositor.GlError!LayerCompositor {
        const vs = try compileShader(c.GL_VERTEX_SHADER, vertexShaderSource(flip_y));
        defer c.glDeleteShader(vs);
        const fs = try compileShader(c.GL_FRAGMENT_SHADER, layer_frag_source);
        defer c.glDeleteShader(fs);

        const prog = c.glCreateProgram();
        if (prog == 0) return gl_compositor.GlError.ProgramLinkFailed;
        errdefer c.glDeleteProgram(prog);
        c.glAttachShader(prog, vs);
        c.glAttachShader(prog, fs);
        c.glLinkProgram(prog);

        var ok: c.GLint = 0;
        c.glGetProgramiv(prog, c.GL_LINK_STATUS, &ok);
        if (ok == 0) return gl_compositor.GlError.ProgramLinkFailed;

        var vao: c.GLuint = 0;
        c.glGenVertexArrays(1, &vao);
        return .{
            .program = prog,
            .vao = vao,
            .locs = .{
                .resolution = c.glGetUniformLocation(prog, "u_resolution"),
                .mode = c.glGetUniformLocation(prog, "u_mode"),
                .rect = c.glGetUniformLocation(prog, "u_rect"),
                .style = c.glGetUniformLocation(prog, "u_style"),
                .color0 = c.glGetUniformLocation(prog, "u_color0"),
                .color1 = c.glGetUniformLocation(prog, "u_color1"),
                .grad_dir = c.glGetUniformLocation(prog, "u_grad_dir"),
                .tex = c.glGetUniformLocation(prog, "u_tex"),
            },
        };
    }

    pub fn deinit(self: *LayerCompositor) void {
        if (self.vao != 0) c.glDeleteVertexArrays(1, &self.vao);
        if (self.program != 0) c.glDeleteProgram(self.program);
        self.vao = 0;
        self.program = 0;
    }

    pub fn beginOverlay(self: *const LayerCompositor, fbo: c.GLuint, vp_x: i32, vp_y: i32, vp_w: u32, vp_h: u32) void {
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, fbo);
        c.glViewport(vp_x, vp_y, @intCast(vp_w), @intCast(vp_h));
        c.glEnable(c.GL_BLEND);
        c.glBlendFunc(c.GL_SRC_ALPHA, c.GL_ONE_MINUS_SRC_ALPHA);
        c.glUseProgram(self.program);
        c.glBindVertexArray(self.vao);
        c.glUniform2f(self.locs.resolution, @floatFromInt(vp_w), @floatFromInt(vp_h));
    }

    pub fn beginFrame(self: *const LayerCompositor, fbo: c.GLuint, vp_x: i32, vp_y: i32, vp_w: u32, vp_h: u32) void {
        self.beginOverlay(fbo, vp_x, vp_y, vp_w, vp_h);
        c.glClearColor(0.0, 0.0, 0.0, 1.0);
        c.glClear(c.GL_COLOR_BUFFER_BIT);
    }

    pub fn drawColorLayer(self: *const LayerCompositor, layer: draft.Draft.ActiveLayer, cm: draft.ColorMaterial) void {
        const c0 = project.RgbColor.parseHex(&cm.color_start) catch project.RgbColor{ .r = 0.06, .g = 0.09, .b = 0.16 };
        const c1 = project.RgbColor.parseHex(&cm.color_end) catch c0;
        const rad = (cm.angle_deg - 90.0) * (std.math.pi / 180.0);
        c.glUniform1i(self.locs.mode, if (cm.kind == .solid) 0 else 1);
        c.glUniform4fv(self.locs.rect, 1, &layer.rect[0]);
        c.glUniform4f(self.locs.style, layer.radius, layer.alpha, 0.0, 1.0);
        c.glUniform3f(self.locs.color0, c0.r, c0.g, c0.b);
        c.glUniform3f(self.locs.color1, c1.r, c1.g, c1.b);
        c.glUniform2f(self.locs.grad_dir, @cos(rad), @sin(rad));
        c.glDrawArrays(c.GL_TRIANGLES, 0, 3);
    }

    pub fn drawTextureLayer(self: *const LayerCompositor, layer: draft.Draft.ActiveLayer, tex_id: c.GLuint, src_aspect: f32) void {
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, tex_id);
        c.glUniform1i(self.locs.tex, 0);
        c.glUniform1i(self.locs.mode, 2);
        c.glUniform4fv(self.locs.rect, 1, &layer.rect[0]);
        c.glUniform4f(self.locs.style, layer.radius, layer.alpha, if (layer.mirror) 1.0 else 0.0, src_aspect);
        c.glDrawArrays(c.GL_TRIANGLES, 0, 3);
    }
};
