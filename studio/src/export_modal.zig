const std = @import("std");
const engine = @import("engine");
const theme = @import("theme.zig");
const gpu_ui = @import("gpu_ui.zig");
const icons = @import("icons.zig");
const widgets = @import("widgets.zig");
const document = @import("document.zig");

const Rect = theme.Rect;
const GpuUi = gpu_ui.GpuUi;
const UiInput = widgets.UiInput;

pub const JobStatus = enum(u8) {
    idle = 0,
    running = 1,
    done = 2,
    cancelled = 3,
    failed = 4,
};

const WorkerPayload = struct {
    allocator: std.mem.Allocator,
    modal: *ExportModal,
    json_snap: []u8,
    out_path: []u8,
    encoder: engine.exporter.EncoderChoice,
    qp: u8,
};

fn fmtBuf(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch "";
}

fn defaultOutputPath(project_path: []const u8, dst: *[512]u8) usize {
    const dir = std.fs.path.dirname(project_path) orelse ".";
    const s = std.fmt.bufPrint(dst, "{s}/export.mp4", .{dir}) catch return 0;
    return s.len;
}

/// In-process background zero-copy VA-API / libx264 exporter modal with live atomic progress.
pub const ExportModal = struct {
    allocator: std.mem.Allocator,
    open: bool = false,
    encoder: engine.exporter.EncoderChoice = .auto,
    qp: u8 = 23,
    out_buf: [512]u8 = @splat(0),
    out_len: usize = 0,

    status: std.atomic.Value(u8) = std.atomic.Value(u8).init(@backingInt(JobStatus.idle)),
    progress: engine.exporter.ExportProgress = .{},
    frames_out: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    used_vaapi: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    pub fn init(allocator: std.mem.Allocator, project_path: []const u8) !*ExportModal {
        const self = try allocator.create(ExportModal);
        self.* = .{ .allocator = allocator };
        self.out_len = defaultOutputPath(project_path, &self.out_buf);
        return self;
    }

    pub fn deinit(self: *ExportModal) void {
        self.progress.cancel.store(true, .release);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        self.allocator.destroy(self);
    }

    pub fn currentStatus(self: *const ExportModal) JobStatus {
        return @fromBackingInt(@intCast(self.status.load(.acquire)));
    }

    fn reclaimFinishedThread(self: *ExportModal) void {
        if (self.thread != null and self.currentStatus() != .running) {
            self.thread.?.join();
            self.thread = null;
        }
    }

    pub fn startExport(self: *ExportModal, doc: *document.Document) !void {
        self.reclaimFinishedThread();
        if (self.currentStatus() == .running) return;

        const snap = try doc.serializeJson(self.allocator);
        errdefer self.allocator.free(snap);
        const out_copy = try self.allocator.dupe(u8, self.out_buf[0..self.out_len]);
        errdefer self.allocator.free(out_copy);

        const payload = try self.allocator.create(WorkerPayload);
        errdefer self.allocator.destroy(payload);
        payload.* = .{
            .allocator = self.allocator,
            .modal = self,
            .json_snap = snap,
            .out_path = out_copy,
            .encoder = self.encoder,
            .qp = self.qp,
        };

        self.progress.frames_done.store(0, .release);
        self.progress.total_frames.store(0, .release);
        self.progress.cancel.store(false, .release);
        self.status.store(@backingInt(JobStatus.running), .release);
        errdefer self.status.store(@backingInt(JobStatus.failed), .release);
        self.thread = try std.Thread.spawn(.{}, workerMain, .{payload});
    }

    fn workerMain(payload: *WorkerPayload) void {
        const alloc = payload.allocator;
        const modal = payload.modal;
        defer {
            alloc.free(payload.json_snap);
            alloc.free(payload.out_path);
            alloc.destroy(payload);
        }

        var proj = engine.project.parseProjectJson(alloc, payload.json_snap, null) catch {
            modal.status.store(@backingInt(JobStatus.failed), .release);
            return;
        };
        defer proj.deinit();

        const res = engine.exporter.exportLoadedProject(alloc, &proj, .{
            .project_path = "",
            .output_path = payload.out_path,
            .encoder = payload.encoder,
            .qp = payload.qp,
            .progress = &modal.progress,
        });
        if (res) |stats| {
            modal.frames_out.store(stats.frames_rendered, .release);
            modal.used_vaapi.store(std.mem.startsWith(u8, stats.backend, "vaapi"), .release);
            modal.status.store(@backingInt(JobStatus.done), .release);
        } else |err| {
            if (err == engine.exporter.ExportError.Cancelled) {
                modal.status.store(@backingInt(JobStatus.cancelled), .release);
            } else {
                std.log.err("wlrec-studio: export failed: {s}", .{@errorName(err)});
                modal.status.store(@backingInt(JobStatus.failed), .release);
            }
        }
    }

    fn drawProgressSection(self: *const ExportModal, ui: *GpuUi, ix: f32, y: f32, iw: f32, status: JobStatus) void {
        const done = self.progress.frames_done.load(.acquire);
        const total = self.progress.total_frames.load(.acquire);
        const frac: f32 = if (total > 0) std.math.clamp(@as(f32, @floatFromInt(done)) / @as(f32, @floatFromInt(total)), 0.0, 1.0) else 0.0;

        var buf: [64]u8 = undefined;
        const msg: []const u8 = switch (status) {
            .idle => self.out_buf[0..self.out_len],
            .running => fmtBuf(&buf, "渲染中 {}/{} ({d:.0}%)", .{ done, total, frac * 100.0 }),
            .done => fmtBuf(&buf, "完成 · {} 帧 · {s}", .{ self.frames_out.load(.acquire), if (self.used_vaapi.load(.acquire)) "VA-API" else "libx264" }),
            .cancelled => "已取消",
            .failed => "导出失败",
        };
        const col = switch (status) {
            .done => theme.palette.emerald,
            .failed => theme.palette.danger_text,
            else => theme.palette.muted,
        };
        ui.text(ix, y, 11, msg, col);

        const bar = Rect{ .x = ix, .y = y + 20.0, .w = iw, .h = 6.0 };
        ui.rect(bar, theme.palette.surface_hover, 3.0, theme.palette.transparent, 0.0, 0.0);
        const fill_w = if (status == .done) iw else iw * frac;
        if (fill_w > 1.0) {
            const fill_col = if (status == .done) theme.palette.emerald else theme.palette.primary_bg;
            ui.rect(.{ .x = bar.x, .y = bar.y, .w = fill_w, .h = bar.h }, fill_col, 3.0, theme.palette.transparent, 0.0, 0.0);
        }
    }

    fn drawFooterButtons(self: *ExportModal, ui: *GpuUi, in: *const UiInput, box: Rect, is_running: bool, doc: *document.Document) void {
        const by = box.y + box.h - 42.0;
        if (is_running) {
            if (widgets.button(ui, in, .{ .x = box.x + box.w - 92.0, .y = by, .w = 72.0, .h = 28.0 }, "取消", .danger)) {
                self.progress.cancel.store(true, .release);
            }
            return;
        }
        if (widgets.button(ui, in, .{ .x = box.x + box.w - 168.0, .y = by, .w = 64.0, .h = 28.0 }, "关闭", .default)) {
            self.open = false;
        }
        if (widgets.iconTextButton(ui, in, .{ .x = box.x + box.w - 98.0, .y = by, .w = 78.0, .h = 28.0 }, icons.export_up, theme.palette.primary_fg, "导出", .primary)) {
            self.startExport(doc) catch |err| {
                std.log.err("wlrec-studio: failed to start export: {s}", .{@errorName(err)});
                self.status.store(@backingInt(JobStatus.failed), .release);
            };
        }
    }

    pub fn draw(self: *ExportModal, ui: *GpuUi, in: *const UiInput, win_w: f32, win_h: f32, doc: *document.Document) void {
        self.reclaimFinishedThread();
        if (!self.open) return;

        ui.flushBatches();
        ui.rect(.{ .x = 0, .y = 0, .w = win_w, .h = win_h }, theme.hex("000000", 0.72), 0.0, theme.palette.transparent, 0.0, 0.0);

        const mw: f32 = 380.0;
        const mh: f32 = 248.0;
        const box = Rect{ .x = @round((win_w - mw) * 0.5), .y = @round((win_h - mh) * 0.5), .w = mw, .h = mh };
        ui.rect(box, theme.palette.card, 12.0, theme.palette.border_strong, 1.0, 26.0);

        const ix = box.x + 20.0;
        const iw = mw - 40.0;
        const status = self.currentStatus();
        const is_running = status == .running;

        ui.text(ix, box.y + 18.0, 14, "导出", theme.palette.fg);
        var spec_buf: [64]u8 = undefined;
        const spec_t = fmtBuf(&spec_buf, "{}×{} · {} fps", .{ doc.proj.output.width, doc.proj.output.height, doc.proj.output.fps });
        ui.text(ix, box.y + 40.0, 11, spec_t, theme.palette.muted);

        if (!is_running and widgets.iconButton(ui, in, .{ .x = box.x + mw - 38.0, .y = box.y + 14.0, .w = 24.0, .h = 24.0 }, icons.close, 14, .ghost)) {
            self.open = false;
        }

        ui.text(ix, box.y + 66.0, 11, "编码器", theme.palette.muted);
        const enc_labels = [_][]const u8{ "自动", "VA-API", "libx264" };
        if (widgets.segmentedRow(ui, in, .{ .x = ix, .y = box.y + 84.0, .w = iw, .h = 26.0 }, &enc_labels, @backingInt(self.encoder), false)) |picked| {
            if (!is_running) self.encoder = @fromBackingInt(@intCast(picked));
        }

        ui.text(ix, box.y + 118.0, 11, "画质", theme.palette.muted);
        const qps = [_]u8{ 18, 23, 28 };
        const qp_labels = [_][]const u8{ "高画质", "标准", "轻量" };
        const qp_idx: usize = if (self.qp <= 19) 0 else if (self.qp <= 25) 1 else 2;
        if (widgets.segmentedRow(ui, in, .{ .x = ix, .y = box.y + 136.0, .w = iw, .h = 26.0 }, &qp_labels, qp_idx, false)) |picked| {
            if (!is_running) self.qp = qps[picked];
        }

        self.drawProgressSection(ui, ix, box.y + 172.0, iw, status);
        self.drawFooterButtons(ui, in, box, is_running, doc);
    }
};

test "ExportModal resolves default output path and renders modal states headlessly" {
    var modal = try ExportModal.init(std.testing.allocator, "/tmp/demo/project.json");
    defer modal.deinit();
    try std.testing.expectEqualStrings("/tmp/demo/export.mp4", modal.out_buf[0..modal.out_len]);

    const json =
        \\{"version":"wlrec.project/v1","output":{"width":1280,"height":720,"fps":30},"sources":{"screen":"a.mp4"}}
    ;
    var doc = try document.Document.initFromJson(std.testing.allocator, json, "/tmp/demo");
    defer doc.deinit();

    var ui = try GpuUi.initHeadless(std.testing.allocator);
    defer ui.deinit();
    modal.open = true;
    var in = UiInput{};
    ui.beginFrame(1280, 720);
    modal.draw(&ui, &in, 1280, 720, &doc);
    ui.flushBatches();
    try std.testing.expect(ui.total_rects >= 8);
    try std.testing.expect(ui.total_glyphs >= 10);
}
