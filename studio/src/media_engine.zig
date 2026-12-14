const std = @import("std");
const c = @import("c");
const engine = @import("engine");

pub const waveform_buckets: usize = 256;
pub const audio_sample_rate: u32 = 48_000;
const max_cached_frames: usize = audio_sample_rate * 600; // cap at 10 minutes per track (~115 MiB stereo i16)

pub fn dbToLinear(db: f32) f32 {
    return std.math.pow(f32, 10.0, db / 20.0);
}

/// Wait-free 3-slot index exchange between one producer (decode worker) and one consumer (UI thread).
pub const TripleSlot = struct {
    write_idx: usize = 0,
    read_idx: usize = 1,
    shared: std.atomic.Value(u32) = std.atomic.Value(u32).init(2), // bits [1:0]=ready_idx, bit 2=fresh

    pub fn publishWrite(self: *TripleSlot) void {
        const next_shared: u32 = @as(u32, @intCast(self.write_idx)) | 4;
        const prev = self.shared.swap(next_shared, .acq_rel);
        self.write_idx = @intCast(prev & 3);
    }

    pub fn acquireRead(self: *TripleSlot) ?usize {
        const cur = self.shared.load(.acquire);
        if ((cur & 4) == 0) return null;
        const prev = self.shared.swap(@intCast(self.read_idx), .acq_rel);
        self.read_idx = @intCast(prev & 3);
        return self.read_idx;
    }
};

pub const FrameSlice = struct {
    pixels: []const u8,
    width: u32,
    height: u32,
    seq: u64,
};

/// Background FFmpeg video decoding worker keeping the 60 fps UI loop non-blocking.
pub const AsyncVideoTrack = struct {
    allocator: std.mem.Allocator,
    reader: engine.decoder.VideoReader,
    slots: [3][]u8,
    triple: TripleSlot = .{},
    width: u32,
    height: u32,
    duration_ms: f64,

    target_bits: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    req_gen: std.atomic.Value(u64) = std.atomic.Value(u64).init(1), // decode frame 0 immediately
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    seq: u64 = 0,
    thread: ?std.Thread = null,

    pub fn init(allocator: std.mem.Allocator, path: []const u8) !*AsyncVideoTrack {
        var reader = try engine.decoder.VideoReader.init(allocator, path);
        errdefer reader.deinit();

        const bytes: usize = @as(usize, reader.width) * @as(usize, reader.height) * 4;
        var slots: [3][]u8 = undefined;
        var alloc_count: usize = 0;
        errdefer for (0..alloc_count) |i| allocator.free(slots[i]);
        for (0..3) |i| {
            slots[i] = try allocator.alloc(u8, bytes);
            alloc_count += 1;
        }

        const self = try allocator.create(AsyncVideoTrack);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .reader = reader,
            .slots = slots,
            .width = reader.width,
            .height = reader.height,
            .duration_ms = reader.duration_ms,
        };
        self.thread = try std.Thread.spawn(.{}, workerMain, .{self});
        return self;
    }

    pub fn deinit(self: *AsyncVideoTrack) void {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.reader.deinit();
        for (self.slots) |buf| self.allocator.free(buf);
        self.allocator.destroy(self);
    }

    pub fn requestTimeMs(self: *AsyncVideoTrack, t_src_ms: f64) void {
        const bits: u64 = @bitCast(t_src_ms);
        const prev = self.target_bits.swap(bits, .acq_rel);
        if (prev != bits) {
            _ = self.req_gen.fetchAdd(1, .release);
        }
    }

    pub fn takeFreshFrame(self: *AsyncVideoTrack) ?FrameSlice {
        const idx = self.triple.acquireRead() orelse return null;
        self.seq += 1;
        return .{
            .pixels = self.slots[idx],
            .width = self.width,
            .height = self.height,
            .seq = self.seq,
        };
    }

    fn workerMain(self: *AsyncVideoTrack) void {
        var last_gen: u64 = 0;
        while (!self.stop.load(.acquire)) {
            const gen = self.req_gen.load(.acquire);
            if (gen == last_gen) {
                _ = c.usleep(3000);
                continue;
            }
            last_gen = gen;
            const target: f64 = @bitCast(self.target_bits.load(.acquire));
            if (self.reader.frameAtMs(target)) |frame| {
                const dst = self.slots[self.triple.write_idx];
                if (frame.pixels.len == dst.len) {
                    @memcpy(dst, frame.pixels);
                    self.triple.publishWrite();
                }
            }
        }
    }
};

