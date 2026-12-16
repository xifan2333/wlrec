const std = @import("std");
pub const c = @import("c");
pub const engine = @import("engine");
pub const theme = @import("theme.zig");
pub const layout = @import("layout.zig");
pub const font_atlas = @import("font_atlas.zig");
pub const icons = @import("icons.zig");
pub const document = @import("document.zig");
pub const media_engine = @import("media_engine.zig");
pub const imported_media = @import("imported_media.zig");
pub const gpu_ui = @import("gpu_ui.zig");
pub const widgets = @import("widgets.zig");
pub const inspector = @import("inspector.zig");
pub const timeline = @import("timeline.zig");
pub const canvas_overlay = @import("canvas_overlay.zig");
pub const context_menu = @import("context_menu.zig");
pub const export_modal = @import("export_modal.zig");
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
        \\  Space              Play / Pause
        \\  Left / Right       Step frame
        \\  B / A / R / Del    Split clip / Add Motion / Snapback / Delete selected
        \\  Ctrl+Z / Shift+Z   Undo / Redo
        \\  Ctrl+S             Save project.json
        \\  Esc                Clear selection / close modal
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

fn saveBytesAtomic(allocator: std.mem.Allocator, path: []const u8, data: []const u8) !void {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    const tmp_z = try std.fmt.allocPrintSentinel(allocator, "{s}.tmp", .{path}, 0);
    defer allocator.free(tmp_z);

    const fd = c.open(tmp_z.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC | c.O_CLOEXEC, @as(c_uint, 0o644));
    if (fd < 0) return error.FileSaveFailed;
    errdefer _ = c.unlink(tmp_z.ptr);
    {
        defer _ = c.close(fd);
        var written: usize = 0;
        while (written < data.len) {
            const n = c.write(fd, data[written..].ptr, data.len - written);
            if (n <= 0) return error.FileSaveFailed;
            written += @intCast(n);
        }
    }
    if (c.rename(tmp_z.ptr, path_z.ptr) != 0) return error.FileSaveFailed;
}

fn saveDocumentAtomic(allocator: std.mem.Allocator, path: []const u8, doc: *document.Document) !void {
    const data = try doc.serializeJson(allocator);
    defer allocator.free(data);
    try saveBytesAtomic(allocator, path, data);
}

