const std = @import("std");
const c = @import("c");
const project = @import("project.zig");

const averror_eagain: c_int = -@as(c_int, @backingInt(std.posix.E.AGAIN));

pub const AudioExportError = error{
    OutOfMemory,
    OpenFailed,
    StreamAllocFailed,
    CodecInitFailed,
    FilterInitFailed,
    WriteFailed,
};

const max_audio_tracks: usize = 8;

const AudioTrackPlan = struct {
    in_stream_idx: c_int,
    out_stream: *c.AVStream,
    enc_ctx: ?*c.AVCodecContext = null,
};

fn copyStreamMetadata(src: *const c.AVStream, dst: *c.AVStream) void {
    const keys = [_][*:0]const u8{ "title", "handler_name", "language" };
    for (keys) |k| {
        if (c.av_dict_get(src.*.metadata, k, null, 0)) |entry| {
            _ = c.av_dict_set(&dst.*.metadata, k, entry.*.value, 0);
        }
    }
}

fn openAacEncoder(global_header: bool) AudioExportError!*c.AVCodecContext {
    const codec = c.avcodec_find_encoder(c.AV_CODEC_ID_AAC) orelse return AudioExportError.CodecInitFailed;
    var ctx: ?*c.AVCodecContext = c.avcodec_alloc_context3(codec) orelse return AudioExportError.CodecInitFailed;
    errdefer c.avcodec_free_context(&ctx);

    ctx.?.sample_fmt = c.AV_SAMPLE_FMT_FLTP;
    ctx.?.sample_rate = 48_000;
    ctx.?.bit_rate = 128_000;
    ctx.?.time_base = c.AVRational{ .num = 1, .den = 48_000 };
    c.av_channel_layout_default(&ctx.?.ch_layout, 2);
    if (global_header) ctx.?.flags |= c.AV_CODEC_FLAG_GLOBAL_HEADER;

    if (c.avcodec_open2(ctx.?, codec, null) < 0) return AudioExportError.CodecInitFailed;
    return ctx.?;
}

fn buildAudioResampleFilter(dec: *const c.AVCodecContext) AudioExportError!struct {
    graph: *c.AVFilterGraph,
    in_ctx: *c.AVFilterContext,
    out_ctx: *c.AVFilterContext,
} {
    var graph: ?*c.AVFilterGraph = c.avfilter_graph_alloc() orelse return AudioExportError.FilterInitFailed;
    errdefer c.avfilter_graph_free(&graph);

    const abuf = c.avfilter_get_by_name("abuffer") orelse return AudioExportError.FilterInitFailed;
    const in_ctx = c.avfilter_graph_alloc_filter(graph.?, abuf, "a_in") orelse return AudioExportError.FilterInitFailed;
    const par = c.av_buffersrc_parameters_alloc() orelse return AudioExportError.FilterInitFailed;
    defer c.av_free(par);

    par.*.format = dec.*.sample_fmt;
    par.*.sample_rate = dec.*.sample_rate;
    par.*.time_base = c.AVRational{ .num = 1, .den = dec.*.sample_rate };
    if (c.av_channel_layout_copy(&par.*.ch_layout, &dec.*.ch_layout) < 0) return AudioExportError.FilterInitFailed;
    if (c.av_buffersrc_parameters_set(in_ctx, par) < 0) return AudioExportError.FilterInitFailed;
    if (c.avfilter_init_str(in_ctx, null) < 0) return AudioExportError.FilterInitFailed;

    const afmt_flt = c.avfilter_get_by_name("aformat") orelse return AudioExportError.FilterInitFailed;
    const afmt_ctx = c.avfilter_graph_alloc_filter(graph.?, afmt_flt, "a_fmt") orelse return AudioExportError.FilterInitFailed;
    if (c.avfilter_init_str(afmt_ctx, "sample_fmts=fltp:sample_rates=48000:channel_layouts=stereo") < 0) {
        return AudioExportError.FilterInitFailed;
    }

    const ns_flt = c.avfilter_get_by_name("asetnsamples") orelse return AudioExportError.FilterInitFailed;
    const ns_ctx = c.avfilter_graph_alloc_filter(graph.?, ns_flt, "a_ns") orelse return AudioExportError.FilterInitFailed;
    if (c.avfilter_init_str(ns_ctx, "n=1024:p=1") < 0) return AudioExportError.FilterInitFailed;

    const sink_flt = c.avfilter_get_by_name("abuffersink") orelse return AudioExportError.FilterInitFailed;
    const out_ctx = c.avfilter_graph_alloc_filter(graph.?, sink_flt, "a_out") orelse return AudioExportError.FilterInitFailed;
    if (c.avfilter_init_str(out_ctx, null) < 0) return AudioExportError.FilterInitFailed;

    if (c.avfilter_link(in_ctx, 0, afmt_ctx, 0) < 0) return AudioExportError.FilterInitFailed;
    if (c.avfilter_link(afmt_ctx, 0, ns_ctx, 0) < 0) return AudioExportError.FilterInitFailed;
    if (c.avfilter_link(ns_ctx, 0, out_ctx, 0) < 0) return AudioExportError.FilterInitFailed;
    if (c.avfilter_graph_config(graph.?, null) < 0) return AudioExportError.FilterInitFailed;

    return .{ .graph = graph.?, .in_ctx = in_ctx, .out_ctx = out_ctx };
}

