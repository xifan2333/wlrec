const std = @import("std");
const c = @import("c");
const common = @import("../common/lib.zig");
const rtmp = @import("rtmp.zig");
const FileSink = @import("file_worker.zig").FileSink;
const av_dict = @import("../c/av_dictionary.zig");

pub const interleave_delta_us: i64 = 100_000;

pub const MuxError = error{
    OutOfMemory,
    UnsupportedTarget,
    MuxContextAllocFailed,
    StreamAllocFailed,
    CodecParamsCopyFailed,
    OutputOpenFailed,
    HeaderWriteFailed,
    PacketWriteFailed,
    TrailerWriteFailed,
} || av_dict.AvDictionaryError;

pub const MuxStats = struct {
    /// Packets the muxer or RTMP connection accepted without error. This is not a durable-write
    /// count: mkv buffers a whole cluster, so a failing target can report its write error only at
    /// trailer time, after the packets were already counted here.
    packets_written: u64 = 0,
    packets_dropped: u64 = 0,
    bytes_written: u64 = 0,
    reconnects: u64 = 0,
};

pub const AudioTrackSpec = struct {
    codec_ctx: *const c.AVCodecContext,
    title: []const u8 = "",
};

pub const MuxTarget = struct {
    sink_type: common.MuxSinkType,
    format_name: [:0]const u8,
};

const ExtensionFormat = struct {
    ext: []const u8,
    format_name: [:0]const u8,
};

const supported_extensions = [_]ExtensionFormat{
    .{ .ext = ".mp4", .format_name = "mp4" },
    .{ .ext = ".mkv", .format_name = "matroska" },
    .{ .ext = ".flv", .format_name = "flv" },
    .{ .ext = ".h264", .format_name = "h264" },
    .{ .ext = ".264", .format_name = "h264" },
};

fn hasValidRtmpPrefix(target: []const u8) bool {
    const schemes = [_][]const u8{ "rtmp://", "rtmps://" };
    for (schemes) |scheme| {
        if (std.ascii.startsWithIgnoreCase(target, scheme)) {
            return target.len > scheme.len;
        }
    }
    return false;
}

/// Parse an output path or streaming URL into a validated sink target and FFmpeg muxer name.
pub fn parseTarget(target: []const u8) MuxError!MuxTarget {
    if (target.len == 0) return MuxError.UnsupportedTarget;
    if (hasValidRtmpPrefix(target)) {
        return .{ .sink_type = .rtmp, .format_name = "flv" };
    }
    for (supported_extensions) |entry| {
        if (std.ascii.endsWithIgnoreCase(target, entry.ext) and target.len > entry.ext.len) {
            return .{ .sink_type = .file, .format_name = entry.format_name };
        }
    }
    return MuxError.UnsupportedTarget;
}

const RtmpSink = struct {
    worker: ?*rtmp.RtmpWorker = null,
    finished: bool = false,

    fn openStreams(
        self: *RtmpSink,
        allocator: std.mem.Allocator,
        target_z: [:0]const u8,
        video_ctx: *const c.AVCodecContext,
        audio_ctx: ?*const c.AVCodecContext,
        mux_opts: []const common.AvOption,
    ) MuxError!void {
        const worker = try rtmp.RtmpWorker.init(allocator, target_z, video_ctx, audio_ctx, mux_opts);
        errdefer worker.deinit();
        try worker.start();
        self.worker = worker;
    }

    fn requestStop(self: *RtmpSink) void {
        if (self.worker) |w| w.requestStop();
    }

    fn finish(self: *RtmpSink) void {
        if (self.finished) return;
        self.finished = true;
        if (self.worker) |w| w.stopAndJoin();
    }

    fn getStats(self: *const RtmpSink) MuxStats {
        if (self.worker) |w| return w.getStats();
        return .{};
    }

    fn deinit(self: *RtmpSink) void {
        self.finish();
        if (self.worker) |w| {
            w.deinit();
            self.worker = null;
        }
    }
};

