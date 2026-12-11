const std = @import("std");
const c = @import("c");
const sink = @import("sink.zig");
const pq = @import("packet_queue.zig");

const video_queue_capacity = 512;
const audio_queue_capacity = 1024;
const FileQueue = pq.PacketQueue(video_queue_capacity, audio_queue_capacity);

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
        const queued = switch (kind) {
            .video => self.queue.pushVideo(raw_pkt),
            .audio => self.queue.pushAudio(raw_pkt),
        };
        if (queued) {
            _ = self.queued.fetchAdd(1, .release);
        } else {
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
        if (self.failed.load(.acquire) or !self.writeOne(item)) {
            self.failed.store(true, .release);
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
