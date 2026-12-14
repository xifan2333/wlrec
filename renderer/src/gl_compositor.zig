const std = @import("std");
const c = @import("c");
const project = @import("project.zig");
const eval = @import("eval.zig");

pub const default_drm_device: [:0]const u8 = "/dev/dri/renderD128";
const drm_mod_invalid: u64 = 0x00ffffffffffffff;

pub fn resolveDrmDevice() []const u8 {
    if (c.getenv("WLREC_DRM_DEVICE")) |raw| {
        const val = std.mem.span(raw);
        if (val.len > 0) return val;
    }
    return default_drm_device;
}

pub const GlError = error{
    OutOfMemory,
    DrmOpenFailed,
    GbmInitFailed,
    EglInitFailed,
    ShaderCompileFailed,
    ProgramLinkFailed,
    FramebufferFailed,
    ZeroCopyUnavailable,
};

// Headless FBO vertex shader (row 0 = top in VA-API / video memory).
const vs_fbo_source: [:0]const u8 =
    \\#version 300 es
    \\out vec2 v_uv;
    \\void main() {
    \\  vec2 pos = vec2((gl_VertexID == 1) ? 3.0 : -1.0, (gl_VertexID == 2) ? 3.0 : -1.0);
    \\  gl_Position = vec4(pos, 0.0, 1.0);
    \\  v_uv = pos * 0.5 + 0.5;
    \\}
    \\
;

// Window surface vertex shader (OpenGL window origin = bottom-left, flip V so v_uv.y=0 at top).
const vs_window_source: [:0]const u8 =
    \\#version 300 es
    \\out vec2 v_uv;
    \\void main() {
    \\  vec2 pos = vec2((gl_VertexID == 1) ? 3.0 : -1.0, (gl_VertexID == 2) ? 3.0 : -1.0);
    \\  gl_Position = vec4(pos, 0.0, 1.0);
    \\  v_uv = vec2(pos.x * 0.5 + 0.5, 0.5 - pos.y * 0.5);
    \\}
    \\
;

const compose_frag_source: [:0]const u8 = @embedFile("compose_frag");

const VaFormatCandidate = struct {
    va_fourcc: c_int,
    sw_format: c_int,
};

const zero_copy_candidates = [_]VaFormatCandidate{
    .{ .va_fourcc = c.VA_FOURCC_ARGB, .sw_format = c.AV_PIX_FMT_BGRA },
    .{ .va_fourcc = c.VA_FOURCC_XRGB, .sw_format = c.AV_PIX_FMT_BGR0 },
    .{ .va_fourcc = c.VA_FOURCC_ABGR, .sw_format = c.AV_PIX_FMT_RGBA },
    .{ .va_fourcc = c.VA_FOURCC_XBGR, .sw_format = c.AV_PIX_FMT_RGB0 },
};

const UniformLocs = struct {
    resolution: c.GLint,
    bg_mode: c.GLint,
    bg_start: c.GLint,
    bg_end: c.GLint,
    bg_dir: c.GLint,
    bg_img_size: c.GLint,
    bg_blur: c.GLint,
    screen_rect: c.GLint,
    screen_style: c.GLint,
    zoom: c.GLint,
    cam_rect: c.GLint,
    cam_style: c.GLint,
    cursor: c.GLint,
    fx_count: c.GLint,
    fx_rect: c.GLint,
    fx_meta: c.GLint,
    has_overlay: c.GLint,
    screen_tex: c.GLint,
    cam_tex: c.GLint,
    bg_tex: c.GLint,
    overlay_tex: c.GLint,
};

