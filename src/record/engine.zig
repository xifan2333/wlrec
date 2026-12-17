const std = @import("std");
const c = @import("c");
const common = @import("../common/lib.zig");
const capture = @import("../capture/lib.zig");
const encode = @import("../encode/lib.zig");
const audio = @import("../audio/lib.zig");
const camera = @import("../camera/lib.zig");
const mux = @import("../mux/lib.zig");
const telemetry = @import("../telemetry/lib.zig");

pub const RecordError = error{
    WaylandConnectFailed,
    VaapiInitFailed,
    UnsupportedFormat,
    SurfaceAllocFailed,
    BufferImportFailed,
    FilterInitFailed,
    EncoderInitFailed,
    AudioInitFailed,
    CameraInitFailed,
    TelemetryInitFailed,
    CaptureFailed,
    EncodeFailed,
    UnsupportedTarget,
    MuxInitFailed,
    MuxWriteFailed,
};

pub const RecordConfig = struct {
    output_paths: []const []const u8,
    source: capture.CaptureTarget = .default_output,
    device_path: ?[*:0]const u8 = null,
    fps: u32 = 60,
    qp: u8 = 23,
    qp_explicit: bool = false,
    bitrate: ?u32 = null,
    keyint_secs: u32 = 0,
    cfr: bool = false,
    audio_sources: []const []const u8 = &.{},
    audio_bitrate: u32 = audio.default_bitrate_bps,
    video_opts: []const common.AvOption = &.{},
    audio_opts: []const common.AvOption = &.{},
    mux_opts: []const common.AvOption = &.{},
    paint_cursors: bool = true,
    track_path: ?[]const u8 = null,
    camera: ?camera.CameraTrackSpec = null,
    max_frames: ?u64 = null,
    duration_secs: u64 = 0,
    stop_fd: ?std.posix.fd_t = null,
};

pub const RecordStats = struct {
    frames_captured: u64 = 0,
    frames_encoded: u64 = 0,
    bytes_written: u64 = 0,
    packets_dropped: u64 = 0,
    reconnects: u64 = 0,
    outputs_count: usize = 0,
    /// Outputs that hit a terminal failure (file I/O error or finish failure) and were isolated.
    /// RTMP outages are not counted here: they show up in `packets_dropped` and `reconnects`.
    outputs_failed: usize = 0,
    first_keyframe_seen: bool = false,
    audio_frames_captured: u64 = 0,
    audio_frames_encoded: u64 = 0,
    audio_frames_dropped: u64 = 0,
    audio_packets_dropped: u64 = 0,
    camera_frames_captured: u64 = 0,
    camera_frames_encoded: u64 = 0,
    camera_frames_dropped: u64 = 0,
    camera_failed: bool = false,
    repeated_frames: u64 = 0,
    telemetry_events: u64 = 0,
};

pub const SurfaceSlot = struct {
    surface: encode.ExportedSurface,
    buffer: capture.DmabufBuffer,
};

/// Target bitrate for RTMP outputs when --bitrate is not given.
pub const default_rtmp_bitrate_kbps: u32 = 4500;

/// VBR profile for a target bitrate: the peak is 1.5x the target and the buffer a quarter of it.
fn vbrProfile(kbps: u32) common.RateControlProfile {
    const maxrate = kbps + @max(@as(u32, 1), kbps / 2);
    const bufsize_kb = @max(@as(u32, 1), kbps / 4);
    return common.RateControlProfile.vbr(kbps, maxrate, bufsize_kb);
}

pub fn selectRateControl(config: RecordConfig) common.RateControlProfile {
    if (config.bitrate) |bps| return vbrProfile(@max(@as(u32, 1), bps / 1000));
    if (config.qp_explicit) return common.RateControlProfile.cqp(config.qp);
    for (config.output_paths) |path| {
        if (mux.parseTarget(path)) |target| {
            if (target.sink_type == .rtmp) {
                return vbrProfile(default_rtmp_bitrate_kbps);
            }
        } else |err| {
            std.log.debug("target rate-control fallback for {s}: {s}", .{ path, @errorName(err) });
        }
    }
    return common.RateControlProfile.cqp(config.qp);
}

fn createSurfaceSlots(device: *encode.VaapiDevice, session: *capture.CopyCaptureSession, slots: *[2]SurfaceSlot) !void {
    var initialized: usize = 0;
    errdefer {
        while (initialized > 0) {
            initialized -= 1;
            slots[initialized].buffer.deinit();
            device.destroySurface(&slots[initialized].surface);
        }
    }

    while (initialized < 2) : (initialized += 1) {
        var surf = device.createAndExportSurface(session.advertisedFormats()) catch |err| {
            return if (err == encode.VaapiError.UnsupportedFormat) error.UnsupportedFormat else error.SurfaceAllocFailed;
        };
        errdefer device.destroySurface(&surf);
        const buf = session.importDmabuf(surf.drm_format, surf.planeSlice()) catch return error.BufferImportFailed;

        slots[initialized] = .{
            .surface = surf,
            .buffer = buf,
        };
    }
}

fn destroySurfaceSlots(device: *encode.VaapiDevice, slots: *[2]SurfaceSlot) void {
    for (slots) |*slot| {
        slot.buffer.deinit();
        device.destroySurface(&slot.surface);
    }
}