const SinkBackend = union(enum) {
    file: FileSink,
    rtmp: RtmpSink,
};

/// Unified container and stream multiplexer wrapping local FileSink and live RtmpSink adapters.
pub const MuxSink = struct {
    allocator: std.mem.Allocator,
    target_z: [:0]u8,
    target_info: MuxTarget,
    backend: SinkBackend,

    /// Allocate the FFmpeg output format context without performing disk or network I/O.
    pub fn init(allocator: std.mem.Allocator, target: []const u8) MuxError!MuxSink {
        const target_info = try parseTarget(target);
        const target_z = allocator.dupeSentinel(u8, target, 0) catch return MuxError.OutOfMemory;
        errdefer allocator.free(target_z);

        const backend: SinkBackend = switch (target_info.sink_type) {
            .file => .{ .file = try FileSink.init(allocator, target_info.format_name, target_z) },
            .rtmp => .{ .rtmp = .{} },
        };

        return .{
            .allocator = allocator,
            .target_z = target_z,
            .target_info = target_info,
            .backend = backend,
        };
    }

    /// Return true when this sink targets a live RTMP/RTMPS endpoint.
    pub fn isRtmp(self: *const MuxSink) bool {
        return self.backend == .rtmp;
    }

    /// Signal an asynchronous worker to stop without blocking on join.
    pub fn requestStop(self: *MuxSink) void {
        switch (self.backend) {
            .file => |*f| f.requestStop(),
            .rtmp => |*r| r.requestStop(),
        }
    }

    /// Return true when the container supports an audio track alongside video.
    pub fn supportsAudio(self: *const MuxSink) bool {
        return !std.mem.eql(u8, self.target_info.format_name, "h264");
    }

    /// Return true when the container supports multiple independent audio tracks.
    pub fn supportsMultiTrackAudio(self: *const MuxSink) bool {
        return self.backend == .file and
            (std.mem.eql(u8, self.target_info.format_name, "mp4") or
                std.mem.eql(u8, self.target_info.format_name, "matroska"));
    }

    /// Return true when the container requires AV_CODEC_FLAG_GLOBAL_HEADER before avcodec_open2.
    pub fn needsGlobalHeader(self: *const MuxSink) bool {
        return switch (self.backend) {
            .file => |*f| f.needsGlobalHeader(),
            .rtmp => true,
        };
    }

    /// Create video and optional single audio stream, open the output, and write the container header.
    pub fn openStreams(
        self: *MuxSink,
        video_ctx: *const c.AVCodecContext,
        audio_ctx: ?*const c.AVCodecContext,
        mux_opts: []const common.AvOption,
    ) MuxError!void {
        if (audio_ctx) |actx| {
            const tracks = [_]AudioTrackSpec{.{ .codec_ctx = actx }};
            return self.openStreamsMulti(video_ctx, &tracks, mux_opts);
        }
        return self.openStreamsMulti(video_ctx, &.{}, mux_opts);
    }

    /// Create video and 0..N independent audio streams, open the output, and write the container header.
    pub fn openStreamsMulti(
        self: *MuxSink,
        video_ctx: *const c.AVCodecContext,
        audio_tracks: []const AudioTrackSpec,
        mux_opts: []const common.AvOption,
    ) MuxError!void {
        if (audio_tracks.len > 0 and !self.supportsAudio()) return MuxError.UnsupportedTarget;
        if (audio_tracks.len > 1 and !self.supportsMultiTrackAudio()) return MuxError.UnsupportedTarget;
        if (audio_tracks.len > common.max_audio_sources) return MuxError.UnsupportedTarget;

        switch (self.backend) {
            .file => |*f| try f.openStreamsMulti(self.target_z, video_ctx, audio_tracks, mux_opts),
            .rtmp => |*r| {
                const actx = if (audio_tracks.len == 1) audio_tracks[0].codec_ctx else null;
                try r.openStreams(self.allocator, self.target_z, video_ctx, actx, mux_opts);
            },
        }
    }

    /// Hand an encoded video packet to the active backend; neither blocks on I/O.
    pub fn writeVideoPacket(self: *MuxSink, raw_pkt: *const c.AVPacket) MuxError!void {
        switch (self.backend) {
            .file => |*f| return f.writeVideoPacket(raw_pkt),
            .rtmp => |*r| {
                const w = r.worker orelse return MuxError.PacketWriteFailed;
                w.enqueueVideoPacket(raw_pkt);
            },
        }
    }

    /// Hand an encoded audio packet for track 0 to the active backend; neither blocks on I/O.
    pub fn writeAudioPacket(self: *MuxSink, raw_pkt: *const c.AVPacket) MuxError!void {
        return self.writeAudioTrackPacket(0, raw_pkt);
    }

    /// Hand an encoded audio packet for `track_index` to the active backend; neither blocks on I/O.
    pub fn writeAudioTrackPacket(self: *MuxSink, track_index: usize, raw_pkt: *const c.AVPacket) MuxError!void {
        switch (self.backend) {
            .file => |*f| return f.writeAudioTrackPacket(track_index, raw_pkt),
            .rtmp => |*r| {
                if (track_index != 0) return MuxError.PacketWriteFailed;
                const w = r.worker orelse return MuxError.PacketWriteFailed;
                w.enqueueAudioPacket(raw_pkt);
            },
        }
    }

    /// Flush buffered packets, write the container trailer, and close the output handle.
    pub fn finish(self: *MuxSink) MuxError!void {
        switch (self.backend) {
            .file => |*f| try f.finish(),
            .rtmp => |*r| r.finish(),
        }
    }

    /// Return true once the file writer thread hit a write error. RTMP sinks never report this.
    pub fn hasFailed(self: *const MuxSink) bool {
        return switch (self.backend) {
            .file => |*f| f.hasFailed(),
            .rtmp => false,
        };
    }

    /// Block until every file packet queued so far was written or dropped. RTMP sinks are unaffected.
    pub fn waitIdle(self: *const MuxSink) void {
        switch (self.backend) {
            .file => |*f| f.waitIdle(),
            .rtmp => {},
        }
    }

    /// Wait until queued file packets are written, then flush the container IO buffer.
    pub fn flushBuffer(self: *MuxSink) void {
        switch (self.backend) {
            .file => |*f| f.flushBuffer(),
            .rtmp => {},
        }
    }

    pub fn getStats(self: *const MuxSink) MuxStats {
        return switch (self.backend) {
            .file => |*f| f.getStats(),
            .rtmp => |*r| r.getStats(),
        };
    }

    pub fn deinit(self: *MuxSink) void {
        switch (self.backend) {
            .file => |*f| f.deinit(),
            .rtmp => |*r| r.deinit(),
        }
        self.allocator.free(self.target_z);
    }
};

