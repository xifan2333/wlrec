const std = @import("std");
const c = @import("c");
const common = @import("../common/lib.zig");
const sink = @import("sink.zig");
const pq = @import("packet_queue.zig");

const video_queue_capacity = 512;
const audio_queue_capacity = 1024;
const FileQueue = pq.PacketQueue(video_queue_capacity, audio_queue_capacity);

const max_queued_bytes: u64 = 64 * 1024 * 1024;
const max_stall_ms: u64 = 5000;

/// Decides whether a packet may enter the queue. A full or stalled queue drops instead of blocking
/// the encode thread; after a video drop the gate stays closed until the next video keyframe so the
/// file never holds inter frames whose reference was dropped. Stalls are measured on the wall clock:
/// packet timestamps may jump by seconds during a static VFR pause and say nothing about backlog.
const Admission = struct {
    max_bytes: u64 = max_queued_bytes,
    max_stall_ms: u64 = max_stall_ms,
    queued_bytes: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    progress_ms: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    wait_for_keyframe: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// `pending` is the number of packets queued but not yet written or dropped by the worker.
    fn admit(self: *Admission, is_video: bool, is_key: bool, size: u64, now_ms: u64, pending: u64) bool {
        if (self.overBudget(size, now_ms, pending)) {
            if (is_video) self.armGate();
            return false;
        }
        // An idle writer has made "progress" as of now; stalls are only counted while work is pending.
        if (pending == 0) self.progress_ms.store(now_ms, .release);
        if (!self.wait_for_keyframe.load(.acquire)) return true;
        if (!(is_video and is_key)) return false;
        self.wait_for_keyframe.store(false, .release);
        return true;
    }

    fn overBudget(self: *const Admission, size: u64, now_ms: u64, pending: u64) bool {
        if (self.queued_bytes.load(.monotonic) + size > self.max_bytes) return true;
        if (pending == 0) return false;
        return now_ms -| self.progress_ms.load(.acquire) > self.max_stall_ms;
    }

    fn armGate(self: *Admission) void {
        self.wait_for_keyframe.store(true, .release);
    }

    /// Producer side: account for a packet before it is pushed, so the consumer cannot release first.
    fn reserve(self: *Admission, size: u64) void {
        _ = self.queued_bytes.fetchAdd(size, .monotonic);
    }

    /// Consumer side (or a failed push): give the bytes back and note that the writer made progress.
    fn release(self: *Admission, size: u64, now_ms: u64) void {
        _ = self.queued_bytes.fetchSub(size, .monotonic);
        self.progress_ms.store(now_ms, .release);
    }
};

fn packetSize(pkt: *const c.AVPacket) u64 {
    return if (pkt.*.size > 0) @intCast(pkt.*.size) else 0;
}

