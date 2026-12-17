const std = @import("std");
const c = @import("c");
const common = @import("../common/lib.zig");
const encode = @import("../encode/lib.zig");
const mux = @import("../mux/lib.zig");
const v4l2 = @import("v4l2.zig");

const averror_eagain: c_int = -@as(c_int, @backingInt(std.posix.E.AGAIN));

pub const CameraPipelineError = error{
    OutOfMemory,
    UnsupportedTarget,
    VaapiDeviceInitFailed,
    DecoderInitFailed,
    FilterInitFailed,
    FilterProcessFailed,
    EncoderInitFailed,
    EncodeDrainFailed,
    MuxInitFailed,
    ThreadSpawnFailed,
} || v4l2.V4l2Error || common.EventFdError || common.RateControlError;

const StageInitError = CameraPipelineError || encode.EncoderError || mux.MuxError;

pub const CameraTrackSpec = struct {
    device: []const u8,
    output: []const u8,
};

pub const CameraConfig = struct {
    device_path: []const u8,
    output_path: []const u8,
    drm_device_path: ?[*:0]const u8 = null,
    rate_control: common.RateControlProfile = common.RateControlProfile.cqp(23),
    keyint_secs: u32 = 0,
    video_opts: []const common.AvOption = &.{},
    mux_opts: []const common.AvOption = &.{},
};

pub const CameraStats = struct {
    frames_captured: u64 = 0,
    frames_encoded: u64 = 0,
    frames_dropped: u64 = 0,
    failed: bool = false,
};

/// Pure monotonic timestamp aligner anchoring V4L2 frames to the shared `VfrClock` origin `t0`.
pub const CameraTimestampAligner = struct {
    last_pts_ms: i64 = -1,

    pub fn mapPtsMs(self: *CameraTimestampAligner, frame_pts_ns: u64, session_start_ns: u64) ?i64 {
        if (session_start_ns == 0 or frame_pts_ns < session_start_ns) return null;
        const rel_ns = frame_pts_ns - session_start_ns;
        var pts_ms = common.VfrClock.rescaleNs(rel_ns, 1, 1000);
        if (pts_ms <= self.last_pts_ms) {
            pts_ms = self.last_pts_ms + 1;
        }
        self.last_pts_ms = pts_ms;
        return pts_ms;
    }
};

/// Copy packed YUYV422 rows into a writable FFmpeg `AVFrame` respecting destination `linesize`.
pub fn copyYuyvToFrame(src: []const u8, width: u32, height: u32, dst_frame: *c.AVFrame) bool {
    const row_bytes: usize = @as(usize, width) * 2;
    const needed: usize = row_bytes * @as(usize, height);
    if (src.len < needed) return false;
    if (dst_frame.*.data[0] == null or dst_frame.*.linesize[0] < @as(c_int, @intCast(row_bytes))) return false;

    const dst_stride: usize = @intCast(dst_frame.*.linesize[0]);
    const dst_ptr = dst_frame.*.data[0];
    for (0..height) |y| {
        const src_off = y * row_bytes;
        const dst_off = y * dst_stride;
        @memcpy(dst_ptr[dst_off .. dst_off + row_bytes], src[src_off .. src_off + row_bytes]);
    }
    return true;
}

const MjpegDecoder = struct {
    ctx: *c.AVCodecContext,
    pkt: *c.AVPacket,

    fn init() CameraPipelineError!MjpegDecoder {
        const codec = c.avcodec_find_decoder(c.AV_CODEC_ID_MJPEG) orelse return CameraPipelineError.DecoderInitFailed;
        var ctx: ?*c.AVCodecContext = c.avcodec_alloc_context3(codec) orelse return CameraPipelineError.DecoderInitFailed;
        errdefer c.avcodec_free_context(&ctx);

        ctx.?.thread_count = 2;
        if (c.avcodec_open2(ctx.?, codec, null) < 0) return CameraPipelineError.DecoderInitFailed;

        var pkt: ?*c.AVPacket = c.av_packet_alloc() orelse return CameraPipelineError.OutOfMemory;
        errdefer c.av_packet_free(&pkt);

        return .{ .ctx = ctx.?, .pkt = pkt.? };
    }

    fn deinit(self: *MjpegDecoder) void {
        var pkt: ?*c.AVPacket = self.pkt;
        c.av_packet_free(&pkt);
        var ctx: ?*c.AVCodecContext = self.ctx;
        c.avcodec_free_context(&ctx);
    }

    /// Decode one MJPEG frame into `out_frame`. Returns false on corrupt/incomplete USB frames.
    fn decode(self: *MjpegDecoder, data: []const u8, out_frame: *c.AVFrame) bool {
        if (data.len == 0 or data.len > std.math.maxInt(c_int)) return false;
        c.av_packet_unref(self.pkt);
        if (c.av_new_packet(self.pkt, @intCast(data.len)) < 0) return false;
        @memcpy(self.pkt.*.data[0..data.len], data);

        if (c.avcodec_send_packet(self.ctx, self.pkt) < 0) return false;

        c.av_frame_unref(out_frame);
        const rc = c.avcodec_receive_frame(self.ctx, out_frame);
        if (rc == averror_eagain or rc < 0) return false;
        return out_frame.*.width > 0 and out_frame.*.height > 0;
    }
};

