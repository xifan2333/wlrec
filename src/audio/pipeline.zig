const std = @import("std");
const c = @import("c");
const common = @import("../common/lib.zig");
const pcm = @import("pcm.zig");
const capture = @import("capture.zig");
const encoder = @import("encoder.zig");

const max_prestart_frames: usize = 24_576;
const dual_starvation_threshold: usize = pcm.frame_samples * 4;

pub const RawPacket = c.AVPacket;

pub const AudioMode = enum {
    mixed,
    separate,
};

/// Non-blocking sink seam receiving encoded AAC packets directly from the audio pump thread.
pub const AudioPacketSink = struct {
    ctx: *anyopaque,
    write_fn: *const fn (ctx: *anyopaque, track_index: usize, raw_pkt: *const RawPacket) bool,

    pub fn write(self: AudioPacketSink, track_index: usize, raw_pkt: *const RawPacket) bool {
        return self.write_fn(self.ctx, track_index, raw_pkt);
    }
};

pub const AudioPipelineError = error{
    OutOfMemory,
    InvalidConfig,
    ThreadSpawnFailed,
} || capture.AudioCaptureError || encoder.AudioEncoderError;

pub const AudioStats = struct {
    frames_captured: u64 = 0,
    frames_encoded: u64 = 0,
    frames_dropped: u64 = 0,
    packets_emitted: u64 = 0,
    packets_dropped: u64 = 0,
    encode_errors: u64 = 0,
};

/// Production lock-free mixer & AAC encoding state machine operating over 1..2 AudioTrackBuffers.
pub const AudioSessionMixer = struct {
    tracks: [2]*pcm.AudioTrackBuffer,
    track_count: usize,
    cursors: [2]pcm.SourceCursor = .{ .{}, .{} },
    anchor_t0_ns: u64 = 0,
    base_pts_samples: i64 = 0,
    next_pts_samples: i64 = 0,
    started: bool = false,

    pub fn init(tracks: []const *pcm.AudioTrackBuffer) AudioSessionMixer {
        std.debug.assert(tracks.len >= 1 and tracks.len <= 2);
        var m = AudioSessionMixer{
            .tracks = .{ tracks[0], if (tracks.len == 2) tracks[1] else tracks[0] },
            .track_count = tracks.len,
        };
        _ = &m;
        return m;
    }

    pub fn trimPrestart(self: *AudioSessionMixer) void {
        for (0..self.track_count) |i| {
            self.tracks[i].trimPrestartBacklog(max_prestart_frames, &self.cursors[i].consumed_frames);
        }
    }

    fn alignNewlyActiveTrack(self: *AudioSessionMixer, idx: usize, st_ns: u64) void {
        const al = pcm.computeStreamAlignment(st_ns, self.anchor_t0_ns);
        const target_pts = self.next_pts_samples;
        const stream_pts: i64 = @intCast(al.offset_frames);
        var skip = al.skip_frames;
        var pad: u64 = 0;

        if (stream_pts < target_pts) {
            skip += @intCast(target_pts - stream_pts);
        } else if (stream_pts > target_pts) {
            pad = @intCast(stream_pts - target_pts);
        }
        self.cursors[idx].configure(skip, pad, self.tracks[idx].droppedFrames());
    }

    fn tryStartBasePts(self: *AudioSessionMixer, t0_ns: u64, force_partial: bool) bool {
        var active_count: usize = 0;
        var max_buffered: usize = 0;
        var min_offset: u64 = std.math.maxInt(u64);

        for (0..self.track_count) |i| {
            const st = self.tracks[i].firstSampleNs();
            if (st == 0) continue;
            active_count += 1;
            const al = pcm.computeStreamAlignment(st, t0_ns);
            min_offset = @min(min_offset, al.offset_frames);
            max_buffered = @max(max_buffered, pcm.readableFrames(&self.tracks[i].ring));
        }
        if (active_count == 0) return false;
        if (active_count < self.track_count and !force_partial and max_buffered < dual_starvation_threshold) {
            return false;
        }

        self.base_pts_samples = @intCast(min_offset);
        self.next_pts_samples = self.base_pts_samples;
        self.started = true;
        return true;
    }

    fn refreshTrackCursors(self: *AudioSessionMixer) void {
        for (0..self.track_count) |i| {
            if (self.cursors[i].aligned) continue;
            const st = self.tracks[i].firstSampleNs();
            if (st > 0) {
                self.alignNewlyActiveTrack(i, st);
            } else {
                self.tracks[i].trimPrestartBacklog(max_prestart_frames, &self.cursors[i].consumed_frames);
            }
        }
    }

    pub fn syncAlignment(self: *AudioSessionMixer, t0_ns: u64, force_partial: bool) bool {
        if (t0_ns == 0) {
            self.trimPrestart();
            return false;
        }
        self.anchor_t0_ns = t0_ns;
        if (!self.started and !self.tryStartBasePts(t0_ns, force_partial)) return false;
        self.refreshTrackCursors();
        return true;
    }

    fn applyReachedDrops(self: *AudioSessionMixer) void {
        if (self.track_count == 1) {
            self.next_pts_samples += @intCast(self.cursors[0].consumeReachedDrops(self.tracks[0]));
            return;
        }
        const d0 = self.cursors[0].consumeReachedDrops(self.tracks[0]);
        const d1 = self.cursors[1].consumeReachedDrops(self.tracks[1]);
        const min_both = @min(d0, d1);
        self.next_pts_samples += @intCast(min_both);
        self.cursors[0].pad_remaining += d0 - min_both;
        self.cursors[1].pad_remaining += d1 - min_both;
    }

    pub fn pullNextBlock(
        self: *AudioSessionMixer,
        t0_ns: u64,
        flushing: bool,
        out_block: *[pcm.block_floats]f32,
        pts_out: *i64,
    ) bool {
        if (!self.syncAlignment(t0_ns, flushing)) return false;
        self.applyReachedDrops();

        if (self.track_count == 1) {
            if (!self.cursors[0].readBlock(self.tracks[0], out_block, flushing)) return false;
            pts_out.* = self.next_pts_samples;
            self.next_pts_samples += pcm.frame_samples;
            return true;
        }

        const r0 = self.cursors[0].readyFrames(self.tracks[0]);
        const r1 = self.cursors[1].readyFrames(self.tracks[1]);
        if (r0 == 0 and r1 == 0) return false;

        const pad_lagging = flushing or (@max(r0, r1) >= dual_starvation_threshold);
        if (!pad_lagging and (r0 < pcm.frame_samples or r1 < pcm.frame_samples)) return false;

        var b0: [pcm.block_floats]f32 = @splat(0.0);
        var b1: [pcm.block_floats]f32 = @splat(0.0);
        const got0 = self.cursors[0].readBlock(self.tracks[0], &b0, pad_lagging);
        const got1 = self.cursors[1].readBlock(self.tracks[1], &b1, pad_lagging);
        if (!got0 and self.cursors[0].aligned) self.cursors[0].skip_remaining += pcm.frame_samples;
        if (!got1 and self.cursors[1].aligned) self.cursors[1].skip_remaining += pcm.frame_samples;

        pcm.mixStereoSoftClamped(&b0, &b1, out_block);
        pts_out.* = self.next_pts_samples;
        self.next_pts_samples += pcm.frame_samples;
        return true;
    }
};