fn buildStereoS16Filter(dec: *const c.AVCodecContext) ?struct {
    graph: *c.AVFilterGraph,
    in_ctx: *c.AVFilterContext,
    out_ctx: *c.AVFilterContext,
} {
    var graph: ?*c.AVFilterGraph = c.avfilter_graph_alloc() orelse return null;
    errdefer c.avfilter_graph_free(&graph);

    const abuf = c.avfilter_get_by_name("abuffer") orelse return null;
    const in_ctx = c.avfilter_graph_alloc_filter(graph.?, abuf, "wf_in") orelse return null;
    const par = c.av_buffersrc_parameters_alloc() orelse return null;
    defer c.av_free(par);

    par.*.format = dec.*.sample_fmt;
    par.*.sample_rate = dec.*.sample_rate;
    par.*.time_base = c.AVRational{ .num = 1, .den = @max(1, dec.*.sample_rate) };
    if (c.av_channel_layout_copy(&par.*.ch_layout, &dec.*.ch_layout) < 0) return null;
    defer c.av_channel_layout_uninit(&par.*.ch_layout);
    if (c.av_buffersrc_parameters_set(in_ctx, par) < 0) return null;
    if (c.avfilter_init_str(in_ctx, null) < 0) return null;

    const afmt = c.avfilter_get_by_name("aformat") orelse return null;
    const fmt_ctx = c.avfilter_graph_alloc_filter(graph.?, afmt, "wf_fmt") orelse return null;
    if (c.avfilter_init_str(fmt_ctx, "sample_fmts=s16:sample_rates=48000:channel_layouts=stereo") < 0) return null;

    const sink = c.avfilter_get_by_name("abuffersink") orelse return null;
    const out_ctx = c.avfilter_graph_alloc_filter(graph.?, sink, "wf_out") orelse return null;
    if (c.avfilter_init_str(out_ctx, null) < 0) return null;

    if (c.avfilter_link(in_ctx, 0, fmt_ctx, 0) < 0) return null;
    if (c.avfilter_link(fmt_ctx, 0, out_ctx, 0) < 0) return null;
    if (c.avfilter_graph_config(graph.?, null) < 0) return null;
    return .{ .graph = graph.?, .in_ctx = in_ctx, .out_ctx = out_ctx };
}

fn streamMetaSlice(st: *const c.AVStream, key: [*:0]const u8) ?[]const u8 {
    const entry = c.av_dict_get(st.*.metadata, key, null, 0) orelse return null;
    if (entry.*.value == null) return null;
    return std.mem.span(entry.*.value);
}

fn computePeaksFromPcm(samples: []const i16, out: *[waveform_buckets]f32) void {
    @memset(out, 0.0);
    const total_frames = samples.len / 2;
    if (total_frames == 0) return;

    var max_peak: f32 = 0.001;
    for (0..waveform_buckets) |b| {
        const f0 = (b * total_frames) / waveform_buckets;
        const f1 = @max(f0 + 1, ((b + 1) * total_frames) / waveform_buckets);
        const end = @min(total_frames, f1);
        var peak: f32 = 0.0;
        var fi = f0;
        while (fi < end) : (fi += 1) {
            const l = @abs(@as(f32, @floatFromInt(samples[fi * 2])) / 32768.0);
            const r = @abs(@as(f32, @floatFromInt(samples[fi * 2 + 1])) / 32768.0);
            peak = @max(peak, @max(l, r));
        }
        out[b] = peak;
        max_peak = @max(max_peak, peak);
    }
    const norm = if (max_peak > 0.08) 1.0 / max_peak else 1.0;
    for (out) |*p| p.* = std.math.clamp(p.* * norm, 0.02, 1.0);
}