/// Software YUV -> BT.709 limited-range NV12 -> VAAPI `hwupload` filter graph.
const SwToVaapiFilter = struct {
    graph: *c.AVFilterGraph,
    in_ctx: *c.AVFilterContext,
    out_ctx: *c.AVFilterContext,
    in_format: c_int,
    in_width: c_int,
    in_height: c_int,

    fn createFilter(
        graph: *c.AVFilterGraph,
        filter_name: [*:0]const u8,
        inst_name: [*:0]const u8,
        args: ?[*:0]const u8,
        hw_dev: ?*c.AVBufferRef,
    ) CameraPipelineError!*c.AVFilterContext {
        const flt = c.avfilter_get_by_name(filter_name) orelse return CameraPipelineError.FilterInitFailed;
        const ctx = c.avfilter_graph_alloc_filter(graph, flt, inst_name) orelse return CameraPipelineError.FilterInitFailed;
        if (hw_dev) |dev| {
            ctx.*.hw_device_ctx = c.av_buffer_ref(dev) orelse return CameraPipelineError.OutOfMemory;
        }
        if (c.avfilter_init_str(ctx, args) < 0) return CameraPipelineError.FilterInitFailed;
        return ctx;
    }

    fn applyOptionalColorParams(par: anytype, colorspace: c.enum_AVColorSpace, color_range: c.enum_AVColorRange) void {
        const Par = @typeInfo(@TypeOf(par)).pointer.child;
        if (comptime @hasField(Par, "color_space")) {
            par.*.color_space = colorspace;
        }
        if (comptime @hasField(Par, "color_range")) {
            par.*.color_range = color_range;
        }
    }

    fn createSrcFilter(
        graph: *c.AVFilterGraph,
        sample_frame: *const c.AVFrame,
    ) CameraPipelineError!*c.AVFilterContext {
        const flt = c.avfilter_get_by_name("buffer") orelse return CameraPipelineError.FilterInitFailed;
        const ctx = c.avfilter_graph_alloc_filter(graph, flt, "cam_in") orelse return CameraPipelineError.FilterInitFailed;
        const par = c.av_buffersrc_parameters_alloc() orelse return CameraPipelineError.FilterInitFailed;
        defer c.av_free(par);

        par.*.format = sample_frame.*.format;
        par.*.width = sample_frame.*.width;
        par.*.height = sample_frame.*.height;
        applyOptionalColorParams(par, sample_frame.*.colorspace, sample_frame.*.color_range);
        par.*.time_base = c.AVRational{ .num = 1, .den = 1000 };
        par.*.sample_aspect_ratio = c.AVRational{ .num = 1, .den = 1 };
        if (c.av_buffersrc_parameters_set(ctx, par) < 0) return CameraPipelineError.FilterInitFailed;
        if (c.avfilter_init_str(ctx, null) < 0) return CameraPipelineError.FilterInitFailed;
        return ctx;
    }

    fn init(
        hw_device_ctx: *c.AVBufferRef,
        sample_frame: *const c.AVFrame,
    ) CameraPipelineError!SwToVaapiFilter {
        var graph: ?*c.AVFilterGraph = c.avfilter_graph_alloc() orelse return CameraPipelineError.FilterInitFailed;
        errdefer c.avfilter_graph_free(&graph);

        const in_ctx = try createSrcFilter(graph.?, sample_frame);
        const scale_ctx = try createFilter(
            graph.?,
            "scale",
            "cam_scale",
            "out_color_matrix=bt709:out_range=tv",
            null,
        );
        const fmt_ctx = try createFilter(graph.?, "format", "cam_fmt", "pix_fmts=nv12", null);
        const upload_ctx = try createFilter(graph.?, "hwupload", "cam_upload", null, hw_device_ctx);
        const out_ctx = try createFilter(graph.?, "buffersink", "cam_out", null, null);

        if (c.avfilter_link(in_ctx, 0, scale_ctx, 0) < 0) return CameraPipelineError.FilterInitFailed;
        if (c.avfilter_link(scale_ctx, 0, fmt_ctx, 0) < 0) return CameraPipelineError.FilterInitFailed;
        if (c.avfilter_link(fmt_ctx, 0, upload_ctx, 0) < 0) return CameraPipelineError.FilterInitFailed;
        if (c.avfilter_link(upload_ctx, 0, out_ctx, 0) < 0) return CameraPipelineError.FilterInitFailed;
        if (c.avfilter_graph_config(graph.?, null) < 0) return CameraPipelineError.FilterInitFailed;

        return .{
            .graph = graph.?,
            .in_ctx = in_ctx,
            .out_ctx = out_ctx,
            .in_format = sample_frame.*.format,
            .in_width = sample_frame.*.width,
            .in_height = sample_frame.*.height,
        };
    }

    fn deinit(self: *SwToVaapiFilter) void {
        var g: ?*c.AVFilterGraph = self.graph;
        c.avfilter_graph_free(&g);
    }

    fn matches(self: *const SwToVaapiFilter, frame: *const c.AVFrame) bool {
        return frame.*.format == self.in_format and frame.*.width == self.in_width and frame.*.height == self.in_height;
    }

    fn upload(self: *SwToVaapiFilter, sw_frame: *c.AVFrame, pts_ms: i64) CameraPipelineError!encode.FilteredFrame {
        sw_frame.*.pts = pts_ms;
        if (c.av_buffersrc_add_frame_flags(self.in_ctx, sw_frame, c.AV_BUFFERSRC_FLAG_KEEP_REF) < 0) {
            return CameraPipelineError.FilterProcessFailed;
        }
        var out_frame: ?*c.AVFrame = c.av_frame_alloc() orelse return CameraPipelineError.OutOfMemory;
        errdefer c.av_frame_free(&out_frame);

        if (c.av_buffersink_get_frame(self.out_ctx, out_frame.?) < 0) {
            return CameraPipelineError.FilterProcessFailed;
        }
        return .{ .raw_frame = out_frame.? };
    }
};