fn mapMuxError(err: mux.MuxError) (RecordError || error{OutOfMemory}) {
    return switch (err) {
        mux.MuxError.OutOfMemory => error.OutOfMemory,
        mux.MuxError.UnsupportedTarget => error.UnsupportedTarget,
        mux.MuxError.MuxContextAllocFailed,
        mux.MuxError.StreamAllocFailed,
        mux.MuxError.CodecParamsCopyFailed,
        mux.MuxError.OutputOpenFailed,
        mux.MuxError.HeaderWriteFailed,
        mux.MuxError.InvalidOptionFormat,
        mux.MuxError.OptionTooLong,
        mux.MuxError.DictSetFailed,
        mux.MuxError.DictCopyFailed,
        mux.MuxError.UnknownOption,
        => error.MuxInitFailed,
        mux.MuxError.PacketWriteFailed,
        mux.MuxError.TrailerWriteFailed,
        => error.MuxWriteFailed,
    };
}

fn drainEncoderPackets(encoder: *encode.VaapiEncoder, sink: *mux.MuxFanout, stats: *RecordStats) !void {
    while (try encoder.receivePacket()) |pkt_val| {
        var pkt = pkt_val;
        defer pkt.deinit();
        if (pkt.is_keyframe) stats.first_keyframe_seen = true;
        sink.writeVideoPacket(pkt.raw_packet) catch |err| return mapMuxError(err);
        stats.frames_encoded += 1;
    }
}

fn syncMuxStats(sink: *const mux.MuxFanout, stats: *RecordStats) void {
    const m = sink.getStats();
    stats.bytes_written = m.bytes_written;
    stats.packets_dropped = m.packets_dropped;
    stats.reconnects = m.reconnects;
    stats.outputs_count = sink.sinkCount();
    stats.outputs_failed = sink.failedCount();
}

fn mapAudioError(err: audio.AudioPipelineError) (RecordError || error{OutOfMemory}) {
    return if (err == audio.AudioPipelineError.OutOfMemory) error.OutOfMemory else error.AudioInitFailed;
}

fn mapCameraError(err: camera.CameraPipelineError) (RecordError || error{OutOfMemory}) {
    return switch (err) {
        camera.CameraPipelineError.OutOfMemory => error.OutOfMemory,
        camera.CameraPipelineError.UnsupportedTarget => error.UnsupportedTarget,
        else => error.CameraInitFailed,
    };
}

fn initCameraPipelineIfEnabled(
    allocator: std.mem.Allocator,
    config: RecordConfig,
) !?*camera.CameraPipeline {
    const cam = config.camera orelse return null;
    const cp = camera.CameraPipeline.init(allocator, .{
        .device_path = cam.device,
        .output_path = cam.output,
        .drm_device_path = config.device_path,
        .rate_control = common.RateControlProfile.cqp(config.qp),
        .keyint_secs = config.keyint_secs,
        .video_opts = config.video_opts,
        .mux_opts = config.mux_opts,
    }) catch |err| return mapCameraError(err);
    errdefer cp.deinit();
    cp.start() catch |err| return mapCameraError(err);
    return cp;
}

fn writeFanoutAudioPacket(ctx: *anyopaque, track_index: usize, raw_pkt: *const audio.RawPacket) bool {
    const fanout: *mux.MuxFanout = @ptrCast(@alignCast(ctx));
    fanout.writeAudioTrackPacket(track_index, raw_pkt) catch |err| {
        std.log.warn("audio mux write failed (track {}): {s}", .{ track_index, @errorName(err) });
        return false;
    };
    return true;
}

fn selectAudioMode(audio_source_count: usize, sink: *const mux.MuxFanout) audio.AudioMode {
    return if (audio_source_count > 1 and sink.supportsMultiTrackAudio()) .separate else .mixed;
}

fn initAudioPipelineIfEnabled(
    allocator: std.mem.Allocator,
    config: RecordConfig,
    sink: *mux.MuxFanout,
) !?*audio.AudioPipeline {
    if (config.audio_sources.len == 0) return null;
    const packet_sink = audio.AudioPacketSink{
        .ctx = sink,
        .write_fn = writeFanoutAudioPacket,
    };
    const mode = selectAudioMode(config.audio_sources.len, sink);
    const ap = audio.AudioPipeline.init(
        allocator,
        config.audio_sources,
        config.audio_bitrate,
        sink.needsGlobalHeader(),
        mode,
        packet_sink,
        config.audio_opts,
    ) catch |err| return mapAudioError(err);
    errdefer ap.deinit();
    ap.start() catch |err| return mapAudioError(err);
    return ap;
}

fn flushRecording(
    encoder: *encode.VaapiEncoder,
    sink: *mux.MuxFanout,
    maybe_audio: ?*audio.AudioPipeline,
    maybe_camera: ?*camera.CameraPipeline,
    stats: *RecordStats,
) !void {
    encoder.sendFrame(null) catch return error.EncodeFailed;
    try drainEncoderPackets(encoder, sink, stats);

    if (maybe_audio) |ap| {
        ap.stopAndFlush();
        if (ap.hasWriteFailed()) return error.MuxWriteFailed;
        const a_stats = ap.getStats();
        stats.audio_frames_captured = a_stats.frames_captured;
        stats.audio_frames_encoded = a_stats.frames_encoded;
        stats.audio_frames_dropped = a_stats.frames_dropped;
        stats.audio_packets_dropped = a_stats.packets_dropped;
    }

    if (maybe_camera) |cp| {
        cp.stopAndFlush();
        const c_stats = cp.getStats();
        stats.camera_frames_captured = c_stats.frames_captured;
        stats.camera_frames_encoded = c_stats.frames_encoded;
        stats.camera_frames_dropped = c_stats.frames_dropped;
        stats.camera_failed = c_stats.failed;
    }

    sink.finish() catch |err| return mapMuxError(err);
    syncMuxStats(sink, stats);
}