fn ptsMs(pts: i64, tb: c.AVRational) f64 {
    if (pts == c.AV_NOPTS_VALUE or tb.den <= 0) return 0.0;
    return @as(f64, @floatFromInt(pts)) * @as(f64, @floatFromInt(tb.num)) * 1000.0 / @as(f64, @floatFromInt(tb.den));
}

fn drainEncodedAudio(
    enc: *c.AVCodecContext,
    out_fmt: *c.AVFormatContext,
    out_stream: *c.AVStream,
    pkt: *c.AVPacket,
) AudioExportError!void {
    while (true) {
        c.av_packet_unref(pkt);
        const rc = c.avcodec_receive_packet(enc, pkt);
        if (rc == averror_eagain or rc == c.AVERROR_EOF) return;
        if (rc < 0) return AudioExportError.WriteFailed;
        c.av_packet_rescale_ts(pkt, enc.*.time_base, out_stream.*.time_base);
        pkt.*.stream_index = out_stream.*.index;
        if (c.av_interleaved_write_frame(out_fmt, pkt) < 0) return AudioExportError.WriteFailed;
    }
}

fn drainFilteredToEncoder(
    out_ctx: *c.AVFilterContext,
    enc: *c.AVCodecContext,
    out_fmt: *c.AVFormatContext,
    out_stream: *c.AVStream,
    filt_frame: *c.AVFrame,
    out_pkt: *c.AVPacket,
    sample_cursor: *i64,
) AudioExportError!void {
    while (true) {
        c.av_frame_unref(filt_frame);
        const rc = c.av_buffersink_get_frame(out_ctx, filt_frame);
        if (rc == averror_eagain or rc == c.AVERROR_EOF) return;
        if (rc < 0) return AudioExportError.WriteFailed;

        filt_frame.*.pts = sample_cursor.*;
        sample_cursor.* += filt_frame.*.nb_samples;
        if (c.avcodec_send_frame(enc, filt_frame) < 0) return AudioExportError.WriteFailed;
        try drainEncodedAudio(enc, out_fmt, out_stream, out_pkt);
    }
}

fn seekInputMs(in_fmt: *c.AVFormatContext, stream_idx: c_int, tb: c.AVRational, target_ms: f64) void {
    const den: f64 = 1000.0 * @as(f64, @floatFromInt(tb.num));
    const ts: i64 = if (den > 0.0) @intFromFloat(@max(0.0, target_ms * @as(f64, @floatFromInt(tb.den)) / den)) else 0;
    _ = c.av_seek_frame(in_fmt, stream_idx, ts, c.AVSEEK_FLAG_BACKWARD);
}