/// Writes the packets of one container file on a dedicated thread, so a slow disk or network
/// share never delays the encode thread or the sinks next to it.
pub const FileWorker = struct {
    allocator: std.mem.Allocator,
    fmt_ctx: *c.AVFormatContext,
    video_stream: *c.AVStream,
    audio_stream: ?*c.AVStream,
    video_src_time_base: c.AVRational,
    audio_src_time_base: c.AVRational,
    queue: FileQueue,
    admission: Admission = .{},
    stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    packets_written: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    packets_dropped: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    /// Packets accepted into the queue / packets the thread has finished with (written or dropped).
    queued: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    completed: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    bytes_written: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    thread: ?std.Thread = null,

    pub fn init(
        allocator: std.mem.Allocator,
        fmt_ctx: *c.AVFormatContext,
        video_stream: *c.AVStream,
        audio_stream: ?*c.AVStream,
        video_src_time_base: c.AVRational,
        audio_src_time_base: c.AVRational,
    ) sink.MuxError!*FileWorker {
        var queue = FileQueue.init() catch return sink.MuxError.OutputOpenFailed;
        errdefer queue.deinit();
        const worker = allocator.create(FileWorker) catch return sink.MuxError.OutOfMemory;
        worker.* = .{
            .allocator = allocator,
            .fmt_ctx = fmt_ctx,
            .video_stream = video_stream,
            .audio_stream = audio_stream,
            .video_src_time_base = video_src_time_base,
            .audio_src_time_base = audio_src_time_base,
            .queue = queue,
        };
        return worker;
    }

    pub fn start(self: *FileWorker) sink.MuxError!void {
        if (self.thread != null) return;
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch return sink.MuxError.OutputOpenFailed;
    }

    /// Queue a video packet. Fails once the worker hit a write error or was asked to stop.
    pub fn enqueueVideo(self: *FileWorker, raw_pkt: *const c.AVPacket) sink.MuxError!void {
        return self.enqueue(.video, raw_pkt);
    }

    /// Queue an audio packet. Fails when the file has no audio stream.
    pub fn enqueueAudio(self: *FileWorker, raw_pkt: *const c.AVPacket) sink.MuxError!void {
        if (self.audio_stream == null) return sink.MuxError.PacketWriteFailed;
        return self.enqueue(.audio, raw_pkt);
    }

    fn enqueue(self: *FileWorker, comptime kind: pq.StreamKind, raw_pkt: *const c.AVPacket) sink.MuxError!void {
        if (self.stop_requested.load(.acquire) or self.failed.load(.acquire)) {
            return sink.MuxError.PacketWriteFailed;
        }
        const is_video = kind == .video;
        const is_key = (raw_pkt.*.flags & c.AV_PKT_FLAG_KEY) != 0;
        const size = packetSize(raw_pkt);
        const now_ms = common.clock.monotonicMs();
        const pending = self.queued.load(.acquire) -% self.completed.load(.acquire);
        if (!self.admission.admit(is_video, is_key, size, now_ms, pending)) {
            _ = self.packets_dropped.fetchAdd(1, .monotonic);
            return;
        }
        // Count the packet before it becomes visible to the writer, so completed never exceeds queued.
        self.admission.reserve(size);
        _ = self.queued.fetchAdd(1, .release);
        const pushed = switch (kind) {
            .video => self.queue.pushVideo(raw_pkt),
            .audio => self.queue.pushAudio(raw_pkt),
        };
        if (!pushed) {
            _ = self.queued.fetchSub(1, .release);
            self.admission.release(size, now_ms);
            if (is_video) self.admission.armGate();
            _ = self.packets_dropped.fetchAdd(1, .monotonic);
        }
    }

    /// Block (bounded, about 2 s) until every packet queued so far was written or dropped. Call it
    /// from the producer thread; afterwards the worker is idle and the caller may touch the muxer.
    pub fn waitIdle(self: *const FileWorker) void {
        var spins: usize = 0;
        while (self.completed.load(.acquire) != self.queued.load(.acquire) and spins < 2000) : (spins += 1) {
            const ts = c.struct_timespec{ .tv_sec = 0, .tv_nsec = 1_000_000 };
            _ = c.nanosleep(&ts, null);
        }
    }

    pub fn hasFailed(self: *const FileWorker) bool {
        return self.failed.load(.acquire);
    }

    pub fn getStats(self: *const FileWorker) sink.MuxStats {
        return .{
            .packets_written = self.packets_written.load(.monotonic),
            .packets_dropped = self.packets_dropped.load(.monotonic),
            .bytes_written = self.bytes_written.load(.monotonic),
        };
    }

    pub fn requestStop(self: *FileWorker) void {
        self.stop_requested.store(true, .release);
        self.queue.signalWake();
    }

    /// Stop accepting packets, write everything already queued, and join the thread.
    pub fn stopAndJoin(self: *FileWorker) void {
        self.requestStop();
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    pub fn deinit(self: *FileWorker) void {
        self.stopAndJoin();
        _ = self.queue.drainDiscard();
        self.queue.deinit();
        self.allocator.destroy(self);
    }

    fn drainReady(self: *FileWorker) void {
        while (self.queue.popOrdered(self.video_src_time_base, self.audio_src_time_base)) |item| {
            self.process(item);
        }
    }

    fn run(self: *FileWorker) void {
        while (true) {
            self.queue.clearWake();
            self.drainReady();
            if (self.stop_requested.load(.acquire)) {
                // Producers are done before stop is requested, so one more pass sees every packet.
                self.drainReady();
                return;
            }
            self.queue.pollWake(50);
        }
    }

    /// Write one packet; after the first failure every remaining packet is discarded and counted.
    fn process(self: *FileWorker, item: pq.QueuedPacket) void {
        defer pq.freeRawPacket(item.pkt);
        defer _ = self.completed.fetchAdd(1, .release);
        const size = packetSize(item.pkt);
        defer self.admission.release(size, common.clock.monotonicMs());
        if (self.failed.load(.acquire) or !self.writeOne(item)) {
            if (!self.failed.swap(true, .acq_rel)) {
                std.log.warn("mux file worker: write failed, dropping the remaining packets", .{});
            }
            _ = self.packets_dropped.fetchAdd(1, .monotonic);
        }
    }

    fn writeOne(self: *FileWorker, item: pq.QueuedPacket) bool {
        const stream = switch (item.kind) {
            .video => self.video_stream,
            .audio => self.audio_stream orelse return false,
        };
        const src_tb = switch (item.kind) {
            .video => self.video_src_time_base,
            .audio => self.audio_src_time_base,
        };
        c.av_packet_rescale_ts(item.pkt, src_tb, stream.*.time_base);
        item.pkt.*.stream_index = stream.*.index;
        item.pkt.*.pos = -1;
        const pkt_bytes: u64 = if (item.pkt.*.size > 0) @intCast(item.pkt.*.size) else 0;
        if (c.av_interleaved_write_frame(self.fmt_ctx, item.pkt) < 0) return false;
        _ = self.bytes_written.fetchAdd(pkt_bytes, .monotonic);
        _ = self.packets_written.fetchAdd(1, .monotonic);
        return true;
    }
};

test "Admission drops on byte overflow and resumes only at the next video keyframe" {
    var a = Admission{ .max_bytes = 100, .max_stall_ms = 1000 };
    try std.testing.expect(a.admit(true, true, 40, 0, 0));
    a.reserve(40);
    try std.testing.expect(a.admit(false, false, 40, 0, 1));
    a.reserve(40);

    // 80 + 40 exceeds 100: the video packet is dropped and the gate closes.
    try std.testing.expect(!a.admit(true, false, 40, 10, 2));

    a.release(40, 20);
    a.release(40, 20);

    // Space is free again, but inter frames and audio stay dropped until a keyframe arrives.
    try std.testing.expect(!a.admit(true, false, 10, 30, 0));
    try std.testing.expect(!a.admit(false, false, 10, 30, 0));
    try std.testing.expect(a.admit(true, true, 10, 40, 0));
    try std.testing.expect(a.admit(false, false, 10, 40, 1));
}

test "Admission drops only when the writer makes no progress while work is pending" {
    var a = Admission{ .max_bytes = 1 << 20, .max_stall_ms = 1000 };
    // Idle for a long time: an empty queue is never a stall, however old the last progress is.
    try std.testing.expect(a.admit(true, true, 10, 60_000, 0));
    // Pending work, writer progressed recently: fine.
    try std.testing.expect(a.admit(true, false, 10, 60_500, 1));
    // Pending work and no progress for 1500 ms: drop and close the gate.
    try std.testing.expect(!a.admit(true, false, 10, 61_500, 2));
    // The writer catches up; only a video keyframe reopens the gate.
    a.reserve(10);
    a.release(10, 61_600);
    try std.testing.expect(!a.admit(true, false, 10, 61_700, 1));
    try std.testing.expect(a.admit(true, true, 10, 61_700, 1));
}

test "finish drains every queued packet before the trailer" {
    const prev_log = c.av_log_get_level();
    c.av_log_set_level(c.AV_LOG_QUIET);
    defer c.av_log_set_level(prev_log);

    const vctx = try sink.allocTestH264Context(true);
    var vctx_opt: ?*c.AVCodecContext = vctx;
    defer c.avcodec_free_context(&vctx_opt);

    var dir_tpl = "/tmp/wlrec-drain-test-XXXXXX".*;
    const dir_ptr = c.mkdtemp(&dir_tpl[0]) orelse return error.TempDirFailed;
    const dir_slice = std.mem.span(dir_ptr);
    defer _ = c.rmdir(dir_ptr);

    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "{s}/drain.flv", .{dir_slice});
    path_buf[path.len] = 0;
    const path_z = path_buf[0..path.len :0];
    defer _ = c.unlink(path_z.ptr);

    var file_sink = try sink.MuxSink.init(std.testing.allocator, path);
    defer file_sink.deinit();
    try file_sink.openStreams(vctx, null);

    const payload = [_]u8{ 0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x21, 0xa0 };
    const total: usize = 300;
    var i: usize = 0;
    while (i < total) : (i += 1) {
        const pkt = try sink.buildTestPacket(.{ .data = &payload, .pts = @as(i64, @intCast(i)) * 33, .duration = 33, .key = i % 30 == 0 });
        var holder: ?*c.AVPacket = pkt;
        defer c.av_packet_free(&holder);
        try file_sink.writeVideoPacket(pkt);
    }
    try file_sink.finish();

    const st = file_sink.getStats();
    try std.testing.expectEqual(@as(u64, total), st.packets_written);
    try std.testing.expectEqual(@as(u64, 0), st.packets_dropped);
}