pub const TextureSlot = struct {
    id: c.GLuint = 0,
    width: u32 = 0,
    height: u32 = 0,
    last_seq: u64 = 0,

    pub fn initDummy(transparent: bool) TextureSlot {
        var id: c.GLuint = 0;
        c.glGenTextures(1, &id);
        c.glBindTexture(c.GL_TEXTURE_2D, id);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_S, c.GL_CLAMP_TO_EDGE);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_WRAP_T, c.GL_CLAMP_TO_EDGE);
        const px = if (transparent) [_]u8{ 0, 0, 0, 0 } else [_]u8{ 0, 0, 0, 255 };
        c.glTexImage2D(c.GL_TEXTURE_2D, 0, c.GL_RGBA8, 1, 1, 0, c.GL_RGBA, c.GL_UNSIGNED_BYTE, &px);
        return .{ .id = id, .width = 1, .height = 1, .last_seq = 0 };
    }

    pub fn upload(self: *TextureSlot, unit: c.GLenum, width: u32, height: u32, pixels: []const u8, seq: u64) void {
        if (seq != 0 and seq == self.last_seq and self.width == width and self.height == height) return;
        c.glActiveTexture(unit);
        c.glBindTexture(c.GL_TEXTURE_2D, self.id);
        c.glPixelStorei(c.GL_UNPACK_ALIGNMENT, 1);
        if (self.width != width or self.height != height) {
            c.glTexImage2D(
                c.GL_TEXTURE_2D,
                0,
                c.GL_RGBA8,
                @intCast(width),
                @intCast(height),
                0,
                c.GL_RGBA,
                c.GL_UNSIGNED_BYTE,
                pixels.ptr,
            );
            self.width = width;
            self.height = height;
        } else {
            c.glTexSubImage2D(
                c.GL_TEXTURE_2D,
                0,
                0,
                0,
                @intCast(width),
                @intCast(height),
                c.GL_RGBA,
                c.GL_UNSIGNED_BYTE,
                pixels.ptr,
            );
        }
        self.last_seq = seq;
    }

    pub fn deinit(self: *TextureSlot) void {
        if (self.id != 0) {
            c.glDeleteTextures(1, &self.id);
            self.id = 0;
        }
    }
};

fn compileShader(shader_type: c.GLenum, source: [:0]const u8) GlError!c.GLuint {
    const shader = c.glCreateShader(shader_type);
    if (shader == 0) return GlError.ShaderCompileFailed;
    errdefer c.glDeleteShader(shader);

    const ptrs = [_][*c]const u8{source.ptr};
    c.glShaderSource(shader, 1, &ptrs, null);
    c.glCompileShader(shader);

    var ok: c.GLint = 0;
    c.glGetShaderiv(shader, c.GL_COMPILE_STATUS, &ok);
    if (ok == 0) {
        var log_buf: [512]u8 = undefined;
        var len: c.GLsizei = 0;
        c.glGetShaderInfoLog(shader, log_buf.len, &len, &log_buf);
        const msg = log_buf[0..@min(@as(usize, @intCast(@max(0, len))), log_buf.len)];
        std.log.err("gl shader compile failed: {s}", .{msg});
        return GlError.ShaderCompileFailed;
    }
    return shader;
}

fn queryUniformLocs(prog: c.GLuint) UniformLocs {
    return .{
        .resolution = c.glGetUniformLocation(prog, "u_resolution"),
        .bg_mode = c.glGetUniformLocation(prog, "u_bg_mode"),
        .bg_start = c.glGetUniformLocation(prog, "u_bg_start"),
        .bg_end = c.glGetUniformLocation(prog, "u_bg_end"),
        .bg_dir = c.glGetUniformLocation(prog, "u_bg_dir"),
        .bg_img_size = c.glGetUniformLocation(prog, "u_bg_img_size"),
        .bg_blur = c.glGetUniformLocation(prog, "u_bg_blur"),
        .screen_rect = c.glGetUniformLocation(prog, "u_screen_rect"),
        .screen_style = c.glGetUniformLocation(prog, "u_screen_style"),
        .zoom = c.glGetUniformLocation(prog, "u_zoom"),
        .cam_rect = c.glGetUniformLocation(prog, "u_cam_rect"),
        .cam_style = c.glGetUniformLocation(prog, "u_cam_style"),
        .cursor = c.glGetUniformLocation(prog, "u_cursor"),
        .fx_count = c.glGetUniformLocation(prog, "u_fx_count"),
        .fx_rect = c.glGetUniformLocation(prog, "u_fx_rect"),
        .fx_meta = c.glGetUniformLocation(prog, "u_fx_meta"),
        .has_overlay = c.glGetUniformLocation(prog, "u_has_overlay"),
        .screen_tex = c.glGetUniformLocation(prog, "u_screen_tex"),
        .cam_tex = c.glGetUniformLocation(prog, "u_cam_tex"),
        .bg_tex = c.glGetUniformLocation(prog, "u_bg_tex"),
        .overlay_tex = c.glGetUniformLocation(prog, "u_overlay_tex"),
    };
}