const SdlWindow = struct {
    window: *c.SDL_Window,
    gl_ctx: c.SDL_GLContext,

    fn init() !SdlWindow {
        if (!c.SDL_Init(c.SDL_INIT_VIDEO | c.SDL_INIT_AUDIO)) {
            if (!c.SDL_Init(c.SDL_INIT_VIDEO)) return error.SdlInitFailed;
        }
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

fn loadOptionalTrackData(allocator: std.mem.Allocator, maybe_path: ?[]const u8) !engine.project.TrackData {
    const tp = maybe_path orelse return engine.project.TrackData.empty(allocator);
    const tb = readWholeFile(allocator, tp, 64 * 1024 * 1024) catch return engine.project.TrackData.empty(allocator);
    defer allocator.free(tb);
    return engine.project.parseTrackJsonl(allocator, tb);
}

fn openOptionalCameraTrack(allocator: std.mem.Allocator, maybe_path: ?[]const u8) ?*media_engine.AsyncVideoTrack {
    const cp = maybe_path orelse return null;
    return media_engine.AsyncVideoTrack.init(allocator, cp) catch null;
}

fn loadOptionalBgImage(allocator: std.mem.Allocator, maybe_path: ?[]const u8) ?engine.decoder.StillImage {
    const bp = maybe_path orelse return null;
    return engine.decoder.StillImage.load(allocator, bp) catch null;
}

/// Owns the live document, undo history, async decode workers, audio playback, and export job.
const BgPickerSlot = struct {
    ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    len: usize = 0,
    buf: [1024]u8 = @splat(0),

    fn take(self: *BgPickerSlot, out: *[1024]u8) ?[]const u8 {
        if (!self.ready.swap(false, .acquire)) return null;
        if (self.len == 0) return null;
        @memcpy(out[0..self.len], self.buf[0..self.len]);
        return out[0..self.len];
    }
};

fn onBgImagePicked(userdata: ?*anyopaque, filelist: [*c]const [*c]const u8, _: c_int) callconv(.c) void {
    const slot: *BgPickerSlot = @ptrCast(@alignCast(userdata orelse return));
    if (filelist == null or filelist[0] == null) return;
    const picked = std.mem.span(filelist[0]);
    if (picked.len == 0 or picked.len > slot.buf.len) return;
    @memcpy(slot.buf[0..picked.len], picked);
    slot.len = picked.len;
    slot.ready.store(true, .release);
}

const Workstation = struct {
    allocator: std.mem.Allocator,
    project_path: []const u8,
    doc: document.Document,
    history: document.HistoryStack,
    track: engine.project.TrackData,
    screen: *media_engine.AsyncVideoTrack,
    camera: ?*media_engine.AsyncVideoTrack,
    audio_cache: *media_engine.AudioCache,
    filmstrip: *media_engine.FilmstripCache,
    filmstrip_uploaded: bool = false,
    audio_player: media_engine.AudioPlayer,
    bg_img: ?engine.decoder.StillImage,
    bg_seq: u64 = 1,
    bg_picker: BgPickerSlot = .{},
    media_picker: BgPickerSlot = .{},
    draft: engine.draft.Draft,
    base_track_count: usize = 0,
    imported_pool: imported_media.ImportedMediaPool,
    callouts: ?engine.callout_raster.CalloutRasterizer,
    exp_modal: *export_modal.ExportModal,
    st: shell_ui.ShellState,
    pending_history: bool = false,

    fn init(allocator: std.mem.Allocator, project_path: []const u8) !Workstation {
        const bytes = try readWholeFile(allocator, project_path, 8 * 1024 * 1024);
        defer allocator.free(bytes);

        var doc = try document.Document.initFromJson(allocator, bytes, std.fs.path.dirname(project_path));
        errdefer doc.deinit();

        var history = try document.HistoryStack.init(allocator, &doc);
        errdefer history.deinit();

        var track = try loadOptionalTrackData(allocator, doc.proj.sources.track);
        errdefer track.deinit();

        const screen = try media_engine.AsyncVideoTrack.init(allocator, doc.proj.sources.screen);
        errdefer screen.deinit();

        const camera = openOptionalCameraTrack(allocator, doc.proj.sources.camera);
        errdefer if (camera) |cm| cm.deinit();

        const audio_cache = try media_engine.AudioCache.initAsync(allocator, doc.proj.sources.screen);
        errdefer audio_cache.deinit();

        const filmstrip = try media_engine.FilmstripCache.initAsync(allocator, doc.proj.sources.screen);
        errdefer filmstrip.deinit();

        var bg_img = loadOptionalBgImage(allocator, doc.proj.background.image);
        errdefer if (bg_img) |*bi| bi.deinit();

        const exp_modal = try export_modal.ExportModal.init(allocator, project_path);
        errdefer exp_modal.deinit();

        var draft_model = try engine.draft.Draft.fromProject(allocator, &doc.proj, screen.duration_ms);
        errdefer draft_model.deinit();
        const base_tracks = draft_model.tracks.items.len;

        return .{
            .allocator = allocator,
            .project_path = project_path,
            .doc = doc,
            .history = history,
            .track = track,
            .screen = screen,
            .camera = camera,
            .audio_cache = audio_cache,
            .filmstrip = filmstrip,
            .audio_player = media_engine.AudioPlayer.init(),
            .bg_img = bg_img,
            .draft = draft_model,
            .base_track_count = base_tracks,
            .imported_pool = imported_media.ImportedMediaPool.init(allocator),
            .callouts = engine.callout_raster.CalloutRasterizer.init(allocator) catch null,
            .exp_modal = exp_modal,
            .st = .{ .project_name = std.fs.path.basename(project_path) },
        };
    }

    fn deinit(self: *Workstation) void {
        self.exp_modal.deinit();
        if (self.callouts) |*r| r.deinit();
        self.imported_pool.deinit();
        self.draft.deinit();
        if (self.bg_img) |*bi| bi.deinit();
        self.audio_player.deinit();
        self.filmstrip.deinit();
        self.audio_cache.deinit();
        if (self.camera) |cm| cm.deinit();
        self.screen.deinit();
        self.track.deinit();
        self.history.deinit();
        self.doc.deinit();
    }

    fn totalOutMs(self: *const Workstation) f64 {
        return @max(1.0, engine.eval.totalOutputDurationMs(self.doc.proj.clips, self.screen.duration_ms));
    }

    fn currentSrcMs(self: *const Workstation) f64 {
        return engine.eval.mapOutputToSourceMs(self.doc.proj.clips, self.screen.duration_ms, self.st.t_out_ms) orelse 0.0;
    }

    fn commitHistory(self: *Workstation) void {
        self.doc.syncView();
        self.history.push(&self.doc) catch |err| {
            std.log.warn("wlrec-studio: history push failed: {s}", .{@errorName(err)});
        };
        self.st.dirty = true;
        self.pending_history = false;
    }

    fn save(self: *Workstation) void {
        if (saveDocumentAtomic(self.allocator, self.project_path, &self.doc)) {
            self.st.dirty = false;
        } else |err| {
            std.log.err("wlrec-studio: save failed: {s}", .{@errorName(err)});
        }
    }

    fn performUndo(self: *Workstation) void {
        if (self.history.undo(&self.doc) catch false) {
            self.st.inspector.selection = .none;
            self.st.inspector.syncHsvFromProject(self.doc.proj.background);
            self.st.dirty = true;
        }
    }

    fn performRedo(self: *Workstation) void {
        if (self.history.redo(&self.doc) catch false) {
            self.st.inspector.selection = .none;
            self.st.inspector.syncHsvFromProject(self.doc.proj.background);
            self.st.dirty = true;
        }
    }

    fn splitAtOutMs(self: *Workstation, t_out_ms: f64) void {
        if (self.doc.splitClipAt(t_out_ms, self.screen.duration_ms) catch null) |idx| {
            self.st.inspector.selection = .{ .clip = idx };
            self.commitHistory();
        }
    }

    fn splitAtPlayhead(self: *Workstation) void {
        self.splitAtOutMs(self.st.t_out_ms);
    }

    fn trimLeftAtPlayhead(self: *Workstation) void {
        if (self.doc.trimClipLeftAt(self.st.t_out_ms, self.screen.duration_ms) catch null) |next_out| {
            self.st.t_out_ms = @min(next_out, self.totalOutMs());
            self.audio_player.reset(self.st.t_out_ms);
            self.commitHistory();
        }
    }

    fn trimRightAtPlayhead(self: *Workstation) void {
        if (self.doc.trimClipRightAt(self.st.t_out_ms, self.screen.duration_ms) catch null) |next_out| {
            self.st.t_out_ms = @min(next_out, self.totalOutMs());
            self.audio_player.reset(self.st.t_out_ms);
            self.commitHistory();
        }
    }

    fn deleteSelected(self: *Workstation) void {
        const deleted = switch (self.st.inspector.selection) {
            .none => false,
            .clip => |i| self.doc.deleteClip(i),
            .motion => |i| self.doc.deleteMotion(i),
            .fx => |i| self.doc.deleteFx(i),
        };
        if (deleted) {
            self.st.inspector.selection = .none;
            self.st.t_out_ms = @min(self.st.t_out_ms, self.totalOutMs());
            self.commitHistory();
        }
    }

    fn addMotionAt(self: *Workstation, at_ms: f64) void {
        if (self.doc.addMotion(at_ms, self.screen.duration_ms, 1.85, 0.0, .spring)) |idx| {
            self.st.inspector.selection = .{ .motion = idx };
            const mid = (self.doc.proj.motions[idx].start_ms + self.doc.proj.motions[idx].end_ms) * 0.5;
            self.st.t_out_ms = engine.eval.mapSourceToOutputMs(self.doc.proj.clips, self.screen.duration_ms, mid);
            self.audio_player.reset(self.st.t_out_ms);
            self.commitHistory();
        } else |err| {
            std.log.warn("wlrec-studio: addMotion failed: {s}", .{@errorName(err)});
        }
    }

    fn addFxKindAt(self: *Workstation, kind: engine.project.FxKind, at_src_ms: f64) void {
        if (self.doc.addFx(kind, at_src_ms, self.screen.duration_ms)) |idx| {
            self.st.inspector.selection = .{ .fx = idx };
            self.commitHistory();
        } else |err| {
            std.log.warn("wlrec-studio: addFx failed: {s}", .{@errorName(err)});
        }
    }

    fn addFxKind(self: *Workstation, kind: engine.project.FxKind) void {
        self.addFxKindAt(kind, self.currentSrcMs());
    }

    fn applyAutoMotions(self: *Workstation) void {
        self.doc.applyAutoMotions(self.track.events, self.screen.duration_ms) catch |err| {
            std.log.warn("wlrec-studio: auto motions failed: {s}", .{@errorName(err)});
            return;
        };
        if (self.doc.proj.motions.len > 0) self.st.inspector.selection = .{ .motion = 0 };
        self.commitHistory();
    }

    fn stepFrame(self: *Workstation, dir: f64) void {
        const step_ms = 1000.0 / @as(f64, @floatFromInt(@max(self.doc.proj.output.fps, 1)));
        self.st.playing = false;
        self.st.t_out_ms = std.math.clamp(self.st.t_out_ms + dir * step_ms, 0.0, self.totalOutMs());
        self.audio_player.reset(self.st.t_out_ms);
    }

    fn handleTextKey(self: *Workstation, key: c.SDL_Keycode, in: *widgets.UiInput) void {
        if (key == c.SDLK_BACKSPACE) in.backspace = true;
        if (key == c.SDLK_RETURN or key == c.SDLK_KP_ENTER) in.enter = true;
        if (key == c.SDLK_ESCAPE) self.st.inspector.blurText();
    }

    fn handleCtrlShortcut(self: *Workstation, key: c.SDL_Keycode, shift: bool) void {
        if (key == c.SDLK_S) self.save();
        if (key == c.SDLK_B) self.splitAtPlayhead();
        if (key == c.SDLK_Z) {
            if (shift) self.performRedo() else self.performUndo();
        }
    }

    fn handleShortcut(self: *Workstation, ev: c.SDL_KeyboardEvent, in: *widgets.UiInput) void {
        if (self.st.inspector.isTextFocused()) return self.handleTextKey(ev.key, in);
        const shift = (ev.mod & c.SDL_KMOD_SHIFT) != 0;
        if ((ev.mod & c.SDL_KMOD_CTRL) != 0) return self.handleCtrlShortcut(ev.key, shift);
        const step: f64 = if (shift) 5.0 else 1.0;
        switch (ev.key) {
            c.SDLK_SPACE => self.st.playing = !self.st.playing,
            c.SDLK_LEFT => self.stepFrame(-step),
            c.SDLK_RIGHT => self.stepFrame(step),
            c.SDLK_A => self.st.timeline.tool = .select,
            c.SDLK_B => self.st.timeline.tool = .blade,
            c.SDLK_S => self.splitAtPlayhead(),
            c.SDLK_Q => self.trimLeftAtPlayhead(),
            c.SDLK_W => self.trimRightAtPlayhead(),
            c.SDLK_N => self.st.timeline.snap_enabled = !self.st.timeline.snap_enabled,
            c.SDLK_Z => if (shift) {
                self.st.timeline.zoom = 1.0;
                self.st.timeline.scroll_x = 0.0;
            },
            c.SDLK_DELETE, c.SDLK_BACKSPACE => self.deleteSelected(),
            c.SDLK_ESCAPE => {
                if (self.st.timeline.tool == .blade) {
                    self.st.timeline.tool = .select;
                    return;
                }
                if (self.exp_modal.currentStatus() != .running) self.exp_modal.open = false;
                self.st.timeline.fx_menu_open = false;
                self.st.menu.close();
                self.st.inspector.selection = .none;
            },
            else => {},
        }
    }

    fn dispatchTimelineAction(self: *Workstation, act: timeline.TimelineAction) void {
        switch (act) {
            .none => {},
            .materialize_clip => {
                self.doc.ensureInitialClip(self.screen.duration_ms) catch |err| {
                    std.log.warn("wlrec-studio: ensureInitialClip failed: {s}", .{@errorName(err)});
                    return;
                };
                if (self.doc.proj.clips.len > 0) self.st.inspector.selection = .{ .clip = 0 };
                self.commitHistory();
            },
            .split_clip => self.splitAtPlayhead(),
            .split_clip_at => self.splitAtOutMs(self.st.timeline.blade_split_out_ms),
            .add_motion => self.addMotionAt(self.currentSrcMs()),
            .add_motion_at => self.addMotionAt(self.st.timeline.insert_ms),
            .auto_motions => self.applyAutoMotions(),
            .add_fx_spotlight => self.addFxKind(.spotlight),
            .add_fx_blur => self.addFxKind(.blur),
            .add_fx_callout => self.addFxKind(.callout),
            .import_media => {},
        }
    }

    fn dispatchTopBarAction(self: *Workstation, act: shell_ui.TopBarAction) void {
        switch (act) {
            .none => {},
            .aspect_changed => self.commitHistory(),
            .undo => self.performUndo(),
            .redo => self.performRedo(),
            .save => self.save(),
            .open_export => {
                self.st.menu.close();
                self.exp_modal.open = true;
            },
        }
    }

    fn uploadStageTextures(
        self: *Workstation,
        pipeline: *engine.gl_compositor.ComposePipeline,
        uniforms: *const engine.eval.FrameUniforms,
        cw: u32,
        ch: u32,
    ) void {
        self.screen.requestTimeMs(uniforms.t_src_ms);
        if (self.screen.takeFreshFrame()) |sf| pipeline.uploadScreen(sf.width, sf.height, sf.pixels, sf.seq);
        if (self.doc.proj.camera.enabled) {
            if (self.camera) |cm| {
                cm.requestTimeMs(uniforms.t_src_ms);
                if (cm.takeFreshFrame()) |cf| pipeline.uploadCamera(cf.width, cf.height, cf.pixels, cf.seq);
            }
        }
        if (uniforms.callout_count == 0) {
            pipeline.clearOverlay();
            return;
        }
        if (self.callouts) |*r| {
            const ok = r.render(cw, ch, uniforms.callouts[0..uniforms.callout_count]) catch false;
            if (ok) {
                pipeline.uploadOverlay(r.width, r.height, r.pixels, r.seq);
                return;
            }
        }
        pipeline.clearOverlay();
    }

    fn drawWorkspacePanels(
        self: *Workstation,
        window: *c.SDL_Window,
        ui: *gpu_ui.GpuUi,
        bg_in: *widgets.UiInput,
        sh: layout.ShellLayout,
        uniforms: *const engine.eval.FrameUniforms,
        total_ms: f64,
    ) void {
        const cov = canvas_overlay.drawCanvasOverlay(ui, bg_in, sh.canvas, &self.st.canvas, self.st.inspector.selection, &self.doc.proj, uniforms);
        if (cov.mutated) self.pending_history = true;
        if (cov.drag_finished and self.pending_history) self.commitHistory();
        switch (cov.right_clicked) {
            .none => {},
            .camera => self.st.menu.openAt(.camera, bg_in.mouse_x, bg_in.mouse_y, 0),
            .screen => self.st.menu.openAt(.screen, bg_in.mouse_x, bg_in.mouse_y, 0),
            .background => self.st.menu.openAt(.background, bg_in.mouse_x, bg_in.mouse_y, 0),
            .fx => |idx| self.st.menu.openAt(.fx, bg_in.mouse_x, bg_in.mouse_y, idx),
        }

        if (shell_ui.drawTransportBar(ui, bg_in, sh, &self.st, self.doc.proj.output.fps, total_ms)) {
            self.audio_player.reset(self.st.t_out_ms);
        }

        const tl = timeline.drawTimeline(ui, bg_in, sh, &self.st.timeline, &self.st.inspector.selection, &self.doc.proj, &self.draft, self.base_track_count, self.audio_cache, self.screen.duration_ms, &self.st.t_out_ms, total_ms);
        if (tl.sought) self.audio_player.reset(self.st.t_out_ms);
        if (tl.mutated) self.pending_history = true;
        if (tl.drag_finished and self.pending_history) self.commitHistory();
        switch (tl.right_clicked) {
            .none => {},
            .clip => |idx| {
                self.st.menu.target_out_ms = if (tl.track_menu_out_ms > 0.0) tl.track_menu_out_ms else self.st.t_out_ms;
                self.st.menu.openAt(.clip, bg_in.mouse_x, bg_in.mouse_y, idx);
            },
            .motion => |idx| self.st.menu.openAt(.motion, bg_in.mouse_x, bg_in.mouse_y, idx),
            .fx => |idx| self.st.menu.openAt(.fx, bg_in.mouse_x, bg_in.mouse_y, idx),
        }
        if (tl.track_menu != .none) {
            const out_ms = if (tl.track_menu_out_ms > 0.0) tl.track_menu_out_ms else self.st.t_out_ms;
            const src_ms = if (tl.track_menu_src_ms > 0.0) tl.track_menu_src_ms else self.currentSrcMs();
            self.st.menu.target_out_ms = out_ms;
            self.st.menu.target_src_ms = src_ms;
            const mk: context_menu.MenuKind = switch (tl.track_menu) {
                .none => .none,
                .clips => .track_clips,
                .motion => .track_motion,
                .fx => .track_fx,
                .audio => .popover_audio,
            };
            self.st.menu.openAt(mk, bg_in.mouse_x, bg_in.mouse_y, 0);
        }
        if (tl.action == .import_media) {
            self.openMediaImporter(window);
        } else {
            self.dispatchTimelineAction(tl.action);
        }
    }

    fn openMediaImporter(self: *Workstation, window: *c.SDL_Window) void {
        const filters = [_]c.SDL_DialogFileFilter{
            .{ .name = "Media", .pattern = "mp4;mkv;mov;webm;png;jpg;jpeg;webp;bmp;mp3;wav;flac;m4a;ogg" },
        };
        c.SDL_ShowOpenFileDialog(onBgImagePicked, &self.media_picker, window, &filters[0], filters.len, null, false);
    }

    fn saveDraftSidecar(self: *const Workstation) void {
        const dir = std.fs.path.dirname(self.project_path) orelse ".";
        const draft_path = std.fs.path.join(self.allocator, &.{ dir, "draft.json" }) catch return;
        defer self.allocator.free(draft_path);
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        self.draft.writeJson(&out.writer) catch return;
        saveBytesAtomic(self.allocator, draft_path, out.written()) catch |err| {
            std.log.warn("wlrec-studio: write draft.json failed: {s}", .{@errorName(err)});
        };
    }

    fn applyImportedMedia(self: *Workstation) void {
        var tmp: [1024]u8 = undefined;
        const picked = self.media_picker.take(&tmp) orelse return;
        const ext = std.fs.path.extension(picked);
        const at_us: i64 = @intFromFloat(@round(@max(0.0, self.st.t_out_ms) * 1000.0));
        if (std.ascii.eqlIgnoreCase(ext, ".png") or std.ascii.eqlIgnoreCase(ext, ".jpg") or
            std.ascii.eqlIgnoreCase(ext, ".jpeg") or std.ascii.eqlIgnoreCase(ext, ".webp") or
            std.ascii.eqlIgnoreCase(ext, ".bmp"))
        {
            _ = self.draft.importImage(picked, 4_000_000, at_us) catch return;
            const mat_id = self.draft.materials.videos.items[self.draft.materials.videos.items.len - 1].id;
            self.imported_pool.addPhoto(mat_id, picked) catch |err| {
                std.log.warn("wlrec-studio: import photo failed: {s}", .{@errorName(err)});
                return;
            };
        } else if (std.ascii.eqlIgnoreCase(ext, ".mp3") or std.ascii.eqlIgnoreCase(ext, ".wav") or
            std.ascii.eqlIgnoreCase(ext, ".flac") or std.ascii.eqlIgnoreCase(ext, ".m4a") or
            std.ascii.eqlIgnoreCase(ext, ".ogg"))
        {
            _ = self.draft.importAudio(picked, 5_000_000, at_us) catch return;
        } else {
            _ = self.draft.importVideo(picked, 5_000_000, at_us) catch return;
            const mat = &self.draft.materials.videos.items[self.draft.materials.videos.items.len - 1];
            const dur_ms = self.imported_pool.addVideo(mat.id, picked) catch |err| {
                std.log.warn("wlrec-studio: import video failed: {s}", .{@errorName(err)});
                return;
            };
            const dur_us: i64 = @intFromFloat(@round(@max(1000.0, dur_ms) * 1000.0));
            mat.duration = dur_us;
            const last_trk = &self.draft.tracks.items[self.draft.tracks.items.len - 1];
            if (last_trk.segments.items.len > 0) {
                last_trk.segments.items[0].target_timerange.duration = dur_us;
                last_trk.segments.items[0].source_timerange = .{ .start = 0, .duration = dur_us };
            }
        }
        self.saveDraftSidecar();
        self.st.dirty = true;
    }

    fn drawImportedOverlays(
        self: *Workstation,
        ui: *gpu_ui.GpuUi,
        layer_comp: *const engine.layer_compositor.LayerCompositor,
        box: theme.Rect,
    ) void {
        if (self.imported_pool.entries.items.len == 0 or !ui.gl_ready) return;
        var buf: [16]engine.draft.Draft.ActiveLayer = undefined;
        const t_us: i64 = @intFromFloat(@round(@max(0.0, self.st.t_out_ms) * 1000.0));
        const layers = self.draft.planFrame(t_us, &buf);

        const gl_x: i32 = @intFromFloat(@round(box.x));
        const gl_y: i32 = @intFromFloat(@round(ui.vp_h - (box.y + box.h)));
        const gl_w: u32 = @intFromFloat(@max(1.0, @round(box.w)));
        const gl_h: u32 = @intFromFloat(@max(1.0, @round(box.h)));

        var began = false;
        for (layers) |layer| {
            const mat_id: []const u8 = switch (layer.content) {
                .photo => |m| m.id,
                .video => |v| v.material.id,
                .color => continue,
            };
            const entry = self.imported_pool.find(mat_id) orelse continue;
            const src_us: i64 = switch (layer.content) {
                .video => |v| v.source_us,
                else => 0,
            };
            const tex_id = imported_media.ImportedMediaPool.prepareTexture(entry, src_us);
            if (!began) {
                layer_comp.beginOverlay(0, gl_x, gl_y, gl_w, gl_h);
                began = true;
            }
            layer_comp.drawTextureLayer(layer, tex_id, entry.aspect());
        }
        if (began) {
            c.glViewport(0, 0, @intFromFloat(@max(1.0, ui.vp_w)), @intFromFloat(@max(1.0, ui.vp_h)));
        }
    }

    fn openBgImagePicker(self: *Workstation, window: *c.SDL_Window) void {
        const filters = [_]c.SDL_DialogFileFilter{
            .{ .name = "Images", .pattern = "png;jpg;jpeg;webp;bmp" },
        };
        c.SDL_ShowOpenFileDialog(onBgImagePicked, &self.bg_picker, window, &filters[0], filters.len, null, false);
    }

    fn applyPickedBgImage(self: *Workstation, pipeline: *engine.gl_compositor.ComposePipeline) void {
        var tmp: [1024]u8 = undefined;
        const picked = self.bg_picker.take(&tmp) orelse return;
        const duped = self.doc.proj.arena.allocator().dupe(u8, picked) catch return;
        const next_img = loadOptionalBgImage(self.allocator, duped) orelse return;
        if (self.bg_img) |*old| old.deinit();
        self.bg_img = next_img;
        self.doc.proj.background.image = duped;
        self.doc.proj.background.mode = .image;
        self.bg_seq += 1;
        pipeline.uploadBgImage(next_img.width, next_img.height, next_img.pixels, self.bg_seq);
        self.commitHistory();
    }

    fn renderFrame(
        self: *Workstation,
        window: *c.SDL_Window,
        ui: *gpu_ui.GpuUi,
        pipeline: *engine.gl_compositor.ComposePipeline,
        layer_comp: *const engine.layer_compositor.LayerCompositor,
        in: *widgets.UiInput,
        win_w: f32,
        win_h: f32,
    ) void {
        self.doc.syncView();
        self.applyPickedBgImage(pipeline);
        self.applyImportedMedia();
        const total_ms = self.totalOutMs();
        const cam_w: u32 = if (self.camera) |cm| cm.width else 0;
        const cam_h: u32 = if (self.camera) |cm| cm.height else 0;
        const uniforms = engine.eval.evalFrame(
            &self.doc.proj,
            self.track.events,
            self.screen.duration_ms,
            self.screen.width,
            self.screen.height,
            cam_w,
            cam_h,
            self.st.t_out_ms,
        ) orelse return;

        const sh = layout.computeShell(win_w, win_h, self.doc.proj.output.width, self.doc.proj.output.height);
        self.uploadStageTextures(pipeline, &uniforms, @intFromFloat(@max(1.0, sh.canvas.w)), @intFromFloat(@max(1.0, sh.canvas.h)));
        if (!self.filmstrip_uploaded and self.filmstrip.isReady()) {
            ui.uploadFilmstrip(media_engine.filmstrip_w, media_engine.filmstrip_h, self.filmstrip.pixels);
            self.filmstrip_uploaded = true;
        }

        ui.beginFrame(win_w, win_h);
        var blocked = widgets.UiInput{};
        const bg_in: *widgets.UiInput = if (self.exp_modal.open or self.st.menu.isOpen()) &blocked else in;

        self.dispatchTopBarAction(shell_ui.drawTopBar(ui, if (self.exp_modal.open) &blocked else in, sh, &self.st, &self.doc.proj, self.history.canUndo(), self.history.canRedo()));
        shell_ui.drawStageBackdrop(ui, sh, &uniforms, self.doc.proj.background.mode);
        ui.drawStage(sh.canvas, pipeline, &self.doc.proj, &uniforms);
        self.drawImportedOverlays(ui, layer_comp, sh.canvas);

        self.drawWorkspacePanels(window, ui, bg_in, sh, &uniforms, total_ms);
        context_menu.drawFloatingRail(ui, if (self.exp_modal.open) &blocked else in, sh.stage, &self.st.menu);

        if (!self.exp_modal.open and self.st.menu.isOpen()) {
            const fx_slot = if (self.st.menu.kind == .fx) self.doc.fxTextSlot(self.st.menu.target_idx) else null;
            const mres = context_menu.drawContextMenu(ui, in, win_w, win_h, &self.st.menu, &self.st.inspector, &self.doc.proj, fx_slot);
            if (mres.insp.mutated) self.pending_history = true;
            if (mres.insp.action == .delete_selected) self.deleteSelected();
            if (mres.insp.action == .split_clip) {
                if (self.doc.splitClipByIndex(self.st.menu.target_idx, self.st.menu.target_out_ms, self.screen.duration_ms) catch null) |idx| {
                    self.st.inspector.selection = .{ .clip = idx };
                    self.commitHistory();
                }
            }
            if (mres.insp.action == .pick_bg_image) self.openBgImagePicker(window);
            switch (mres.cmd) {
                .none => {},
                .split_at_menu => self.splitAtOutMs(self.st.menu.target_out_ms),
                .trim_left_at_menu => self.trimLeftAtPlayhead(),
                .trim_right_at_menu => self.trimRightAtPlayhead(),
                .add_motion_at_menu => self.addMotionAt(self.st.menu.target_src_ms),
                .auto_motions => self.applyAutoMotions(),
                .add_fx_spotlight_at_menu => self.addFxKindAt(.spotlight, self.st.menu.target_src_ms),
                .add_fx_blur_at_menu => self.addFxKindAt(.blur, self.st.menu.target_src_ms),
                .add_fx_callout_at_menu => self.addFxKindAt(.callout, self.st.menu.target_src_ms),
            }
        }
        if (self.pending_history and !in.mouse_down and in.active_id == 0) self.commitHistory();

        self.exp_modal.draw(ui, in, win_w, win_h, &self.doc);
        ui.flushBatches();
    }
};

fn pollSdlEvents(ws: *Workstation, in: *widgets.UiInput, scale: f32) bool {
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
                } else if (ev.button.button == c.SDL_BUTTON_RIGHT) {
                    in.mouse_x = ev.button.x * scale;
                    in.mouse_y = ev.button.y * scale;
                    in.rmb_pressed = true;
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
            c.SDL_EVENT_TEXT_INPUT => if (ev.text.text != null) in.pushText(std.mem.span(ev.text.text)),
            c.SDL_EVENT_KEY_DOWN => ws.handleShortcut(ev.key, in),
            else => {},
        }
    }
    const mods = c.SDL_GetModState();
    in.shift_down = (mods & c.SDL_KMOD_SHIFT) != 0;
    in.ctrl_down = (mods & c.SDL_KMOD_CTRL) != 0;
    return true;
}