test "parseTarget classifies container files and RTMP URLs" {
    const mp4 = try parseTarget("/tmp/demo.mp4");
    try std.testing.expectEqual(common.MuxSinkType.file, mp4.sink_type);
    try std.testing.expectEqualStrings("mp4", mp4.format_name);

    const mkv = try parseTarget("capture.MKV");
    try std.testing.expectEqual(common.MuxSinkType.file, mkv.sink_type);
    try std.testing.expectEqualStrings("matroska", mkv.format_name);

    const flv = try parseTarget("stream.flv");
    try std.testing.expectEqual(common.MuxSinkType.file, flv.sink_type);
    try std.testing.expectEqualStrings("flv", flv.format_name);

    const h264 = try parseTarget("raw.h264");
    try std.testing.expectEqual(common.MuxSinkType.file, h264.sink_type);
    try std.testing.expectEqualStrings("h264", h264.format_name);

    const rtmp_target = try parseTarget("rtmp://live.example.com/app/key");
    try std.testing.expectEqual(common.MuxSinkType.rtmp, rtmp_target.sink_type);
    try std.testing.expectEqualStrings("flv", rtmp_target.format_name);

    const rtmps_target = try parseTarget("rtmps://live.example.com/app/key");
    try std.testing.expectEqual(common.MuxSinkType.rtmp, rtmps_target.sink_type);
    try std.testing.expectEqualStrings("flv", rtmps_target.format_name);

    try std.testing.expectError(MuxError.UnsupportedTarget, parseTarget(""));
    try std.testing.expectError(MuxError.UnsupportedTarget, parseTarget(".mp4"));
    try std.testing.expectError(MuxError.UnsupportedTarget, parseTarget("rtmp://"));
    try std.testing.expectError(MuxError.UnsupportedTarget, parseTarget("output.avi"));
}

