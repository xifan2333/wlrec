const std = @import("std");
const c = @import("c");

const averror_eagain: c_int = -@as(c_int, @backingInt(std.posix.E.AGAIN));

pub const DecoderError = error{
    OutOfMemory,
    OpenFailed,
    StreamInfoFailed,
    NoVideoStream,
    CodecNotFound,
    CodecAllocFailed,
    CodecParamsFailed,
    CodecOpenFailed,
    FilterInitFailed,
    FrameAllocFailed,
};

pub const RgbaFrame = struct {
    pixels: []const u8,
    width: u32,
    height: u32,
    seq: u64,
};

const RgbaFilter = struct {
    graph: *c.AVFilterGraph,
    in_ctx: *c.AVFilterContext,
    out_ctx: *c.AVFilterContext,
    in_format: c_int,
    in_width: c_int,
    in_height: c_int,

    fn createNamed(graph: *c.AVFilterGraph, name: [*:0]const u8, inst: [*:0]const u8, args: ?[*:0]const u8) DecoderError!*c.AVFilterContext {
        const flt = c.avfilter_get_by_name(name) orelse return DecoderError.FilterInitFailed;
        const ctx = c.avfilter_graph_alloc_filter(graph, flt, inst) orelse return DecoderError.FilterInitFailed;
        if (c.avfilter_init_str(ctx, args) < 0) return DecoderError.FilterInitFailed;
        return ctx;
    }

    fn init(sample: *const c.AVFrame) DecoderError!RgbaFilter {
        var graph: ?*c.AVFilterGraph = c.avfilter_graph_alloc() orelse return DecoderError.FilterInitFailed;
        errdefer c.avfilter_graph_free(&graph);

        const src_flt = c.avfilter_get_by_name("buffer") orelse return DecoderError.FilterInitFailed;
        const in_ctx = c.avfilter_graph_alloc_filter(graph.?, src_flt, "dec_in") orelse return DecoderError.FilterInitFailed;
        const par = c.av_buffersrc_parameters_alloc() orelse return DecoderError.FilterInitFailed;
        defer c.av_free(par);

        par.*.format = sample.*.format;
        par.*.width = sample.*.width;
        par.*.height = sample.*.height;
        par.*.time_base = c.AVRational{ .num = 1, .den = 1000 };
        par.*.sample_aspect_ratio = c.AVRational{ .num = 1, .den = 1 };
        if (c.av_buffersrc_parameters_set(in_ctx, par) < 0) return DecoderError.FilterInitFailed;
        if (c.avfilter_init_str(in_ctx, null) < 0) return DecoderError.FilterInitFailed;

        const fmt_ctx = try createNamed(graph.?, "format", "dec_rgba", "pix_fmts=rgba");
        const out_ctx = try createNamed(graph.?, "buffersink", "dec_out", null);

        if (c.avfilter_link(in_ctx, 0, fmt_ctx, 0) < 0) return DecoderError.FilterInitFailed;
        if (c.avfilter_link(fmt_ctx, 0, out_ctx, 0) < 0) return DecoderError.FilterInitFailed;
        if (c.avfilter_graph_config(graph.?, null) < 0) return DecoderError.FilterInitFailed;

        return .{
            .graph = graph.?,
            .in_ctx = in_ctx,
            .out_ctx = out_ctx,
            .in_format = sample.*.format,
            .in_width = sample.*.width,
            .in_height = sample.*.height,
        };
    }

    fn deinit(self: *RgbaFilter) void {
        var g: ?*c.AVFilterGraph = self.graph;
        c.avfilter_graph_free(&g);
    }

    fn matches(self: *const RgbaFilter, frame: *const c.AVFrame) bool {
        return frame.*.format == self.in_format and frame.*.width == self.in_width and frame.*.height == self.in_height;
    }

    fn convertToPackedRgba(self: *RgbaFilter, in_frame: *c.AVFrame, out_frame: *c.AVFrame, dst: []u8) bool {
        if (c.av_buffersrc_add_frame_flags(self.in_ctx, in_frame, c.AV_BUFFERSRC_FLAG_KEEP_REF) < 0) return false;
        c.av_frame_unref(out_frame);
        if (c.av_buffersink_get_frame(self.out_ctx, out_frame) < 0) return false;

        const w: usize = @intCast(out_frame.*.width);
        const h: usize = @intCast(out_frame.*.height);
        const row_bytes = w * 4;
        if (dst.len < row_bytes * h or out_frame.*.data[0] == null) return false;
        const stride: usize = @intCast(out_frame.*.linesize[0]);
        const src = out_frame.*.data[0];
        for (0..h) |y| {
            @memcpy(dst[y * row_bytes ..][0..row_bytes], src[y * stride ..][0..row_bytes]);
        }
        return true;
    }
};

