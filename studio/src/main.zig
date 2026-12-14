const std = @import("std");
pub const c = @import("c");
pub const engine = @import("engine");
pub const theme = @import("theme.zig");
pub const layout = @import("layout.zig");
pub const font_atlas = @import("font_atlas.zig");
pub const icons = @import("icons.zig");
pub const document = @import("document.zig");
pub const media_engine = @import("media_engine.zig");
pub const gpu_ui = @import("gpu_ui.zig");
pub const widgets = @import("widgets.zig");
pub const inspector = @import("inspector.zig");
pub const timeline = @import("timeline.zig");
pub const canvas_overlay = @import("canvas_overlay.zig");
pub const shell_ui = @import("shell_ui.zig");

pub const CliError = error{
    MissingProjectPath,
    UnknownOption,
};

pub const ParsedCli = union(enum) {
    help,
    open: []const u8,
};

pub fn parseArgs(args: []const []const u8) CliError!ParsedCli {
    if (args.len <= 1) return .help;
    var project_path: ?[]const u8 = null;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) return .help;
        if (std.mem.startsWith(u8, arg, "-") or project_path != null) return CliError.UnknownOption;
        project_path = arg;
    }
    return .{ .open = project_path orelse return CliError.MissingProjectPath };
}

fn printUsage(writer: anytype) !void {
    try writer.writeAll(
        \\wlrec-studio - Native GPU Screen Studio workstation (SDL3 + GLES 3.0 + FreeType)
        \\
        \\Usage:
        \\  wlrec-studio <project.json>
        \\
        \\Shortcuts:
        \\  Space          Play / Pause
        \\  Left / Right   Step frame
        \\  Ctrl+S         Save project.json
        \\  Esc            Clear selection / close modal
        \\
    );
}

fn readWholeFile(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) ![]u8 {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);

    const fd = c.open(path_z.ptr, c.O_RDONLY | c.O_CLOEXEC);
    if (fd < 0) return error.FileOpenFailed;
    defer _ = c.close(fd);

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    var chunk: [8192]u8 = undefined;
    while (true) {
        const n = c.read(fd, &chunk[0], chunk.len);
        if (n < 0) return error.FileReadFailed;
        if (n == 0) break;
        const count: usize = @intCast(n);
        if (buf.items.len + count > max_bytes) return error.FileTooLarge;
        try buf.appendSlice(allocator, chunk[0..count]);
    }
    return buf.toOwnedSlice(allocator);
}

fn saveProjectFile(allocator: std.mem.Allocator, path: []const u8, proj: *const engine.project.Project) !void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try engine.project.writeProjectJson(&out.writer, proj);

    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const tmp_z = try std.fmt.allocPrintSentinel(allocator, "{s}.tmp", .{path}, 0);
    defer allocator.free(tmp_z);

    const fd = c.open(tmp_z.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_CLOEXEC, @as(c_uint, 0o644));
    if (fd < 0) return error.FileSaveFailed;
    errdefer _ = c.unlink(tmp_z.ptr);
    {
        defer _ = c.close(fd);
        const data = out.written();
        var written: usize = 0;
        while (written < data.len) {
            const n = c.write(fd, data[written..].ptr, data.len - written);
            if (n <= 0) return error.FileSaveFailed;
            written += @intCast(n);
        }
    }
    if (c.rename(tmp_z.ptr, path_z.ptr) != 0) return error.FileSaveFailed;
}

const SdlWindow = struct {
    window: *c.SDL_Window,
    gl_ctx: c.SDL_GLContext,

    fn init() !SdlWindow {
        if (!c.SDL_Init(c.SDL_INIT_VIDEO)) return error.SdlInitFailed;
        errdefer c.SDL_Quit();

        _ = c.SDL_GL_SetAttribute(c.SDL_GL_CONTEXT_PROFILE_MASK, c.SDL_GL_CONTEXT_PROFILE_ES);
        _ = c.SDL_GL_SetAttribute(c.SDL_GL_CONTEXT_MAJOR_VERSION, 3);
        _ = c.SDL_GL_SetAttribute(c.SDL_GL_CONTEXT_MINOR_VERSION, 0);
        _ = c.SDL_GL_SetAttribute(c.SDL_GL_DOUBLEBUFFER, 1);

        const flags = c.SDL_WINDOW_OPENGL | c.SDL_WINDOW_RESIZABLE | c.SDL_WINDOW_HIGH_PIXEL_DENSITY;
        const win = c.SDL_CreateWindow("wlrec studio", 1280, 720, flags) orelse return error.WindowCreateFailed;
        errdefer c.SDL_DestroyWindow(win);

        const gl_ctx = c.SDL_GL_CreateContext(win) orelse return error.GlContextFailed;
        _ = c.SDL_GL_SetSwapInterval(1);
        _ = c.SDL_StartTextInput(win);
        return .{ .window = win, .gl_ctx = gl_ctx };
    }

    fn deinit(self: *SdlWindow) void {
        _ = c.SDL_StopTextInput(self.window);
        _ = c.SDL_GL_DestroyContext(self.gl_ctx);
        c.SDL_DestroyWindow(self.window);
        c.SDL_Quit();
    }
};