fn appendS16Frame(allocator: std.mem.Allocator, dst: *std.ArrayList(i16), frame: *const c.AVFrame) void {
    if (frame.*.data[0] == null or frame.*.nb_samples <= 0) return;
    const cur_frames = dst.items.len / 2;
    if (cur_frames >= max_cached_frames) return;
    const add_frames: usize = @min(@as(usize, @intCast(frame.*.nb_samples)), max_cached_frames - cur_frames);
    const ptr: [*]const i16 = @ptrCast(@alignCast(frame.*.data[0]));
    dst.appendSlice(allocator, ptr[0 .. add_frames * 2]) catch |err| {
        std.log.warn("media_engine: audio cache append failed: {s}", .{@errorName(err)});
    };
}

fn drainAudioFilter(
    allocator: std.mem.Allocator,
    out_ctx: *c.AVFilterContext,
    filt_frame: *c.AVFrame,
    dst: *std.ArrayList(i16),
) void {
    while (c.av_buffersink_get_frame(out_ctx, filt_frame) == 0) {
        defer c.av_frame_unref(filt_frame);
        appendS16Frame(allocator, dst, filt_frame);
    }
}

fn decodeSingleAudioStream(
    allocator: std.mem.Allocator,
    fmt_ctx: *c.AVFormatContext,
    stream_idx: c_int,
    stop: *const std.atomic.Value(bool),
    dst: *std.ArrayList(i16),
) void {
    const st = fmt_ctx.*.streams[@intCast(stream_idx)];
    const codec = c.avcodec_find_decoder(st.*.codecpar.*.codec_id) orelse return;
    var dec: ?*c.AVCodecContext = c.avcodec_alloc_context3(codec) orelse return;
    defer c.avcodec_free_context(&dec);

    if (c.avcodec_parameters_to_context(dec.?, st.*.codecpar) < 0) return;
    if (c.avcodec_open2(dec.?, codec, null) < 0) return;

    const filt = buildStereoS16Filter(dec.?) orelse return;
    var graph: ?*c.AVFilterGraph = filt.graph;
    defer c.avfilter_graph_free(&graph);

    var pkt: ?*c.AVPacket = c.av_packet_alloc() orelse return;
    defer c.av_packet_free(&pkt);
    var dec_frame: ?*c.AVFrame = c.av_frame_alloc() orelse return;
    defer c.av_frame_free(&dec_frame);
    var filt_frame: ?*c.AVFrame = c.av_frame_alloc() orelse return;
    defer c.av_frame_free(&filt_frame);

    _ = c.av_seek_frame(fmt_ctx, stream_idx, 0, c.AVSEEK_FLAG_BACKWARD);
    while (!stop.load(.acquire) and c.av_read_frame(fmt_ctx, pkt.?) >= 0) {
        defer c.av_packet_unref(pkt.?);
        if (pkt.?.stream_index != stream_idx) continue;
        if (c.avcodec_send_packet(dec.?, pkt.?) < 0) continue;
        while (c.avcodec_receive_frame(dec.?, dec_frame.?) == 0) {
            defer c.av_frame_unref(dec_frame.?);
            if (c.av_buffersrc_add_frame_flags(filt.in_ctx, dec_frame.?, c.AV_BUFFERSRC_FLAG_KEEP_REF) >= 0) {
                drainAudioFilter(allocator, filt.out_ctx, filt_frame.?, dst);
            }
        }
    }
    _ = c.av_buffersrc_add_frame_flags(filt.in_ctx, null, 0);
    drainAudioFilter(allocator, filt.out_ctx, filt_frame.?, dst);
}