fn isGracefulStop(err: anyerror) bool {
    return err == capture.CaptureError.Interrupted or err == capture.CaptureError.Timeout;
}

fn mapVaapiError(err: encode.VaapiError) (RecordError || error{OutOfMemory}) {
    if (err == encode.VaapiError.OutOfMemory) return error.OutOfMemory;
    return if (err == encode.VaapiError.UnsupportedFormat) error.UnsupportedFormat else error.VaapiInitFailed;
}

fn rebindDeviceAndSlots(
    session: *capture.CopyCaptureSession,
    device: *encode.VaapiDevice,
    slots: *[2]SurfaceSlot,
    stop_fd: ?std.posix.fd_t,
    deadline_ms: ?u64,
) !void {
    session.waitConstraints(stop_fd, deadline_ms) catch |err| {
        if (isGracefulStop(err)) return err;
        if (err == capture.CaptureError.OutOfMemory) return error.OutOfMemory;
        return error.CaptureFailed;
    };

    device.reconfigure(session.width, session.height, session.advertisedFormats()) catch |err| {
        return mapVaapiError(err);
    };

    var new_slots: [2]SurfaceSlot = undefined;
    try createSurfaceSlots(device, session, &new_slots);

    destroySurfaceSlots(device, slots);
    slots.* = new_slots;
}

fn captureFirstFrameWithRetry(
    session: *capture.CopyCaptureSession,
    device: *encode.VaapiDevice,
    slots: *[2]SurfaceSlot,
    deadline_ms: ?u64,
    config: RecordConfig,
) !u64 {
    while (true) {
        return session.captureFrame(&slots[0].buffer, config.stop_fd, deadline_ms) catch |err| {
            if (isGracefulStop(err)) return err;
            if (err != capture.CaptureError.BufferConstraints) return error.CaptureFailed;
            try rebindDeviceAndSlots(session, device, slots, config.stop_fd, deadline_ms);
            continue;
        };
    }
}

fn initFirstFrame(
    session: *capture.CopyCaptureSession,
    device: *encode.VaapiDevice,
    slots: *[2]SurfaceSlot,
    deadline_ms: ?u64,
    clock: *common.VfrClock,
    config: RecordConfig,
    global_header: bool,
) !struct { filter: encode.VaapiFilterGraph, encoder: encode.VaapiEncoder, first_out: encode.FilteredFrame } {
    const pts_ns = try captureFirstFrameWithRetry(session, device, slots, deadline_ms, config);
    _ = clock.registerFrame(pts_ns);

    const enc_dims = encode.filter_graph.transformedDimensions(session.width, session.height, session.frame_transform);
    var filter = encode.VaapiFilterGraph.init(
        device,
        enc_dims.width,
        enc_dims.height,
        session.frame_transform,
    ) catch return error.FilterInitFailed;
    errdefer filter.deinit();

    var first_out = filter.filterSurface(slots[0].surface.surface_id, 0) catch return error.FilterInitFailed;
    errdefer first_out.deinit();

    const rc = selectRateControl(config);
    const gop_size: u32 = if (config.keyint_secs > 0) config.fps *| config.keyint_secs else 0;
    const encoder = encode.VaapiEncoder.initFromFilteredFrame(
        enc_dims.width,
        enc_dims.height,
        &first_out,
        rc,
        config.fps,
        gop_size,
        global_header,
        config.video_opts,
    ) catch return error.EncoderInitFailed;

    return .{ .filter = filter, .encoder = encoder, .first_out = first_out };
}

const HwVideoPipeline = struct {
    session: *capture.CopyCaptureSession,
    device: *encode.VaapiDevice,
    slots: *[2]SurfaceSlot,
    filter: *encode.VaapiFilterGraph,
    encoder: *encode.VaapiEncoder,
    sink: *mux.MuxFanout,
    maybe_audio: ?*audio.AudioPipeline,
    maybe_camera: ?*camera.CameraPipeline,
    maybe_telemetry: ?*telemetry.TelemetryWriter,
    fps: u32,
    stop_fd: ?std.posix.fd_t,
    deadline_ms: ?u64,
    stats: *RecordStats,
    cfr: bool,
    held: ?*c.AVFrame = null,

    fn holdFrame(self: *HwVideoPipeline, src: *const c.AVFrame) void {
        if (self.held == null) self.held = c.av_frame_alloc();
        const dst = self.held orelse return;
        c.av_frame_unref(dst);
        _ = c.av_frame_ref(dst, src);
    }

    /// Re-send the most recent frame so a static screen still produces a constant frame rate.
    fn encodeHeld(self: *HwVideoPipeline, pts_ms: i64) !void {
        const frame = self.held orelse return;
        frame.*.pts = pts_ms;
        self.encoder.sendRawFrame(frame) catch return error.EncodeFailed;
        try drainEncoderPackets(self.encoder, self.sink, self.stats);
        self.stats.repeated_frames += 1;
    }

    fn reinitFilter(self: *HwVideoPipeline) encode.FilterError!void {
        const new_filter = try encode.VaapiFilterGraph.init(
            self.device,
            self.encoder.width,
            self.encoder.height,
            self.session.frame_transform,
        );
        self.filter.deinit();
        self.filter.* = new_filter;
    }

    fn captureSlot(self: *HwVideoPipeline, slot_idx: usize) !u64 {
        return self.captureSlotWithDeadline(slot_idx, self.deadline_ms);
    }

    fn captureSlotWithDeadline(self: *HwVideoPipeline, slot_idx: usize, deadline: ?u64) !u64 {
        return self.session.captureFrame(&self.slots[slot_idx].buffer, self.stop_fd, deadline) catch |err| {
            if (isGracefulStop(err) or err == capture.CaptureError.BufferConstraints) return err;
            return error.CaptureFailed;
        };
    }

    fn rebind(self: *HwVideoPipeline) !void {
        try rebindDeviceAndSlots(self.session, self.device, self.slots, self.stop_fd, self.deadline_ms);
        self.reinitFilter() catch return error.FilterInitFailed;
        if (self.maybe_telemetry) |tw| tw.setDimensions(self.session.width, self.session.height, self.fps);
    }

    fn encodeSlot(self: *HwVideoPipeline, slot_idx: usize, pts_ms: i64) !void {
        if (self.session.frame_transform != self.filter.wl_transform) {
            self.reinitFilter() catch return error.EncodeFailed;
        }
        var out_frame = self.filter.filterSurface(self.slots[slot_idx].surface.surface_id, pts_ms) catch return error.EncodeFailed;
        defer out_frame.deinit();

        self.encoder.sendFrame(&out_frame) catch return error.EncodeFailed;
        if (self.cfr) self.holdFrame(out_frame.raw_frame);
        try drainEncoderPackets(self.encoder, self.sink, self.stats);
    }

    fn flush(self: *HwVideoPipeline) !void {
        try flushRecording(self.encoder, self.sink, self.maybe_audio, self.maybe_camera, self.stats);
    }
};