const MediaSession = struct {
    proj: engine.project.Project,
    track: engine.project.TrackData,
    screen: engine.decoder.VideoReader,
    camera: ?engine.decoder.VideoReader,
    bg_img: ?engine.decoder.StillImage,
    callouts: ?engine.callout_raster.CalloutRasterizer,

    fn init(allocator: std.mem.Allocator, project_path: []const u8) !MediaSession {
        const bytes = try readWholeFile(allocator, project_path, 8 * 1024 * 1024);
        defer allocator.free(bytes);
        var proj = try engine.project.parseProjectJson(allocator, bytes, std.fs.path.dirname(project_path));
        errdefer proj.deinit();

        var track = if (proj.sources.track) |tp| blk: {
            const tb = readWholeFile(allocator, tp, 64 * 1024 * 1024) catch break :blk engine.project.TrackData.empty(allocator);
            defer allocator.free(tb);
            break :blk try engine.project.parseTrackJsonl(allocator, tb);
        } else engine.project.TrackData.empty(allocator);
        errdefer track.deinit();

        var screen = try engine.decoder.VideoReader.init(allocator, proj.sources.screen);
        errdefer screen.deinit();

        var camera: ?engine.decoder.VideoReader = if (proj.sources.camera) |cp|
            engine.decoder.VideoReader.init(allocator, cp) catch null
        else
            null;
        errdefer if (camera) |*cm| cm.deinit();

        var bg_img: ?engine.decoder.StillImage = if (proj.background.image) |bp|
            engine.decoder.StillImage.load(allocator, bp) catch null
        else
            null;
        errdefer if (bg_img) |*bi| bi.deinit();

        const callouts: ?engine.callout_raster.CalloutRasterizer = engine.callout_raster.CalloutRasterizer.init(allocator) catch null;
        return .{
            .proj = proj,
            .track = track,
            .screen = screen,
            .camera = camera,
            .bg_img = bg_img,
            .callouts = callouts,
        };
    }

    fn deinit(self: *MediaSession) void {
        if (self.callouts) |*r| r.deinit();
        if (self.bg_img) |*bi| bi.deinit();
        if (self.camera) |*cm| cm.deinit();
        self.screen.deinit();
        self.track.deinit();
        self.proj.deinit();
    }
};

fn handleKeyEvent(
    allocator: std.mem.Allocator,
    project_path: []const u8,
    ev: c.SDL_KeyboardEvent,
    in: *widgets.UiInput,
    st: *shell_ui.ShellState,
    proj: *const engine.project.Project,
    total_out_ms: f64,
) void {
    if (st.inspector.hex_field.focused) {
        if (ev.key == c.SDLK_BACKSPACE) in.backspace = true;
        if (ev.key == c.SDLK_RETURN or ev.key == c.SDLK_KP_ENTER) in.enter = true;
        if (ev.key == c.SDLK_ESCAPE) st.inspector.hex_field.focused = false;
        return;
    }
    const step_ms = 1000.0 / @as(f64, @floatFromInt(@max(proj.output.fps, 1)));
    switch (ev.key) {
        c.SDLK_SPACE => st.playing = !st.playing,
        c.SDLK_LEFT => {
            st.playing = false;
            st.t_out_ms = @max(0.0, st.t_out_ms - step_ms);
        },
        c.SDLK_RIGHT => {
            st.playing = false;
            st.t_out_ms = @min(total_out_ms, st.t_out_ms + step_ms);
        },
        c.SDLK_ESCAPE => {
            st.timeline.fx_menu_open = false;
            st.inspector.selection = .none;
        },
        c.SDLK_S => {
            if ((ev.mod & c.SDL_KMOD_CTRL) != 0) {
                saveProjectFile(allocator, project_path, proj) catch |err| {
                    std.log.err("wlrec-studio: save failed: {s}", .{@errorName(err)});
                    return;
                };
                st.dirty = false;
            }
        },
        else => {},
    }
}