const EncodeStage = struct {
    filter: SwToVaapiFilter,
    encoder: encode.VaapiEncoder,

    fn deinit(self: *EncodeStage) void {
        self.encoder.deinit();
        self.filter.deinit();
    }
};

fn mapMuxInitError(err: mux.MuxError) CameraPipelineError {
    return switch (err) {
        mux.MuxError.OutOfMemory => CameraPipelineError.OutOfMemory,
        mux.MuxError.UnsupportedTarget => CameraPipelineError.UnsupportedTarget,
        else => CameraPipelineError.MuxInitFailed,
    };
}

/// Independent background webcam capture -> decode -> VAAPI H.264 encode -> container mux pipeline.
/// Runtime I/O/device faults are isolated so the main screen recording never aborts.
pub const CameraPipeline = struct {
    allocator: std.mem.Allocator,
    capture: v4l2.V4l2Capture,
    hw_device_ctx: *c.AVBufferRef,
    mjpeg_decoder: ?MjpegDecoder,
    sink: mux.MuxSink,
    rate_control: common.RateControlProfile,
    keyint_secs: u32,
    video_opts: []const common.AvOption,
    mux_opts: []const common.AvOption,
    stop_ev: common.EventFd,

    thread: ?std.Thread = null,
    session_start_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    frames_captured: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    frames_encoded: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    frames_dropped: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn init(allocator: std.mem.Allocator, config: CameraConfig) CameraPipelineError!*CameraPipeline {
        try config.rate_control.validate();

        var sink = mux.MuxSink.init(allocator, config.output_path) catch |err| return mapMuxInitError(err);
        errdefer sink.deinit();
        if (sink.isRtmp()) return CameraPipelineError.UnsupportedTarget;

        var stop_ev = try common.EventFd.init();
        errdefer stop_ev.deinit();

        var cap = try v4l2.V4l2Capture.init(config.device_path);
        errdefer cap.deinit();

        const drm_path = config.drm_device_path orelse encode.default_drm_device.ptr;
        var hw_dev: ?*c.AVBufferRef = null;
        if (c.av_hwdevice_ctx_create(&hw_dev, c.AV_HWDEVICE_TYPE_VAAPI, drm_path, null, 0) < 0 or hw_dev == null) {
            return CameraPipelineError.VaapiDeviceInitFailed;
        }
        errdefer c.av_buffer_unref(&hw_dev);

        var decoder: ?MjpegDecoder = if (cap.pixel_format == .mjpg) try MjpegDecoder.init() else null;
        errdefer if (decoder) |*dec| dec.deinit();

        const self = allocator.create(CameraPipeline) catch return CameraPipelineError.OutOfMemory;
        self.* = .{
            .allocator = allocator,
            .capture = cap,
            .hw_device_ctx = hw_dev.?,
            .mjpeg_decoder = decoder,
            .sink = sink,
            .rate_control = config.rate_control,
            .keyint_secs = config.keyint_secs,
            .video_opts = config.video_opts,
            .mux_opts = config.mux_opts,
            .stop_ev = stop_ev,
        };
        return self;
    }

    pub fn start(self: *CameraPipeline) CameraPipelineError!void {
        if (self.thread != null) return;
        self.thread = std.Thread.spawn(.{}, workerMain, .{self}) catch {
            return CameraPipelineError.ThreadSpawnFailed;
        };
    }

    pub fn setSessionStartNs(self: *CameraPipeline, start_ns: u64) void {
        self.session_start_ns.store(start_ns, .release);
    }

    pub fn stopAndFlush(self: *CameraPipeline) void {
        self.stop_requested.store(true, .release);
        self.stop_ev.notify();
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    pub fn getStats(self: *const CameraPipeline) CameraStats {
        return .{
            .frames_captured = self.frames_captured.load(.acquire),
            .frames_encoded = self.frames_encoded.load(.acquire),
            .frames_dropped = self.frames_dropped.load(.acquire),
            .failed = self.failed.load(.acquire),
        };
    }

    pub fn deinit(self: *CameraPipeline) void {
        self.stopAndFlush();
        if (self.mjpeg_decoder) |*dec| dec.deinit();
        var hw_dev: ?*c.AVBufferRef = self.hw_device_ctx;
        c.av_buffer_unref(&hw_dev);
        self.capture.deinit();
        self.sink.deinit();
        self.stop_ev.deinit();
        self.allocator.destroy(self);
    }

    fn prepareYuyvFrame(self: *CameraPipeline, data: []const u8, sw_frame: *c.AVFrame) bool {
        if (sw_frame.*.format != c.AV_PIX_FMT_YUYV422 or
            sw_frame.*.width != @as(c_int, @intCast(self.capture.width)) or
            sw_frame.*.height != @as(c_int, @intCast(self.capture.height)))
        {
            c.av_frame_unref(sw_frame);
            sw_frame.*.format = c.AV_PIX_FMT_YUYV422;
            sw_frame.*.width = @intCast(self.capture.width);
            sw_frame.*.height = @intCast(self.capture.height);
            if (c.av_frame_get_buffer(sw_frame, 32) < 0) return false;
        }
        if (c.av_frame_make_writable(sw_frame) < 0) return false;
        return copyYuyvToFrame(data, self.capture.width, self.capture.height, sw_frame);
    }

    fn prepareSwFrame(self: *CameraPipeline, data: []const u8, sw_frame: *c.AVFrame) bool {
        return switch (self.capture.pixel_format) {
            .mjpg => if (self.mjpeg_decoder) |*dec| dec.decode(data, sw_frame) else false,
            .yuyv => self.prepareYuyvFrame(data, sw_frame),
        };
    }

    fn drainEncoder(self: *CameraPipeline, encoder: *encode.VaapiEncoder) bool {
        while (true) {
            const maybe_pkt = encoder.receivePacket() catch |err| {
                std.log.warn("camera: encoder receive failed: {s}", .{@errorName(err)});
                return false;
            };
            var pkt = maybe_pkt orelse return true;
            defer pkt.deinit();

            self.sink.writeVideoPacket(pkt.raw_packet) catch |err| {
                std.log.warn("camera: mux write failed: {s}", .{@errorName(err)});
                return false;
            };
            _ = self.frames_encoded.fetchAdd(1, .monotonic);
        }
    }

    fn initStageAndFirstFrame(
        self: *CameraPipeline,
        sw_frame: *c.AVFrame,
        pts_ms: i64,
    ) StageInitError!EncodeStage {
        var filter = try SwToVaapiFilter.init(self.hw_device_ctx, sw_frame);
        errdefer filter.deinit();

        var first_hw = try filter.upload(sw_frame, pts_ms);
        defer first_hw.deinit();

        const width: u32 = @intCast(sw_frame.*.width);
        const height: u32 = @intCast(sw_frame.*.height);
        const gop_size: u32 = if (self.keyint_secs > 0) self.capture.fps *| self.keyint_secs else 0;
        var encoder = try encode.VaapiEncoder.initFromFilteredFrame(
            width,
            height,
            &first_hw,
            self.rate_control,
            self.capture.fps,
            gop_size,
            self.sink.needsGlobalHeader(),
            self.video_opts,
        );
        errdefer encoder.deinit();

        try self.sink.openStreams(encoder.codec_ctx, null, self.mux_opts);
        try encoder.sendFrame(&first_hw);
        if (!self.drainEncoder(&encoder)) return CameraPipelineError.EncodeDrainFailed;

        return .{ .filter = filter, .encoder = encoder };
    }

    fn encodeFrame(
        self: *CameraPipeline,
        stage_slot: *?EncodeStage,
        sw_frame: *c.AVFrame,
        pts_ms: i64,
    ) bool {
        if (stage_slot.*) |*stage| {
            if (!stage.filter.matches(sw_frame)) {
                std.log.warn("camera: unexpected mid-stream pixel format or dimension change", .{});
                return false;
            }
            var hw_frame = stage.filter.upload(sw_frame, pts_ms) catch |err| {
                std.log.warn("camera: hwupload failed: {s}", .{@errorName(err)});
                return false;
            };
            defer hw_frame.deinit();

            stage.encoder.sendFrame(&hw_frame) catch |err| {
                std.log.warn("camera: encoder send failed: {s}", .{@errorName(err)});
                return false;
            };
            return self.drainEncoder(&stage.encoder);
        }

        stage_slot.* = self.initStageAndFirstFrame(sw_frame, pts_ms) catch |err| {
            std.log.warn("camera: encode stage init failed: {s}", .{@errorName(err)});
            return false;
        };
        return true;
    }

    fn flushStage(self: *CameraPipeline, stage_slot: *?EncodeStage) void {
        if (stage_slot.*) |*stage| {
            stage.encoder.sendFrame(null) catch |err| {
                std.log.warn("camera: encoder flush failed: {s}", .{@errorName(err)});
                self.failed.store(true, .release);
            };
            if (!self.drainEncoder(&stage.encoder)) {
                self.failed.store(true, .release);
            }
            self.sink.finish() catch |err| {
                std.log.warn("camera: mux finish failed: {s}", .{@errorName(err)});
                self.failed.store(true, .release);
            };
            stage.deinit();
            stage_slot.* = null;
        }
    }

    fn processCapturedFrame(
        self: *CameraPipeline,
        frame: *const v4l2.CapturedFrame,
        aligner: *CameraTimestampAligner,
        sw_frame: *c.AVFrame,
        stage_slot: *?EncodeStage,
    ) bool {
        if (frame.is_error or frame.data.len == 0) {
            _ = self.frames_dropped.fetchAdd(1, .monotonic);
            return true;
        }
        const start_ns = self.session_start_ns.load(.acquire);
        if (start_ns == 0 or frame.pts_ns < start_ns) return true;

        if (!self.prepareSwFrame(frame.data, sw_frame)) {
            _ = self.frames_dropped.fetchAdd(1, .monotonic);
            return true;
        }
        const pts_ms = aligner.mapPtsMs(frame.pts_ns, start_ns) orelse return true;
        _ = self.frames_captured.fetchAdd(1, .monotonic);
        return self.encodeFrame(stage_slot, sw_frame, pts_ms);
    }

    fn workerMain(self: *CameraPipeline) void {
        var sw_frame: ?*c.AVFrame = c.av_frame_alloc();
        if (sw_frame == null) {
            self.failed.store(true, .release);
            return;
        }
        defer c.av_frame_free(&sw_frame);

        var aligner = CameraTimestampAligner{};
        var stage_slot: ?EncodeStage = null;
        defer self.flushStage(&stage_slot);

        while (!self.stop_requested.load(.acquire)) {
            var frame = self.capture.acquireFrame(self.stop_ev.fd, 100) catch |err| {
                if (err == v4l2.V4l2Error.Stopped) break;
                if (err == v4l2.V4l2Error.Timeout) continue;
                std.log.warn("camera: capture error ({s}); isolating camera track", .{@errorName(err)});
                self.failed.store(true, .release);
                break;
            };
            defer frame.release();

            if (!self.processCapturedFrame(&frame, &aligner, sw_frame.?, &stage_slot) or self.sink.hasFailed()) {
                self.failed.store(true, .release);
                break;
            }
        }
    }
};

test "CameraTimestampAligner drops pre-start frames and enforces strict monotonicity" {
    var aligner = CameraTimestampAligner{};
    try std.testing.expect(aligner.mapPtsMs(1_000_000_000, 0) == null);
    try std.testing.expect(aligner.mapPtsMs(999_000_000, 1_000_000_000) == null);

    try std.testing.expectEqual(@as(i64, 0), aligner.mapPtsMs(1_000_000_000, 1_000_000_000).?);
    // Duplicate or sub-ms jitter bumps by +1 ms so muxers never see non-monotonic PTS.
    try std.testing.expectEqual(@as(i64, 1), aligner.mapPtsMs(1_000_400_000, 1_000_000_000).?);
    try std.testing.expectEqual(@as(i64, 33), aligner.mapPtsMs(1_033_333_333, 1_000_000_000).?);
}

test "copyYuyvToFrame copies packed rows and rejects short buffers" {
    var frame: ?*c.AVFrame = c.av_frame_alloc() orelse return error.OutOfMemory;
    defer c.av_frame_free(&frame);

    frame.?.format = c.AV_PIX_FMT_YUYV422;
    frame.?.width = 4;
    frame.?.height = 2;
    try std.testing.expect(c.av_frame_get_buffer(frame.?, 32) >= 0);

    const short_buf: [10]u8 = @splat(0);
    try std.testing.expect(!copyYuyvToFrame(&short_buf, 4, 2, frame.?));

    const valid_buf = [_]u8{
        1, 2,  3,  4,  5,  6,  7,  8,
        9, 10, 11, 12, 13, 14, 15, 16,
    };
    try std.testing.expect(copyYuyvToFrame(&valid_buf, 4, 2, frame.?));

    const stride: usize = @intCast(frame.?.linesize[0]);
    try std.testing.expectEqualSlices(u8, valid_buf[0..8], frame.?.data[0][0..8]);
    try std.testing.expectEqualSlices(u8, valid_buf[8..16], frame.?.data[0][stride .. stride + 8]);
}

test "CameraPipeline rejects RTMP targets, unsupported extensions, and missing devices" {
    try std.testing.expectError(
        CameraPipelineError.UnsupportedTarget,
        CameraPipeline.init(std.testing.allocator, .{
            .device_path = "/dev/video_wlrec_nonexistent",
            .output_path = "rtmp://127.0.0.1/live/cam",
        }),
    );

    try std.testing.expectError(
        CameraPipelineError.UnsupportedTarget,
        CameraPipeline.init(std.testing.allocator, .{
            .device_path = "/dev/video_wlrec_nonexistent",
            .output_path = "/tmp/cam.txt",
        }),
    );

    try std.testing.expectError(
        v4l2.V4l2Error.OpenFailed,
        CameraPipeline.init(std.testing.allocator, .{
            .device_path = "/dev/video_wlrec_nonexistent",
            .output_path = "/tmp/wlrec-cam-unit-test.mp4",
        }),
    );
}

test "applyOptionalColorParams compiles for FFmpeg 6.1 and populates FFmpeg 7+ structs" {
    const Ffmpeg6Params = struct {
        width: c_int = 1280,
    };
    const Ffmpeg7Params = struct {
        width: c_int = 1280,
        color_space: c.enum_AVColorSpace = c.AVCOL_SPC_UNSPECIFIED,
        color_range: c.enum_AVColorRange = c.AVCOL_RANGE_UNSPECIFIED,
    };

    var p6 = Ffmpeg6Params{};
    SwToVaapiFilter.applyOptionalColorParams(&p6, c.AVCOL_SPC_BT470BG, c.AVCOL_RANGE_JPEG);
    try std.testing.expectEqual(@as(c_int, 1280), p6.width);

    var p7 = Ffmpeg7Params{};
    SwToVaapiFilter.applyOptionalColorParams(&p7, c.AVCOL_SPC_BT470BG, c.AVCOL_RANGE_JPEG);
    try std.testing.expectEqual(@as(c.enum_AVColorSpace, c.AVCOL_SPC_BT470BG), p7.color_space);
    try std.testing.expectEqual(@as(c.enum_AVColorRange, c.AVCOL_RANGE_JPEG), p7.color_range);
}