fn shouldStop(stats: *const RecordStats, config: *const RecordConfig, deadline_ms: ?u64) bool {
    if (common.isFdSignaled(config.stop_fd)) return true;
    if (config.max_frames) |mf| {
        if (stats.frames_captured >= mf) return true;
    }
    if (deadline_ms) |dl| {
        if (common.clock.monotonicMs() >= dl) return true;
    }
    return false;
}

const LoopAction = enum {
    advance,
    retry,
    stop,
};

fn stepSession(
    pipeline: anytype,
    slot_idx: usize,
    clock: *common.VfrClock,
    stats: *RecordStats,
) !LoopAction {
    const pts_ns = pipeline.captureSlot(slot_idx) catch |err| {
        if (isGracefulStop(err)) return .stop;
        if (err != capture.CaptureError.BufferConstraints) return err;
        pipeline.rebind() catch |rebind_err| {
            if (isGracefulStop(rebind_err)) return .stop;
            return rebind_err;
        };
        return .retry;
    };

    if (clock.shouldDrop(pts_ns)) return .advance;

    stats.frames_captured += 1;
    const rel_pts_ns = clock.registerFrame(pts_ns);
    const pts_ms = common.VfrClock.rescaleNs(rel_pts_ns, 1, 1000);
    try pipeline.encodeSlot(slot_idx, pts_ms);
    return .advance;
}

/// Comptime-generic recording loop driver: alternates double-buffered slots, handles
/// `BufferConstraints` rebinding, VFR dropping, graceful stop, and final flush with zero vtable.
fn driveSession(
    pipeline: anytype,
    clock: *common.VfrClock,
    config: *const RecordConfig,
    deadline_ms: ?u64,
    stats: *RecordStats,
) !void {
    var slot_idx: usize = 1;
    while (!shouldStop(stats, config, deadline_ms)) {
        switch (try stepSession(pipeline, slot_idx, clock, stats)) {
            .advance => slot_idx = (slot_idx + 1) % 2,
            .retry => {},
            .stop => break,
        }
    }
    try pipeline.flush();
}

const CfrStep = union(enum) {
    repeat,
    skip,
    stop,
    emit: u64,
};

/// Wait for the next frame up to `capture_deadline`. A timeout means the screen is idle and the
/// caller should repeat the previous picture; `emit` carries the frame's relative timestamp.
fn cfrCapture(
    pipeline: anytype,
    slot_idx: usize,
    capture_deadline: u64,
    next_rel_ns: u64,
    frame_ns: u64,
    start_ns: u64,
    stats: *RecordStats,
) !CfrStep {
    const pts_ns = pipeline.captureSlotWithDeadline(slot_idx, capture_deadline) catch |err| switch (err) {
        error.Timeout => return .repeat,
        error.BufferConstraints => {
            try pipeline.rebind();
            return .skip;
        },
        else => {
            if (isGracefulStop(err)) return .stop;
            return err;
        },
    };
    if (pts_ns < start_ns) return .skip;
    const rel_ns = pts_ns - start_ns;
    // A frame that arrives before the next slot belongs to the frame already emitted.
    if (rel_ns + frame_ns / 2 < next_rel_ns) return .skip;
    stats.frames_captured += 1;
    try pipeline.encodeSlot(slot_idx, @intCast(next_rel_ns / std.time.ns_per_ms));
    return .{ .emit = rel_ns };
}