pub fn allocTestH264Context(with_extradata: bool) !*c.AVCodecContext {
    const extradata_bytes = [_]u8{
        0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0xc0, 0x15, 0xd9, 0x01, 0x41, 0xfb, 0x01, 0x10, 0x00, 0x00,
        0x03, 0x00, 0x10, 0x00, 0x00, 0x03, 0x03, 0xc8, 0xf1, 0x42, 0x99, 0x60, 0x00, 0x00, 0x00, 0x01,
        0x68, 0xcb, 0x8c, 0xb2,
    };

    const ctx = c.avcodec_alloc_context3(null) orelse return error.OutOfMemory;
    ctx.*.codec_type = c.AVMEDIA_TYPE_VIDEO;
    ctx.*.codec_id = c.AV_CODEC_ID_H264;
    ctx.*.width = 320;
    ctx.*.height = 240;
    ctx.*.pix_fmt = c.AV_PIX_FMT_NV12;
    ctx.*.time_base = .{ .num = 1, .den = 1000 };
    ctx.*.framerate = .{ .num = 30, .den = 1 };

    if (with_extradata) {
        const ed = c.av_mallocz(extradata_bytes.len + c.AV_INPUT_BUFFER_PADDING_SIZE) orelse {
            var ctx_opt: ?*c.AVCodecContext = ctx;
            c.avcodec_free_context(&ctx_opt);
            return error.OutOfMemory;
        };
        @memcpy(@as([*]u8, @ptrCast(ed))[0..extradata_bytes.len], &extradata_bytes);
        ctx.*.extradata = @ptrCast(ed);
        ctx.*.extradata_size = extradata_bytes.len;
    }
    return ctx;
}

pub fn allocTestAacContext() !*c.AVCodecContext {
    const codec = c.avcodec_find_encoder_by_name("aac") orelse
        c.avcodec_find_encoder(c.AV_CODEC_ID_AAC) orelse
        return error.OutOfMemory;
    const ctx = c.avcodec_alloc_context3(codec) orelse return error.OutOfMemory;
    errdefer {
        var ctx_opt: ?*c.AVCodecContext = ctx;
        c.avcodec_free_context(&ctx_opt);
    }

    c.av_channel_layout_default(&ctx.*.ch_layout, 2);
    ctx.*.sample_rate = 48_000;
    ctx.*.sample_fmt = c.AV_SAMPLE_FMT_FLTP;
    ctx.*.bit_rate = 128_000;
    ctx.*.time_base = .{ .num = 1, .den = 48_000 };
    ctx.*.flags |= c.AV_CODEC_FLAG_GLOBAL_HEADER;
    if (c.avcodec_open2(ctx, codec, null) < 0) return error.OutOfMemory;
    return ctx;
}

/// Synthetic encoded packet reused by every mux test fixture.
pub const TestPacketSpec = struct {
    data: []const u8,
    pts: i64,
    duration: i64,
    key: bool = false,
};

const test_idr_slice = [_]u8{ 0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x21, 0xa0 };
const test_aac_frame = [_]u8{ 0x21, 0x10, 0x04, 0x60, 0x8c, 0x1c };