const EncodedLane = struct {
    mixer: AudioSessionMixer,
    enc: encoder.AudioEncoder,
    title: common.BoundedString(128) = .{},
};

/// Real-time background audio pump bridging 1..2 AudioCapture streams into 1 (mixed) or N (separate)
/// AudioEncoders and pushing encoded AAC packets directly into a non-blocking AudioPacketSink.
pub const AudioPipeline = struct {
    allocator: std.mem.Allocator,
    in_wake: common.EventFd,
    sources: [common.max_audio_sources]?*capture.AudioCapture = @splat(null),
    source_count: usize = 0,
    lanes: [common.max_audio_sources]?EncodedLane = @splat(null),
    lane_count: usize = 0,
    packet_sink: AudioPacketSink,

    session_start_ns: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    write_failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    frames_encoded: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    packets_emitted: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    packets_dropped: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    encode_errors: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    thread: ?std.Thread = null,

    fn initLanes(
        created: []const ?*capture.AudioCapture,
        sources: []const []const u8,
        mode: AudioMode,
        bitrate_bps: u32,
        global_header: bool,
        audio_opts: []const common.AvOption,
        out_lanes: *[common.max_audio_sources]?EncodedLane,
    ) AudioPipelineError!usize {
        const separate = mode == .separate and sources.len > 1;
        const lane_count: usize = if (separate) sources.len else 1;
        var built: usize = 0;
        errdefer for (out_lanes[0..built]) |*maybe_lane| {
            if (maybe_lane.*) |*lane| lane.enc.deinit();
        };

        if (separate) {
            for (0..lane_count) |i| {
                const track_slice = [_]*pcm.AudioTrackBuffer{&created[i].?.track};
                var lane = EncodedLane{
                    .mixer = AudioSessionMixer.init(&track_slice),
                    .enc = try encoder.AudioEncoder.init(bitrate_bps, global_header, audio_opts),
                };
                lane.title.set(sources[i]);
                out_lanes[i] = lane;
                built += 1;
            }
        } else {
            var track_ptrs: [common.max_audio_sources]*pcm.AudioTrackBuffer = undefined;
            for (0..sources.len) |i| track_ptrs[i] = &created[i].?.track;
            var lane = EncodedLane{
                .mixer = AudioSessionMixer.init(track_ptrs[0..sources.len]),
                .enc = try encoder.AudioEncoder.init(bitrate_bps, global_header, audio_opts),
            };
            lane.title.set(if (sources.len == 1) sources[0] else "mixed");
            out_lanes[0] = lane;
            built = 1;
        }
        return lane_count;
    }

    pub fn init(
        allocator: std.mem.Allocator,
        sources: []const []const u8,
        bitrate_bps: u32,
        global_header: bool,
        mode: AudioMode,
        packet_sink: AudioPacketSink,
        audio_opts: []const common.AvOption,
    ) AudioPipelineError!*AudioPipeline {
        if (sources.len == 0 or sources.len > common.max_audio_sources) return AudioPipelineError.InvalidConfig;

        var in_wake = common.EventFd.init() catch return AudioPipelineError.WakeFdCreateFailed;
        errdefer in_wake.deinit();

        const sig = in_wake.signaler();
        var created: [common.max_audio_sources]?*capture.AudioCapture = @splat(null);
        var count: usize = 0;
        errdefer for (created[0..count]) |maybe_cap| {
            if (maybe_cap) |cap| cap.deinit();
        };

        for (sources) |src_name| {
            created[count] = try capture.AudioCapture.init(allocator, src_name, sig);
            count += 1;
        }

        var lanes: [common.max_audio_sources]?EncodedLane = @splat(null);
        const lane_count = try initLanes(created[0..count], sources, mode, bitrate_bps, global_header, audio_opts, &lanes);
        errdefer for (lanes[0..lane_count]) |*maybe_lane| {
            if (maybe_lane.*) |*lane| lane.enc.deinit();
        };

        const self = allocator.create(AudioPipeline) catch return AudioPipelineError.OutOfMemory;
        self.* = .{
            .allocator = allocator,
            .in_wake = in_wake,
            .sources = created,
            .source_count = count,
            .lanes = lanes,
            .lane_count = lane_count,
            .packet_sink = packet_sink,
        };
        return self;
    }

    pub fn trackCount(self: *const AudioPipeline) usize {
        return self.lane_count;
    }

    pub fn codecContext(self: *const AudioPipeline) *const c.AVCodecContext {
        return self.laneCodecContext(0);
    }

    pub fn laneCodecContext(self: *const AudioPipeline, idx: usize) *const c.AVCodecContext {
        return self.lanes[idx].?.enc.codec_ctx;
    }

    pub fn laneTitle(self: *const AudioPipeline, idx: usize) []const u8 {
        return self.lanes[idx].?.title.slice();
    }

    pub fn hasWriteFailed(self: *const AudioPipeline) bool {
        return self.write_failed.load(.acquire);
    }

    pub fn setSessionStartNs(self: *AudioPipeline, start_ns: u64) void {
        const safe_ns = @max(@as(u64, 1), start_ns);
        _ = self.session_start_ns.cmpxchgStrong(0, safe_ns, .release, .monotonic);
        self.in_wake.signaler().notify();
    }

    pub fn start(self: *AudioPipeline) AudioPipelineError!void {
        if (self.thread != null) return;
        self.thread = std.Thread.spawn(.{}, pumpThreadMain, .{self}) catch {
            return AudioPipelineError.ThreadSpawnFailed;
        };
    }

    pub fn stopAndFlush(self: *AudioPipeline) void {
        self.stop_requested.store(true, .release);
        self.in_wake.signaler().notify();
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    pub fn deinit(self: *AudioPipeline) void {
        self.stopAndFlush();
        for (self.sources[0..self.source_count]) |maybe_cap| {
            if (maybe_cap) |cap| cap.deinit();
        }
        for (self.lanes[0..self.lane_count]) |*maybe_lane| {
            if (maybe_lane.*) |*lane| lane.enc.deinit();
        }
        self.in_wake.deinit();
        self.allocator.destroy(self);
    }

    pub fn getStats(self: *const AudioPipeline) AudioStats {
        var captured: u64 = 0;
        var dropped: u64 = 0;
        for (self.sources[0..self.source_count]) |maybe_cap| {
            if (maybe_cap) |cap| {
                captured += cap.track.capturedFrames();
                dropped += cap.track.droppedFrames();
            }
        }
        return .{
            .frames_captured = captured,
            .frames_encoded = self.frames_encoded.load(.acquire),
            .frames_dropped = dropped,
            .packets_emitted = self.packets_emitted.load(.acquire),
            .packets_dropped = self.packets_dropped.load(.acquire),
            .encode_errors = self.encode_errors.load(.acquire),
        };
    }

    fn drainLanePackets(self: *AudioPipeline, lane_idx: usize) void {
        const lane = &self.lanes[lane_idx].?;
        while (true) {
            const maybe_pkt = lane.enc.receivePacket() catch |err| {
                std.log.warn("audio encoder receivePacket failed: {s}", .{@errorName(err)});
                _ = self.encode_errors.fetchAdd(1, .monotonic);
                return;
            };
            const pkt = maybe_pkt orelse return;
            if (self.write_failed.load(.acquire)) {
                _ = self.packets_dropped.fetchAdd(1, .monotonic);
                continue;
            }
            if (self.packet_sink.write(lane_idx, pkt)) {
                _ = self.packets_emitted.fetchAdd(1, .monotonic);
            } else {
                self.write_failed.store(true, .release);
                _ = self.packets_dropped.fetchAdd(1, .monotonic);
            }
        }
    }

    fn pumpLaneBlocks(self: *AudioPipeline, lane_idx: usize, t0_ns: u64, flushing: bool) void {
        const lane = &self.lanes[lane_idx].?;
        var block: [pcm.block_floats]f32 = undefined;
        var pts: i64 = 0;

        while (lane.mixer.pullNextBlock(t0_ns, flushing, &block, &pts)) {
            lane.enc.submitStereoBlock(&block, pts) catch |err| {
                std.log.warn("audio encoder submitStereoBlock failed: {s}", .{@errorName(err)});
                _ = self.encode_errors.fetchAdd(1, .monotonic);
                continue;
            };
            _ = self.frames_encoded.fetchAdd(pcm.frame_samples, .monotonic);
            self.drainLanePackets(lane_idx);
        }
    }

    fn pumpAvailableBlocks(self: *AudioPipeline, flushing: bool) void {
        const t0_ns = self.session_start_ns.load(.acquire);
        for (0..self.lane_count) |i| {
            self.pumpLaneBlocks(i, t0_ns, flushing);
        }
    }

    fn flushTailAndEncoder(self: *AudioPipeline) void {
        self.pumpAvailableBlocks(false);
        self.pumpAvailableBlocks(true);
        for (0..self.lane_count) |i| {
            const lane = &self.lanes[i].?;
            if (!lane.mixer.started) continue;
            lane.enc.flush() catch |err| {
                std.log.warn("audio encoder flush failed: {s}", .{@errorName(err)});
                _ = self.encode_errors.fetchAdd(1, .monotonic);
                continue;
            };
            self.drainLanePackets(i);
        }
    }

    fn pumpThreadMain(self: *AudioPipeline) void {
        while (!self.stop_requested.load(.acquire)) {
            self.pumpAvailableBlocks(false);
            if (!self.stop_requested.load(.acquire)) {
                self.in_wake.wait(25);
            }
        }
        self.flushTailAndEncoder();
    }
};

test "AudioSessionMixer + AudioEncoder dual-source silent endpoint resilience and multi-block flush" {
    const DummySink = struct {
        counts: [common.max_audio_sources]usize = @splat(0),
        allow: bool = true,
        fn write(ctx: *anyopaque, track_index: usize, _: *const c.AVPacket) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.counts[track_index] += 1;
            return self.allow;
        }
    };
    var dummy = DummySink{};
    const dummy_sink = AudioPacketSink{ .ctx = &dummy, .write_fn = DummySink.write };

    try std.testing.expectError(
        AudioPipelineError.InvalidConfig,
        AudioPipeline.init(std.testing.allocator, &.{}, encoder.default_bitrate_bps, true, .mixed, dummy_sink, &.{}),
    );

    var enc = try encoder.AudioEncoder.init(encoder.default_bitrate_bps, true, &.{});
    defer enc.deinit();

    var desk = pcm.AudioTrackBuffer{};
    var mic = pcm.AudioTrackBuffer{};
    const tracks = [_]*pcm.AudioTrackBuffer{ &desk, &mic };
    var mixer = AudioSessionMixer.init(&tracks);

    const t0_ns: u64 = 2_000_000_000;
    const tone_a: [pcm.block_floats]f32 = @splat(0.2);

    // Desktop pushes 3 blocks while mic never emits a single callback (silent/idle endpoint)
    for (0..3) |i| {
        const ts_a: u64 = if (i == 0) t0_ns else 0;
        _ = desk.pushInterleaved(&tone_a, ts_a);
    }

    var block: [pcm.block_floats]f32 = undefined;
    var pts: i64 = 0;
    var encoded_blocks: usize = 0;

    // Flush must align active desktop stream despite silent mic and encode all 3 blocks
    while (mixer.pullNextBlock(t0_ns, true, &block, &pts)) {
        try enc.submitStereoBlock(&block, pts);
        encoded_blocks += 1;
        while (try enc.receivePacket()) |pkt| {
            try std.testing.expect(dummy_sink.write(0, pkt));
        }
    }
    try enc.flush();
    while (try enc.receivePacket()) |pkt| {
        try std.testing.expect(dummy_sink.write(0, pkt));
    }

    try std.testing.expectEqual(@as(usize, 3), encoded_blocks);
    try std.testing.expect(dummy.counts[0] >= 3);
}