/// Constant-frame-rate driver: capture with a per-frame deadline and repeat the last frame when
/// the compositor has nothing new, so encoders and live platforms see a fixed cadence.
fn driveSessionCfr(
    pipeline: anytype,
    clock: *common.VfrClock,
    config: *const RecordConfig,
    deadline_ms: ?u64,
    stats: *RecordStats,
) !void {
    const fps = if (config.fps == 0) 30 else config.fps;
    const frame_ns: u64 = std.time.ns_per_s / fps;
    const start_ns = clock.start_ns orelse 0;
    // PTS zero was already submitted from the first frame before this loop starts.
    var next_rel_ns: u64 = frame_ns;
    var slot_idx: usize = 1;

    while (!shouldStop(stats, config, deadline_ms)) {
        const target_ms = (start_ns + next_rel_ns) / std.time.ns_per_ms;
        const capture_deadline: u64 = if (deadline_ms) |dl| @min(dl, target_ms) else target_ms;
        const step = try cfrCapture(pipeline, slot_idx, capture_deadline, next_rel_ns, frame_ns, start_ns, stats);
        switch (step) {
            .repeat => {
                try pipeline.encodeHeld(@intCast(next_rel_ns / std.time.ns_per_ms));
                next_rel_ns += frame_ns;
            },
            .skip => {},
            .stop => break,
            .emit => |rel_ns| {
                slot_idx = (slot_idx + 1) % 2;
                next_rel_ns += frame_ns;
                while (next_rel_ns <= rel_ns) next_rel_ns += frame_ns;
            },
        }
    }
    try pipeline.flush();
}

fn mapCursorKind(kind: capture.CursorEventKind) telemetry.CursorEventKind {
    return switch (kind) {
        .enter => .enter,
        .leave => .leave,
        .move => .move,
        .hotspot => .hotspot,
    };
}

fn onCursorTelemetry(ctx: ?*anyopaque, ev: capture.CursorEvent) void {
    const tw: *telemetry.TelemetryWriter = @ptrCast(@alignCast(ctx));
    tw.recordCursor(.{
        .kind = mapCursorKind(ev.kind),
        .time_ns = ev.time_ns,
        .x = ev.x,
        .y = ev.y,
    });
}

fn initTelemetryIfEnabled(allocator: std.mem.Allocator, config: RecordConfig) !?telemetry.TelemetryWriter {
    const path = config.track_path orelse return null;
    return telemetry.TelemetryWriter.init(allocator, path) catch |err| switch (err) {
        telemetry.TelemetryError.OutOfMemory => error.OutOfMemory,
        else => error.TelemetryInitFailed,
    };
}

fn openFanoutStreams(
    sink: *mux.MuxFanout,
    encoder: *const encode.VaapiEncoder,
    maybe_audio: ?*const audio.AudioPipeline,
    mux_opts: []const common.AvOption,
) !void {
    if (maybe_audio) |ap| {
        var specs: [common.max_audio_sources]mux.AudioTrackSpec = undefined;
        const count = ap.trackCount();
        for (0..count) |i| {
            specs[i] = .{
                .codec_ctx = ap.laneCodecContext(i),
                .title = ap.laneTitle(i),
            };
        }
        sink.openStreamsMulti(encoder.codec_ctx, specs[0..count], mux_opts) catch |err| return mapMuxError(err);
    } else {
        sink.openStreamsMulti(encoder.codec_ctx, &.{}, mux_opts) catch |err| return mapMuxError(err);
    }
}

fn attachTelemetryToSession(
    session: *capture.CopyCaptureSession,
    tw: *telemetry.TelemetryWriter,
    origin_ns: ?u64,
    fps: u32,
) void {
    if (origin_ns) |ns| tw.setOriginNs(ns);
    tw.setDimensions(session.width, session.height, fps);
    if (!session.attachCursorSink(.{ .ctx = tw, .on_event = onCursorTelemetry })) {
        std.log.warn("telemetry: compositor seat exposes no pointer; cursor trajectory unavailable", .{});
    }
}

const Sidecars = struct {
    audio_pipeline: ?*audio.AudioPipeline = null,
    camera_pipeline: ?*camera.CameraPipeline = null,
    telemetry_writer: ?telemetry.TelemetryWriter = null,

    fn init(allocator: std.mem.Allocator, config: RecordConfig, sink: *mux.MuxFanout) !Sidecars {
        const ap = try initAudioPipelineIfEnabled(allocator, config, sink);
        errdefer if (ap) |p| p.deinit();

        const cp = try initCameraPipelineIfEnabled(allocator, config);
        errdefer if (cp) |p| p.deinit();

        const tw = try initTelemetryIfEnabled(allocator, config);
        return .{
            .audio_pipeline = ap,
            .camera_pipeline = cp,
            .telemetry_writer = tw,
        };
    }

    fn deinit(self: *Sidecars) void {
        if (self.telemetry_writer) |*tw| tw.deinit();
        if (self.camera_pipeline) |cp| cp.deinit();
        if (self.audio_pipeline) |ap| ap.deinit();
    }

    fn telemetryPtr(self: *Sidecars) ?*telemetry.TelemetryWriter {
        return if (self.telemetry_writer) |*tw| tw else null;
    }
};