/// Async background audio PCM cache & 256-bucket peak waveform extractor.
/// Keeps app cold start < 100ms while providing real waveforms and instant SDL3 audio scrubbing.
pub const AudioCache = struct {
    allocator: std.mem.Allocator,
    path_z: [:0]u8,
    sys_pcm: std.ArrayList(i16) = .empty,
    mic_pcm: std.ArrayList(i16) = .empty,
    sys_peaks: [waveform_buckets]f32 = @splat(0.0),
    mic_peaks: [waveform_buckets]f32 = @splat(0.0),
    has_sys: bool = false,
    has_mic: bool = false,
    ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    pub fn initAsync(allocator: std.mem.Allocator, screen_path: []const u8) !*AudioCache {
        const path_z = try allocator.dupeSentinel(u8, screen_path, 0);
        errdefer allocator.free(path_z);

        const self = try allocator.create(AudioCache);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .path_z = path_z,
        };
        self.thread = try std.Thread.spawn(.{}, extractMain, .{self});
        return self;
    }

    pub fn deinit(self: *AudioCache) void {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.sys_pcm.deinit(self.allocator);
        self.mic_pcm.deinit(self.allocator);
        self.allocator.free(self.path_z);
        self.allocator.destroy(self);
    }

    pub fn isReady(self: *const AudioCache) bool {
        return self.ready.load(.acquire);
    }

    fn extractMain(self: *AudioCache) void {
        var fmt_ctx: ?*c.AVFormatContext = null;
        if (c.avformat_open_input(&fmt_ctx, self.path_z.ptr, null, null) < 0 or fmt_ctx == null) {
            self.ready.store(true, .release);
            return;
        }
        defer c.avformat_close_input(&fmt_ctx);
        if (c.avformat_find_stream_info(fmt_ctx.?, null) < 0) {
            self.ready.store(true, .release);
            return;
        }

        var sys_idx: ?c_int = null;
        var mic_idx: ?c_int = null;
        var audio_ord: usize = 0;
        const n_streams: usize = @intCast(fmt_ctx.?.nb_streams);
        for (0..n_streams) |i| {
            const st = fmt_ctx.?.streams[i];
            if (st.*.codecpar.*.codec_type != c.AVMEDIA_TYPE_AUDIO) continue;
            const role = engine.audio_clip.resolveTrackRole(
                streamMetaSlice(st, "title"),
                streamMetaSlice(st, "handler_name"),
                audio_ord,
            );
            audio_ord += 1;
            if (role == .system and sys_idx == null) sys_idx = @intCast(i);
            if (role == .mic and mic_idx == null) mic_idx = @intCast(i);
        }

        if (sys_idx) |si| {
            decodeSingleAudioStream(self.allocator, fmt_ctx.?, si, &self.stop, &self.sys_pcm);
            computePeaksFromPcm(self.sys_pcm.items, &self.sys_peaks);
            self.has_sys = self.sys_pcm.items.len > 0;
        }
        if (mic_idx) |mi| {
            decodeSingleAudioStream(self.allocator, fmt_ctx.?, mi, &self.stop, &self.mic_pcm);
            computePeaksFromPcm(self.mic_pcm.items, &self.mic_peaks);
            self.has_mic = self.mic_pcm.items.len > 0;
        }
        self.ready.store(true, .release);
    }
};

fn sampleStereoAt(pcm: []const i16, t_src_ms: f64) [2]f32 {
    const frames = pcm.len / 2;
    if (frames == 0 or t_src_ms < 0.0) return .{ 0.0, 0.0 };
    const f_idx_f = (t_src_ms / 1000.0) * @as(f64, @floatFromInt(audio_sample_rate));
    const idx: usize = @intFromFloat(@floor(f_idx_f));
    if (idx >= frames) return .{ 0.0, 0.0 };
    return .{
        @as(f32, @floatFromInt(pcm[idx * 2])) / 32768.0,
        @as(f32, @floatFromInt(pcm[idx * 2 + 1])) / 32768.0,
    };
}

fn mixMixedSample(
    cache: *const AudioCache,
    proj: *const engine.project.Project,
    src_dur_ms: f64,
    sample_t_out: f64,
    sys_gain: f32,
    mic_gain: f32,
) [2]i16 {
    const t_src = engine.eval.mapOutputToSourceMs(proj.clips, src_dur_ms, sample_t_out) orelse return .{ 0, 0 };
    var l: f32 = 0.0;
    var r: f32 = 0.0;
    if (sys_gain > 0.001) {
        const ss = sampleStereoAt(cache.sys_pcm.items, t_src);
        l += ss[0] * sys_gain;
        r += ss[1] * sys_gain;
    }
    if (mic_gain > 0.001) {
        const ms = sampleStereoAt(cache.mic_pcm.items, t_src);
        l += ms[0] * mic_gain;
        r += ms[1] * mic_gain;
    }
    return .{
        @intFromFloat(@round(std.math.clamp(l, -1.0, 1.0) * 32767.0)),
        @intFromFloat(@round(std.math.clamp(r, -1.0, 1.0) * 32767.0)),
    };
}