/// Three synthetic H.264 access units, the first carrying the keyframe flag.
pub const test_video_specs = [_]TestPacketSpec{
    .{ .data = &test_idr_slice, .pts = 0, .duration = 33, .key = true },
    .{ .data = &test_idr_slice, .pts = 33, .duration = 33 },
    .{ .data = &test_idr_slice, .pts = 100, .duration = 33 },
};

/// Six synthetic AAC frames of 1024 samples starting at `start_pts`.
pub fn testAudioSpecs(start_pts: i64) [6]TestPacketSpec {
    var specs: [6]TestPacketSpec = undefined;
    for (&specs, 0..) |*spec, idx| {
        spec.* = .{
            .data = &test_aac_frame,
            .pts = start_pts + @as(i64, @intCast(idx)) * 1024,
            .duration = 1024,
        };
    }
    return specs;
}

/// Build one synthetic packet from `spec`; the caller owns it and frees it with `av_packet_free`.
pub fn buildTestPacket(spec: TestPacketSpec) !*c.AVPacket {
    const pkt = c.av_packet_alloc() orelse return error.OutOfMemory;
    var holder: ?*c.AVPacket = pkt;
    errdefer c.av_packet_free(&holder);
    try std.testing.expectEqual(@as(c_int, 0), c.av_new_packet(pkt, @intCast(spec.data.len)));
    @memcpy(pkt.*.data[0..spec.data.len], spec.data);
    pkt.*.pts = spec.pts;
    pkt.*.dts = spec.pts;
    pkt.*.duration = spec.duration;
    if (spec.key) pkt.*.flags |= c.AV_PKT_FLAG_KEY;
    return pkt;
}

/// Write `specs` to any sink-shaped destination exposing `writeVideoPacket`/`writeAudioPacket`.
pub fn sendTestBatch(dst: anytype, comptime is_video: bool, specs: []const TestPacketSpec) !void {
    for (specs) |spec| {
        const pkt = try buildTestPacket(spec);
        var holder: ?*c.AVPacket = pkt;
        defer c.av_packet_free(&holder);
        if (is_video) try dst.writeVideoPacket(pkt) else try dst.writeAudioPacket(pkt);
    }
}

fn sendTestVideoBatch(sink_ptr: *MuxSink) !void {
    try sendTestBatch(sink_ptr, true, &test_video_specs);
}

fn sendTestAudioBatch(sink_ptr: *MuxSink) !void {
    const specs = testAudioSpecs(-1024);
    try sendTestBatch(sink_ptr, false, &specs);
}

const TestAvContexts = struct {
    prev_log: c_int,
    video: *c.AVCodecContext,
    audio: *c.AVCodecContext,

    fn init() !TestAvContexts {
        const prev_log = c.av_log_get_level();
        c.av_log_set_level(c.AV_LOG_ERROR);
        errdefer c.av_log_set_level(prev_log);

        const vctx = try allocTestH264Context(true);
        errdefer {
            var opt: ?*c.AVCodecContext = vctx;
            c.avcodec_free_context(&opt);
        }
        const actx = try allocTestAacContext();
        return .{ .prev_log = prev_log, .video = vctx, .audio = actx };
    }

    fn deinit(self: *TestAvContexts) void {
        var a_opt: ?*c.AVCodecContext = self.audio;
        c.avcodec_free_context(&a_opt);
        var v_opt: ?*c.AVCodecContext = self.video;
        c.avcodec_free_context(&v_opt);
        c.av_log_set_level(self.prev_log);
    }
};