/// Pure GLES 3.0 Screen Studio shader pipeline reusable by both headless `GlCompositor`
/// and windowed SDL3 `wlrec-studio` without duplicating shader or uniform bindings.
pub const ComposePipeline = struct {
    program: c.GLuint,
    vao: c.GLuint,
    locs: UniformLocs,
    screen_tex: TextureSlot,
    cam_tex: TextureSlot,
    bg_tex: TextureSlot,
    overlay_tex: TextureSlot,
    has_bg_image: bool = false,
    has_overlay: bool = false,

    pub fn init(flip_y_for_window: bool) GlError!ComposePipeline {
        const vs = try compileShader(c.GL_VERTEX_SHADER, if (flip_y_for_window) vs_window_source else vs_fbo_source);
        defer c.glDeleteShader(vs);
        const fs = try compileShader(c.GL_FRAGMENT_SHADER, compose_frag_source);
        defer c.glDeleteShader(fs);

        const prog = c.glCreateProgram();
        if (prog == 0) return GlError.ProgramLinkFailed;
        errdefer c.glDeleteProgram(prog);
        c.glAttachShader(prog, vs);
        c.glAttachShader(prog, fs);
        c.glLinkProgram(prog);

        var linked: c.GLint = 0;
        c.glGetProgramiv(prog, c.GL_LINK_STATUS, &linked);
        if (linked == 0) return GlError.ProgramLinkFailed;

        var vao: c.GLuint = 0;
        c.glGenVertexArrays(1, &vao);

        return .{
            .program = prog,
            .vao = vao,
            .locs = queryUniformLocs(prog),
            .screen_tex = TextureSlot.initDummy(false),
            .cam_tex = TextureSlot.initDummy(false),
            .bg_tex = TextureSlot.initDummy(false),
            .overlay_tex = TextureSlot.initDummy(true),
        };
    }

    pub fn deinit(self: *ComposePipeline) void {
        self.screen_tex.deinit();
        self.cam_tex.deinit();
        self.bg_tex.deinit();
        self.overlay_tex.deinit();
        if (self.vao != 0) c.glDeleteVertexArrays(1, &self.vao);
        if (self.program != 0) c.glDeleteProgram(self.program);
        self.vao = 0;
        self.program = 0;
    }

    pub fn uploadScreen(self: *ComposePipeline, width: u32, height: u32, pixels: []const u8, seq: u64) void {
        self.screen_tex.upload(c.GL_TEXTURE0, width, height, pixels, seq);
    }

    pub fn uploadCamera(self: *ComposePipeline, width: u32, height: u32, pixels: []const u8, seq: u64) void {
        self.cam_tex.upload(c.GL_TEXTURE1, width, height, pixels, seq);
    }

    pub fn uploadBgImage(self: *ComposePipeline, width: u32, height: u32, pixels: []const u8, seq: u64) void {
        self.bg_tex.upload(c.GL_TEXTURE2, width, height, pixels, seq);
        self.has_bg_image = width > 0 and height > 0;
    }

    pub fn clearBgImage(self: *ComposePipeline) void {
        self.has_bg_image = false;
    }

    pub fn uploadOverlay(self: *ComposePipeline, width: u32, height: u32, pixels: []const u8, seq: u64) void {
        self.overlay_tex.upload(c.GL_TEXTURE3, width, height, pixels, seq);
        self.has_overlay = width > 0 and height > 0;
    }

    pub fn clearOverlay(self: *ComposePipeline) void {
        self.has_overlay = false;
    }

    fn bindTextures(self: *const ComposePipeline) void {
        c.glActiveTexture(c.GL_TEXTURE0);
        c.glBindTexture(c.GL_TEXTURE_2D, self.screen_tex.id);
        c.glActiveTexture(c.GL_TEXTURE1);
        c.glBindTexture(c.GL_TEXTURE_2D, self.cam_tex.id);
        c.glActiveTexture(c.GL_TEXTURE2);
        c.glBindTexture(c.GL_TEXTURE_2D, self.bg_tex.id);
        c.glActiveTexture(c.GL_TEXTURE3);
        c.glBindTexture(c.GL_TEXTURE_2D, self.overlay_tex.id);
        c.glUniform1i(self.locs.screen_tex, 0);
        c.glUniform1i(self.locs.cam_tex, 1);
        c.glUniform1i(self.locs.bg_tex, 2);
        c.glUniform1i(self.locs.overlay_tex, 3);
    }

    fn bindBackgroundUniforms(self: *const ComposePipeline, bg: project.BackgroundSpec, width: u32, height: u32) void {
        const mode_i: c.GLint = switch (bg.mode) {
            .gradient => 0,
            .solid => 1,
            .image => 2,
            .none => 3,
        };
        const rad = (bg.angle_deg - 90.0) * (std.math.pi / 180.0);
        c.glUniform2f(self.locs.resolution, @floatFromInt(width), @floatFromInt(height));
        c.glUniform1i(self.locs.bg_mode, mode_i);
        c.glUniform3f(self.locs.bg_start, bg.color_start.r, bg.color_start.g, bg.color_start.b);
        c.glUniform3f(self.locs.bg_end, bg.color_end.r, bg.color_end.g, bg.color_end.b);
        c.glUniform2f(self.locs.bg_dir, @cos(rad), @sin(rad));
        if (self.has_bg_image) {
            c.glUniform2f(self.locs.bg_img_size, @floatFromInt(self.bg_tex.width), @floatFromInt(self.bg_tex.height));
        } else {
            c.glUniform2f(self.locs.bg_img_size, 0.0, 0.0);
        }
        c.glUniform1f(self.locs.bg_blur, bg.blur_px);
    }

    fn bindFxUniforms(self: *const ComposePipeline, uniforms: *const eval.FrameUniforms) void {
        const count = @min(uniforms.gpu_fx_count, eval.max_gpu_fx);
        c.glUniform1i(self.locs.fx_count, @intCast(count));
        if (count == 0) return;

        var rects: [eval.max_gpu_fx * 4]f32 = @splat(0.0);
        var metas: [eval.max_gpu_fx * 4]f32 = @splat(0.0);
        for (0..count) |i| {
            @memcpy(rects[i * 4 ..][0..4], &uniforms.gpu_fx[i].rect);
            @memcpy(metas[i * 4 ..][0..4], &uniforms.gpu_fx[i].meta);
        }
        c.glUniform4fv(self.locs.fx_rect, @intCast(count), &rects[0]);
        c.glUniform4fv(self.locs.fx_meta, @intCast(count), &metas[0]);
    }

    pub fn draw(
        self: *const ComposePipeline,
        fbo: c.GLuint,
        vp_x: i32,
        vp_y: i32,
        vp_w: u32,
        vp_h: u32,
        proj: *const project.Project,
        uniforms: *const eval.FrameUniforms,
    ) void {
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, fbo);
        c.glViewport(vp_x, vp_y, @intCast(vp_w), @intCast(vp_h));
        c.glUseProgram(self.program);
        c.glBindVertexArray(self.vao);

        self.bindTextures();
        self.bindBackgroundUniforms(proj.background, vp_w, vp_h);

        c.glUniform4fv(self.locs.screen_rect, 1, &uniforms.screen_rect[0]);
        c.glUniform4f(
            self.locs.screen_style,
            proj.frame.radius,
            proj.frame.shadow,
            uniforms.screen_alpha,
            uniforms.tilt_rad,
        );
        c.glUniform3fv(self.locs.zoom, 1, &uniforms.zoom[0]);

        c.glUniform4fv(self.locs.cam_rect, 1, &uniforms.cam_rect[0]);
        c.glUniform4f(
            self.locs.cam_style,
            uniforms.cam_radius,
            uniforms.cam_alpha,
            if (proj.camera.mirror) 1.0 else 0.0,
            uniforms.cam_aspect,
        );
        c.glUniform4fv(self.locs.cursor, 1, &uniforms.cursor[0]);
        self.bindFxUniforms(uniforms);
        c.glUniform1f(self.locs.has_overlay, if (self.has_overlay) 1.0 else 0.0);

        c.glDrawArrays(c.GL_TRIANGLES, 0, 3);
    }
};