fn runSessionPipeline(
    session: *capture.CopyCaptureSession,
    device: *encode.VaapiDevice,
    slots: *[2]SurfaceSlot,
    config: RecordConfig,
    deadline_ms: ?u64,
    clock: *common.VfrClock,
    sink: *mux.MuxFanout,
    sidecars: *Sidecars,
    stats: *RecordStats,
) !void {
    const init_res = initFirstFrame(
        session,
        device,
        slots,
        deadline_ms,
        clock,
        config,
        sink.needsGlobalHeader(),
    ) catch |err| {
        if (isGracefulStop(err)) return;
        return err;
    };
    var filter = init_res.filter;
    defer filter.deinit();
    var encoder = init_res.encoder;
    defer encoder.deinit();
    stats.frames_captured += 1;

    try openFanoutStreams(sink, &encoder, sidecars.audio_pipeline, config.mux_opts);

    if (clock.start_ns) |ns| {
        if (sidecars.audio_pipeline) |ap| ap.setSessionStartNs(ns);
        if (sidecars.camera_pipeline) |cp| cp.setSessionStartNs(ns);
    }
    // Anchor telemetry origin to VfrClock start before attaching cursor session so t_ms is strictly monotonic.
    if (sidecars.telemetryPtr()) |tw| attachTelemetryToSession(session, tw, clock.start_ns, config.fps);

    var pipeline = HwVideoPipeline{
        .session = session,
        .device = device,
        .slots = slots,
        .filter = &filter,
        .encoder = &encoder,
        .sink = sink,
        .maybe_audio = sidecars.audio_pipeline,
        .maybe_camera = sidecars.camera_pipeline,
        .maybe_telemetry = sidecars.telemetryPtr(),
        .fps = config.fps,
        .stop_fd = config.stop_fd,
        .deadline_ms = deadline_ms,
        .stats = stats,
        .cfr = config.cfr,
    };

    {
        var first_out = init_res.first_out;
        defer first_out.deinit();
        encoder.sendFrame(&first_out) catch return error.EncodeFailed;
        // Seed the CFR repeat frame; PTS zero is this frame.
        if (config.cfr) pipeline.holdFrame(first_out.raw_frame);
    }
    try drainEncoderPackets(&encoder, sink, stats);
    if (config.cfr) {
        try driveSessionCfr(&pipeline, clock, &config, deadline_ms, stats);
    } else {
        try driveSession(&pipeline, clock, &config, deadline_ms, stats);
    }
    if (pipeline.held) |h| {
        var held: ?*c.AVFrame = h;
        c.av_frame_free(&held);
        pipeline.held = null;
    }
}

fn finishTelemetry(
    session: *capture.CopyCaptureSession,
    maybe_telemetry: *?telemetry.TelemetryWriter,
    stats: *RecordStats,
) void {
    const tw = if (maybe_telemetry.*) |*writer| writer else return;
    session.detachCursorSink();
    tw.finish(common.clock.monotonicNs());
    stats.telemetry_events = tw.events_written;
}

/// Run end-to-end zero-copy screen recording session.
pub fn runRecording(allocator: std.mem.Allocator, config: RecordConfig) !RecordStats {
    var stats = RecordStats{};

    var sink = mux.MuxFanout.init(allocator, config.output_paths) catch |err| return mapMuxError(err);
    defer sink.deinit();
    if (config.audio_sources.len > 0 and !sink.supportsAudio()) {
        return error.UnsupportedTarget;
    }

    var sidecars = try Sidecars.init(allocator, config, &sink);
    defer sidecars.deinit();

    var session: capture.CopyCaptureSession = .{};
    session.initWithOptions(allocator, null, .{
        .target = config.source,
        .paint_cursors = config.paint_cursors,
    }) catch |err| {
        if (err == capture.CaptureError.OutOfMemory) return error.OutOfMemory;
        return error.WaylandConnectFailed;
    };
    defer session.deinit();

    var device = encode.VaapiDevice.init(
        allocator,
        config.device_path,
        session.width,
        session.height,
        session.advertisedFormats(),
    ) catch |err| return mapVaapiError(err);
    defer device.deinit();

    var slots: [2]SurfaceSlot = undefined;
    try createSurfaceSlots(&device, &session, &slots);
    defer destroySurfaceSlots(&device, &slots);

    var clock = common.VfrClock.init(config.fps);
    const start_ms = common.clock.monotonicMs();
    const deadline_ms: ?u64 = if (config.duration_secs > 0) start_ms + config.duration_secs * 1000 else null;

    try runSessionPipeline(&session, &device, &slots, config, deadline_ms, &clock, &sink, &sidecars, &stats);
    finishTelemetry(&session, &sidecars.telemetry_writer, &stats);

    return stats;
}