test "MuxSink supportsAudio rejects raw h264 with audio and muxes concurrent A/V streams" {
    var ctxs = try TestAvContexts.init();
    defer ctxs.deinit();
    const vctx = ctxs.video;
    const actx = ctxs.audio;

    var dir_tpl = "/tmp/wlrec-avmux-test-XXXXXX".*;
    const dir_ptr = c.mkdtemp(&dir_tpl[0]) orelse return error.TempDirFailed;
    const dir_slice = std.mem.span(dir_ptr);
    defer _ = c.rmdir(dir_ptr);

    var h264_buf: [128]u8 = undefined;
    const h264_path = try std.fmt.bufPrint(&h264_buf, "{s}/raw.h264", .{dir_slice});
    var raw_sink = try MuxSink.init(std.testing.allocator, h264_path);
    defer raw_sink.deinit();
    try std.testing.expect(!raw_sink.supportsAudio());
    try std.testing.expectError(MuxError.UnsupportedTarget, raw_sink.openStreams(vctx, actx, &.{}));

    const idr_slice_bytes = [_]u8{ 0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x21, 0xa0 };
    const aac_frame_bytes = [_]u8{ 0x21, 0x10, 0x04, 0x60, 0x8c, 0x1c };

    // Verify >100ms static VFR pause flushes live audio incrementally before finish()
    {
        var pause_buf: [128]u8 = undefined;
        const pause_path = try std.fmt.bufPrint(pause_buf[0 .. pause_buf.len - 1], "{s}/vfr_pause.flv", .{dir_slice});
        pause_buf[pause_path.len] = 0;
        const pause_z = pause_buf[0..pause_path.len :0];
        defer _ = c.unlink(pause_z.ptr);

        var flv_sink = try MuxSink.init(std.testing.allocator, pause_path);
        defer flv_sink.deinit();
        try flv_sink.openStreams(vctx, actx, &.{});

        const vp = c.av_packet_alloc() orelse return error.OutOfMemory;
        var vp_opt: ?*c.AVPacket = vp;
        defer c.av_packet_free(&vp_opt);
        try std.testing.expectEqual(@as(c_int, 0), c.av_new_packet(vp, idr_slice_bytes.len));
        @memcpy(vp.*.data[0..idr_slice_bytes.len], &idr_slice_bytes);
        vp.*.pts = 0;
        vp.*.dts = 0;
        vp.*.flags |= c.AV_PKT_FLAG_KEY;
        try flv_sink.writeVideoPacket(vp);

        // Emit 12 audio frames (256 ms > 100 ms max_interleave_delta) with no video packets.
        for (0..12) |i| {
            const ap = c.av_packet_alloc() orelse return error.OutOfMemory;
            var ap_opt: ?*c.AVPacket = ap;
            defer c.av_packet_free(&ap_opt);
            try std.testing.expectEqual(@as(c_int, 0), c.av_new_packet(ap, aac_frame_bytes.len));
            @memcpy(ap.*.data[0..aac_frame_bytes.len], &aac_frame_bytes);
            const pts: i64 = @intCast(i * 1024);
            ap.*.pts = pts;
            ap.*.dts = pts;
            ap.*.duration = 1024;
            try flv_sink.writeAudioPacket(ap);
        }
        // Writes are asynchronous: let the worker finish before flushing the container buffer.
        flv_sink.flushBuffer();

        const file = try std.Io.Dir.cwd().openFile(std.Io.Threaded.global_single_threaded.io(), pause_path, .{});
        defer file.close(std.Io.Threaded.global_single_threaded.io());
        const size_mid_pause = (try file.stat(std.Io.Threaded.global_single_threaded.io())).size;
        try std.testing.expect(size_mid_pause > 450);

        // Video resumes after the static desktop pause.
        c.av_packet_unref(vp);
        try std.testing.expectEqual(@as(c_int, 0), c.av_new_packet(vp, idr_slice_bytes.len));
        @memcpy(vp.*.data[0..idr_slice_bytes.len], &idr_slice_bytes);
        vp.*.pts = 300;
        vp.*.dts = 300;
        vp.*.flags |= c.AV_PKT_FLAG_KEY;
        try flv_sink.writeVideoPacket(vp);
        try flv_sink.finish();
    }

    const exts = [_][]const u8{ "mp4", "mkv", "flv" };
    for (exts) |ext| {
        var path_buf: [128]u8 = undefined;
        const path_slice = try std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}/av.{s}", .{ dir_slice, ext });
        path_buf[path_slice.len] = 0;
        const path_z = path_buf[0..path_slice.len :0];
        defer _ = c.unlink(path_z.ptr);

        var av_sink = try MuxSink.init(std.testing.allocator, path_slice);
        defer av_sink.deinit();
        try std.testing.expect(av_sink.supportsAudio());
        try av_sink.openStreams(vctx, actx, &.{});

        const audio_thread = try std.Thread.spawn(.{}, sendTestAudioBatch, .{&av_sink});
        try sendTestVideoBatch(&av_sink);
        audio_thread.join();

        try av_sink.finish();
        const stats = av_sink.getStats();
        try std.testing.expectEqual(@as(u64, 9), stats.packets_written);
        try std.testing.expect(stats.bytes_written > 0);
    }
}