/// Exclusive OwningHandle for a VAAPI RGB32 surface bound directly as a GLES3 FBO via DMA-BUF EGLImage.
pub const VaapiRenderTarget = struct {
    va_display: c.VADisplay,
    egl_display: c.EGLDisplay,
    destroy_image_fn: c.PFNEGLDESTROYIMAGEKHRPROC,
    surface_id: c.VASurfaceID,
    sw_format: c_int,
    egl_image: c.EGLImageKHR,
    fbo: c.GLuint,
    tex: c.GLuint,
    fds: [4]std.posix.fd_t = @splat(-1),
    num_objects: u32 = 0,
    width: u32,
    height: u32,

    pub fn deinit(self: *VaapiRenderTarget) void {
        if (self.fbo != 0) {
            c.glDeleteFramebuffers(1, &self.fbo);
            self.fbo = 0;
        }
        if (self.tex != 0) {
            c.glDeleteTextures(1, &self.tex);
            self.tex = 0;
        }
        if (self.egl_image != null) {
            if (self.destroy_image_fn) |destroy_fn| {
                _ = destroy_fn(self.egl_display, self.egl_image);
            }
            self.egl_image = null;
        }
        for (0..self.num_objects) |i| {
            if (self.fds[i] >= 0) {
                _ = c.close(self.fds[i]);
                self.fds[i] = -1;
            }
        }
        self.num_objects = 0;
        if (self.surface_id != c.VA_INVALID_ID) {
            var s = self.surface_id;
            _ = c.vaDestroySurfaces(self.va_display, &s, 1);
            self.surface_id = c.VA_INVALID_ID;
        }
    }
};