fn ptsToMs(pts: i64, tb: c.AVRational) f64 {
    if (pts == c.AV_NOPTS_VALUE or tb.den <= 0) return 0.0;
    return @as(f64, @floatFromInt(pts)) * @as(f64, @floatFromInt(tb.num)) * 1000.0 / @as(f64, @floatFromInt(tb.den));
}

fn streamDurationMs(fmt_ctx: *const c.AVFormatContext, stream: *const c.AVStream) f64 {
    if (stream.*.duration != c.AV_NOPTS_VALUE and stream.*.duration > 0) {
        return ptsToMs(stream.*.duration, stream.*.time_base);
    }
    if (fmt_ctx.*.duration != c.AV_NOPTS_VALUE and fmt_ctx.*.duration > 0) {
        return @as(f64, @floatFromInt(fmt_ctx.*.duration)) / (@as(f64, @floatFromInt(c.AV_TIME_BASE)) / 1000.0);
    }
    return 0.0;
}

const BufferedSlot = struct {
    pixels: []u8,
    pts_ms: f64 = 0.0,
    valid: bool = false,
};

/// Sequential VFR-safe video decoder holding current + peeked RGBA frame to sample by timestamp.
pub const VideoReader = struct {
    allocator: std.mem.Allocator,
    fmt_ctx: *c.AVFormatContext,
    codec_ctx: *c.AVCodecContext,
    hw_dev: ?*c.AVBufferRef = null,
    stream_index: c_int,
    time_base: c.AVRational,
    width: u32,
    height: u32,
    duration_ms: f64,

    pkt: *c.AVPacket,
    dec_frame: *c.AVFrame,
    sw_frame: *c.AVFrame,
    rgba_frame: *c.AVFrame,
    filter: ?RgbaFilter = null,
    current: BufferedSlot,
    next: BufferedSlot,
    eof: bool = false,
    flushed: bool = false,
    seq: u64 = 0,

    fn tryAttachVaapi(codec_ctx: *c.AVCodecContext, codec_id: c.enum_AVCodecID) ?*c.AVBufferRef {
        // Only engage VA-API decode for hardware video streams (skip still image formats like PNG/MJPEG/PPM).
        if (codec_id != c.AV_CODEC_ID_H264 and codec_id != c.AV_CODEC_ID_HEVC and codec_id != c.AV_CODEC_ID_VP9 and codec_id != c.AV_CODEC_ID_AV1) {
            return null;
        }
        const dev_path: [*:0]const u8 = if (c.getenv("WLREC_DRM_DEVICE")) |raw| blk: {
            break :blk if (std.mem.span(raw).len > 0) raw else "/dev/dri/renderD128";
        } else "/dev/dri/renderD128";

        var hw_dev: ?*c.AVBufferRef = null;
        if (c.av_hwdevice_ctx_create(&hw_dev, c.AV_HWDEVICE_TYPE_VAAPI, dev_path, null, 0) < 0 or hw_dev == null) {
            return null;
        }
        codec_ctx.*.hw_device_ctx = c.av_buffer_ref(hw_dev.?);
        return hw_dev;
    }

    fn openCodecWithOptionalVaapi(
        stream: *const c.AVStream,
    ) DecoderError!struct { ctx: *c.AVCodecContext, hw_dev: ?*c.AVBufferRef } {
        const codec = c.avcodec_find_decoder(stream.*.codecpar.*.codec_id) orelse return DecoderError.CodecNotFound;
        var codec_ctx: ?*c.AVCodecContext = c.avcodec_alloc_context3(codec) orelse return DecoderError.CodecAllocFailed;
        errdefer c.avcodec_free_context(&codec_ctx);

        if (c.avcodec_parameters_to_context(codec_ctx.?, stream.*.codecpar) < 0) return DecoderError.CodecParamsFailed;
        codec_ctx.?.thread_count = 2;
        var hw_dev = tryAttachVaapi(codec_ctx.?, stream.*.codecpar.*.codec_id);
        errdefer if (hw_dev != null) c.av_buffer_unref(&hw_dev);

        if (c.avcodec_open2(codec_ctx.?, codec, null) >= 0) {
            return .{ .ctx = codec_ctx.?, .hw_dev = hw_dev };
        }
        if (hw_dev == null) return DecoderError.CodecOpenFailed;
        c.av_buffer_unref(&codec_ctx.?.hw_device_ctx);
        c.av_buffer_unref(&hw_dev);
        if (c.avcodec_open2(codec_ctx.?, codec, null) < 0) return DecoderError.CodecOpenFailed;
        return .{ .ctx = codec_ctx.?, .hw_dev = null };
    }

    pub fn init(allocator: std.mem.Allocator, path: []const u8) DecoderError!VideoReader {
        const path_z = allocator.dupeSentinel(u8, path, 0) catch return DecoderError.OutOfMemory;
        defer allocator.free(path_z);

        var fmt_ctx: ?*c.AVFormatContext = null;
        if (c.avformat_open_input(&fmt_ctx, path_z.ptr, null, null) < 0 or fmt_ctx == null) {
            return DecoderError.OpenFailed;
        }
        errdefer c.avformat_close_input(&fmt_ctx);

        if (c.avformat_find_stream_info(fmt_ctx.?, null) < 0) return DecoderError.StreamInfoFailed;

        const sidx = c.av_find_best_stream(fmt_ctx.?, c.AVMEDIA_TYPE_VIDEO, -1, -1, null, 0);
        if (sidx < 0) return DecoderError.NoVideoStream;
        const stream = fmt_ctx.?.streams[@intCast(sidx)];

        const dec = try openCodecWithOptionalVaapi(stream);
        var codec_ctx: ?*c.AVCodecContext = dec.ctx;
        errdefer c.avcodec_free_context(&codec_ctx);
        var hw_dev = dec.hw_dev;
        errdefer if (hw_dev != null) c.av_buffer_unref(&hw_dev);

        const w: u32 = @intCast(@max(@as(c_int, 1), codec_ctx.?.width));
        const h: u32 = @intCast(@max(@as(c_int, 1), codec_ctx.?.height));
        const buf_bytes: usize = @as(usize, w) * @as(usize, h) * 4;

        var pkt: ?*c.AVPacket = c.av_packet_alloc() orelse return DecoderError.OutOfMemory;
        errdefer c.av_packet_free(&pkt);
        var dec_frame: ?*c.AVFrame = c.av_frame_alloc() orelse return DecoderError.FrameAllocFailed;
        errdefer c.av_frame_free(&dec_frame);
        var sw_frame: ?*c.AVFrame = c.av_frame_alloc() orelse return DecoderError.FrameAllocFailed;
        errdefer c.av_frame_free(&sw_frame);
        var rgba_frame: ?*c.AVFrame = c.av_frame_alloc() orelse return DecoderError.FrameAllocFailed;
        errdefer c.av_frame_free(&rgba_frame);

        const cur_buf = allocator.alloc(u8, buf_bytes) catch return DecoderError.OutOfMemory;
        errdefer allocator.free(cur_buf);
        const nxt_buf = allocator.alloc(u8, buf_bytes) catch return DecoderError.OutOfMemory;
        errdefer allocator.free(nxt_buf);

        return .{
            .allocator = allocator,
            .fmt_ctx = fmt_ctx.?,
            .codec_ctx = codec_ctx.?,
            .hw_dev = hw_dev,
            .stream_index = sidx,
            .time_base = stream.*.time_base,
            .width = w,
            .height = h,
            .duration_ms = streamDurationMs(fmt_ctx.?, stream),
            .pkt = pkt.?,
            .dec_frame = dec_frame.?,
            .sw_frame = sw_frame.?,
            .rgba_frame = rgba_frame.?,
            .current = .{ .pixels = cur_buf },
            .next = .{ .pixels = nxt_buf },
        };
    }

    pub fn deinit(self: *VideoReader) void {
        if (self.filter) |*f| f.deinit();
        self.allocator.free(self.current.pixels);
        self.allocator.free(self.next.pixels);
        var rf: ?*c.AVFrame = self.rgba_frame;
        c.av_frame_free(&rf);
        var sf: ?*c.AVFrame = self.sw_frame;
        c.av_frame_free(&sf);
        var df: ?*c.AVFrame = self.dec_frame;
        c.av_frame_free(&df);
        var p: ?*c.AVPacket = self.pkt;
        c.av_packet_free(&p);
        var cc: ?*c.AVCodecContext = self.codec_ctx;
        c.avcodec_free_context(&cc);
        if (self.hw_dev != null) c.av_buffer_unref(&self.hw_dev);
        var fc: ?*c.AVFormatContext = self.fmt_ctx;
        c.avformat_close_input(&fc);
    }

    fn receiveDecodedFrame(self: *VideoReader) bool {
        while (true) {
            c.av_frame_unref(self.dec_frame);
            const rc = c.avcodec_receive_frame(self.codec_ctx, self.dec_frame);
            if (rc == 0) return true;
            if (rc != averror_eagain) {
                self.eof = true;
                return false;
            }
            if (self.flushed) {
                self.eof = true;
                return false;
            }
            const read_rc = c.av_read_frame(self.fmt_ctx, self.pkt);
            if (read_rc < 0) {
                self.flushed = true;
                _ = c.avcodec_send_packet(self.codec_ctx, null);
                continue;
            }
            defer c.av_packet_unref(self.pkt);
            if (self.pkt.*.stream_index != self.stream_index) continue;
            if (c.avcodec_send_packet(self.codec_ctx, self.pkt) < 0) continue;
        }
    }

    fn decodeIntoSlot(self: *VideoReader, slot: *BufferedSlot) bool {
        if (self.eof) return false;
        if (!self.receiveDecodedFrame()) return false;

        var src_frame: *c.AVFrame = self.dec_frame;
        if (self.dec_frame.*.format == c.AV_PIX_FMT_VAAPI) {
            c.av_frame_unref(self.sw_frame);
            if (c.av_hwframe_transfer_data(self.sw_frame, self.dec_frame, 0) < 0) return false;
            src_frame = self.sw_frame;
        }

        if (self.filter == null or !self.filter.?.matches(src_frame)) {
            if (self.filter) |*old| old.deinit();
            self.filter = RgbaFilter.init(src_frame) catch return false;
        }
        if (!self.filter.?.convertToPackedRgba(src_frame, self.rgba_frame, slot.pixels)) {
            return false;
        }
        const best_pts = if (self.dec_frame.*.best_effort_timestamp != c.AV_NOPTS_VALUE)
            self.dec_frame.*.best_effort_timestamp
        else
            self.dec_frame.*.pts;
        slot.pts_ms = ptsToMs(best_pts, self.time_base);
        slot.valid = true;
        return true;
    }

    fn seekBackwardToMs(self: *VideoReader, target_ms: f64) void {
        const ts_num = target_ms * @as(f64, @floatFromInt(self.time_base.den));
        const ts_den = 1000.0 * @as(f64, @floatFromInt(self.time_base.num));
        const target_ts: i64 = if (ts_den > 0.0) @intFromFloat(@max(0.0, ts_num / ts_den)) else 0;
        _ = c.av_seek_frame(self.fmt_ctx, self.stream_index, target_ts, c.AVSEEK_FLAG_BACKWARD);
        c.avcodec_flush_buffers(self.codec_ctx);
        self.current.valid = false;
        self.next.valid = false;
        self.eof = false;
        self.flushed = false;
    }

    fn swapNextToCurrent(self: *VideoReader) void {
        const tmp = self.current;
        self.current = self.next;
        self.next = tmp;
        self.next.valid = false;
        self.seq += 1;
    }

    /// Return the latest decoded RGBA frame whose timestamp is `<= target_ms` (or first frame before start).
    pub fn frameAtMs(self: *VideoReader, target_ms: f64) ?RgbaFrame {
        if (self.current.valid and target_ms + 0.5 < self.current.pts_ms) {
            self.seekBackwardToMs(target_ms);
        }
        if (!self.current.valid) {
            if (!self.decodeIntoSlot(&self.current)) return null;
            self.seq += 1;
        }
        while (true) {
            if (!self.next.valid) {
                if (!self.decodeIntoSlot(&self.next)) break;
            }
            if (self.next.pts_ms <= target_ms + 0.5) {
                self.swapNextToCurrent();
            } else {
                break;
            }
        }
        return .{
            .pixels = self.current.pixels,
            .width = self.width,
            .height = self.height,
            .seq = self.seq,
        };
    }
};

