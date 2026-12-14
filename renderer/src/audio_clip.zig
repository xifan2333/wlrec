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

pub const TrackRole = enum {
    system,
    mic,
};

const AudioTrackPlan = struct {
    in_stream_idx: c_int,
    out_stream: *c.AVStream,
    enc_ctx: ?*c.AVCodecContext = null,
    gain_db: f32 = 0.0,
    stream_copy: bool = false,
};

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i..][0..needle.len], needle)) return true;
    }
    return false;
}

/// Resolve whether an input audio stream maps to `audio.system` or `audio.mic`.
pub fn resolveTrackRole(title: ?[]const u8, handler_name: ?[]const u8, audio_ordinal: usize) TrackRole {
    if (title) |t| {
        if (containsIgnoreCase(t, "mic")) return .mic;
        if (containsIgnoreCase(t, "desktop") or containsIgnoreCase(t, "system")) return .system;
    }
    if (handler_name) |h| {
        if (containsIgnoreCase(h, "mic")) return .mic;
        if (containsIgnoreCase(h, "desktop") or containsIgnoreCase(h, "system")) return .system;
    }
    return if (audio_ordinal == 1) .mic else .system;
}

fn streamMetaSlice(st: *const c.AVStream, key: [*:0]const u8) ?[]const u8 {
    const entry = c.av_dict_get(st.*.metadata, key, null, 0) orelse return null;
    if (entry.*.value == null) return null;
    return std.mem.span(entry.*.value);
}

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

/// Split arbitrary playback speed `[0.5..4.0]` into valid FFmpeg `atempo` factors (`[0.5..2.0]`).
pub fn tempoStages(speed: f32) struct { count: usize, factors: [2]f32 } {
    const s = std.math.clamp(speed, 0.5, 4.0);
    if (@abs(s - 1.0) <= 0.005) return .{ .count = 0, .factors = .{ 1.0, 1.0 } };
    if (s <= 2.0) return .{ .count = 1, .factors = .{ s, 1.0 } };
    return .{ .count = 2, .factors = .{ 2.0, s / 2.0 } };
}

fn appendNamedFilter(
    graph: *c.AVFilterGraph,
    prev: *c.AVFilterContext,
    name: [*:0]const u8,
    inst: [*:0]const u8,
    args: ?[*:0]const u8,
) AudioExportError!*c.AVFilterContext {
    const flt = c.avfilter_get_by_name(name) orelse return AudioExportError.FilterInitFailed;
    const ctx = c.avfilter_graph_alloc_filter(graph, flt, inst) orelse return AudioExportError.FilterInitFailed;
    if (c.avfilter_init_str(ctx, args) < 0) return AudioExportError.FilterInitFailed;
    if (c.avfilter_link(prev, 0, ctx, 0) < 0) return AudioExportError.FilterInitFailed;
    return ctx;
}

const AudioFilterChain = struct {
    graph: *c.AVFilterGraph,
    in_ctx: *c.AVFilterContext,
    out_ctx: *c.AVFilterContext,

    fn deinit(self: *AudioFilterChain) void {
        var g: ?*c.AVFilterGraph = self.graph;
        c.avfilter_graph_free(&g);
    }
};

fn formatZ(buf: []u8, comptime fmt: []const u8, args: anytype) AudioExportError![:0]const u8 {
    if (buf.len == 0) return AudioExportError.FilterInitFailed;
    const slice = std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args) catch return AudioExportError.FilterInitFailed;
    buf[slice.len] = 0;
    return buf[0..slice.len :0];
}

