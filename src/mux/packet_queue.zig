const std = @import("std");
const c = @import("c");
const common = @import("../common/lib.zig");

pub const StreamKind = enum {
    video,
    audio,
};

pub const AudioPacketEntry = struct {
    pkt: *c.AVPacket,
    track_index: u8 = 0,
};

pub const QueuedPacket = struct {
    kind: StreamKind,
    pkt: *c.AVPacket,
    track_index: u8 = 0,
};

pub fn freeRawPacket(pkt: *c.AVPacket) void {
    var p: ?*c.AVPacket = pkt;
    c.av_packet_free(&p);
}

/// Allocate a new AVPacket that shares `raw_pkt`'s data through reference counting.
pub fn cloneForQueue(raw_pkt: *const c.AVPacket) ?*c.AVPacket {
    const cloned = c.av_packet_alloc() orelse return null;
    if (c.av_packet_ref(cloned, raw_pkt) < 0) {
        freeRawPacket(cloned);
        return null;
    }
    return cloned;
}

/// Allocate and configure a new AVStream's id, time_base, and optional frame rate.
pub fn initStream(
    ctx: *c.AVFormatContext,
    time_base: c.AVRational,
    avg_frame_rate: ?c.AVRational,
) ?*c.AVStream {
    const stream = c.avformat_new_stream(ctx, null) orelse return null;
    stream.*.id = @intCast(ctx.*.nb_streams - 1);
    stream.*.time_base = time_base;
    if (avg_frame_rate) |fps| {
        if (fps.num > 0 and fps.den > 0) stream.*.avg_frame_rate = fps;
    }
    return stream;
}

/// Rescale packet timestamps for `stream`, assign stream_index/pos, and return packet byte size.
pub fn preparePacketForStream(pkt: *c.AVPacket, src_tb: c.AVRational, stream: *const c.AVStream) u64 {
    c.av_packet_rescale_ts(pkt, src_tb, stream.*.time_base);
    pkt.*.stream_index = stream.*.index;
    pkt.*.pos = -1;
    return if (pkt.*.size > 0) @intCast(pkt.*.size) else 0;
}

/// Prepare `pkt` for `stream` and write it via `av_interleaved_write_frame`, returning byte size on success.
pub fn writeInterleavedPacket(
    fmt_ctx: *c.AVFormatContext,
    stream: *const c.AVStream,
    src_tb: c.AVRational,
    pkt: *c.AVPacket,
) ?u64 {
    const pkt_bytes = preparePacketForStream(pkt, src_tb, stream);
    if (c.av_interleaved_write_frame(fmt_ctx, pkt) < 0) return null;
    return pkt_bytes;
}

fn effectiveDts(pkt: *const c.AVPacket) i64 {
    if (pkt.*.dts != c.AV_NOPTS_VALUE) return pkt.*.dts;
    if (pkt.*.pts != c.AV_NOPTS_VALUE) return pkt.*.pts;
    return 0;
}

/// Video and audio packet queues plus an eventfd that wakes the consumer thread.
/// Each queue has exactly one producer thread and one consumer thread.
pub fn PacketQueue(comptime video_capacity: usize, comptime audio_capacity: usize) type {
    return struct {
        const Self = @This();

        video: common.SpscRingBuffer(*c.AVPacket, video_capacity) = .init(),
        audio: common.SpscRingBuffer(AudioPacketEntry, audio_capacity) = .init(),
        wake: common.EventFd,

        pub fn init() error{WakeFdFailed}!Self {
            const wake = common.EventFd.init() catch return error.WakeFdFailed;
            return .{ .wake = wake };
        }

        pub fn deinit(self: *Self) void {
            self.wake.deinit();
        }

        /// Clone and enqueue a video packet. Returns false, without blocking, when it was not queued.
        pub fn pushVideo(self: *Self, raw_pkt: *const c.AVPacket) bool {
            const cloned = cloneForQueue(raw_pkt) orelse return false;
            if (!self.video.push(cloned)) {
                freeRawPacket(cloned);
                return false;
            }
            self.signalWake();
            return true;
        }

        /// Clone and enqueue an audio packet on track 0. Returns false when not queued.
        pub fn pushAudio(self: *Self, raw_pkt: *const c.AVPacket) bool {
            return self.pushAudioTrack(raw_pkt, 0);
        }

        /// Clone and enqueue an audio packet tagged with `track_index`. Returns false when not queued.
        pub fn pushAudioTrack(self: *Self, raw_pkt: *const c.AVPacket, track_index: u8) bool {
            const cloned = cloneForQueue(raw_pkt) orelse return false;
            if (!self.audio.push(.{ .pkt = cloned, .track_index = track_index })) {
                freeRawPacket(cloned);
                return false;
            }
            self.signalWake();
            return true;
        }

        /// Pop the queued packet with the lowest DTS across both queues. Consumer side only.
        pub fn popOrdered(self: *Self, video_tb: c.AVRational, audio_tb: c.AVRational) ?QueuedPacket {
            const v_peek = self.video.peek();
            const a_peek = self.audio.peek();
            if (v_peek == null and a_peek == null) return null;

            const pick_video = if (v_peek != null and a_peek != null)
                c.av_compare_ts(effectiveDts(v_peek.?), video_tb, effectiveDts(a_peek.?.pkt), audio_tb) <= 0
            else
                v_peek != null;

            if (pick_video) return .{ .kind = .video, .pkt = self.video.pop().? };
            const entry = self.audio.pop().?;
            return .{ .kind = .audio, .pkt = entry.pkt, .track_index = entry.track_index };
        }

        /// Free every queued packet and return how many were discarded. Consumer side only.
        pub fn drainDiscard(self: *Self) u64 {
            var discarded: u64 = 0;
            while (self.video.pop()) |pkt| {
                freeRawPacket(pkt);
                discarded += 1;
            }
            while (self.audio.pop()) |entry| {
                freeRawPacket(entry.pkt);
                discarded += 1;
            }
            return discarded;
        }

        pub fn signalWake(self: *const Self) void {
            self.wake.notify();
        }

        pub fn clearWake(self: *const Self) void {
            self.wake.clear();
        }

        /// Block until the wake fd is signalled or `timeout_ms` elapses.
        pub fn pollWake(self: *const Self, timeout_ms: i32) void {
            self.wake.poll(timeout_ms);
        }
    };
}

test "PacketQueue rejects pushes when full and drains what is left" {
    var queue = try PacketQueue(4, 4).init();
    defer queue.deinit();

    const pkt = c.av_packet_alloc() orelse return error.OutOfMemory;
    var holder: ?*c.AVPacket = pkt;
    defer c.av_packet_free(&holder);
    try std.testing.expectEqual(@as(c_int, 0), c.av_new_packet(pkt, 16));

    var i: usize = 0;
    while (i < 4) : (i += 1) try std.testing.expect(queue.pushVideo(pkt));
    try std.testing.expect(!queue.pushVideo(pkt));
    try std.testing.expect(queue.pushAudio(pkt));

    try std.testing.expectEqual(@as(usize, 4), queue.video.readable());
    try std.testing.expectEqual(@as(u64, 5), queue.drainDiscard());
    try std.testing.expectEqual(@as(usize, 0), queue.video.readable());
    try std.testing.expectEqual(@as(usize, 0), queue.audio.readable());
}