/// Real-time SDL3 audio stream mixer playing cached PCM aligned to `clips`, `speed`, `muted`, and `gain_db`.
pub const AudioPlayer = struct {
    stream: ?*c.SDL_AudioStream = null,
    cursor_ms: f64 = 0.0,
    was_playing: bool = false,

    pub fn init() AudioPlayer {
        const spec = c.SDL_AudioSpec{
            .format = c.SDL_AUDIO_S16,
            .channels = 2,
            .freq = @intCast(audio_sample_rate),
        };
        const st = c.SDL_OpenAudioDeviceStream(c.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, &spec, null, null);
        if (st) |s| _ = c.SDL_ResumeAudioStreamDevice(s);
        return .{ .stream = st };
    }

    pub fn deinit(self: *AudioPlayer) void {
        if (self.stream) |s| {
            c.SDL_DestroyAudioStream(s);
            self.stream = null;
        }
    }

    pub fn reset(self: *AudioPlayer, t_out_ms: f64) void {
        if (self.stream) |s| _ = c.SDL_ClearAudioStream(s);
        self.cursor_ms = t_out_ms;
    }

    pub fn pump(
        self: *AudioPlayer,
        cache: *const AudioCache,
        proj: *const engine.project.Project,
        src_dur_ms: f64,
        t_out_ms: f64,
        playing: bool,
    ) void {
        const s = self.stream orelse return;
        if (!playing or !cache.isReady()) {
            if (self.was_playing) self.reset(t_out_ms);
            self.was_playing = false;
            return;
        }
        if (!self.was_playing or @abs(self.cursor_ms - t_out_ms) > 120.0) {
            self.reset(t_out_ms);
        }
        self.was_playing = true;

        const target_queued_bytes: c_int = @intCast((audio_sample_rate / 12) * 4);
        if (c.SDL_GetAudioStreamQueued(s) >= target_queued_bytes) return;

        const chunk_frames: usize = 1024;
        var out_buf: [chunk_frames * 2]i16 = undefined;
        const sys_gain: f32 = if (proj.audio.system.muted) 0.0 else dbToLinear(proj.audio.system.gain_db);
        const mic_gain: f32 = if (proj.audio.mic.muted) 0.0 else dbToLinear(proj.audio.mic.gain_db);
        const step_ms: f64 = 1000.0 / @as(f64, @floatFromInt(audio_sample_rate));

        for (0..chunk_frames) |fi| {
            const sample_t_out = self.cursor_ms + @as(f64, @floatFromInt(fi)) * step_ms;
            const pair = mixMixedSample(cache, proj, src_dur_ms, sample_t_out, sys_gain, mic_gain);
            out_buf[fi * 2] = pair[0];
            out_buf[fi * 2 + 1] = pair[1];
        }
        _ = c.SDL_PutAudioStreamData(s, &out_buf[0], @intCast(out_buf.len * @sizeOf(i16)));
        self.cursor_ms += @as(f64, @floatFromInt(chunk_frames)) * step_ms;
    }
};

pub const filmstrip_tiles: usize = 8;
pub const filmstrip_tile_w: u32 = 120;
pub const filmstrip_tile_h: u32 = 68;
pub const filmstrip_w: u32 = filmstrip_tile_w * filmstrip_tiles;
pub const filmstrip_h: u32 = filmstrip_tile_h;

fn downsampleRgbaTile(
    src: []const u8,
    sw: u32,
    sh: u32,
    dst: []u8,
    tile_idx: usize,
) void {
    if (sw == 0 or sh == 0) return;
    const dst_stride: usize = @as(usize, filmstrip_w) * 4;
    const tile_x0: usize = tile_idx * @as(usize, filmstrip_tile_w);
    for (0..filmstrip_tile_h) |ty| {
        const sy: usize = (@as(usize, ty) * @as(usize, sh)) / @as(usize, filmstrip_tile_h);
        for (0..filmstrip_tile_w) |tx| {
            const sx: usize = (@as(usize, tx) * @as(usize, sw)) / @as(usize, filmstrip_tile_w);
            const si = (sy * @as(usize, sw) + sx) * 4;
            const di = ty * dst_stride + (tile_x0 + tx) * 4;
            if (si + 4 <= src.len and di + 4 <= dst.len) {
                @memcpy(dst[di..][0..4], src[si..][0..4]);
            }
        }
    }
}

