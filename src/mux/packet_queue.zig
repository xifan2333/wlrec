const std = @import("std");
const c = @import("c");
const common = @import("../common/lib.zig");

pub const StreamKind = enum {
    video,
    audio,
};

pub const QueuedPacket = struct {
    kind: StreamKind,
    pkt: *c.AVPacket,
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

/// Milliseconds on the monotonic clock.
pub fn monotonicMs() u64 {
    var ts: c.struct_timespec = undefined;
    if (c.clock_gettime(c.CLOCK_MONOTONIC, &ts) != 0) return 0;
    const sec: u64 = @intCast(@max(@as(i64, 0), ts.tv_sec));
    const nsec: u64 = @intCast(@max(@as(i64, 0), ts.tv_nsec));
    return sec * 1000 + nsec / 1_000_000;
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
        audio: common.SpscRingBuffer(*c.AVPacket, audio_capacity) = .init(),
        wake_fd: std.posix.fd_t,

        pub fn init() error{WakeFdFailed}!Self {
            const fd = c.eventfd(0, c.EFD_NONBLOCK | c.EFD_CLOEXEC);
            if (fd < 0) return error.WakeFdFailed;
            return .{ .wake_fd = fd };
        }

        pub fn deinit(self: *Self) void {
            _ = c.close(self.wake_fd);
        }

        /// Clone and enqueue a video packet. Returns false, without blocking, when it was not queued.
        pub fn pushVideo(self: *Self, raw_pkt: *const c.AVPacket) bool {
            return self.pushTo(&self.video, raw_pkt);
        }

        /// Clone and enqueue an audio packet. Returns false, without blocking, when it was not queued.
        pub fn pushAudio(self: *Self, raw_pkt: *const c.AVPacket) bool {
            return self.pushTo(&self.audio, raw_pkt);
        }

        fn pushTo(self: *const Self, ring: anytype, raw_pkt: *const c.AVPacket) bool {
            const cloned = cloneForQueue(raw_pkt) orelse return false;
            if (!ring.push(cloned)) {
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
                c.av_compare_ts(effectiveDts(v_peek.?), video_tb, effectiveDts(a_peek.?), audio_tb) <= 0
            else
                v_peek != null;

            if (pick_video) return .{ .kind = .video, .pkt = self.video.pop().? };
            return .{ .kind = .audio, .pkt = self.audio.pop().? };
        }

        /// Free every queued packet and return how many were discarded. Consumer side only.
        pub fn drainDiscard(self: *Self) u64 {
            var discarded: u64 = 0;
            while (self.video.pop()) |pkt| {
                freeRawPacket(pkt);
                discarded += 1;
            }
            while (self.audio.pop()) |pkt| {
                freeRawPacket(pkt);
                discarded += 1;
            }
            return discarded;
        }

        pub fn signalWake(self: *const Self) void {
            const val: u64 = 1;
            _ = c.write(self.wake_fd, &val, @sizeOf(u64));
        }

        pub fn clearWake(self: *const Self) void {
            var val: u64 = 0;
            _ = c.read(self.wake_fd, &val, @sizeOf(u64));
        }

        /// Block until the wake fd is signalled or `timeout_ms` elapses.
        pub fn pollWake(self: *const Self, timeout_ms: i32) void {
            var pfd = [_]c.struct_pollfd{
                .{ .fd = self.wake_fd, .events = c.POLLIN, .revents = 0 },
            };
            _ = c.poll(&pfd[0], 1, timeout_ms);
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