test "MuxSink writes valid MP4, MKV, FLV, and H264 files with synthetic packets" {
    var dir_tpl = "/tmp/wlrec-mux-test-XXXXXX".*;
    const dir_ptr = c.mkdtemp(&dir_tpl[0]) orelse return error.TempDirFailed;
    const dir_slice = std.mem.span(dir_ptr);
    defer _ = c.rmdir(dir_ptr);

    const exts = [_][]const u8{ "mp4", "mkv", "flv", "h264" };
    for (exts) |ext| {
        var path_buf: [128]u8 = undefined;
        const path_slice = try std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}/test.{s}", .{ dir_slice, ext });
        path_buf[path_slice.len] = 0;
        const path_z = path_buf[0..path_slice.len :0];
        defer _ = c.unlink(path_z.ptr);

        var sink = try MuxSink.init(std.testing.allocator, path_slice);
        defer sink.deinit();

        const expect_global = !std.mem.eql(u8, ext, "h264");
        try std.testing.expectEqual(expect_global, sink.needsGlobalHeader());

        const ctx = try allocTestH264Context(true);
        var ctx_opt: ?*c.AVCodecContext = ctx;
        defer c.avcodec_free_context(&ctx_opt);

        try sink.openStreams(ctx, null, &.{});
        try sendTestVideoBatch(&sink);

        try sink.finish();
        const stats = sink.getStats();
        try std.testing.expectEqual(@as(u64, 3), stats.packets_written);
        try std.testing.expectEqual(@as(u64, 0), stats.packets_dropped);
        try std.testing.expect(stats.bytes_written > 0);

        const fd = c.open(path_z.ptr, c.O_RDONLY);
        try std.testing.expect(fd >= 0);
        defer _ = c.close(fd);
        var head: [8]u8 = undefined;
        try std.testing.expectEqual(@as(isize, 8), c.read(fd, &head[0], 8));
        if (std.mem.eql(u8, ext, "mp4")) {
            try std.testing.expectEqualSlices(u8, "ftyp", head[4..8]);
        } else if (std.mem.eql(u8, ext, "flv")) {
            try std.testing.expectEqualSlices(u8, "FLV", head[0..3]);
        } else if (std.mem.eql(u8, ext, "mkv")) {
            try std.testing.expectEqualSlices(u8, &[_]u8{ 0x1a, 0x45, 0xdf, 0xa3 }, head[0..4]);
        }
    }
}