test "RecordStats default values and rate control selection" {
    const stats = RecordStats{};
    try std.testing.expectEqual(@as(u64, 0), stats.frames_captured);
    try std.testing.expectEqual(@as(u64, 0), stats.frames_encoded);
    try std.testing.expectEqual(@as(u64, 0), stats.packets_dropped);
    try std.testing.expectEqual(@as(u64, 0), stats.reconnects);
    try std.testing.expectEqual(false, stats.first_keyframe_seen);

    const cqp_rc = selectRateControl(.{ .output_paths = &.{"a.h264"}, .qp = 21 });
    try std.testing.expectEqual(common.RateControlProfile.Mode.cqp, cqp_rc.mode);
    try std.testing.expectEqual(@as(u8, 21), cqp_rc.qp);

    const rtmp_rc = selectRateControl(.{ .output_paths = &.{"rtmp://127.0.0.1/live/key"} });
    try std.testing.expectEqual(common.RateControlProfile.Mode.vbr, rtmp_rc.mode);
    try std.testing.expectEqual(@as(u32, 4500), rtmp_rc.bitrate_kbps);
    try std.testing.expectEqual(@as(u32, 6750), rtmp_rc.maxrate_kbps);

    const mixed_rc = selectRateControl(.{
        .output_paths = &.{ "archive.mp4", "rtmps://127.0.0.1/live/key" },
    });
    try std.testing.expectEqual(common.RateControlProfile.Mode.vbr, mixed_rc.mode);
    try std.testing.expectEqual(@as(u32, 4500), mixed_rc.bitrate_kbps);

    const vbr_rc = selectRateControl(.{
        .output_paths = &.{ "archive.mp4", "rtmp://127.0.0.1/live/key" },
        .bitrate = 6_000_000,
    });
    try std.testing.expectEqual(common.RateControlProfile.Mode.vbr, vbr_rc.mode);
    try std.testing.expectEqual(@as(u32, 6000), vbr_rc.bitrate_kbps);

    const explicit_qp_rc = selectRateControl(.{
        .output_paths = &.{ "archive.mp4", "rtmp://127.0.0.1/live/key" },
        .qp = 23,
        .qp_explicit = true,
    });
    try std.testing.expectEqual(common.RateControlProfile.Mode.cqp, explicit_qp_rc.mode);
    try std.testing.expectEqual(@as(u8, 23), explicit_qp_rc.qp);

    try std.testing.expectEqual(RecordError.UnsupportedTarget, mapMuxError(mux.MuxError.UnsupportedTarget));
    try std.testing.expectEqual(RecordError.MuxInitFailed, mapMuxError(mux.MuxError.OutputOpenFailed));
    try std.testing.expectEqual(RecordError.MuxWriteFailed, mapMuxError(mux.MuxError.TrailerWriteFailed));
    try std.testing.expectEqual(RecordError.UnsupportedFormat, mapVaapiError(encode.VaapiError.UnsupportedFormat));
    try std.testing.expectEqual(RecordError.VaapiInitFailed, mapVaapiError(encode.VaapiError.DeviceCreateFailed));
    try std.testing.expect(isGracefulStop(capture.CaptureError.Timeout));
    try std.testing.expect(isGracefulStop(capture.CaptureError.Interrupted));
    try std.testing.expect(!isGracefulStop(capture.CaptureError.BufferConstraints));

    try std.testing.expectEqual(RecordError.AudioInitFailed, mapAudioError(audio.AudioPipelineError.EncoderOpenFailed));
    try std.testing.expectEqual(error.OutOfMemory, mapAudioError(audio.AudioPipelineError.OutOfMemory));
    try std.testing.expectEqual(RecordError.CameraInitFailed, mapCameraError(camera.CameraPipelineError.OpenFailed));
    try std.testing.expectEqual(RecordError.UnsupportedTarget, mapCameraError(camera.CameraPipelineError.UnsupportedTarget));
    try std.testing.expectEqual(error.OutOfMemory, mapCameraError(camera.CameraPipelineError.OutOfMemory));

    try std.testing.expect(try initCameraPipelineIfEnabled(std.testing.allocator, .{ .output_paths = &.{"out.mp4"} }) == null);
    try std.testing.expectError(
        RecordError.UnsupportedTarget,
        initCameraPipelineIfEnabled(std.testing.allocator, .{
            .output_paths = &.{"out.mp4"},
            .camera = .{
                .device = "/dev/video_wlrec_nonexistent",
                .output = "rtmp://127.0.0.1/live/cam",
            },
        }),
    );

    try std.testing.expectError(
        RecordError.UnsupportedTarget,
        runRecording(std.testing.allocator, .{
            .output_paths = &.{"/tmp/wlrec-raw-reject.h264"},
            .audio_sources = &.{"@DEFAULT_MONITOR@"},
        }),
    );

    try std.testing.expectError(
        RecordError.UnsupportedTarget,
        runRecording(std.testing.allocator, .{
            .output_paths = &.{ "/tmp/wlrec-mix-a.h264", "/tmp/wlrec-mix-b.mp4" },
        }),
    );

    var wake = try common.EventFd.init();
    defer wake.deinit();
    const stop_cfg = RecordConfig{ .output_paths = &.{"out.mp4"}, .stop_fd = wake.fd };
    try std.testing.expect(!shouldStop(&stats, &stop_cfg, null));
    wake.signaler().notify();
    try std.testing.expect(shouldStop(&stats, &stop_cfg, null));
}

const FakeStep = union(enum) {
    frame: u64,
    timeout,
    constraints,
    interrupted,
    fatal,
};

const FakeVideoPipeline = struct {
    steps: []const FakeStep,
    cursor: usize = 0,
    rebind_err: ?anyerror = null,
    rebinds: usize = 0,
    flushes: usize = 0,
    encoded_slots: [8]usize = @splat(99),
    encoded_pts_ms: [8]i64 = @splat(-1),
    encoded_count: usize = 0,
    held_pts_ms: [8]i64 = @splat(-1),
    held_count: usize = 0,

    fn captureSlot(self: *FakeVideoPipeline, slot_idx: usize) !u64 {
        return self.captureSlotWithDeadline(slot_idx, null);
    }

    fn captureSlotWithDeadline(self: *FakeVideoPipeline, _: usize, _: ?u64) !u64 {
        if (self.cursor >= self.steps.len) return capture.CaptureError.Interrupted;
        const step = self.steps[self.cursor];
        self.cursor += 1;
        return switch (step) {
            .frame => |pts_ns| pts_ns,
            .timeout => capture.CaptureError.Timeout,
            .constraints => capture.CaptureError.BufferConstraints,
            .interrupted => capture.CaptureError.Interrupted,
            .fatal => error.CaptureFailed,
        };
    }

    fn rebind(self: *FakeVideoPipeline) !void {
        self.rebinds += 1;
        if (self.rebind_err) |err| return err;
    }

    fn encodeSlot(self: *FakeVideoPipeline, slot_idx: usize, pts_ms: i64) !void {
        self.encoded_slots[self.encoded_count] = slot_idx;
        self.encoded_pts_ms[self.encoded_count] = pts_ms;
        self.encoded_count += 1;
    }

    fn encodeHeld(self: *FakeVideoPipeline, pts_ms: i64) !void {
        self.held_pts_ms[self.held_count] = pts_ms;
        self.held_count += 1;
    }

    fn flush(self: *FakeVideoPipeline) !void {
        self.flushes += 1;
    }
};