/// Async background filmstrip thumbnail extractor producing one horizontal 8-tile RGBA8 strip.
pub const FilmstripCache = struct {
    allocator: std.mem.Allocator,
    path: []u8,
    pixels: []u8,
    ready: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    thread: ?std.Thread = null,

    pub fn initAsync(allocator: std.mem.Allocator, screen_path: []const u8) !*FilmstripCache {
        const path = try allocator.dupe(u8, screen_path);
        errdefer allocator.free(path);
        const pixels = try allocator.alloc(u8, @as(usize, filmstrip_w) * @as(usize, filmstrip_h) * 4);
        errdefer allocator.free(pixels);
        @memset(pixels, 0);

        const self = try allocator.create(FilmstripCache);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .path = path,
            .pixels = pixels,
        };
        self.thread = try std.Thread.spawn(.{}, extractMain, .{self});
        return self;
    }

    pub fn deinit(self: *FilmstripCache) void {
        self.stop.store(true, .release);
        if (self.thread) |t| t.join();
        self.allocator.free(self.pixels);
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }

    pub fn isReady(self: *const FilmstripCache) bool {
        return self.ready.load(.acquire);
    }

    fn extractMain(self: *FilmstripCache) void {
        var reader = engine.decoder.VideoReader.init(self.allocator, self.path) catch return;
        defer reader.deinit();
        const dur = @max(1.0, reader.duration_ms);
        for (0..filmstrip_tiles) |ti| {
            if (self.stop.load(.acquire)) return;
            const frac = (@as(f64, @floatFromInt(ti)) + 0.5) / @as(f64, @floatFromInt(filmstrip_tiles));
            if (reader.frameAtMs(dur * frac)) |frame| {
                downsampleRgbaTile(frame.pixels, frame.width, frame.height, self.pixels, ti);
            }
        }
        self.ready.store(true, .release);
    }
};

test "TripleSlot wait-free swap, dbToLinear, and async AudioCache peak extraction work cleanly" {
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), dbToLinear(0.0), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5012), dbToLinear(-6.0), 1e-3);

    var ts = TripleSlot{};
    try std.testing.expect(ts.acquireRead() == null);
    ts.publishWrite();
    const r1 = ts.acquireRead().?;
    try std.testing.expectEqual(@as(usize, 0), r1);
    try std.testing.expect(ts.acquireRead() == null);

    // Async waveform extraction on a synthetic 2-track AAC MP4
    const prev_log = c.av_log_get_level();
    c.av_log_set_level(c.AV_LOG_QUIET);
    defer c.av_log_set_level(prev_log);

    const tmp_mp4: [:0]const u8 = "/tmp/wlrec_studio_wf_test.mp4";
    defer _ = c.unlink(tmp_mp4.ptr);
    const cmd: [:0]const u8 =
        "ffmpeg -y -v error " ++
        "-f lavfi -i sine=frequency=440:sample_rate=48000:duration=0.6 " ++
        "-f lavfi -i sine=frequency=880:sample_rate=48000:duration=0.6 " ++
        "-map 0:a -map 1:a -c:a aac -b:a 64k " ++
        "-metadata:s:a:0 title=desktop -metadata:s:a:1 title=mic " ++
        "/tmp/wlrec_studio_wf_test.mp4";
    if (c.system(cmd.ptr) != 0) return;

    var cache = try AudioCache.initAsync(std.testing.allocator, tmp_mp4);
    defer cache.deinit();

    var spins: usize = 0;
    while (!cache.isReady() and spins < 400) : (spins += 1) {
        _ = c.usleep(5000);
    }
    try std.testing.expect(cache.isReady());
    try std.testing.expect(cache.has_sys and cache.has_mic);
    try std.testing.expect(cache.sys_peaks[64] > 0.5);
    try std.testing.expect(cache.mic_peaks[64] > 0.5);
}