test "MuxSink validates mux options for file and RTMP targets" {
    const prev_log = c.av_log_get_level();
    c.av_log_set_level(c.AV_LOG_QUIET);
    defer c.av_log_set_level(prev_log);

    const ctx = try allocTestH264Context(true);
    var ctx_opt: ?*c.AVCodecContext = ctx;
    defer c.avcodec_free_context(&ctx_opt);

    const valid = [_]common.AvOption{.{ .key = "movflags", .value = "faststart" }};
    const invalid = [_]common.AvOption{.{ .key = "wlrec_unknown_mux_opt", .value = "1" }};

    const path_z: [:0]const u8 = "/tmp/wlrec-mux-options-test.mp4";
    defer _ = c.unlink(path_z.ptr);

    var bad_file = try MuxSink.init(std.testing.allocator, path_z);
    defer bad_file.deinit();
    try std.testing.expectError(MuxError.UnknownOption, bad_file.openStreams(ctx, null, &invalid));
    try std.testing.expect(c.access(path_z.ptr, c.F_OK) != 0);

    var good_file = try MuxSink.init(std.testing.allocator, path_z);
    defer good_file.deinit();
    try good_file.openStreams(ctx, null, &valid);
    try sendTestVideoBatch(&good_file);
    try good_file.finish();
    try std.testing.expectEqual(@as(u64, 3), good_file.getStats().packets_written);

    var bad_rtmp = try MuxSink.init(std.testing.allocator, "rtmp://127.0.0.1:19359/live/opts");
    defer bad_rtmp.deinit();
    try std.testing.expectError(MuxError.UnknownOption, bad_rtmp.openStreams(ctx, null, &invalid));
}

test "MuxSink muxes two independent audio tracks with title metadata into MP4 and rejects FLV" {
    var ctxs = try TestAvContexts.init();
    defer ctxs.deinit();

    const tracks = [_]AudioTrackSpec{
        .{ .codec_ctx = ctxs.audio, .title = "desktop" },
        .{ .codec_ctx = ctxs.audio, .title = "mic" },
    };

    var flv_sink = try MuxSink.init(std.testing.allocator, "/tmp/wlrec-mt-reject.flv");
    defer flv_sink.deinit();
    try std.testing.expect(!flv_sink.supportsMultiTrackAudio());
    try std.testing.expectError(MuxError.UnsupportedTarget, flv_sink.openStreamsMulti(ctxs.video, &tracks, &.{}));

    var rtmp_sink = try MuxSink.init(std.testing.allocator, "rtmp://127.0.0.1/live/mt");
    defer rtmp_sink.deinit();
    try std.testing.expect(!rtmp_sink.supportsMultiTrackAudio());

    const path_z: [:0]const u8 = "/tmp/wlrec-mux-multitrack-test.mp4";
    defer _ = c.unlink(path_z.ptr);

    {
        var mp4_sink = try MuxSink.init(std.testing.allocator, path_z);
        defer mp4_sink.deinit();
        try std.testing.expect(mp4_sink.supportsMultiTrackAudio());
        try mp4_sink.openStreamsMulti(ctxs.video, &tracks, &.{});

        try sendTestVideoBatch(&mp4_sink);
        for (testAudioSpecs(0)) |spec| {
            const p0 = try buildTestPacket(spec);
            var h0: ?*c.AVPacket = p0;
            defer c.av_packet_free(&h0);
            try mp4_sink.writeAudioTrackPacket(0, p0);

            const p1 = try buildTestPacket(spec);
            var h1: ?*c.AVPacket = p1;
            defer c.av_packet_free(&h1);
            try mp4_sink.writeAudioTrackPacket(1, p1);
        }
        try mp4_sink.finish();
        try std.testing.expectEqual(@as(u64, 15), mp4_sink.getStats().packets_written);
    }

    var in_ctx: ?*c.AVFormatContext = null;
    try std.testing.expectEqual(@as(c_int, 0), c.avformat_open_input(&in_ctx, path_z.ptr, null, null));
    defer c.avformat_close_input(&in_ctx);
    try std.testing.expectEqual(@as(c_uint, 3), in_ctx.?.nb_streams);
    const s1_title = c.av_dict_get(in_ctx.?.streams[1].*.metadata, "handler_name", null, 0);
    const s2_title = c.av_dict_get(in_ctx.?.streams[2].*.metadata, "handler_name", null, 0);
    try std.testing.expect(s1_title != null and s2_title != null);
}