test "AudioSessionMixer preserves continuous stream PTS when sibling overflows" {
    var desk = pcm.AudioTrackBuffer{};
    var mic = pcm.AudioTrackBuffer{};
    const tracks = [_]*pcm.AudioTrackBuffer{ &desk, &mic };
    var mixer = AudioSessionMixer.init(&tracks);

    const t0_ns: u64 = 1_000_000_000;
    const tone: [pcm.block_floats]f32 = @splat(0.15);
    _ = desk.pushInterleaved(&tone, t0_ns);
    _ = desk.pushInterleaved(&tone, 0);

    // Mic overflows by 500 frames after block 0 while desktop stays continuous
    _ = mic.pushInterleaved(&tone, t0_ns);
    mic.overflow_pushed_mark.store(pcm.frame_samples, .release);
    _ = mic.dropped_frames.fetchAdd(500, .release);
    _ = mic.pushInterleaved(&tone, 0);

    var block: [pcm.block_floats]f32 = undefined;
    var pts0: i64 = -1;
    var pts1: i64 = -1;
    try std.testing.expect(mixer.pullNextBlock(t0_ns, false, &block, &pts0));
    try std.testing.expect(mixer.pullNextBlock(t0_ns, false, &block, &pts1));

    // Continuous desktop timeline stays at exact 0 -> 1024 without jumping ahead of VfrClock,
    // while mic receives 500 frames of silence pad to stay phase-aligned after its drop!
    try std.testing.expectEqual(@as(i64, 0), pts0);
    try std.testing.expectEqual(@as(i64, 1024), pts1);
}