/// Owned packed RGBA8 still image decoded via FFmpeg (PNG, JPEG, WebP, BMP).
pub const StillImage = struct {
    allocator: std.mem.Allocator,
    pixels: []u8,
    width: u32,
    height: u32,

    pub fn load(allocator: std.mem.Allocator, path: []const u8) DecoderError!StillImage {
        var reader = try VideoReader.init(allocator, path);
        defer reader.deinit();
        const frame = reader.frameAtMs(0.0) orelse return DecoderError.FrameAllocFailed;
        const pixels = allocator.dupe(u8, frame.pixels) catch return DecoderError.OutOfMemory;
        return .{
            .allocator = allocator,
            .pixels = pixels,
            .width = frame.width,
            .height = frame.height,
        };
    }

    pub fn deinit(self: *StillImage) void {
        self.allocator.free(self.pixels);
    }
};

test "ptsToMs converts FFmpeg timestamps cleanly and StillImage loads packed RGBA pixels" {
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), ptsToMs(c.AV_NOPTS_VALUE, .{ .num = 1, .den = 1000 }), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 500.0), ptsToMs(15, .{ .num = 1, .den = 30 }), 1e-4);
    try std.testing.expectError(DecoderError.OpenFailed, VideoReader.init(std.testing.allocator, "/tmp/wlrec_render_missing.mp4"));
    try std.testing.expectError(DecoderError.OpenFailed, StillImage.load(std.testing.allocator, "/tmp/wlrec_render_missing.png"));

    // Write a minimal 2x2 binary PPM image and verify FFmpeg still decoding returns exact RGBA pixels.
    const tmp_path: [:0]const u8 = "/tmp/wlrec_render_still_test.ppm";
    defer _ = c.unlink(tmp_path.ptr);
    const fd = c.open(tmp_path.ptr, c.O_WRONLY | c.O_CREAT | c.O_TRUNC, @as(c_uint, 0o644));
    try std.testing.expect(fd >= 0);
    const ppm = "P6\n2 2\n255\n" ++ [_]u8{
        255, 0, 0,   0,   255, 0,
        0,   0, 255, 255, 255, 255,
    };
    try std.testing.expectEqual(@as(isize, @intCast(ppm.len)), c.write(fd, ppm.ptr, ppm.len));
    _ = c.close(fd);

    var img = try StillImage.load(std.testing.allocator, tmp_path);
    defer img.deinit();
    try std.testing.expectEqual(@as(u32, 2), img.width);
    try std.testing.expectEqual(@as(u32, 2), img.height);
    try std.testing.expectEqual(@as(usize, 16), img.pixels.len);
    try std.testing.expectEqual(@as(u8, 255), img.pixels[0]); // red pixel R
    try std.testing.expectEqual(@as(u8, 0), img.pixels[1]); // red pixel G
    try std.testing.expectEqual(@as(u8, 255), img.pixels[3]); // red pixel A
    try std.testing.expectEqual(@as(u8, 255), img.pixels[5]); // green pixel G
    try std.testing.expectEqual(@as(u8, 255), img.pixels[10]); // blue pixel B
}
