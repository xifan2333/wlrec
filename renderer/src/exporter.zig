const std = @import("std");
const c = @import("c");
const project = @import("project.zig");
const eval = @import("eval.zig");
const decoder = @import("decoder.zig");
const callout_raster = @import("callout_raster.zig");
const gl_compositor = @import("gl_compositor.zig");
const audio_clip = @import("audio_clip.zig");

const averror_eagain: c_int = -@as(c_int, @backingInt(std.posix.E.AGAIN));

pub const EncoderChoice = enum {
    auto,
    vaapi,
    libx264,

    pub fn parse(raw: []const u8) ?EncoderChoice {
        const map = std.StaticStringMap(EncoderChoice).initComptime(.{
            .{ "auto", .auto },
            .{ "vaapi", .vaapi },
            .{ "libx264", .libx264 },
        });
        return map.get(raw);
    }

    pub fn label(self: EncoderChoice) []const u8 {
        return switch (self) {
            .auto => "auto",
            .vaapi => "vaapi",
            .libx264 => "libx264",
        };
    }
};

pub const ExportProgress = struct {
    frames_done: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    total_frames: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    cancel: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

pub const ExportOptions = struct {
    project_path: []const u8,
    output_path: []const u8,
    encoder: EncoderChoice = .auto,
    qp: u8 = 23,
    progress: ?*ExportProgress = null,
};

pub const ExportStats = struct {
    frames_rendered: u64 = 0,
    packets_written: u64 = 0,
    audio_tracks: usize = 0,
    backend: []const u8 = "vaapi",
};

pub const ExportError = error{
    OutOfMemory,
    ProjectReadFailed,
    TrackReadFailed,
    EmptyTimeline,
    Cancelled,
    EncoderInitFailed,
    MuxInitFailed,
    EncodeFailed,
    MuxWriteFailed,
} || project.ProjectError || decoder.DecoderError || callout_raster.RasterError || gl_compositor.GlError || audio_clip.AudioExportError;

fn dummyFree(opaque_ptr: ?*anyopaque, data: [*c]u8) callconv(.c) void {
    _ = opaque_ptr;
    _ = data;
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

fn writeVideoPackets(
    enc: *c.AVCodecContext,
    out_fmt: *c.AVFormatContext,
    video_stream: *c.AVStream,
    pkt: *c.AVPacket,
    stats: *ExportStats,
) ExportError!void {
    while (true) {
        c.av_packet_unref(pkt);
        const rc = c.avcodec_receive_packet(enc, pkt);
        if (rc == averror_eagain or rc == c.AVERROR_EOF) return;
        if (rc < 0) return ExportError.EncodeFailed;
        c.av_packet_rescale_ts(pkt, enc.*.time_base, video_stream.*.time_base);
        pkt.*.stream_index = video_stream.*.index;
        if (c.av_interleaved_write_frame(out_fmt, pkt) < 0) return ExportError.MuxWriteFailed;
        stats.packets_written += 1;
    }
}

/// Zero-copy GLES3 FBO -> VAAPI RGB32 -> `scale_vaapi=format=nv12` -> `h264_vaapi` backend.
const VaapiBackend = struct {
    hw_dev: *c.AVBufferRef,
    target: gl_compositor.VaapiRenderTarget,
    in_frames: *c.AVBufferRef,
    graph: *c.AVFilterGraph,
    in_ctx: *c.AVFilterContext,
    out_ctx: *c.AVFilterContext,
    enc: *c.AVCodecContext,
    nv12_frame: *c.AVFrame,
    width: u32,
    height: u32,

    fn createVaapiFilter(
        hw_dev: *c.AVBufferRef,
        in_frames: *c.AVBufferRef,
        width: u32,
        height: u32,
        fps: u32,
    ) ExportError!struct { graph: *c.AVFilterGraph, in_ctx: *c.AVFilterContext, out_ctx: *c.AVFilterContext } {
        var graph: ?*c.AVFilterGraph = c.avfilter_graph_alloc() orelse return ExportError.EncoderInitFailed;
        errdefer c.avfilter_graph_free(&graph);

        const buf_flt = c.avfilter_get_by_name("buffer") orelse return ExportError.EncoderInitFailed;
        const in_ctx = c.avfilter_graph_alloc_filter(graph.?, buf_flt, "v_in") orelse return ExportError.EncoderInitFailed;
        const par = c.av_buffersrc_parameters_alloc() orelse return ExportError.EncoderInitFailed;
        defer c.av_free(par);
        par.*.format = c.AV_PIX_FMT_VAAPI;
        par.*.width = @intCast(width);
        par.*.height = @intCast(height);
        par.*.time_base = c.AVRational{ .num = 1, .den = @intCast(fps) };
        par.*.hw_frames_ctx = in_frames;
        if (c.av_buffersrc_parameters_set(in_ctx, par) < 0) return ExportError.EncoderInitFailed;
        if (c.avfilter_init_str(in_ctx, null) < 0) return ExportError.EncoderInitFailed;

        const sc_flt = c.avfilter_get_by_name("scale_vaapi") orelse return ExportError.EncoderInitFailed;
        const sc_ctx = c.avfilter_graph_alloc_filter(graph.?, sc_flt, "v_scale") orelse return ExportError.EncoderInitFailed;
        sc_ctx.*.hw_device_ctx = c.av_buffer_ref(hw_dev) orelse return ExportError.OutOfMemory;
        if (c.avfilter_init_str(sc_ctx, "format=nv12") < 0) return ExportError.EncoderInitFailed;

        const sink_flt = c.avfilter_get_by_name("buffersink") orelse return ExportError.EncoderInitFailed;
        const out_ctx = c.avfilter_graph_alloc_filter(graph.?, sink_flt, "v_out") orelse return ExportError.EncoderInitFailed;
        if (c.avfilter_init_str(out_ctx, null) < 0) return ExportError.EncoderInitFailed;

        if (c.avfilter_link(in_ctx, 0, sc_ctx, 0) < 0) return ExportError.EncoderInitFailed;
        if (c.avfilter_link(sc_ctx, 0, out_ctx, 0) < 0) return ExportError.EncoderInitFailed;
        if (c.avfilter_graph_config(graph.?, null) < 0) return ExportError.EncoderInitFailed;
        return .{ .graph = graph.?, .in_ctx = in_ctx, .out_ctx = out_ctx };
    }

    fn openVaapiEncoder(
        out_hw_ctx: *c.AVBufferRef,
        width: u32,
        height: u32,
        fps: u32,
        qp: u8,
        global_header: bool,
    ) ExportError!*c.AVCodecContext {
        const codec = c.avcodec_find_encoder_by_name("h264_vaapi") orelse return ExportError.EncoderInitFailed;
        var enc: ?*c.AVCodecContext = c.avcodec_alloc_context3(codec) orelse return ExportError.EncoderInitFailed;
        errdefer c.avcodec_free_context(&enc);
        enc.?.width = @intCast(width);
        enc.?.height = @intCast(height);
        enc.?.pix_fmt = c.AV_PIX_FMT_VAAPI;
        enc.?.time_base = c.AVRational{ .num = 1, .den = @intCast(fps) };
        enc.?.framerate = c.AVRational{ .num = @intCast(fps), .den = 1 };
        enc.?.hw_frames_ctx = c.av_buffer_ref(out_hw_ctx) orelse return ExportError.OutOfMemory;
        enc.?.max_b_frames = 0;
        if (global_header) enc.?.flags |= c.AV_CODEC_FLAG_GLOBAL_HEADER;
        if (c.av_opt_set(enc.?.priv_data, "rc_mode", "CQP", 0) < 0) return ExportError.EncoderInitFailed;
        if (c.av_opt_set_int(enc.?.priv_data, "qp", qp, 0) < 0) return ExportError.EncoderInitFailed;
        if (c.avcodec_open2(enc.?, codec, null) < 0) return ExportError.EncoderInitFailed;
        return enc.?;
    }

    fn primeNv12FramesCtx(
        in_ctx: *c.AVFilterContext,
        out_ctx: *c.AVFilterContext,
        in_frames: *c.AVBufferRef,
        surface_id: c.VASurfaceID,
        width: u32,
        height: u32,
        nv12: *c.AVFrame,
    ) ExportError!*c.AVBufferRef {
        var pi: ?*c.AVFrame = c.av_frame_alloc() orelse return ExportError.OutOfMemory;
        defer c.av_frame_free(&pi);
        pi.?.format = c.AV_PIX_FMT_VAAPI;
        pi.?.width = @intCast(width);
        pi.?.height = @intCast(height);
        pi.?.hw_frames_ctx = c.av_buffer_ref(in_frames) orelse return ExportError.OutOfMemory;
        pi.?.data[3] = @ptrFromInt(@as(usize, surface_id));
        pi.?.buf[0] = c.av_buffer_create(null, 0, dummyFree, null, 0);
        pi.?.pts = 0;
        if (c.av_buffersrc_add_frame_flags(in_ctx, pi.?, c.AV_BUFFERSRC_FLAG_KEEP_REF) < 0) {
            return ExportError.EncoderInitFailed;
        }
        if (c.av_buffersink_get_frame(out_ctx, nv12) < 0) return ExportError.EncoderInitFailed;
        return nv12.*.hw_frames_ctx orelse return ExportError.EncoderInitFailed;
    }

    fn init(
        allocator: std.mem.Allocator,
        gl: *gl_compositor.GlCompositor,
        width: u32,
        height: u32,
        fps: u32,
        qp: u8,
        global_header: bool,
    ) ExportError!VaapiBackend {
        const drm_z = allocator.dupeSentinel(u8, gl_compositor.resolveDrmDevice(), 0) catch return ExportError.OutOfMemory;
        defer allocator.free(drm_z);

        var hw_dev: ?*c.AVBufferRef = null;
        if (c.av_hwdevice_ctx_create(&hw_dev, c.AV_HWDEVICE_TYPE_VAAPI, drm_z.ptr, null, 0) < 0 or hw_dev == null) {
            return ExportError.EncoderInitFailed;
        }
        errdefer c.av_buffer_unref(&hw_dev);

        const hw_ctx: *c.AVHWDeviceContext = @ptrCast(@alignCast(hw_dev.?.data));
        const va_ctx: *c.AVVAAPIDeviceContext = @ptrCast(@alignCast(hw_ctx.hwctx));
        var target = try gl.createVaapiTarget(va_ctx.display, width, height);
        errdefer target.deinit();

        var in_frames: ?*c.AVBufferRef = c.av_hwframe_ctx_alloc(hw_dev.?) orelse return ExportError.EncoderInitFailed;
        errdefer c.av_buffer_unref(&in_frames);
        const fctx: *c.AVHWFramesContext = @ptrCast(@alignCast(in_frames.?.data));
        fctx.format = c.AV_PIX_FMT_VAAPI;
        fctx.sw_format = target.sw_format;
        fctx.width = @intCast(width);
        fctx.height = @intCast(height);
        if (c.av_hwframe_ctx_init(in_frames.?) < 0) return ExportError.EncoderInitFailed;

        const filt = try createVaapiFilter(hw_dev.?, in_frames.?, width, height, fps);
        var graph: ?*c.AVFilterGraph = filt.graph;
        errdefer c.avfilter_graph_free(&graph);

        var nv12: ?*c.AVFrame = c.av_frame_alloc() orelse return ExportError.OutOfMemory;
        errdefer c.av_frame_free(&nv12);

        const out_hw_ctx = try primeNv12FramesCtx(filt.in_ctx, filt.out_ctx, in_frames.?, target.surface_id, width, height, nv12.?);
        const enc = try openVaapiEncoder(out_hw_ctx, width, height, fps, qp, global_header);
        c.av_frame_unref(nv12.?);

        return .{
            .hw_dev = hw_dev.?,
            .target = target,
            .in_frames = in_frames.?,
            .graph = filt.graph,
            .in_ctx = filt.in_ctx,
            .out_ctx = filt.out_ctx,
            .enc = enc,
            .nv12_frame = nv12.?,
            .width = width,
            .height = height,
        };
    }

    fn deinit(self: *VaapiBackend) void {
        var nf: ?*c.AVFrame = self.nv12_frame;
        c.av_frame_free(&nf);
        var e: ?*c.AVCodecContext = self.enc;
        c.avcodec_free_context(&e);
        var g: ?*c.AVFilterGraph = self.graph;
        c.avfilter_graph_free(&g);
        var fr: ?*c.AVBufferRef = self.in_frames;
        c.av_buffer_unref(&fr);
        self.target.deinit();
        var hd: ?*c.AVBufferRef = self.hw_dev;
        c.av_buffer_unref(&hd);
    }

    fn submitRendered(
        self: *VaapiBackend,
        pts: i64,
        out_fmt: *c.AVFormatContext,
        video_stream: *c.AVStream,
        pkt: *c.AVPacket,
        stats: *ExportStats,
    ) ExportError!void {
        var in_f: ?*c.AVFrame = c.av_frame_alloc() orelse return ExportError.OutOfMemory;
        defer c.av_frame_free(&in_f);
        in_f.?.format = c.AV_PIX_FMT_VAAPI;
        in_f.?.width = @intCast(self.width);
        in_f.?.height = @intCast(self.height);
        in_f.?.hw_frames_ctx = c.av_buffer_ref(self.in_frames) orelse return ExportError.OutOfMemory;
        in_f.?.data[3] = @ptrFromInt(@as(usize, self.target.surface_id));
        in_f.?.buf[0] = c.av_buffer_create(null, 0, dummyFree, null, 0);
        in_f.?.pts = pts;

        if (c.av_buffersrc_add_frame_flags(self.in_ctx, in_f.?, c.AV_BUFFERSRC_FLAG_KEEP_REF) < 0) {
            return ExportError.EncodeFailed;
        }
        c.av_frame_unref(self.nv12_frame);
        if (c.av_buffersink_get_frame(self.out_ctx, self.nv12_frame) < 0) return ExportError.EncodeFailed;
        if (c.avcodec_send_frame(self.enc, self.nv12_frame) < 0) return ExportError.EncodeFailed;
        try writeVideoPackets(self.enc, out_fmt, video_stream, pkt, stats);
    }
};

/// Software `glReadPixels` -> BT.709 `yuv420p` -> `libx264` fallback backend.
const Libx264Backend = struct {
    allocator: std.mem.Allocator,
    target: gl_compositor.SwRenderTarget,
    rgba_frame: *c.AVFrame,
    yuv_frame: *c.AVFrame,
    graph: *c.AVFilterGraph,
    in_ctx: *c.AVFilterContext,
    out_ctx: *c.AVFilterContext,
    enc: *c.AVCodecContext,
    rgba_buf: []u8,

    fn createSwFilter(width: u32, height: u32, fps: u32) ExportError!struct {
        graph: *c.AVFilterGraph,
        in_ctx: *c.AVFilterContext,
        out_ctx: *c.AVFilterContext,
    } {
        var graph: ?*c.AVFilterGraph = c.avfilter_graph_alloc() orelse return ExportError.EncoderInitFailed;
        errdefer c.avfilter_graph_free(&graph);

        const buf_flt = c.avfilter_get_by_name("buffer") orelse return ExportError.EncoderInitFailed;
        const in_ctx = c.avfilter_graph_alloc_filter(graph.?, buf_flt, "sw_in") orelse return ExportError.EncoderInitFailed;
        const par = c.av_buffersrc_parameters_alloc() orelse return ExportError.EncoderInitFailed;
        defer c.av_free(par);
        par.*.format = c.AV_PIX_FMT_RGBA;
        par.*.width = @intCast(width);
        par.*.height = @intCast(height);
        par.*.time_base = c.AVRational{ .num = 1, .den = @intCast(fps) };
        par.*.sample_aspect_ratio = c.AVRational{ .num = 1, .den = 1 };
        if (c.av_buffersrc_parameters_set(in_ctx, par) < 0) return ExportError.EncoderInitFailed;
        if (c.avfilter_init_str(in_ctx, null) < 0) return ExportError.EncoderInitFailed;

        const sc_flt = c.avfilter_get_by_name("scale") orelse return ExportError.EncoderInitFailed;
        const sc_ctx = c.avfilter_graph_alloc_filter(graph.?, sc_flt, "sw_scale") orelse return ExportError.EncoderInitFailed;
        if (c.avfilter_init_str(sc_ctx, "out_color_matrix=bt709:out_range=tv") < 0) return ExportError.EncoderInitFailed;

        const fmt_flt = c.avfilter_get_by_name("format") orelse return ExportError.EncoderInitFailed;
        const fmt_ctx = c.avfilter_graph_alloc_filter(graph.?, fmt_flt, "sw_fmt") orelse return ExportError.EncoderInitFailed;
        if (c.avfilter_init_str(fmt_ctx, "pix_fmts=yuv420p") < 0) return ExportError.EncoderInitFailed;

        const sink_flt = c.avfilter_get_by_name("buffersink") orelse return ExportError.EncoderInitFailed;
        const out_ctx = c.avfilter_graph_alloc_filter(graph.?, sink_flt, "sw_out") orelse return ExportError.EncoderInitFailed;
        if (c.avfilter_init_str(out_ctx, null) < 0) return ExportError.EncoderInitFailed;

        if (c.avfilter_link(in_ctx, 0, sc_ctx, 0) < 0) return ExportError.EncoderInitFailed;
        if (c.avfilter_link(sc_ctx, 0, fmt_ctx, 0) < 0) return ExportError.EncoderInitFailed;
        if (c.avfilter_link(fmt_ctx, 0, out_ctx, 0) < 0) return ExportError.EncoderInitFailed;
        if (c.avfilter_graph_config(graph.?, null) < 0) return ExportError.EncoderInitFailed;
        return .{ .graph = graph.?, .in_ctx = in_ctx, .out_ctx = out_ctx };
    }

    fn init(
        allocator: std.mem.Allocator,
        width: u32,
        height: u32,
        fps: u32,
        qp: u8,
        global_header: bool,
    ) ExportError!Libx264Backend {
        var target = try gl_compositor.SwRenderTarget.init(width, height);
        errdefer target.deinit();

        const rgba_buf = allocator.alloc(u8, @as(usize, width) * @as(usize, height) * 4) catch return ExportError.OutOfMemory;
        errdefer allocator.free(rgba_buf);

        var rgba_f: ?*c.AVFrame = c.av_frame_alloc() orelse return ExportError.OutOfMemory;
        errdefer c.av_frame_free(&rgba_f);
        rgba_f.?.format = c.AV_PIX_FMT_RGBA;
        rgba_f.?.width = @intCast(width);
        rgba_f.?.height = @intCast(height);
        if (c.av_frame_get_buffer(rgba_f.?, 32) < 0) return ExportError.OutOfMemory;

        var yuv_f: ?*c.AVFrame = c.av_frame_alloc() orelse return ExportError.OutOfMemory;
        errdefer c.av_frame_free(&yuv_f);

        const filt = try createSwFilter(width, height, fps);
        var graph: ?*c.AVFilterGraph = filt.graph;
        errdefer c.avfilter_graph_free(&graph);

        const codec = c.avcodec_find_encoder_by_name("libx264") orelse
            c.avcodec_find_encoder(c.AV_CODEC_ID_H264) orelse
            return ExportError.EncoderInitFailed;
        var enc: ?*c.AVCodecContext = c.avcodec_alloc_context3(codec) orelse return ExportError.EncoderInitFailed;
        errdefer c.avcodec_free_context(&enc);
        enc.?.width = @intCast(width);
        enc.?.height = @intCast(height);
        enc.?.pix_fmt = c.AV_PIX_FMT_YUV420P;
        enc.?.time_base = c.AVRational{ .num = 1, .den = @intCast(fps) };
        enc.?.framerate = c.AVRational{ .num = @intCast(fps), .den = 1 };
        enc.?.max_b_frames = 0;
        if (global_header) enc.?.flags |= c.AV_CODEC_FLAG_GLOBAL_HEADER;
        _ = c.av_opt_set(enc.?.priv_data, "preset", "veryfast", 0);
        _ = c.av_opt_set_int(enc.?.priv_data, "crf", qp, 0);
        if (c.avcodec_open2(enc.?, codec, null) < 0) return ExportError.EncoderInitFailed;

        return .{
            .allocator = allocator,
            .target = target,
            .rgba_frame = rgba_f.?,
            .yuv_frame = yuv_f.?,
            .graph = filt.graph,
            .in_ctx = filt.in_ctx,
            .out_ctx = filt.out_ctx,
            .enc = enc.?,
            .rgba_buf = rgba_buf,
        };
    }

    fn deinit(self: *Libx264Backend) void {
        var e: ?*c.AVCodecContext = self.enc;
        c.avcodec_free_context(&e);
        var g: ?*c.AVFilterGraph = self.graph;
        c.avfilter_graph_free(&g);
        var yf: ?*c.AVFrame = self.yuv_frame;
        c.av_frame_free(&yf);
        var rf: ?*c.AVFrame = self.rgba_frame;
        c.av_frame_free(&rf);
        self.allocator.free(self.rgba_buf);
        self.target.deinit();
    }

    fn submitRendered(
        self: *Libx264Backend,
        pts: i64,
        out_fmt: *c.AVFormatContext,
        video_stream: *c.AVStream,
        pkt: *c.AVPacket,
        stats: *ExportStats,
    ) ExportError!void {
        self.target.readRgba(self.rgba_buf);
        if (c.av_frame_make_writable(self.rgba_frame) < 0) return ExportError.EncodeFailed;
        const row_bytes: usize = @as(usize, self.target.width) * 4;
        const dst_stride: usize = @intCast(self.rgba_frame.*.linesize[0]);
        for (0..self.target.height) |y| {
            @memcpy(
                self.rgba_frame.*.data[0][y * dst_stride ..][0..row_bytes],
                self.rgba_buf[y * row_bytes ..][0..row_bytes],
            );
        }
        self.rgba_frame.*.pts = pts;

        if (c.av_buffersrc_add_frame_flags(self.in_ctx, self.rgba_frame, c.AV_BUFFERSRC_FLAG_KEEP_REF) < 0) {
            return ExportError.EncodeFailed;
        }
        c.av_frame_unref(self.yuv_frame);
        if (c.av_buffersink_get_frame(self.out_ctx, self.yuv_frame) < 0) return ExportError.EncodeFailed;
        if (c.avcodec_send_frame(self.enc, self.yuv_frame) < 0) return ExportError.EncodeFailed;
        try writeVideoPackets(self.enc, out_fmt, video_stream, pkt, stats);
    }
};

const VideoEncoderBackend = union(enum) {
    vaapi: VaapiBackend,
    libx264: Libx264Backend,

    fn init(
        allocator: std.mem.Allocator,
        choice: EncoderChoice,
        gl: *gl_compositor.GlCompositor,
        width: u32,
        height: u32,
        fps: u32,
        qp: u8,
        global_header: bool,
    ) ExportError!VideoEncoderBackend {
        return switch (choice) {
            .vaapi => .{ .vaapi = try VaapiBackend.init(allocator, gl, width, height, fps, qp, global_header) },
            .libx264 => .{ .libx264 = try Libx264Backend.init(allocator, width, height, fps, qp, global_header) },
            .auto => {
                if (VaapiBackend.init(allocator, gl, width, height, fps, qp, global_header)) |v| {
                    return .{ .vaapi = v };
                } else |err| {
                    std.log.warn("wlrec-render: zero-copy VAAPI unavailable ({s}); falling back to libx264", .{@errorName(err)});
                    return .{ .libx264 = try Libx264Backend.init(allocator, width, height, fps, qp, global_header) };
                }
            },
        };
    }

    fn deinit(self: *VideoEncoderBackend) void {
        switch (self.*) {
            .vaapi => |*v| v.deinit(),
            .libx264 => |*s| s.deinit(),
        }
    }

    fn fbo(self: *const VideoEncoderBackend) c.GLuint {
        return switch (self.*) {
            .vaapi => |*v| v.target.fbo,
            .libx264 => |*s| s.target.fbo,
        };
    }

    fn codecCtx(self: *const VideoEncoderBackend) *c.AVCodecContext {
        return switch (self.*) {
            .vaapi => |*v| v.enc,
            .libx264 => |*s| s.enc,
        };
    }

    fn name(self: *const VideoEncoderBackend) []const u8 {
        return switch (self.*) {
            .vaapi => "vaapi (zero-copy)",
            .libx264 => "libx264",
        };
    }

    fn submitRendered(
        self: *VideoEncoderBackend,
        pts: i64,
        out_fmt: *c.AVFormatContext,
        video_stream: *c.AVStream,
        pkt: *c.AVPacket,
        stats: *ExportStats,
    ) ExportError!void {
        switch (self.*) {
            .vaapi => |*v| try v.submitRendered(pts, out_fmt, video_stream, pkt, stats),
            .libx264 => |*s| try s.submitRendered(pts, out_fmt, video_stream, pkt, stats),
        }
    }
};

fn loadOptionalTrack(allocator: std.mem.Allocator, maybe_path: ?[]const u8) ExportError!project.TrackData {
    const path = maybe_path orelse return project.TrackData.empty(allocator);
    const bytes = readWholeFile(allocator, path, 64 * 1024 * 1024) catch return ExportError.TrackReadFailed;
    defer allocator.free(bytes);
    return try project.parseTrackJsonl(allocator, bytes);
}

fn openOutputMuxer(
    allocator: std.mem.Allocator,
    output_path: []const u8,
) ExportError!struct { ctx: *c.AVFormatContext, path_z: [:0]u8 } {
    const path_z = allocator.dupeSentinel(u8, output_path, 0) catch return ExportError.OutOfMemory;
    errdefer allocator.free(path_z);

    var ofmt: ?*c.AVFormatContext = null;
    if (c.avformat_alloc_output_context2(&ofmt, null, null, path_z.ptr) < 0 or ofmt == null) {
        return ExportError.MuxInitFailed;
    }
    return .{ .ctx = ofmt.?, .path_z = path_z };
}

fn uploadSourceFrames(
    screen: *decoder.VideoReader,
    maybe_cam: *?decoder.VideoReader,
    cam_enabled: bool,
    gl: *gl_compositor.GlCompositor,
    t_src_ms: f64,
) void {
    if (screen.frameAtMs(t_src_ms)) |sf| {
        gl.pipeline.uploadScreen(sf.width, sf.height, sf.pixels, sf.seq);
    }
    if (!cam_enabled) return;
    if (maybe_cam.*) |*cm| {
        if (cm.frameAtMs(t_src_ms)) |cf| {
            gl.pipeline.uploadCamera(cf.width, cf.height, cf.pixels, cf.seq);
        }
    }
}

fn projectHasCallouts(proj: *const project.Project) bool {
    for (proj.fx) |f| {
        if (f.kind == .callout) return true;
    }
    return false;
}

fn uploadCalloutOverlay(
    maybe_raster: *?callout_raster.CalloutRasterizer,
    gl: *gl_compositor.GlCompositor,
    width: u32,
    height: u32,
    uniforms: *const eval.FrameUniforms,
) ExportError!void {
    if (uniforms.callout_count == 0) {
        gl.pipeline.clearOverlay();
        return;
    }
    if (maybe_raster.*) |*r| {
        if (try r.render(width, height, uniforms.callouts[0..uniforms.callout_count])) {
            gl.pipeline.uploadOverlay(r.width, r.height, r.pixels, r.seq);
            return;
        }
    }
    gl.pipeline.clearOverlay();
}

fn isExportCancelled(progress: ?*ExportProgress) bool {
    const p = progress orelse return false;
    return p.cancel.load(.acquire);
}

fn reportFrameProgress(progress: ?*ExportProgress, done: u64) void {
    if (progress) |p| p.frames_done.store(done, .release);
}

const VideoLoopCtx = struct {
    proj: *const project.Project,
    track: []const project.TrackEvent,
    screen: *decoder.VideoReader,
    maybe_cam: *?decoder.VideoReader,
    gl: *gl_compositor.GlCompositor,
    backend: *VideoEncoderBackend,
    out_fmt: *c.AVFormatContext,
    video_stream: *c.AVStream,
    progress: ?*ExportProgress,
    stats: *ExportStats,

    fn renderOneFrame(self: *VideoLoopCtx, fi: u64, pkt: *c.AVPacket, maybe_raster: *?callout_raster.CalloutRasterizer) ExportError!bool {
        if (isExportCancelled(self.progress)) return ExportError.Cancelled;
        const cam_w: u32 = if (self.maybe_cam.*) |*cm| cm.width else 0;
        const cam_h: u32 = if (self.maybe_cam.*) |*cm| cm.height else 0;
        const t_out_ms = (@as(f64, @floatFromInt(fi)) * 1000.0) / @as(f64, @floatFromInt(self.proj.output.fps));
        const uniforms = eval.evalFrame(
            self.proj,
            self.track,
            self.screen.duration_ms,
            self.screen.width,
            self.screen.height,
            cam_w,
            cam_h,
            t_out_ms,
        ) orelse return false;

        uploadSourceFrames(self.screen, self.maybe_cam, self.proj.camera.enabled, self.gl, uniforms.t_src_ms);
        try uploadCalloutOverlay(maybe_raster, self.gl, self.proj.output.width, self.proj.output.height, &uniforms);
        self.gl.renderToFbo(self.backend.fbo(), self.proj.output.width, self.proj.output.height, self.proj, &uniforms);
        try self.backend.submitRendered(@intCast(fi), self.out_fmt, self.video_stream, pkt, self.stats);
        self.stats.frames_rendered += 1;
        reportFrameProgress(self.progress, self.stats.frames_rendered);
        return true;
    }
};

fn renderVideoLoop(allocator: std.mem.Allocator, ctx: *VideoLoopCtx, total_frames: u64) ExportError!void {
    var pkt: ?*c.AVPacket = c.av_packet_alloc() orelse return ExportError.OutOfMemory;
    defer c.av_packet_free(&pkt);

    var maybe_raster: ?callout_raster.CalloutRasterizer = if (projectHasCallouts(ctx.proj))
        try callout_raster.CalloutRasterizer.init(allocator)
    else
        null;
    defer if (maybe_raster) |*r| r.deinit();

    if (ctx.progress) |p| p.total_frames.store(total_frames, .release);

    for (0..total_frames) |fi| {
        if (!try ctx.renderOneFrame(fi, pkt.?, &maybe_raster)) break;
    }

    if (c.avcodec_send_frame(ctx.backend.codecCtx(), null) < 0) return ExportError.EncodeFailed;
    try writeVideoPackets(ctx.backend.codecCtx(), ctx.out_fmt, ctx.video_stream, pkt.?, ctx.stats);
}

fn openOptionalCamera(allocator: std.mem.Allocator, proj: *const project.Project) ExportError!?decoder.VideoReader {
    if (!proj.camera.enabled) return null;
    const path = proj.sources.camera orelse return null;
    return try decoder.VideoReader.init(allocator, path);
}

fn uploadOptionalBgImage(
    allocator: std.mem.Allocator,
    proj: *const project.Project,
    gl: *gl_compositor.GlCompositor,
) ExportError!void {
    if (proj.background.mode != .image) return;
    const path = proj.background.image orelse return;
    var img = try decoder.StillImage.load(allocator, path);
    defer img.deinit();
    gl.pipeline.uploadBgImage(img.width, img.height, img.pixels, 1);
}

fn writeContainerHeader(out_fmt: *c.AVFormatContext, path_z: [:0]const u8) ExportError!void {
    if ((out_fmt.*.oformat.*.flags & c.AVFMT_NOFILE) == 0) {
        if (c.avio_open(&out_fmt.*.pb, path_z.ptr, c.AVIO_FLAG_WRITE) < 0) return ExportError.MuxInitFailed;
    }
    var mux_opts: ?*c.AVDictionary = null;
    defer c.av_dict_free(&mux_opts);
    _ = c.av_dict_set(&mux_opts, "movflags", "+faststart", 0);
    if (c.avformat_write_header(out_fmt, &mux_opts) < 0) return ExportError.MuxInitFailed;
}

fn runMuxedExport(
    allocator: std.mem.Allocator,
    opts: ExportOptions,
    proj: *const project.Project,
    track: []const project.TrackEvent,
    screen: *decoder.VideoReader,
    maybe_cam: *?decoder.VideoReader,
    total_frames: u64,
) ExportError!ExportStats {
    var gl = try gl_compositor.GlCompositor.init(allocator, null);
    defer gl.deinit();
    try uploadOptionalBgImage(allocator, proj, &gl);

    const mux = try openOutputMuxer(allocator, opts.output_path);
    defer allocator.free(mux.path_z);
    var out_fmt: ?*c.AVFormatContext = mux.ctx;
    defer c.avformat_free_context(out_fmt);
    defer if (out_fmt.?.pb != null) {
        _ = c.avio_closep(&out_fmt.?.pb);
    };

    const global_hdr = (out_fmt.?.oformat.*.flags & c.AVFMT_GLOBALHEADER) != 0;
    var backend = try VideoEncoderBackend.init(
        allocator,
        opts.encoder,
        &gl,
        proj.output.width,
        proj.output.height,
        proj.output.fps,
        opts.qp,
        global_hdr,
    );
    defer backend.deinit();

    const v_stream = c.avformat_new_stream(out_fmt.?, null) orelse return ExportError.MuxInitFailed;
    if (c.avcodec_parameters_from_context(v_stream.*.codecpar, backend.codecCtx()) < 0) return ExportError.MuxInitFailed;
    v_stream.*.time_base = backend.codecCtx().*.time_base;

    var audio = try audio_clip.AudioCopier.init(
        allocator,
        proj.sources.screen,
        out_fmt.?,
        proj.clips,
        proj.audio,
        screen.duration_ms,
    );
    defer audio.deinit();

    try writeContainerHeader(out_fmt.?, mux.path_z);

    var stats = ExportStats{
        .audio_tracks = audio.track_count,
        .backend = backend.name(),
    };
    var loop_ctx = VideoLoopCtx{
        .proj = proj,
        .track = track,
        .screen = screen,
        .maybe_cam = maybe_cam,
        .gl = &gl,
        .backend = &backend,
        .out_fmt = out_fmt.?,
        .video_stream = v_stream,
        .progress = opts.progress,
        .stats = &stats,
    };
    try renderVideoLoop(allocator, &loop_ctx, total_frames);
    try audio.exportAll(out_fmt.?, proj.clips);
    if (c.av_write_trailer(out_fmt.?) < 0) return ExportError.MuxWriteFailed;
    return stats;
}

/// Export an already-loaded `Project` (used in-process by `wlrec-studio` and by `exportProject`).
pub fn exportLoadedProject(
    allocator: std.mem.Allocator,
    proj: *const project.Project,
    opts: ExportOptions,
) ExportError!ExportStats {
    var track = try loadOptionalTrack(allocator, proj.sources.track);
    defer track.deinit();

    var screen = try decoder.VideoReader.init(allocator, proj.sources.screen);
    defer screen.deinit();

    var maybe_cam = try openOptionalCamera(allocator, proj);
    defer if (maybe_cam) |*cm| cm.deinit();

    const out_dur_ms = eval.totalOutputDurationMs(proj.clips, screen.duration_ms);
    if (out_dur_ms <= 0.0) return ExportError.EmptyTimeline;
    const total_frames: u64 = @max(1, @as(u64, @intFromFloat(@ceil(out_dur_ms * @as(f64, @floatFromInt(proj.output.fps)) / 1000.0))));

    return runMuxedExport(allocator, opts, proj, track.events, &screen, &maybe_cam, total_frames);
}

/// Export a `wlrec.project/v1` JSON project file to an H.264 + AAC container file.
pub fn exportProject(allocator: std.mem.Allocator, opts: ExportOptions) ExportError!ExportStats {
    const json_bytes = readWholeFile(allocator, opts.project_path, 8 * 1024 * 1024) catch {
        return ExportError.ProjectReadFailed;
    };
    defer allocator.free(json_bytes);

    var proj = try project.parseProjectJson(allocator, json_bytes, std.fs.path.dirname(opts.project_path));
    defer proj.deinit();

    return exportLoadedProject(allocator, &proj, opts);
}

test "EncoderChoice parsing and ExportProgress atomic state" {
    try std.testing.expectEqual(EncoderChoice.auto, EncoderChoice.parse("auto").?);
    try std.testing.expectEqual(EncoderChoice.vaapi, EncoderChoice.parse("vaapi").?);
    try std.testing.expectEqual(EncoderChoice.libx264, EncoderChoice.parse("libx264").?);
    try std.testing.expect(EncoderChoice.parse("nvenc") == null);
    try std.testing.expectEqualStrings("libx264", EncoderChoice.libx264.label());

    var prog = ExportProgress{};
    try std.testing.expect(!isExportCancelled(&prog));
    prog.cancel.store(true, .release);
    try std.testing.expect(isExportCancelled(&prog));
    reportFrameProgress(&prog, 42);
    try std.testing.expectEqual(@as(u64, 42), prog.frames_done.load(.acquire));

    try std.testing.expectError(
        ExportError.ProjectReadFailed,
        exportProject(std.testing.allocator, .{
            .project_path = "/tmp/wlrec_nonexistent_project.json",
            .output_path = "/tmp/wlrec_nonexistent_out.mp4",
        }),
    );
}