test "separate 1-track AudioSessionMixers emit independent lanes anchored to same t0" {
    var track_a = pcm.AudioTrackBuffer{};
    var track_b = pcm.AudioTrackBuffer{};
    const slice_a = [_]*pcm.AudioTrackBuffer{&track_a};
    const slice_b = [_]*pcm.AudioTrackBuffer{&track_b};
    var lane_a = AudioSessionMixer.init(&slice_a);
    var lane_b = AudioSessionMixer.init(&slice_b);

    const t0_ns: u64 = 3_000_000_000;
    const tone_a: [pcm.block_floats]f32 = @splat(0.25);
    const tone_b: [pcm.block_floats]f32 = @splat(-0.25);
    _ = track_a.pushInterleaved(&tone_a, t0_ns);
    _ = track_b.pushInterleaved(&tone_b, t0_ns + 50 * std.time.ns_per_ms);

    var out_a: [pcm.block_floats]f32 = undefined;
    var out_b: [pcm.block_floats]f32 = undefined;
    var pts_a: i64 = -1;
    var pts_b: i64 = -1;
    try std.testing.expect(lane_a.pullNextBlock(t0_ns, false, &out_a, &pts_a));
    try std.testing.expect(lane_b.pullNextBlock(t0_ns, false, &out_b, &pts_b));
    try std.testing.expectEqual(@as(i64, 0), pts_a);
    try std.testing.expectEqual(@as(i64, 2400), pts_b); // 50ms @ 48kHz = 2400 samples
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), out_a[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, -0.25), out_b[0], 1e-6);
}