fn pollSdlEvents(
    allocator: std.mem.Allocator,
    project_path: []const u8,
    in: *widgets.UiInput,
    st: *shell_ui.ShellState,
    proj: *const engine.project.Project,
    total_out_ms: f64,
    scale: f32,
) bool {
    var ev: c.SDL_Event = undefined;
    while (c.SDL_PollEvent(&ev)) {
        switch (ev.type) {
            c.SDL_EVENT_QUIT => return false,
            c.SDL_EVENT_MOUSE_MOTION => {
                in.mouse_x = ev.motion.x * scale;
                in.mouse_y = ev.motion.y * scale;
            },
            c.SDL_EVENT_MOUSE_BUTTON_DOWN => {
                if (ev.button.button == c.SDL_BUTTON_LEFT) {
                    in.mouse_x = ev.button.x * scale;
                    in.mouse_y = ev.button.y * scale;
                    in.mouse_down = true;
                    in.mouse_pressed = true;
                }
            },
            c.SDL_EVENT_MOUSE_BUTTON_UP => {
                if (ev.button.button == c.SDL_BUTTON_LEFT) {
                    in.mouse_x = ev.button.x * scale;
                    in.mouse_y = ev.button.y * scale;
                    in.mouse_down = false;
                    in.mouse_released = true;
                }
            },
            c.SDL_EVENT_MOUSE_WHEEL => in.wheel_y += ev.wheel.y,
            c.SDL_EVENT_TEXT_INPUT => {
                if (ev.text.text != null) in.pushText(std.mem.span(ev.text.text));
            },
            c.SDL_EVENT_KEY_DOWN => handleKeyEvent(allocator, project_path, ev.key, in, st, proj, total_out_ms),
            else => {},
        }
    }
    return true;
}

fn uploadLiveStageTextures(
    media: *MediaSession,
    pipeline: *engine.gl_compositor.ComposePipeline,
    uniforms: *const engine.eval.FrameUniforms,
    canvas_w: u32,
    canvas_h: u32,
) void {
    if (media.screen.frameAtMs(uniforms.t_src_ms)) |sf| {
        pipeline.uploadScreen(sf.width, sf.height, sf.pixels, sf.seq);
    }
    if (media.proj.camera.enabled) {
        if (media.camera) |*cm| {
            if (cm.frameAtMs(uniforms.t_src_ms)) |cf| {
                pipeline.uploadCamera(cf.width, cf.height, cf.pixels, cf.seq);
            }
        }
    }
    if (uniforms.callout_count == 0) {
        pipeline.clearOverlay();
        return;
    }
    if (media.callouts) |*r| {
        const rendered = r.render(canvas_w, canvas_h, uniforms.callouts[0..uniforms.callout_count]) catch false;
        if (rendered) {
            pipeline.uploadOverlay(r.width, r.height, r.pixels, r.seq);
            return;
        }
    }
    pipeline.clearOverlay();
}

fn renderWorkstationFrame(
    allocator: std.mem.Allocator,
    project_path: []const u8,
    media: *MediaSession,
    ui: *gpu_ui.GpuUi,
    pipeline: *engine.gl_compositor.ComposePipeline,
    in: *widgets.UiInput,
    st: *shell_ui.ShellState,
    win_w: f32,
    win_h: f32,
    total_out_ms: f64,
) void {
    const cam_w: u32 = if (media.camera) |cm| cm.width else 0;
    const cam_h: u32 = if (media.camera) |cm| cm.height else 0;
    const uniforms = engine.eval.evalFrame(
        &media.proj,
        media.track.events,
        media.screen.duration_ms,
        media.screen.width,
        media.screen.height,
        cam_w,
        cam_h,
        st.t_out_ms,
    ) orelse return;

    const sh = layout.computeShell(win_w, win_h, media.proj.output.width, media.proj.output.height);
    const cw: u32 = @intFromFloat(@max(1.0, sh.canvas.w));
    const ch: u32 = @intFromFloat(@max(1.0, sh.canvas.h));
    uploadLiveStageTextures(media, pipeline, &uniforms, cw, ch);

    ui.beginFrame(win_w, win_h);
    if (shell_ui.drawTopBar(ui, in, sh, st, &media.proj, false, false) == .save) {
        if (saveProjectFile(allocator, project_path, &media.proj)) {
            st.dirty = false;
        } else |err| {
            std.log.err("wlrec-studio: save failed: {s}", .{@errorName(err)});
        }
    }
    shell_ui.drawStageBackdrop(ui, sh, &uniforms, media.proj.background.mode);
    ui.drawStage(sh.canvas, pipeline, &media.proj, &uniforms);
    const cov_res = canvas_overlay.drawCanvasOverlay(ui, in, sh.canvas, &st.canvas, st.inspector.selection, &media.proj, &uniforms);
    if (cov_res.mutated) st.dirty = true;
    _ = shell_ui.drawTransportBar(ui, in, sh, st, media.proj.output.fps, total_out_ms);

    const insp_res = inspector.drawInspector(ui, in, sh, &st.inspector, &media.proj);
    if (insp_res.mutated) st.dirty = true;

    const tl_res = timeline.drawTimeline(ui, in, sh, &st.timeline, &st.inspector.selection, &media.proj, null, media.screen.duration_ms, &st.t_out_ms, total_out_ms);
    if (tl_res.mutated) st.dirty = true;
    ui.flushBatches();
}