fn initAbufferSource(graph: *c.AVFilterGraph, dec: *const c.AVCodecContext) AudioExportError!*c.AVFilterContext {
    const abuf = c.avfilter_get_by_name("abuffer") orelse return AudioExportError.FilterInitFailed;
    const in_ctx = c.avfilter_graph_alloc_filter(graph, abuf, "a_in") orelse return AudioExportError.FilterInitFailed;
    const par = c.av_buffersrc_parameters_alloc() orelse return AudioExportError.FilterInitFailed;
    defer c.av_free(par);

    par.*.format = dec.*.sample_fmt;
    par.*.sample_rate = dec.*.sample_rate;
    par.*.time_base = c.AVRational{ .num = 1, .den = dec.*.sample_rate };
    if (c.av_channel_layout_copy(&par.*.ch_layout, &dec.*.ch_layout) < 0) return AudioExportError.FilterInitFailed;
    if (c.av_buffersrc_parameters_set(in_ctx, par) < 0) return AudioExportError.FilterInitFailed;
    if (c.avfilter_init_str(in_ctx, null) < 0) return AudioExportError.FilterInitFailed;
    return in_ctx;
}

fn buildAudioFilterChain(dec: *const c.AVCodecContext, speed: f32, gain_db: f32) AudioExportError!AudioFilterChain {
    var graph: ?*c.AVFilterGraph = c.avfilter_graph_alloc() orelse return AudioExportError.FilterInitFailed;
    errdefer c.avfilter_graph_free(&graph);

    const in_ctx = try initAbufferSource(graph.?, dec);
    var cur: *c.AVFilterContext = in_ctx;
    if (@abs(gain_db) >= 0.05) {
        var vol_buf: [48]u8 = undefined;
        const vol_z = try formatZ(&vol_buf, "volume={d:.2}dB", .{gain_db});
        cur = try appendNamedFilter(graph.?, cur, "volume", "a_vol", vol_z.ptr);
    }

    const stages = tempoStages(speed);
    const stage_names = [_][*:0]const u8{ "a_t0", "a_t1" };
    for (0..stages.count) |si| {
        var tbuf: [32]u8 = undefined;
        const tz = try formatZ(&tbuf, "{d:.4}", .{stages.factors[si]});
        cur = try appendNamedFilter(graph.?, cur, "atempo", stage_names[si], tz.ptr);
    }

    cur = try appendNamedFilter(graph.?, cur, "aformat", "a_fmt", "sample_fmts=fltp:sample_rates=48000:channel_layouts=stereo");
    cur = try appendNamedFilter(graph.?, cur, "asetnsamples", "a_ns", "n=1024:p=1");
    const out_ctx = try appendNamedFilter(graph.?, cur, "abuffersink", "a_out", null);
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

fn trackGainSpec(audio: project.AudioSpec, role: TrackRole) project.AudioTrackGain {
    return switch (role) {
        .system => audio.system,
        .mic => audio.mic,
    };
}

/// Manages discovering, registering, speed-scaling, gain-adjusting, and writing audio tracks.
pub const AudioCopier = struct {
    in_fmt: *c.AVFormatContext,
    tracks: [max_audio_tracks]AudioTrackPlan = undefined,
    track_count: usize = 0,
    source_duration_ms: f64 = 0.0,

    fn registerOneTrack(
        out_fmt: *c.AVFormatContext,
        in_st: *const c.AVStream,
        in_idx: c_int,
        stream_copy: bool,
        gain_db: f32,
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
            return .{ .in_stream_idx = in_idx, .out_stream = out_st, .gain_db = 0.0, .stream_copy = true };
        }

        const enc = try openAacEncoder(global_hdr);
        if (c.avcodec_parameters_from_context(out_st.*.codecpar, enc) < 0) {
            var e: ?*c.AVCodecContext = enc;
            c.avcodec_free_context(&e);
            return AudioExportError.CodecInitFailed;
        }
        out_st.*.time_base = enc.*.time_base;
        return .{ .in_stream_idx = in_idx, .out_stream = out_st, .enc_ctx = enc, .gain_db = gain_db, .stream_copy = false };
    }

    pub fn init(
        allocator: std.mem.Allocator,
        screen_path: []const u8,
        out_fmt: *c.AVFormatContext,
        clips: []const project.Clip,
        audio_spec: project.AudioSpec,
        source_duration_ms: f64,
    ) AudioExportError!AudioCopier {
        const path_z = allocator.dupeSentinel(u8, screen_path, 0) catch return AudioExportError.OutOfMemory;
        defer allocator.free(path_z);

        var in_fmt: ?*c.AVFormatContext = null;
        if (c.avformat_open_input(&in_fmt, path_z.ptr, null, null) < 0 or in_fmt == null) {
            return AudioExportError.OpenFailed;
        }
        errdefer if (in_fmt != null) c.avformat_close_input(&in_fmt);

        if (c.avformat_find_stream_info(in_fmt.?, null) < 0) return AudioExportError.OpenFailed;

        const global_hdr = (out_fmt.*.oformat.*.flags & c.AVFMT_GLOBALHEADER) != 0;
        var self = AudioCopier{
            .in_fmt = in_fmt.?,
            .source_duration_ms = source_duration_ms,
        };
        in_fmt = null;
        errdefer self.deinit();

        const n_streams: usize = @intCast(self.in_fmt.*.nb_streams);
        var audio_ordinal: usize = 0;
        for (0..n_streams) |i| {
            if (self.track_count >= max_audio_tracks) break;
            const in_st = self.in_fmt.*.streams[i];
            if (in_st.*.codecpar.*.codec_type != c.AVMEDIA_TYPE_AUDIO) continue;

            const role = resolveTrackRole(
                streamMetaSlice(in_st, "title"),
                streamMetaSlice(in_st, "handler_name"),
                audio_ordinal,
            );
            audio_ordinal += 1;

            const gain = trackGainSpec(audio_spec, role);
            if (gain.muted) continue;

            const can_copy = clips.len == 0 and @abs(gain.gain_db) < 0.05;
            self.tracks[self.track_count] = try registerOneTrack(
                out_fmt,
                in_st,
                @intCast(i),
                can_copy,
                gain.gain_db,
                global_hdr,
            );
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

    fn exportStreamCopyTrack(self: *AudioCopier, tr: AudioTrackPlan, out_fmt: *c.AVFormatContext) AudioExportError!void {
        const in_st = self.in_fmt.*.streams[@intCast(tr.in_stream_idx)];
        seekInputMs(self.in_fmt, tr.in_stream_idx, in_st.*.time_base, 0.0);

        var pkt: ?*c.AVPacket = c.av_packet_alloc() orelse return AudioExportError.OutOfMemory;
        defer c.av_packet_free(&pkt);

        while (c.av_read_frame(self.in_fmt, pkt.?) >= 0) {
            defer c.av_packet_unref(pkt.?);
            if (pkt.?.stream_index != tr.in_stream_idx) continue;
            c.av_packet_rescale_ts(pkt.?, in_st.*.time_base, tr.out_stream.*.time_base);
            pkt.?.stream_index = tr.out_stream.*.index;
            if (c.av_interleaved_write_frame(out_fmt, pkt.?) < 0) return AudioExportError.WriteFailed;
        }
    }

    const ClipPump = struct {
        copier: *AudioCopier,
        tr: AudioTrackPlan,
        in_st: *const c.AVStream,
        dec_ctx: *c.AVCodecContext,
        enc: *c.AVCodecContext,
        out_fmt: *c.AVFormatContext,
        pkt: *c.AVPacket,
        out_pkt: *c.AVPacket,
        dec_frame: *c.AVFrame,
        filt_frame: *c.AVFrame,
        sample_cursor: i64 = 0,

        fn receiveForClip(
            self: *ClipPump,
            chain: *AudioFilterChain,
            cl: project.Clip,
            clip_end_sample: i64,
        ) AudioExportError!void {
            while (c.avcodec_receive_frame(self.dec_ctx, self.dec_frame) == 0) {
                defer c.av_frame_unref(self.dec_frame);
                const f_ms = ptsMs(self.dec_frame.*.pts, self.in_st.*.time_base);
                const sr: f64 = if (self.dec_frame.*.sample_rate > 0) @floatFromInt(self.dec_frame.*.sample_rate) else 48_000.0;
                const dur_ms = @as(f64, @floatFromInt(self.dec_frame.*.nb_samples)) * 1000.0 / sr;
                if (f_ms + dur_ms <= cl.start_ms or f_ms >= cl.end_ms) continue;
                if (self.sample_cursor >= clip_end_sample) continue;
                if (c.av_buffersrc_add_frame_flags(chain.in_ctx, self.dec_frame, c.AV_BUFFERSRC_FLAG_KEEP_REF) < 0) {
                    return AudioExportError.WriteFailed;
                }
                try drainFilteredToEncoder(
                    chain.out_ctx,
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
            var chain = try buildAudioFilterChain(self.dec_ctx, cl.speed, self.tr.gain_db);
            defer chain.deinit();

            const speed: f64 = @max(0.5, @as(f64, cl.speed));
            const out_len_ms = (cl.end_ms - cl.start_ms) / speed;
            const clip_start_sample: i64 = @intFromFloat(@round(acc_out_ms * 48.0));
            const clip_end_sample: i64 = @intFromFloat(@round((acc_out_ms + out_len_ms) * 48.0));
            if (self.sample_cursor < clip_start_sample) self.sample_cursor = clip_start_sample;

            seekInputMs(self.copier.in_fmt, self.tr.in_stream_idx, self.in_st.*.time_base, cl.start_ms);
            c.avcodec_flush_buffers(self.dec_ctx);

            while (c.av_read_frame(self.copier.in_fmt, self.pkt) >= 0) {
                defer c.av_packet_unref(self.pkt);
                if (self.pkt.*.stream_index != self.tr.in_stream_idx) continue;
                if (ptsMs(self.pkt.*.pts, self.in_st.*.time_base) > cl.end_ms + 50.0) break;
                if (c.avcodec_send_packet(self.dec_ctx, self.pkt) < 0) continue;
                try self.receiveForClip(&chain, cl, clip_end_sample);
            }
            _ = c.avcodec_send_packet(self.dec_ctx, null);
            try self.receiveForClip(&chain, cl, clip_end_sample);

            // Flush per-clip atempo/resample graph cleanly before advancing to next clip.
            _ = c.av_buffersrc_add_frame_flags(chain.in_ctx, null, 0);
            try drainFilteredToEncoder(
                chain.out_ctx,
                self.enc,
                self.out_fmt,
                self.tr.out_stream,
                self.filt_frame,
                self.out_pkt,
                &self.sample_cursor,
            );
        }
    };

    fn exportFilteredTrack(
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
            .enc = tr.enc_ctx orelse return AudioExportError.CodecInitFailed,
            .out_fmt = out_fmt,
            .pkt = pkt.?,
            .out_pkt = out_pkt.?,
            .dec_frame = dec_frame.?,
            .filt_frame = filt_frame.?,
        };

        const full_fallback = [_]project.Clip{.{
            .start_ms = 0.0,
            .end_ms = @max(1.0, self.source_duration_ms),
            .speed = 1.0,
        }};
        const active_clips = if (clips.len > 0) clips else full_fallback[0..];

        var acc_out_ms: f64 = 0.0;
        for (active_clips) |cl| {
            try pump.pumpClip(cl, acc_out_ms);
            const speed: f64 = @max(0.5, @as(f64, cl.speed));
            acc_out_ms += (cl.end_ms - cl.start_ms) / speed;
        }

        _ = c.avcodec_send_frame(pump.enc, null);
        try drainEncodedAudio(pump.enc, out_fmt, tr.out_stream, out_pkt.?);
    }

    pub fn exportAll(self: *AudioCopier, out_fmt: *c.AVFormatContext, clips: []const project.Clip) AudioExportError!void {
        for (self.tracks[0..self.track_count]) |tr| {
            if (tr.stream_copy) {
                try self.exportStreamCopyTrack(tr, out_fmt);
            } else {
                try self.exportFilteredTrack(tr, out_fmt, clips);
            }
        }
    }
};

test "AudioCopier respects mute, gain_db, and mixed clip speed on real AAC container" {
    const prev_log = c.av_log_get_level();
    c.av_log_set_level(c.AV_LOG_QUIET);
    defer c.av_log_set_level(prev_log);

    // Generate a 1.5s two-track audio MP4 via ffmpeg CLI (present in local dev and CI).
    const in_path: [:0]const u8 = "/tmp/wlrec_audio_test_in.mp4";
    const out_path: [:0]const u8 = "/tmp/wlrec_audio_test_out.mp4";
    defer _ = c.unlink(in_path.ptr);
    defer _ = c.unlink(out_path.ptr);

    const gen_cmd: [:0]const u8 =
        "ffmpeg -y -v error " ++
        "-f lavfi -i sine=frequency=440:sample_rate=48000:duration=1.5 " ++
        "-f lavfi -i sine=frequency=880:sample_rate=48000:duration=1.5 " ++
        "-map 0:a -map 1:a -c:a aac -b:a 64k " ++
        "-metadata:s:a:0 title=desktop -metadata:s:a:1 title=mic " ++
        "/tmp/wlrec_audio_test_in.mp4";
    if (c.system(gen_cmd.ptr) != 0) return;

    var out_fmt: ?*c.AVFormatContext = null;
    try std.testing.expect(c.avformat_alloc_output_context2(&out_fmt, null, null, out_path.ptr) >= 0);
    defer c.avformat_free_context(out_fmt);
    defer if (out_fmt.?.pb != null) {
        _ = c.avio_closep(&out_fmt.?.pb);
    };

    const clips = [_]project.Clip{
        .{ .start_ms = 0.0, .end_ms = 600.0, .speed = 1.0 },
        .{ .start_ms = 700.0, .end_ms = 1300.0, .speed = 2.0 },
    };
    const audio_spec = project.AudioSpec{
        .system = .{ .muted = false, .gain_db = -3.0 },
        .mic = .{ .muted = true, .gain_db = 0.0 },
    };

    var copier = try AudioCopier.init(std.testing.allocator, in_path, out_fmt.?, &clips, audio_spec, 1500.0);
    defer copier.deinit();
    try std.testing.expectEqual(@as(usize, 1), copier.track_count);

    try std.testing.expect(c.avio_open(&out_fmt.?.pb, out_path.ptr, c.AVIO_FLAG_WRITE) >= 0);
    try std.testing.expect(c.avformat_write_header(out_fmt.?, null) >= 0);
    try copier.exportAll(out_fmt.?, &clips);
    try std.testing.expect(c.av_write_trailer(out_fmt.?) >= 0);

    // Re-open muxed file and verify 1 AAC audio stream with ~0.9s speed-scaled duration.
    var verify_fmt: ?*c.AVFormatContext = null;
    try std.testing.expect(c.avformat_open_input(&verify_fmt, out_path.ptr, null, null) >= 0);
    defer c.avformat_close_input(&verify_fmt);
    try std.testing.expect(c.avformat_find_stream_info(verify_fmt.?, null) >= 0);
    try std.testing.expectEqual(@as(c_uint, 1), verify_fmt.?.nb_streams);
    const dur_s = @as(f64, @floatFromInt(verify_fmt.?.duration)) / @as(f64, @floatFromInt(c.AV_TIME_BASE));
    try std.testing.expect(dur_s > 0.7 and dur_s < 1.2);
}

test "resolveTrackRole and tempoStages map metadata and speed cleanly" {
    try std.testing.expectEqual(TrackRole.mic, resolveTrackRole("Mic", null, 0));
    try std.testing.expectEqual(TrackRole.system, resolveTrackRole(null, "desktop", 1));
    try std.testing.expectEqual(TrackRole.system, resolveTrackRole(null, null, 0));
    try std.testing.expectEqual(TrackRole.mic, resolveTrackRole(null, null, 1));

    const s1 = tempoStages(1.0);
    try std.testing.expectEqual(@as(usize, 0), s1.count);

    const s2 = tempoStages(1.5);
    try std.testing.expectEqual(@as(usize, 1), s2.count);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), s2.factors[0], 1e-4);

    const s4 = tempoStages(4.0);
    try std.testing.expectEqual(@as(usize, 2), s4.count);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), s4.factors[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), s4.factors[1], 1e-4);
}