/// Exclusive OwningHandle for a standard GLES3 RGBA8 FBO with CPU `glReadPixels` readback.
pub const SwRenderTarget = struct {
    fbo: c.GLuint,
    tex: c.GLuint,
    width: u32,
    height: u32,

    pub fn init(width: u32, height: u32) GlError!SwRenderTarget {
        var fbo: c.GLuint = 0;
        var tex: c.GLuint = 0;
        c.glGenFramebuffers(1, &fbo);
        errdefer c.glDeleteFramebuffers(1, &fbo);
        c.glGenTextures(1, &tex);
        errdefer c.glDeleteTextures(1, &tex);

        c.glBindTexture(c.GL_TEXTURE_2D, tex);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MIN_FILTER, c.GL_LINEAR);
        c.glTexParameteri(c.GL_TEXTURE_2D, c.GL_TEXTURE_MAG_FILTER, c.GL_LINEAR);
        c.glTexImage2D(
            c.GL_TEXTURE_2D,
            0,
            c.GL_RGBA8,
            @intCast(width),
            @intCast(height),
            0,
            c.GL_RGBA,
            c.GL_UNSIGNED_BYTE,
            null,
        );

        c.glBindFramebuffer(c.GL_FRAMEBUFFER, fbo);
        c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, tex, 0);
        if (c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER) != c.GL_FRAMEBUFFER_COMPLETE) {
            return GlError.FramebufferFailed;
        }
        return .{ .fbo = fbo, .tex = tex, .width = width, .height = height };
    }

    pub fn readRgba(self: *const SwRenderTarget, dst: []u8) void {
        c.glBindFramebuffer(c.GL_FRAMEBUFFER, self.fbo);
        c.glPixelStorei(c.GL_PACK_ALIGNMENT, 1);
        c.glReadPixels(0, 0, @intCast(self.width), @intCast(self.height), c.GL_RGBA, c.GL_UNSIGNED_BYTE, dst.ptr);
    }

    pub fn deinit(self: *SwRenderTarget) void {
        if (self.fbo != 0) c.glDeleteFramebuffers(1, &self.fbo);
        if (self.tex != 0) c.glDeleteTextures(1, &self.tex);
        self.fbo = 0;
        self.tex = 0;
    }
};

fn closeDescFds(desc: *const c.VADRMPRIMESurfaceDescriptor) void {
    const count = @min(@as(usize, desc.num_objects), 4);
    for (0..count) |i| {
        if (desc.objects[i].fd >= 0) _ = c.close(desc.objects[i].fd);
    }
}