fn runWorkstation(allocator: std.mem.Allocator, project_path: []const u8) !void {
    c.av_log_set_level(c.AV_LOG_ERROR);
    var media = try MediaSession.init(allocator, project_path);
    defer media.deinit();

    var win = try SdlWindow.init();
    defer win.deinit();

    var ui = try gpu_ui.GpuUi.init(allocator);
    defer ui.deinit();

    var pipeline = try engine.gl_compositor.ComposePipeline.init(true);
    defer pipeline.deinit();
    if (media.bg_img) |bi| pipeline.uploadBgImage(bi.width, bi.height, bi.pixels, 1);

    var st = shell_ui.ShellState{ .project_name = std.fs.path.basename(project_path) };
    var in = widgets.UiInput{};
    var last_ticks = c.SDL_GetTicks();

    while (true) {
        var win_w_i: c_int = 1280;
        var win_h_i: c_int = 720;
        var pix_w_i: c_int = 1280;
        var pix_h_i: c_int = 720;
        _ = c.SDL_GetWindowSize(win.window, &win_w_i, &win_h_i);
        _ = c.SDL_GetWindowSizeInPixels(win.window, &pix_w_i, &pix_h_i);
        const win_w: f32 = @floatFromInt(@max(1, pix_w_i));
        const win_h: f32 = @floatFromInt(@max(1, pix_h_i));
        const scale = win_w / @as(f32, @floatFromInt(@max(1, win_w_i)));

        const total_out_ms = @max(1.0, engine.eval.totalOutputDurationMs(media.proj.clips, media.screen.duration_ms));
        if (!pollSdlEvents(allocator, project_path, &in, &st, &media.proj, total_out_ms, scale)) break;

        const now = c.SDL_GetTicks();
        const dt_ms: f64 = @floatFromInt(@min(@as(u64, 80), now -| last_ticks));
        last_ticks = now;
        if (st.playing) {
            st.t_out_ms += dt_ms;
            if (st.t_out_ms >= total_out_ms) st.t_out_ms = 0.0;
        }

        renderWorkstationFrame(allocator, project_path, &media, &ui, &pipeline, &in, &st, win_w, win_h, total_out_ms);
        _ = c.SDL_GL_SwapWindow(win.window);
        in.endFrame();
    }
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var stderr_buf: [1024]u8 = undefined;
    var stderr_w = std.Io.File.stderr().writer(init.io, &stderr_buf);
    const stderr = &stderr_w.interface;

    var stdout_buf: [1024]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writer(init.io, &stdout_buf);
    const stdout = &stdout_w.interface;

    const parsed = parseArgs(args) catch |err| {
        try stderr.print("Error: {s}\n\n", .{@errorName(err)});
        try printUsage(stderr);
        try stderr.flush();
        std.process.exit(2);
    };

    switch (parsed) {
        .help => {
            try printUsage(stdout);
            try stdout.flush();
        },
        .open => |project_path| try runWorkstation(init.gpa, project_path),
    }
}

test "parseArgs handles help, valid project path, and usage errors" {
    const help_args = [_][]const u8{ "wlrec-studio", "--help" };
    try std.testing.expectEqual(ParsedCli.help, try parseArgs(&help_args));

    const open_args = [_][]const u8{ "wlrec-studio", "/tmp/demo/project.json" };
    const res = try parseArgs(&open_args);
    try std.testing.expectEqualStrings("/tmp/demo/project.json", res.open);

    const bad_opt = [_][]const u8{ "wlrec-studio", "--bogus" };
    try std.testing.expectError(CliError.UnknownOption, parseArgs(&bad_opt));
}

test {
    std.testing.refAllDecls(@This());
}