test "driveSession alternates slots, retries same slot on BufferConstraints, and drops VFR excess" {
    const steps = [_]FakeStep{
        .constraints,
        .{ .frame = 1_000_000_000 }, // t0 -> slot 1 (retried after rebind), pts 0 ms
        .{ .frame = 1_005_000_000 }, // 5 ms < 16.6 ms @ 60fps -> VFR dropped (slot 0)
        .{ .frame = 1_030_000_000 }, // 30 ms -> slot 1, pts 30 ms
        .{ .frame = 1_060_000_000 }, // 60 ms -> slot 0, pts 60 ms
    };
    var fake = FakeVideoPipeline{ .steps = &steps };
    var clock = common.VfrClock.init(60);
    const cfg = RecordConfig{ .output_paths = &.{"out.mp4"}, .max_frames = 3 };
    var stats = RecordStats{};

    try driveSession(&fake, &clock, &cfg, null, &stats);

    try std.testing.expectEqual(@as(usize, 1), fake.rebinds);
    try std.testing.expectEqual(@as(usize, 1), fake.flushes);
    try std.testing.expectEqual(@as(u64, 3), stats.frames_captured);
    try std.testing.expectEqual(@as(usize, 3), fake.encoded_count);
    try std.testing.expectEqualSlices(usize, &.{ 1, 1, 0 }, fake.encoded_slots[0..3]);
    try std.testing.expectEqualSlices(i64, &.{ 0, 30, 60 }, fake.encoded_pts_ms[0..3]);
}

test "driveSession flushes on graceful Interrupted/rebind-Interrupted and aborts on fatal error" {
    // Interrupted during rebind still flushes cleanly.
    const rebind_int_steps = [_]FakeStep{.constraints};
    var fake_int = FakeVideoPipeline{
        .steps = &rebind_int_steps,
        .rebind_err = capture.CaptureError.Interrupted,
    };
    var clock = common.VfrClock.init(60);
    const cfg = RecordConfig{ .output_paths = &.{"out.mp4"} };
    var stats = RecordStats{};
    try driveSession(&fake_int, &clock, &cfg, null, &stats);
    try std.testing.expectEqual(@as(usize, 1), fake_int.rebinds);
    try std.testing.expectEqual(@as(usize, 1), fake_int.flushes);

    // Fatal capture error propagates without calling flush.
    const fatal_steps = [_]FakeStep{.fatal};
    var fake_fatal = FakeVideoPipeline{ .steps = &fatal_steps };
    try std.testing.expectError(error.CaptureFailed, driveSession(&fake_fatal, &clock, &cfg, null, &stats));
    try std.testing.expectEqual(@as(usize, 0), fake_fatal.flushes);
}

test "onCursorTelemetry bridges capture cursor events into TelemetryWriter" {
    const path = "/tmp/wlrec-engine-cursor-bridge-test.jsonl";
    defer _ = std.os.linux.unlink(path);

    var tw = try telemetry.TelemetryWriter.init(std.testing.allocator, path);
    defer tw.deinit();
    tw.setOriginNs(1_000_000_000);
    tw.setDimensions(1920, 1080, 60);

    onCursorTelemetry(&tw, .{ .kind = .enter, .time_ns = 1_005_000_000 });
    onCursorTelemetry(&tw, .{ .kind = .move, .time_ns = 1_010_000_000, .x = 960, .y = 540 });
    onCursorTelemetry(&tw, .{ .kind = .hotspot, .time_ns = 1_012_000_000, .x = 3, .y = 5 });
    onCursorTelemetry(&tw, .{ .kind = .leave, .time_ns = 1_020_000_000 });
    tw.finish(1_025_000_000);

    try std.testing.expect(!tw.write_failed);
    try std.testing.expectEqual(@as(u64, 4), tw.events_written);
}

test "driveSessionCfr advances PTS strictly on early frames and repeats on timeout" {
    const start_ns: u64 = 1_000_000_000;
    const ms = std.time.ns_per_ms;
    // At 30 fps (frame_ns = 33.33 ms):
    // - 20 ms arrives within half a frame of slot 1 (33 ms) -> emits at 33 ms and MUST advance to 66 ms
    // - 36 ms arrives before slot 2's window (66 - 16.6 = 50 ms) -> skipped, must not duplicate 33 ms
    // - 55 ms arrives within slot 2's window -> emits at 66 ms and advances to 99 ms (3 * 33_333_333 ns)
    // - timeout -> repeats held frame at 99 ms and advances to 133 ms
    const steps = [_]FakeStep{
        .{ .frame = start_ns + 20 * ms },
        .{ .frame = start_ns + 36 * ms },
        .{ .frame = start_ns + 55 * ms },
        .timeout,
        .interrupted,
    };
    var fake = FakeVideoPipeline{ .steps = &steps };
    var clock = common.VfrClock.init(30);
    _ = clock.registerFrame(start_ns);
    const cfg = RecordConfig{ .output_paths = &.{"out.flv"}, .fps = 30, .cfr = true };
    var stats = RecordStats{};

    try driveSessionCfr(&fake, &clock, &cfg, null, &stats);

    try std.testing.expectEqual(@as(usize, 1), fake.flushes);
    try std.testing.expectEqual(@as(usize, 2), fake.encoded_count);
    try std.testing.expectEqualSlices(i64, &.{ 33, 66 }, fake.encoded_pts_ms[0..2]);
    try std.testing.expectEqual(@as(usize, 1), fake.held_count);
    try std.testing.expectEqualSlices(i64, &.{99}, fake.held_pts_ms[0..1]);
}