fn runWorkstation(allocator: std.mem.Allocator, project_path: []const u8) !void {
    c.av_log_set_level(c.AV_LOG_ERROR);

    var win = try SdlWindow.init();
    defer win.deinit();

    var ws = try Workstation.init(allocator, project_path);
    defer ws.deinit();

    var ui = try gpu_ui.GpuUi.init(allocator);
    defer ui.deinit();

    var pipeline = try engine.gl_compositor.ComposePipeline.init(true);
    defer pipeline.deinit();
    var layer_comp = try engine.layer_compositor.LayerCompositor.init(true);
    defer layer_comp.deinit();
    if (ws.bg_img) |bi| pipeline.uploadBgImage(bi.width, bi.height, bi.pixels, 1);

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

        if (!pollSdlEvents(&ws, &in, scale)) break;

        const now = c.SDL_GetTicks();
        const dt_ms: f64 = @floatFromInt(@min(@as(u64, 80), now -| last_ticks));
        last_ticks = now;
        const total_ms = ws.totalOutMs();
        if (ws.st.playing and !ws.exp_modal.open) {
            ws.st.t_out_ms += dt_ms;
            if (ws.st.t_out_ms >= total_ms) {
                ws.st.t_out_ms = 0.0;
                ws.audio_player.reset(0.0);
            }
        }
        ws.audio_player.pump(ws.audio_cache, &ws.doc.proj, ws.screen.duration_ms, ws.st.t_out_ms, ws.st.playing and !ws.exp_modal.open);

        ws.renderFrame(win.window, &ui, &pipeline, &layer_comp, &in, win_w, win_h);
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