/// Manages discovering, registering, and writing clip-aligned audio tracks from `sources.screen`.
pub const AudioCopier = struct {
    in_fmt: *c.AVFormatContext,
    tracks: [max_audio_tracks]AudioTrackPlan = undefined,
    track_count: usize = 0,
    stream_copy: bool,

    fn registerOneTrack(
        out_fmt: *c.AVFormatContext,
        in_st: *const c.AVStream,
        in_idx: c_int,
        stream_copy: bool,
        global_hdr: bool,
    ) AudioExportError!AudioTrackPlan {
        const out_st = c.avformat_new_stream(out_fmt, null) orelse return AudioExportError.StreamAllocFailed;
        copyStreamMetadata(in_st, out_st);

        if (stream_copy) {
            if (c.avcodec_parameters_copy(out_st.*.codecpar, in_st.*.codecpar) < 0) {
                return AudioExportError.CodecInitFailed;
            }
            out_st.*.codecpar.*.codec_tag = 0;
            out_st.*.time_base = in_st.*.time_base;
            return .{ .in_stream_idx = in_idx, .out_stream = out_st };
        }

        const enc = try openAacEncoder(global_hdr);
        if (c.avcodec_parameters_from_context(out_st.*.codecpar, enc) < 0) {
            var e: ?*c.AVCodecContext = enc;
            c.avcodec_free_context(&e);
            return AudioExportError.CodecInitFailed;
        }
        out_st.*.time_base = enc.*.time_base;
        return .{ .in_stream_idx = in_idx, .out_stream = out_st, .enc_ctx = enc };
    }

    pub fn init(
        allocator: std.mem.Allocator,
        screen_path: []const u8,
        out_fmt: *c.AVFormatContext,
        clips: []const project.Clip,
    ) AudioExportError!AudioCopier {
        const path_z = allocator.dupeSentinel(u8, screen_path, 0) catch return AudioExportError.OutOfMemory;
        defer allocator.free(path_z);

        var in_fmt: ?*c.AVFormatContext = null;
        if (c.avformat_open_input(&in_fmt, path_z.ptr, null, null) < 0 or in_fmt == null) {
            return AudioExportError.OpenFailed;
        }
        errdefer if (in_fmt != null) c.avformat_close_input(&in_fmt);

        if (c.avformat_find_stream_info(in_fmt.?, null) < 0) return AudioExportError.OpenFailed;

        const stream_copy = clips.len == 0;
        const global_hdr = (out_fmt.*.oformat.*.flags & c.AVFMT_GLOBALHEADER) != 0;

        var self = AudioCopier{
            .in_fmt = in_fmt.?,
            .stream_copy = stream_copy,
        };
        // Ownership transferred to `self`; disarm raw pointer cleanup to prevent double-close.
        in_fmt = null;
        errdefer self.deinit();

        const n_streams: usize = @intCast(self.in_fmt.*.nb_streams);
        for (0..n_streams) |i| {
            if (self.track_count >= max_audio_tracks) break;
            const in_st = self.in_fmt.*.streams[i];
            if (in_st.*.codecpar.*.codec_type != c.AVMEDIA_TYPE_AUDIO) continue;
            self.tracks[self.track_count] = try registerOneTrack(out_fmt, in_st, @intCast(i), stream_copy, global_hdr);
            self.track_count += 1;
        }
        return self;
    }

    pub fn deinit(self: *AudioCopier) void {
        for (0..self.track_count) |i| {
            if (self.tracks[i].enc_ctx) |enc| {
                var e: ?*c.AVCodecContext = enc;
                c.avcodec_free_context(&e);
                self.tracks[i].enc_ctx = null;
            }
        }
        var fc: ?*c.AVFormatContext = self.in_fmt;
        c.avformat_close_input(&fc);
    }

    fn exportStreamCopy(self: *AudioCopier, out_fmt: *c.AVFormatContext) AudioExportError!void {
        var pkt: ?*c.AVPacket = c.av_packet_alloc() orelse return AudioExportError.OutOfMemory;
        defer c.av_packet_free(&pkt);

        while (c.av_read_frame(self.in_fmt, pkt.?) >= 0) {
            defer c.av_packet_unref(pkt.?);
            for (self.tracks[0..self.track_count]) |tr| {
                if (pkt.?.stream_index != tr.in_stream_idx) continue;
                const in_st = self.in_fmt.*.streams[@intCast(tr.in_stream_idx)];
                c.av_packet_rescale_ts(pkt.?, in_st.*.time_base, tr.out_stream.*.time_base);
                pkt.?.stream_index = tr.out_stream.*.index;
                if (c.av_interleaved_write_frame(out_fmt, pkt.?) < 0) return AudioExportError.WriteFailed;
                break;
            }
        }
    }

    const ClipPump = struct {
        copier: *AudioCopier,
        tr: AudioTrackPlan,
        in_st: *const c.AVStream,
        dec_ctx: *c.AVCodecContext,
        filt_in: *c.AVFilterContext,
        filt_out: *c.AVFilterContext,
        enc: *c.AVCodecContext,
        out_fmt: *c.AVFormatContext,
        pkt: *c.AVPacket,
        out_pkt: *c.AVPacket,
        dec_frame: *c.AVFrame,
        filt_frame: *c.AVFrame,
        sample_cursor: i64 = 0,

        fn receiveForClip(self: *ClipPump, cl: project.Clip, clip_end_sample: i64) AudioExportError!void {
            while (c.avcodec_receive_frame(self.dec_ctx, self.dec_frame) == 0) {
                defer c.av_frame_unref(self.dec_frame);
                const f_ms = ptsMs(self.dec_frame.*.pts, self.in_st.*.time_base);
                const sr: f64 = if (self.dec_frame.*.sample_rate > 0) @floatFromInt(self.dec_frame.*.sample_rate) else 48_000.0;
                const dur_ms = @as(f64, @floatFromInt(self.dec_frame.*.nb_samples)) * 1000.0 / sr;
                if (f_ms + dur_ms <= cl.start_ms or f_ms >= cl.end_ms) continue;
                if (self.sample_cursor >= clip_end_sample) continue;
                if (c.av_buffersrc_add_frame_flags(self.filt_in, self.dec_frame, c.AV_BUFFERSRC_FLAG_KEEP_REF) < 0) {
                    return AudioExportError.WriteFailed;
                }
                try drainFilteredToEncoder(
                    self.filt_out,
                    self.enc,
                    self.out_fmt,
                    self.tr.out_stream,
                    self.filt_frame,
                    self.out_pkt,
                    &self.sample_cursor,
                );
            }
        }

        fn pumpClip(self: *ClipPump, cl: project.Clip, acc_out_ms: f64) AudioExportError!void {
            // Re-anchor sample cursor to exact cumulative output clip offset to prevent multi-cut A/V drift.
            const clip_start_sample: i64 = @intFromFloat(@round(acc_out_ms * 48.0));
            const clip_end_sample: i64 = @intFromFloat(@round((acc_out_ms + (cl.end_ms - cl.start_ms)) * 48.0));
            if (self.sample_cursor < clip_start_sample) self.sample_cursor = clip_start_sample;

            seekInputMs(self.copier.in_fmt, self.tr.in_stream_idx, self.in_st.*.time_base, cl.start_ms);
            c.avcodec_flush_buffers(self.dec_ctx);

            while (c.av_read_frame(self.copier.in_fmt, self.pkt) >= 0) {
                defer c.av_packet_unref(self.pkt);
                if (self.pkt.*.stream_index != self.tr.in_stream_idx) continue;
                if (ptsMs(self.pkt.*.pts, self.in_st.*.time_base) > cl.end_ms + 50.0) break;
                if (c.avcodec_send_packet(self.dec_ctx, self.pkt) < 0) continue;
                try self.receiveForClip(cl, clip_end_sample);
            }
            // Flush decoder at EOF so trailing samples inside the final clip are not lost.
            _ = c.avcodec_send_packet(self.dec_ctx, null);
            try self.receiveForClip(cl, clip_end_sample);
        }
    };

    fn exportClippedTrack(
        self: *AudioCopier,
        tr: AudioTrackPlan,
        out_fmt: *c.AVFormatContext,
        clips: []const project.Clip,
    ) AudioExportError!void {
        const in_st = self.in_fmt.*.streams[@intCast(tr.in_stream_idx)];
        const dec_codec = c.avcodec_find_decoder(in_st.*.codecpar.*.codec_id) orelse return AudioExportError.CodecInitFailed;
        var dec_ctx: ?*c.AVCodecContext = c.avcodec_alloc_context3(dec_codec) orelse return AudioExportError.CodecInitFailed;
        defer c.avcodec_free_context(&dec_ctx);

        if (c.avcodec_parameters_to_context(dec_ctx.?, in_st.*.codecpar) < 0) return AudioExportError.CodecInitFailed;
        if (c.avcodec_open2(dec_ctx.?, dec_codec, null) < 0) return AudioExportError.CodecInitFailed;

        const filt = try buildAudioResampleFilter(dec_ctx.?);
        var fgraph: ?*c.AVFilterGraph = filt.graph;
        defer c.avfilter_graph_free(&fgraph);

        var pkt: ?*c.AVPacket = c.av_packet_alloc() orelse return AudioExportError.OutOfMemory;
        defer c.av_packet_free(&pkt);
        var out_pkt: ?*c.AVPacket = c.av_packet_alloc() orelse return AudioExportError.OutOfMemory;
        defer c.av_packet_free(&out_pkt);
        var dec_frame: ?*c.AVFrame = c.av_frame_alloc() orelse return AudioExportError.OutOfMemory;
        defer c.av_frame_free(&dec_frame);
        var filt_frame: ?*c.AVFrame = c.av_frame_alloc() orelse return AudioExportError.OutOfMemory;
        defer c.av_frame_free(&filt_frame);

        var pump = ClipPump{
            .copier = self,
            .tr = tr,
            .in_st = in_st,
            .dec_ctx = dec_ctx.?,
            .filt_in = filt.in_ctx,
            .filt_out = filt.out_ctx,
            .enc = tr.enc_ctx orelse return AudioExportError.CodecInitFailed,
            .out_fmt = out_fmt,
            .pkt = pkt.?,
            .out_pkt = out_pkt.?,
            .dec_frame = dec_frame.?,
            .filt_frame = filt_frame.?,
        };

        var acc_out_ms: f64 = 0.0;
        for (clips) |cl| {
            try pump.pumpClip(cl, acc_out_ms);
            acc_out_ms += cl.end_ms - cl.start_ms;
        }

        _ = c.av_buffersrc_add_frame_flags(filt.in_ctx, null, 0);
        try drainFilteredToEncoder(filt.out_ctx, pump.enc, out_fmt, tr.out_stream, filt_frame.?, out_pkt.?, &pump.sample_cursor);
        _ = c.avcodec_send_frame(pump.enc, null);
        try drainEncodedAudio(pump.enc, out_fmt, tr.out_stream, out_pkt.?);
    }

    pub fn exportAll(self: *AudioCopier, out_fmt: *c.AVFormatContext, clips: []const project.Clip) AudioExportError!void {
        if (self.track_count == 0) return;
        if (self.stream_copy) return self.exportStreamCopy(out_fmt);
        for (self.tracks[0..self.track_count]) |tr| {
            try self.exportClippedTrack(tr, out_fmt, clips);
        }
    }
};