/// Headless GBM + EGL + OpenGL ES 3.0 compositor executing the shared `ComposePipeline`.
pub const GlCompositor = struct {
    drm_fd: std.posix.fd_t,
    gbm: *c.gbm_device,
    egl_display: c.EGLDisplay,
    egl_context: c.EGLContext,
    pipeline: ComposePipeline,

    pub fn init(allocator: std.mem.Allocator, device_path: ?[]const u8) GlError!GlCompositor {
        const path = device_path orelse resolveDrmDevice();
        const path_z = allocator.dupeSentinel(u8, path, 0) catch return GlError.OutOfMemory;
        defer allocator.free(path_z);

        var drm_fd = c.open(path_z.ptr, c.O_RDWR | c.O_CLOEXEC);
        if (drm_fd < 0) return GlError.DrmOpenFailed;
        errdefer if (drm_fd >= 0) {
            _ = c.close(drm_fd);
        };

        const gbm = c.gbm_create_device(drm_fd) orelse return GlError.GbmInitFailed;
        errdefer c.gbm_device_destroy(gbm);

        const dpy = c.eglGetPlatformDisplay(c.EGL_PLATFORM_GBM_KHR, gbm, null);
        if (dpy == null or c.eglInitialize(dpy, null, null) == c.EGL_FALSE) return GlError.EglInitFailed;
        errdefer _ = c.eglTerminate(dpy);

        if (c.eglBindAPI(c.EGL_OPENGL_ES_API) == c.EGL_FALSE) return GlError.EglInitFailed;

        const cfg_attrs = [_]c.EGLint{ c.EGL_RENDERABLE_TYPE, c.EGL_OPENGL_ES3_BIT, c.EGL_NONE };
        var cfg: c.EGLConfig = null;
        var ncfg: c.EGLint = 0;
        if (c.eglChooseConfig(dpy, &cfg_attrs, &cfg, 1, &ncfg) == c.EGL_FALSE or ncfg == 0) {
            return GlError.EglInitFailed;
        }
        const ctx_attrs = [_]c.EGLint{
            c.EGL_CONTEXT_MAJOR_VERSION, 3,
            c.EGL_CONTEXT_MINOR_VERSION, 0,
            c.EGL_NONE,
        };
        const ctx = c.eglCreateContext(dpy, cfg, null, &ctx_attrs);
        if (ctx == null) return GlError.EglInitFailed;
        errdefer _ = c.eglDestroyContext(dpy, ctx);

        if (c.eglMakeCurrent(dpy, null, null, ctx) == c.EGL_FALSE) return GlError.EglInitFailed;

        var pipeline = try ComposePipeline.init(false);
        errdefer pipeline.deinit();

        const owned_fd = drm_fd;
        drm_fd = -1;
        return .{
            .drm_fd = owned_fd,
            .gbm = gbm,
            .egl_display = dpy,
            .egl_context = ctx,
            .pipeline = pipeline,
        };
    }

    pub fn deinit(self: *GlCompositor) void {
        self.pipeline.deinit();
        _ = c.eglMakeCurrent(self.egl_display, null, null, null);
        _ = c.eglDestroyContext(self.egl_display, self.egl_context);
        _ = c.eglTerminate(self.egl_display);
        c.gbm_device_destroy(self.gbm);
        if (self.drm_fd >= 0) _ = c.close(self.drm_fd);
    }

    fn tryBuildVaapiTarget(
        self: *GlCompositor,
        va_dpy: c.VADisplay,
        width: u32,
        height: u32,
        cand: VaFormatCandidate,
        create_img_fn: *const fn (c.EGLDisplay, c.EGLContext, c.EGLenum, c.EGLClientBuffer, [*c]const c.EGLint) callconv(.c) c.EGLImageKHR,
        destroy_img_fn: c.PFNEGLDESTROYIMAGEKHRPROC,
        tex_img_fn: *const fn (c.GLenum, c.GLeglImageOES) callconv(.c) void,
    ) GlError!VaapiRenderTarget {
        var attribs: [2]c.VASurfaceAttrib = std.mem.zeroes([2]c.VASurfaceAttrib);
        attribs[0].type = c.VASurfaceAttribPixelFormat;
        attribs[0].flags = c.VA_SURFACE_ATTRIB_SETTABLE;
        attribs[0].value.type = c.VAGenericValueTypeInteger;
        attribs[0].value.value.i = cand.va_fourcc;
        attribs[1].type = c.VASurfaceAttribUsageHint;
        attribs[1].flags = c.VA_SURFACE_ATTRIB_SETTABLE;
        attribs[1].value.type = c.VAGenericValueTypeInteger;
        attribs[1].value.value.i = c.VA_SURFACE_ATTRIB_USAGE_HINT_ENCODER;

        var surf: c.VASurfaceID = c.VA_INVALID_ID;
        if (c.vaCreateSurfaces(va_dpy, c.VA_RT_FORMAT_RGB32, width, height, &surf, 1, &attribs[0], 2) != c.VA_STATUS_SUCCESS) {
            return GlError.ZeroCopyUnavailable;
        }
        errdefer _ = c.vaDestroySurfaces(va_dpy, &surf, 1);

        var desc: c.VADRMPRIMESurfaceDescriptor = std.mem.zeroes(c.VADRMPRIMESurfaceDescriptor);
        if (c.vaExportSurfaceHandle(
            va_dpy,
            surf,
            c.VA_SURFACE_ATTRIB_MEM_TYPE_DRM_PRIME_2,
            c.VA_EXPORT_SURFACE_READ_WRITE | c.VA_EXPORT_SURFACE_COMPOSED_LAYERS,
            &desc,
        ) != c.VA_STATUS_SUCCESS) {
            return GlError.ZeroCopyUnavailable;
        }
        errdefer closeDescFds(&desc);

        if (desc.num_layers == 0 or desc.num_objects == 0 or desc.num_objects > 4) {
            return GlError.ZeroCopyUnavailable;
        }

        const obj_idx = desc.layers[0].object_index[0];
        const mod = desc.objects[obj_idx].drm_format_modifier;
        var ia: [20]c.EGLint = undefined;
        var n: usize = 0;
        ia[n] = c.EGL_WIDTH;
        ia[n + 1] = @intCast(width);
        n += 2;
        ia[n] = c.EGL_HEIGHT;
        ia[n + 1] = @intCast(height);
        n += 2;
        ia[n] = c.EGL_LINUX_DRM_FOURCC_EXT;
        ia[n + 1] = @bitCast(desc.layers[0].drm_format);
        n += 2;
        ia[n] = c.EGL_DMA_BUF_PLANE0_FD_EXT;
        ia[n + 1] = desc.objects[obj_idx].fd;
        n += 2;
        ia[n] = c.EGL_DMA_BUF_PLANE0_OFFSET_EXT;
        ia[n + 1] = @intCast(desc.layers[0].offset[0]);
        n += 2;
        ia[n] = c.EGL_DMA_BUF_PLANE0_PITCH_EXT;
        ia[n + 1] = @intCast(desc.layers[0].pitch[0]);
        n += 2;
        if (mod != drm_mod_invalid) {
            ia[n] = c.EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT;
            ia[n + 1] = @bitCast(@as(u32, @truncate(mod)));
            n += 2;
            ia[n] = c.EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT;
            ia[n + 1] = @bitCast(@as(u32, @truncate(mod >> 32)));
            n += 2;
        }
        ia[n] = c.EGL_NONE;

        const img = create_img_fn(self.egl_display, null, c.EGL_LINUX_DMA_BUF_EXT, null, &ia[0]);
        if (img == null) return GlError.ZeroCopyUnavailable;
        errdefer if (destroy_img_fn) |dfn| {
            _ = dfn(self.egl_display, img);
        };

        var fbo: c.GLuint = 0;
        var tex: c.GLuint = 0;
        c.glGenFramebuffers(1, &fbo);
        errdefer c.glDeleteFramebuffers(1, &fbo);
        c.glGenTextures(1, &tex);
        errdefer c.glDeleteTextures(1, &tex);

        c.glBindFramebuffer(c.GL_FRAMEBUFFER, fbo);
        c.glBindTexture(c.GL_TEXTURE_2D, tex);
        tex_img_fn(c.GL_TEXTURE_2D, img);
        c.glFramebufferTexture2D(c.GL_FRAMEBUFFER, c.GL_COLOR_ATTACHMENT0, c.GL_TEXTURE_2D, tex, 0);
        if (c.glCheckFramebufferStatus(c.GL_FRAMEBUFFER) != c.GL_FRAMEBUFFER_COMPLETE) {
            return GlError.FramebufferFailed;
        }

        var target = VaapiRenderTarget{
            .va_display = va_dpy,
            .egl_display = self.egl_display,
            .destroy_image_fn = destroy_img_fn,
            .surface_id = surf,
            .sw_format = cand.sw_format,
            .egl_image = img,
            .fbo = fbo,
            .tex = tex,
            .num_objects = desc.num_objects,
            .width = width,
            .height = height,
        };
        for (0..desc.num_objects) |i| {
            target.fds[i] = desc.objects[i].fd;
        }
        return target;
    }

    /// Negotiate a zero-copy VAAPI RGB32 surface bound directly as a GLES3 FBO color attachment.
    pub fn createVaapiTarget(self: *GlCompositor, va_dpy: c.VADisplay, width: u32, height: u32) GlError!VaapiRenderTarget {
        const create_raw = c.eglGetProcAddress("eglCreateImageKHR") orelse return GlError.ZeroCopyUnavailable;
        const destroy_raw = c.eglGetProcAddress("eglDestroyImageKHR") orelse return GlError.ZeroCopyUnavailable;
        const tex_raw = c.eglGetProcAddress("glEGLImageTargetTexture2DOES") orelse return GlError.ZeroCopyUnavailable;

        const create_fn: *const fn (c.EGLDisplay, c.EGLContext, c.EGLenum, c.EGLClientBuffer, [*c]const c.EGLint) callconv(.c) c.EGLImageKHR = @ptrCast(create_raw);
        const destroy_fn: c.PFNEGLDESTROYIMAGEKHRPROC = @ptrCast(destroy_raw);
        const tex_fn: *const fn (c.GLenum, c.GLeglImageOES) callconv(.c) void = @ptrCast(tex_raw);

        for (zero_copy_candidates) |cand| {
            if (self.tryBuildVaapiTarget(va_dpy, width, height, cand, create_fn, destroy_fn, tex_fn)) |target| {
                return target;
            } else |err| {
                std.log.debug("wlrec-render: zero-copy candidate skipped: {s}", .{@errorName(err)});
            }
        }
        return GlError.ZeroCopyUnavailable;
    }

    pub fn uploadScreen(self: *GlCompositor, width: u32, height: u32, pixels: []const u8, seq: u64) void {
        self.pipeline.uploadScreen(width, height, pixels, seq);
    }

    pub fn uploadCamera(self: *GlCompositor, width: u32, height: u32, pixels: []const u8, seq: u64) void {
        self.pipeline.uploadCamera(width, height, pixels, seq);
    }

    pub fn uploadBgImage(self: *GlCompositor, width: u32, height: u32, pixels: []const u8, seq: u64) void {
        self.pipeline.uploadBgImage(width, height, pixels, seq);
    }

    pub fn uploadOverlay(self: *GlCompositor, width: u32, height: u32, pixels: []const u8, seq: u64) void {
        self.pipeline.uploadOverlay(width, height, pixels, seq);
    }

    pub fn clearOverlay(self: *GlCompositor) void {
        self.pipeline.clearOverlay();
    }

    /// Draw one composited frame into `fbo` and wait for GPU completion before VAAPI/readback handoff.
    pub fn renderToFbo(
        self: *GlCompositor,
        fbo: c.GLuint,
        width: u32,
        height: u32,
        proj: *const project.Project,
        uniforms: *const eval.FrameUniforms,
    ) void {
        self.pipeline.draw(fbo, 0, 0, width, height, proj, uniforms);
        c.glFinish();
    }
};

test "GlCompositor structural checks and upgraded compose.frag embedding" {
    try std.testing.expect(@sizeOf(GlCompositor) > 0);
    try std.testing.expect(@sizeOf(ComposePipeline) > 0);
    try std.testing.expect(std.mem.indexOf(u8, compose_frag_source, "uniform vec4 u_fx_rect[8];") != null);
    try std.testing.expect(std.mem.indexOf(u8, compose_frag_source, "sdArrowPointer") != null);
    try std.testing.expect(resolveDrmDevice().len > 0);
}
