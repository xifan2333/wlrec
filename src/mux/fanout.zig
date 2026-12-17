const std = @import("std");
const c = @import("c");
const common = @import("../common/lib.zig");
const sink = @import("sink.zig");

const FanoutSlot = struct {
    sink: sink.MuxSink,
    failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// Packets handed to this slot that never reached its sink: the write that failed plus every
    /// packet skipped afterwards. RTMP workers count their own drops inside the sink.
    dropped: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
};

fn slotStats(slot: *const FanoutSlot) sink.MuxStats {
    var st = slot.sink.getStats();
    st.packets_dropped += slot.dropped.load(.monotonic);
    return st;
}

/// A slot is failed once the fan-out isolated it or its file writer thread reported a write error.
fn slotFailed(slot: *const FanoutSlot) bool {
    return slot.failed.load(.acquire) or slot.sink.hasFailed();
}

fn hasDuplicateTarget(targets: []const []const u8) bool {
    for (targets, 0..) |target, i| {
        for (targets[i + 1 ..]) |other| {
            if (std.mem.eql(u8, target, other)) return true;
        }
    }
    return false;
}

/// Multi-sink fan-out coordinator distributing immutable AVPacket references
/// across 1..N distinct container files and/or RTMP endpoints with fault isolation.
pub const MuxFanout = struct {
    allocator: std.mem.Allocator,
    slots: []FanoutSlot,

    pub fn init(allocator: std.mem.Allocator, targets: []const []const u8) sink.MuxError!MuxFanout {
        if (targets.len == 0 or hasDuplicateTarget(targets)) {
            return sink.MuxError.UnsupportedTarget;
        }

        const slots = allocator.alloc(FanoutSlot, targets.len) catch return sink.MuxError.OutOfMemory;
        var initialized: usize = 0;
        errdefer {
            for (slots[0..initialized]) |*slot| slot.sink.deinit();
            allocator.free(slots);
        }

        for (targets, 0..) |target, idx| {
            slots[idx] = .{ .sink = try sink.MuxSink.init(allocator, target) };
            initialized += 1;
            if (idx > 0 and slots[idx].sink.needsGlobalHeader() != slots[0].sink.needsGlobalHeader()) {
                return sink.MuxError.UnsupportedTarget;
            }
        }

        return .{
            .allocator = allocator,
            .slots = slots,
        };
    }

    pub fn sinkCount(self: *const MuxFanout) usize {
        return self.slots.len;
    }

    /// Return true when every configured target supports an audio stream.
    pub fn supportsAudio(self: *const MuxFanout) bool {
        for (self.slots) |*slot| {
            if (!slot.sink.supportsAudio()) return false;
        }
        return true;
    }

    /// Return true when every configured target supports multiple independent audio tracks.
    pub fn supportsMultiTrackAudio(self: *const MuxFanout) bool {
        for (self.slots) |*slot| {
            if (!slot.sink.supportsMultiTrackAudio()) return false;
        }
        return true;
    }

    /// Return the unified AV_CODEC_FLAG_GLOBAL_HEADER requirement across all sinks.
    pub fn needsGlobalHeader(self: *const MuxFanout) bool {
        return self.slots[0].sink.needsGlobalHeader();
    }

    /// Return true when at least one configured target is an RTMP/RTMPS stream.
    pub fn hasRtmpTarget(self: *const MuxFanout) bool {
        for (self.slots) |*slot| {
            if (slot.sink.isRtmp()) return true;
        }
        return false;
    }

    /// Open streams and write container headers across all targets, rolling back on startup error.
    pub fn openStreams(
        self: *MuxFanout,
        video_ctx: *const c.AVCodecContext,
        audio_ctx: ?*const c.AVCodecContext,
        mux_opts: []const common.AvOption,
    ) sink.MuxError!void {
        if (audio_ctx) |actx| {
            const tracks = [_]sink.AudioTrackSpec{.{ .codec_ctx = actx }};
            return self.openStreamsMulti(video_ctx, &tracks, mux_opts);
        }
        return self.openStreamsMulti(video_ctx, &.{}, mux_opts);
    }

    /// Open video and 0..N independent audio tracks across all targets, rolling back on startup error.
    pub fn openStreamsMulti(
        self: *MuxFanout,
        video_ctx: *const c.AVCodecContext,
        audio_tracks: []const sink.AudioTrackSpec,
        mux_opts: []const common.AvOption,
    ) sink.MuxError!void {
        if (audio_tracks.len > 0 and !self.supportsAudio()) return sink.MuxError.UnsupportedTarget;
        if (audio_tracks.len > 1 and !self.supportsMultiTrackAudio()) return sink.MuxError.UnsupportedTarget;

        var opened: usize = 0;
        errdefer {
            for (self.slots[0..opened]) |*slot| slot.sink.requestStop();
            for (self.slots[0..opened]) |*slot| {
                slot.sink.finish() catch |err| {
                    std.log.warn("mux fanout rollback finish ({s}): {s}", .{ slot.sink.target_z, @errorName(err) });
                };
            }
        }

        for (self.slots) |*slot| {
            try slot.sink.openStreamsMulti(video_ctx, audio_tracks, mux_opts);
            opened += 1;
        }
    }

    fn writeToSlot(slot: *FanoutSlot, comptime is_video: bool, track_index: usize, raw_pkt: *const c.AVPacket) bool {
        if (slotFailed(slot)) {
            _ = slot.dropped.fetchAdd(1, .monotonic);
            return false;
        }
        const result = if (is_video)
            slot.sink.writeVideoPacket(raw_pkt)
        else
            slot.sink.writeAudioTrackPacket(track_index, raw_pkt);

        result catch |err| {
            slot.failed.store(true, .release);
            _ = slot.dropped.fetchAdd(1, .monotonic);
            std.log.warn("mux fanout sink isolated ({s}): {s}", .{ slot.sink.target_z, @errorName(err) });
            return false;
        };
        return true;
    }

    fn fanoutPacket(self: *MuxFanout, comptime is_video: bool, track_index: usize, raw_pkt: *const c.AVPacket) sink.MuxError!void {
        var delivered: usize = 0;
        for (self.slots) |*slot| {
            if (writeToSlot(slot, is_video, track_index, raw_pkt)) delivered += 1;
        }
        if (delivered == 0) return sink.MuxError.PacketWriteFailed;
    }

    /// Fan out an immutable encoded video packet to every active sink via AVPacket refcounting.
    pub fn writeVideoPacket(self: *MuxFanout, raw_pkt: *const c.AVPacket) sink.MuxError!void {
        return self.fanoutPacket(true, 0, raw_pkt);
    }

    /// Fan out an immutable encoded audio packet on track 0 to every active sink.
    pub fn writeAudioPacket(self: *MuxFanout, raw_pkt: *const c.AVPacket) sink.MuxError!void {
        return self.fanoutPacket(false, 0, raw_pkt);
    }

    /// Fan out an immutable encoded audio packet for `track_index` to every active sink.
    pub fn writeAudioTrackPacket(self: *MuxFanout, track_index: usize, raw_pkt: *const c.AVPacket) sink.MuxError!void {
        return self.fanoutPacket(false, track_index, raw_pkt);
    }

    /// Stop RTMP workers concurrently and flush/finalize every sink without short-circuiting siblings.
    pub fn finish(self: *MuxFanout) sink.MuxError!void {
        for (self.slots) |*slot| slot.sink.requestStop();

        var healthy_finished: usize = 0;
        var first_err: ?sink.MuxError = null;
        for (self.slots) |*slot| {
            const was_failed = slotFailed(slot);
            slot.sink.finish() catch |err| {
                slot.failed.store(true, .release);
                std.log.warn("mux fanout finish failed ({s}): {s}", .{ slot.sink.target_z, @errorName(err) });
                if (first_err == null) first_err = err;
                continue;
            };
            if (!was_failed) healthy_finished += 1;
        }

        if (healthy_finished == 0) {
            if (first_err) |err| return err;
        }
    }

    /// Return aggregated mux telemetry summed across all configured sinks.
    pub fn getStats(self: *const MuxFanout) sink.MuxStats {
        var total = sink.MuxStats{};
        for (self.slots) |*slot| {
            const st = slotStats(slot);
            total.packets_written += st.packets_written;
            total.packets_dropped += st.packets_dropped;
            total.bytes_written += st.bytes_written;
            total.reconnects += st.reconnects;
        }
        return total;
    }

    pub fn sinkStats(self: *const MuxFanout, index: usize) sink.MuxStats {
        return slotStats(&self.slots[index]);
    }

    /// Return true when the sink hit a terminal failure (write or finish error) and was isolated.
    /// RTMP sinks reconnect on their own, so an outage never sets this; read their drops and reconnects.
    pub fn sinkFailed(self: *const MuxFanout, index: usize) bool {
        return slotFailed(&self.slots[index]);
    }

    /// Count sinks for which `sinkFailed` is true.
    pub fn failedCount(self: *const MuxFanout) usize {
        var failed: usize = 0;
        for (self.slots) |*slot| {
            if (slotFailed(slot)) failed += 1;
        }
        return failed;
    }

    pub fn deinit(self: *MuxFanout) void {
        for (self.slots) |*slot| slot.sink.requestStop();
        for (self.slots) |*slot| slot.sink.deinit();
        self.allocator.free(self.slots);
    }
};

fn sendFanoutVideoBatch(fanout: *MuxFanout) !void {
    try sink.sendTestBatch(fanout, true, &sink.test_video_specs);
}

fn sendFanoutAudioBatch(fanout: *MuxFanout) !void {
    const specs = sink.testAudioSpecs(0);
    try sink.sendTestBatch(fanout, false, &specs);
}

test "MuxFanout validates empty, duplicate, and incompatible header combinations" {
    try std.testing.expectError(sink.MuxError.UnsupportedTarget, MuxFanout.init(std.testing.allocator, &.{}));

    const dup_targets = [_][]const u8{ "/tmp/a.mp4", "/tmp/a.mp4" };
    try std.testing.expectError(sink.MuxError.UnsupportedTarget, MuxFanout.init(std.testing.allocator, &dup_targets));

    const mixed_h264_mp4 = [_][]const u8{ "/tmp/raw.h264", "/tmp/out.mp4" };
    try std.testing.expectError(sink.MuxError.UnsupportedTarget, MuxFanout.init(std.testing.allocator, &mixed_h264_mp4));

    const mixed_rtmp_h264 = [_][]const u8{ "rtmp://127.0.0.1/live/a", "/tmp/raw.h264" };
    try std.testing.expectError(sink.MuxError.UnsupportedTarget, MuxFanout.init(std.testing.allocator, &mixed_rtmp_h264));

    const compat_targets = [_][]const u8{ "/tmp/out.mp4", "/tmp/out.mkv", "rtmp://127.0.0.1/live/a" };
    var fanout = try MuxFanout.init(std.testing.allocator, &compat_targets);
    defer fanout.deinit();
    try std.testing.expectEqual(@as(usize, 3), fanout.sinkCount());
    try std.testing.expect(fanout.needsGlobalHeader());
    try std.testing.expect(fanout.supportsAudio());
    try std.testing.expect(fanout.hasRtmpTarget());

    const raw_pair = [_][]const u8{ "/tmp/a.h264", "/tmp/b.264" };
    var raw_fanout = try MuxFanout.init(std.testing.allocator, &raw_pair);
    defer raw_fanout.deinit();
    try std.testing.expect(!raw_fanout.needsGlobalHeader());
    try std.testing.expect(!raw_fanout.supportsAudio());
    try std.testing.expect(!raw_fanout.hasRtmpTarget());
}

test "MuxFanout writes multi-container A/V while isolating unreachable RTMP endpoints" {
    const prev_log = c.av_log_get_level();
    c.av_log_set_level(c.AV_LOG_QUIET);
    defer c.av_log_set_level(prev_log);

    const vctx = try sink.allocTestH264Context(true);
    var vctx_opt: ?*c.AVCodecContext = vctx;
    defer c.avcodec_free_context(&vctx_opt);

    const actx = try sink.allocTestAacContext();
    var actx_opt: ?*c.AVCodecContext = actx;
    defer c.avcodec_free_context(&actx_opt);

    var dir_tpl = "/tmp/wlrec-fanout-test-XXXXXX".*;
    const dir_ptr = c.mkdtemp(&dir_tpl[0]) orelse return error.TempDirFailed;
    const dir_slice = std.mem.span(dir_ptr);
    defer _ = c.rmdir(dir_ptr);

    var mp4_buf: [128]u8 = undefined;
    const mp4_slice = try std.fmt.bufPrint(mp4_buf[0 .. mp4_buf.len - 1], "{s}/archive.mp4", .{dir_slice});
    mp4_buf[mp4_slice.len] = 0;
    const mp4_z = mp4_buf[0..mp4_slice.len :0];
    defer _ = c.unlink(mp4_z.ptr);

    var mkv_buf: [128]u8 = undefined;
    const mkv_slice = try std.fmt.bufPrint(mkv_buf[0 .. mkv_buf.len - 1], "{s}/backup.mkv", .{dir_slice});
    mkv_buf[mkv_slice.len] = 0;
    const mkv_z = mkv_buf[0..mkv_slice.len :0];
    defer _ = c.unlink(mkv_z.ptr);

    const targets = [_][]const u8{
        mp4_slice,
        mkv_slice,
        "rtmp://127.0.0.1:19358/live/primary",
        "rtmp://127.0.0.1:19359/live/secondary",
    };

    var fanout = try MuxFanout.init(std.testing.allocator, &targets);
    defer fanout.deinit();
    try fanout.openStreams(vctx, actx, &.{});

    const audio_thread = try std.Thread.spawn(.{}, sendFanoutAudioBatch, .{&fanout});
    try sendFanoutVideoBatch(&fanout);
    audio_thread.join();

    const sleep_ts = c.struct_timespec{ .tv_sec = 0, .tv_nsec = 30_000_000 };
    _ = c.nanosleep(&sleep_ts, null);

    try fanout.finish();

    const mp4_st = fanout.sinkStats(0);
    const mkv_st = fanout.sinkStats(1);
    const rtmp0_st = fanout.sinkStats(2);
    const rtmp1_st = fanout.sinkStats(3);

    try std.testing.expectEqual(@as(u64, 9), mp4_st.packets_written);
    try std.testing.expectEqual(@as(u64, 0), mp4_st.packets_dropped);
    try std.testing.expect(mp4_st.bytes_written > 0);

    try std.testing.expectEqual(@as(u64, 9), mkv_st.packets_written);
    try std.testing.expectEqual(@as(u64, 0), mkv_st.packets_dropped);
    try std.testing.expect(mkv_st.bytes_written > 0);

    try std.testing.expectEqual(@as(u64, 0), rtmp0_st.packets_written);
    try std.testing.expectEqual(@as(u64, 9), rtmp0_st.packets_dropped);
    try std.testing.expectEqual(@as(u64, 0), rtmp1_st.packets_written);
    try std.testing.expectEqual(@as(u64, 9), rtmp1_st.packets_dropped);

    const agg = fanout.getStats();
    try std.testing.expectEqual(@as(u64, 18), agg.packets_written);
    try std.testing.expectEqual(@as(u64, 18), agg.packets_dropped);
    // Unreachable RTMP endpoints drop packets but are not terminally failed: they keep retrying.
    try std.testing.expectEqual(@as(usize, 0), fanout.failedCount());

    const mp4_fd = c.open(mp4_z.ptr, c.O_RDONLY);
    try std.testing.expect(mp4_fd >= 0);
    defer _ = c.close(mp4_fd);
    var head: [8]u8 = undefined;
    try std.testing.expectEqual(@as(isize, 8), c.read(mp4_fd, &head[0], 8));
    try std.testing.expectEqualSlices(u8, "ftyp", head[4..8]);
}

test "MuxFanout allows several raw .h264 outputs and writes identical streams to each" {
    const prev_log = c.av_log_get_level();
    c.av_log_set_level(c.AV_LOG_QUIET);
    defer c.av_log_set_level(prev_log);

    const vctx = try sink.allocTestH264Context(false);
    var vctx_opt: ?*c.AVCodecContext = vctx;
    defer c.avcodec_free_context(&vctx_opt);

    var dir_tpl = "/tmp/wlrec-raw-test-XXXXXX".*;
    const dir_ptr = c.mkdtemp(&dir_tpl[0]) orelse return error.TempDirFailed;
    const dir_slice = std.mem.span(dir_ptr);
    defer _ = c.rmdir(dir_ptr);

    var a_buf: [128]u8 = undefined;
    const a_slice = try std.fmt.bufPrint(a_buf[0 .. a_buf.len - 1], "{s}/a.h264", .{dir_slice});
    a_buf[a_slice.len] = 0;
    const a_z = a_buf[0..a_slice.len :0];
    defer _ = c.unlink(a_z.ptr);

    var b_buf: [128]u8 = undefined;
    const b_slice = try std.fmt.bufPrint(b_buf[0 .. b_buf.len - 1], "{s}/b.264", .{dir_slice});
    b_buf[b_slice.len] = 0;
    const b_z = b_buf[0..b_slice.len :0];
    defer _ = c.unlink(b_z.ptr);

    // Same path twice is still rejected; two distinct raw outputs are allowed by design.
    const same_path = [_][]const u8{ a_slice, a_slice };
    try std.testing.expectError(sink.MuxError.UnsupportedTarget, MuxFanout.init(std.testing.allocator, &same_path));

    const targets = [_][]const u8{ a_slice, b_slice };
    var fanout = try MuxFanout.init(std.testing.allocator, &targets);
    defer fanout.deinit();
    try fanout.openStreams(vctx, null, &.{});
    try sendFanoutVideoBatch(&fanout);
    try fanout.finish();

    try std.testing.expectEqual(@as(usize, 0), fanout.failedCount());
    try std.testing.expectEqual(@as(u64, 3), fanout.sinkStats(0).packets_written);
    try std.testing.expectEqual(@as(u64, 3), fanout.sinkStats(1).packets_written);
    try std.testing.expectEqual(fanout.sinkStats(0).bytes_written, fanout.sinkStats(1).bytes_written);
    try std.testing.expect(fanout.sinkStats(0).bytes_written > 0);
}

/// Send `count` 64 KiB video packets numbered from `first`: larger than avio's buffer, so every
/// write reaches the OS. Only packet 0 is a keyframe.
fn sendLargeVideoPackets(fanout: *MuxFanout, first: usize, count: usize) !void {
    var payload: [64 * 1024 + 5]u8 = undefined;
    @memset(&payload, 0x88);
    @memcpy(payload[0..5], &[_]u8{ 0x00, 0x00, 0x00, 0x01, 0x65 });
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const pkt = try sink.buildTestPacket(.{ .data = &payload, .pts = @as(i64, @intCast(first + i)) * 33, .duration = 33, .key = first + i == 0 });
        var holder: ?*c.AVPacket = pkt;
        defer c.av_packet_free(&holder);
        try fanout.writeVideoPacket(pkt);
    }
}

test "MuxFanout isolates a sink whose target fails with a real I/O error" {
    const prev_log = c.av_log_get_level();
    c.av_log_set_level(c.AV_LOG_QUIET);
    defer c.av_log_set_level(prev_log);

    const vctx = try sink.allocTestH264Context(true);
    var vctx_opt: ?*c.AVCodecContext = vctx;
    defer c.avcodec_free_context(&vctx_opt);

    var dir_tpl = "/tmp/wlrec-fault-test-XXXXXX".*;
    const dir_ptr = c.mkdtemp(&dir_tpl[0]) orelse return error.TempDirFailed;
    const dir_slice = std.mem.span(dir_ptr);
    defer _ = c.rmdir(dir_ptr);

    var ok_buf: [128]u8 = undefined;
    const ok_slice = try std.fmt.bufPrint(ok_buf[0 .. ok_buf.len - 1], "{s}/healthy.flv", .{dir_slice});
    ok_buf[ok_slice.len] = 0;
    const ok_z = ok_buf[0..ok_slice.len :0];
    defer _ = c.unlink(ok_z.ptr);

    var bad_buf: [128]u8 = undefined;
    const bad_slice = try std.fmt.bufPrint(bad_buf[0 .. bad_buf.len - 1], "{s}/faulted.flv", .{dir_slice});
    bad_buf[bad_slice.len] = 0;
    const bad_z = bad_buf[0..bad_slice.len :0];
    // /dev/full opens fine but fails every write with ENOSPC. FLV hands each tag straight to avio, so
    // the error surfaces mid-session; mkv defers it to the trailer and mp4 fails at the header.
    try std.testing.expectEqual(@as(c_int, 0), c.symlink("/dev/full", bad_z.ptr));
    defer _ = c.unlink(bad_z.ptr);

    const targets = [_][]const u8{ ok_slice, bad_slice };
    var fanout = try MuxFanout.init(std.testing.allocator, &targets);
    defer fanout.deinit();
    try fanout.openStreams(vctx, null, &.{});

    const total: usize = 20;
    const sent: u64 = total;
    // avio buffers the container header and the first packets, so the write error only surfaces after
    // a few of them. Feed packets one at a time until the worker reports it: the slot must flag the
    // failure on its own, without finish() and without a later packet being rejected.
    var next: usize = 0;
    while (next < total and !fanout.sinkFailed(1)) : (next += 1) {
        try sendLargeVideoPackets(&fanout, next, 1);
        for (fanout.slots) |*slot| slot.sink.waitIdle();
    }
    try std.testing.expect(fanout.sinkFailed(1));
    try std.testing.expect(next < total);
    try std.testing.expect(!fanout.sinkFailed(0));

    try sendLargeVideoPackets(&fanout, next, total - next);
    try fanout.finish();

    try std.testing.expect(!fanout.sinkFailed(0));
    try std.testing.expect(fanout.sinkFailed(1));
    try std.testing.expectEqual(@as(usize, 1), fanout.failedCount());

    const healthy = fanout.sinkStats(0);
    try std.testing.expectEqual(sent, healthy.packets_written);
    try std.testing.expectEqual(@as(u64, 0), healthy.packets_dropped);

    // Every packet is either written or dropped; the failed write and all later skips count as drops.
    const faulted = fanout.sinkStats(1);
    try std.testing.expect(faulted.packets_dropped > 0);
    try std.testing.expect(faulted.packets_written < sent);
    try std.testing.expectEqual(sent, faulted.packets_written + faulted.packets_dropped);
}

fn sentinelPath(buf: []u8, comptime fmt: []const u8, args: anytype) ![:0]u8 {
    const text = try std.fmt.bufPrint(buf[0 .. buf.len - 1], fmt, args);
    buf[text.len] = 0;
    return buf[0..text.len :0];
}

test "MuxFanout does not delay sibling sinks while a file target is slow" {
    const prev_log = c.av_log_get_level();
    c.av_log_set_level(c.AV_LOG_QUIET);
    defer c.av_log_set_level(prev_log);

    const vctx = try sink.allocTestH264Context(true);
    var vctx_opt: ?*c.AVCodecContext = vctx;
    defer c.avcodec_free_context(&vctx_opt);

    var dir_tpl = "/tmp/wlrec-slow-test-XXXXXX".*;
    const dir_ptr = c.mkdtemp(&dir_tpl[0]) orelse return error.TempDirFailed;
    const dir_slice = std.mem.span(dir_ptr);
    defer _ = c.rmdir(dir_ptr);

    var slow_buf: [128]u8 = undefined;
    const slow_z = try sentinelPath(&slow_buf, "{s}/slow.flv", .{dir_slice});
    defer _ = c.unlink(slow_z.ptr);
    var ok_buf: [128]u8 = undefined;
    const ok_z = try sentinelPath(&ok_buf, "{s}/healthy.flv", .{dir_slice});
    defer _ = c.unlink(ok_z.ptr);

    // A FIFO whose reader sleeps before draining stands in for a slow disk or a stuck network share.
    var mkfifo_buf: [256]u8 = undefined;
    const mkfifo_cmd = try sentinelPath(&mkfifo_buf, "mkfifo {s}", .{slow_z});
    try std.testing.expectEqual(@as(c_int, 0), c.system(mkfifo_cmd.ptr));
    var reader_buf: [320]u8 = undefined;
    const reader_cmd = try sentinelPath(&reader_buf, "(exec 3<{s}; sleep 3; cat <&3) >/dev/null 2>&1 </dev/null &", .{slow_z});
    try std.testing.expectEqual(@as(c_int, 0), c.system(reader_cmd.ptr));

    // The slow target comes first: before the worker thread, it blocked everything behind it.
    const targets = [_][]const u8{ slow_z, ok_z };
    var fanout = try MuxFanout.init(std.testing.allocator, &targets);
    defer fanout.deinit();
    try fanout.openStreams(vctx, null, &.{});

    const total: usize = 12;
    var slowest_ms: u64 = 0;
    var i: usize = 0;
    while (i < total) : (i += 1) {
        const t0 = common.clock.monotonicMs();
        try sendLargeVideoPackets(&fanout, i, 1);
        slowest_ms = @max(slowest_ms, common.clock.monotonicMs() - t0);
    }
    try std.testing.expect(slowest_ms < 1000);

    // While the slow target is still stuck, the healthy sibling already wrote everything.
    fanout.slots[1].sink.waitIdle();
    try std.testing.expectEqual(@as(u64, total), fanout.sinkStats(1).packets_written);
    try std.testing.expect(fanout.sinkStats(0).packets_written < total);
    try std.testing.expect(!fanout.sinkFailed(0));

    // Once the reader drains, finish() writes the whole backlog: a file must not lose its tail.
    try fanout.finish();
    try std.testing.expectEqual(@as(u64, total), fanout.sinkStats(0).packets_written);
    try std.testing.expectEqual(@as(u64, 0), fanout.sinkStats(0).packets_dropped);
    try std.testing.expectEqual(@as(usize, 0), fanout.failedCount());
}

// Reachable-RTMP fan-out scenarios (issue #7 acceptance): real FFmpeg listeners receive the
// streams, so delivery is verified by the receiver's own frame count, not by sink counters.

// Bare command names: the shell that spawns them resolves them through PATH.
const ffmpeg_bin = "ffmpeg";
const ffprobe_bin = "ffprobe";
const warmup_packets: usize = 10;

/// Return true when an executable called `name` exists in one of the PATH directories.
fn onPath(name: []const u8) bool {
    const path_env = std.mem.span(c.getenv("PATH") orelse return false);
    var dirs = std.mem.splitScalar(u8, path_env, ':');
    var buf: [4096]u8 = undefined;
    while (dirs.next()) |dir| {
        const candidate = std.fmt.bufPrint(buf[0 .. buf.len - 1], "{s}/{s}", .{ if (dir.len == 0) "." else dir, name }) catch continue;
        buf[candidate.len] = 0;
        if (c.access(@ptrCast(&buf[0]), c.X_OK) == 0) return true;
    }
    return false;
}

fn ffmpegAvailable() bool {
    return onPath(ffmpeg_bin) and onPath(ffprobe_bin);
}

const RtmpPorts = struct { a: u16, b: u16 };

/// Ask the kernel for two distinct free loopback ports by listening on port 0, then release them.
/// A port can be taken again before the receiver binds it; for a test helper that window is accepted.
fn freeRtmpPorts(io: std.Io) !RtmpPorts {
    const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var first = try addr.listen(io, .{});
    defer first.deinit(io);
    var second = try addr.listen(io, .{});
    defer second.deinit(io);
    return .{ .a = first.socket.address.getPort(), .b = second.socket.address.getPort() };
}

fn sleepMs(ms: i64) void {
    const ts = c.struct_timespec{ .tv_sec = @divTrunc(ms, 1000), .tv_nsec = @rem(ms, 1000) * 1_000_000 };
    _ = c.nanosleep(&ts, null);
}

/// Payload that starts with a valid IDR NAL so FFmpeg's H.264 parser can resolve stream dimensions.
fn idrPayload(comptime n: usize) [n]u8 {
    @setEvalBranchQuota(100_000);
    var buf: [n]u8 = @splat(0x55);
    const prefix = [_]u8{ 0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x21, 0xa0 };
    for (prefix, 0..) |b, i| buf[i] = b;
    return buf;
}

const burst_payload: [16 * 1024]u8 = idrPayload(16 * 1024);

fn tmpPath(dir: []const u8, name: []const u8) ![:0]u8 {
    const joined = try std.fmt.allocPrint(std.testing.allocator, "{s}/{s}", .{ dir, name });
    defer std.testing.allocator.free(joined);
    return std.testing.allocator.dupeSentinel(u8, joined, 0);
}

fn rtmpUrl(port: u16, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(std.testing.allocator, "rtmp://127.0.0.1:{d}/live/{s}", .{ port, name });
}

/// Listen on `url` and record the received stream to `rec_path` (FLV); progress text goes to `log_path`.
fn spawnReceiver(io: std.Io, url: []const u8, rec_path: []const u8, log_path: []const u8) !std.process.Child {
    const cmd = try std.fmt.allocPrint(
        std.testing.allocator,
        "exec {s} -hide_banner -loglevel info -y -listen 1 -i {s} -c copy -f flv {s} 2> {s}",
        .{ ffmpeg_bin, url, rec_path, log_path },
    );
    defer std.testing.allocator.free(cmd);
    return std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", cmd },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
}

/// SIGKILL first: std's kill only requests termination, which a SIGSTOPped receiver never handles.
fn killReceiver(io: std.Io, child: *std.process.Child) void {
    if (child.id) |pid| {
        std.posix.kill(pid, .KILL) catch |err| std.log.debug("receiver SIGKILL: {s}", .{@errorName(err)});
    }
    child.kill(io);
}

fn readLog(path: [:0]const u8, buf: []u8) []const u8 {
    const fd = c.open(path.ptr, c.O_RDONLY);
    if (fd < 0) return buf[0..0];
    defer _ = c.close(fd);
    var len: usize = 0;
    while (len < buf.len) {
        const n = c.read(fd, &buf[len], buf.len - len);
        if (n <= 0) break;
        len += @intCast(n);
    }
    return buf[0..len];
}

/// Count the video packets in a media file with ffprobe. FFmpeg's progress text (`frame=`) differs
/// between versions, ffprobe's machine-readable output does not.
fn videoPackets(io: std.Io, media: [:0]const u8, out_path: [:0]const u8) !?u64 {
    const cmd = try std.fmt.allocPrint(
        std.testing.allocator,
        "exec {s} -v error -count_packets -select_streams v:0 -show_entries stream=nb_read_packets -of csv=p=0 {s} > {s}",
        .{ ffprobe_bin, media, out_path },
    );
    defer std.testing.allocator.free(cmd);
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", cmd },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const term = try child.wait(io);
    if (!term.success()) return null;
    var buf: [64]u8 = undefined;
    const text = std.mem.trim(u8, readLog(out_path, &buf), " \r\n,");
    return std.fmt.parseInt(u64, text, 10) catch null;
}

/// Wait (bounded) until the receiver printed its final summary, i.e. it saw EOF and flushed.
fn waitForSummary(path: [:0]const u8) void {
    var buf: [64 * 1024]u8 = undefined;
    var attempt: usize = 0;
    while (attempt < 60) : (attempt += 1) {
        if (std.mem.indexOf(u8, readLog(path, &buf), "video:") != null) return;
        sleepMs(100);
    }
}

fn sendBurst(fanout: *MuxFanout, base_pts: i64, count: usize, gap_ms: i64) !void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const pts = base_pts + @as(i64, @intCast(i)) * 33;
        const vpkt = try sink.buildTestPacket(.{ .data = &burst_payload, .pts = pts, .duration = 33, .key = i % 5 == 0 });
        var vholder: ?*c.AVPacket = vpkt;
        defer c.av_packet_free(&vholder);
        try fanout.writeVideoPacket(vpkt);

        const apkt = try sink.buildTestPacket(sink.testAudioSpecs(pts * 48)[0]);
        var aholder: ?*c.AVPacket = apkt;
        defer c.av_packet_free(&aholder);
        try fanout.writeAudioPacket(apkt);

        if (gap_ms > 0) sleepMs(gap_ms);
    }
}

const Scenario = enum { delivery, disconnect, stall, reconnect };

const ScenarioPlan = struct { count: usize, gap_ms: i64 };

fn planFor(scenario: Scenario) ScenarioPlan {
    return switch (scenario) {
        .delivery => .{ .count = 10, .gap_ms = 20 },
        .disconnect => .{ .count = 60, .gap_ms = 25 },
        .stall => .{ .count = 1000, .gap_ms = 10 },
        .reconnect => .{ .count = 100, .gap_ms = 25 },
    };
}

const ScenarioResult = struct {
    video_sent: u64,
    stats: [3]sink.MuxStats,
    failed: usize,
    frames_a: ?u64,
    frames_b: ?u64,
    /// Video frames FFmpeg demuxes when it re-reads the finished archive.
    archive_frames: ?u64 = null,
};

fn freeCodec(ctx: *c.AVCodecContext) void {
    var opt: ?*c.AVCodecContext = ctx;
    c.avcodec_free_context(&opt);
}

const TestCodecs = struct {
    video: *c.AVCodecContext,
    audio: *c.AVCodecContext,

    fn init() !TestCodecs {
        const video = try sink.allocTestH264Context(true);
        errdefer freeCodec(video);
        const audio = try sink.allocTestAacContext();
        return .{ .video = video, .audio = audio };
    }

    fn deinit(self: *TestCodecs) void {
        freeCodec(self.video);
        freeCodec(self.audio);
    }
};

/// Temp directory, archive path, receiver log paths and RTMP URLs for one scenario.
const RtmpPaths = struct {
    dir: [:0]u8,
    mp4: [:0]u8,
    log_a: [:0]u8,
    log_b: [:0]u8,
    log_v: [:0]u8,
    rec_a: [:0]u8,
    rec_b: [:0]u8,
    url_a: []u8,
    url_b: []u8,

    fn init(io: std.Io) !RtmpPaths {
        const ports = try freeRtmpPorts(io);
        const alloc = std.testing.allocator;
        var tpl = "/tmp/wlrec-rtmp-fanout-XXXXXX".*;
        const dir_ptr = c.mkdtemp(&tpl[0]) orelse return error.TempDirFailed;
        const dir = try alloc.dupeSentinel(u8, std.mem.span(dir_ptr), 0);
        errdefer alloc.free(dir);
        const mp4 = try tmpPath(dir, "archive.mp4");
        errdefer alloc.free(mp4);
        const log_a = try tmpPath(dir, "a.log");
        errdefer alloc.free(log_a);
        const log_b = try tmpPath(dir, "b.log");
        errdefer alloc.free(log_b);
        const log_v = try tmpPath(dir, "verify.log");
        errdefer alloc.free(log_v);
        const rec_a = try tmpPath(dir, "a.flv");
        errdefer alloc.free(rec_a);
        const rec_b = try tmpPath(dir, "b.flv");
        errdefer alloc.free(rec_b);
        const url_a = try rtmpUrl(ports.a, "a");
        errdefer alloc.free(url_a);
        const url_b = try rtmpUrl(ports.b, "b");
        return .{ .dir = dir, .mp4 = mp4, .log_a = log_a, .log_b = log_b, .log_v = log_v, .rec_a = rec_a, .rec_b = rec_b, .url_a = url_a, .url_b = url_b };
    }

    fn deinit(self: *RtmpPaths) void {
        const alloc = std.testing.allocator;
        for ([_][:0]const u8{ self.mp4, self.log_a, self.log_b, self.log_v, self.rec_a, self.rec_b }) |path| _ = c.unlink(path.ptr);
        _ = c.rmdir(self.dir.ptr);
        alloc.free(self.dir);
        alloc.free(self.mp4);
        alloc.free(self.log_a);
        alloc.free(self.log_b);
        alloc.free(self.log_v);
        alloc.free(self.rec_a);
        alloc.free(self.rec_b);
        alloc.free(self.url_a);
        alloc.free(self.url_b);
    }
};

const Receivers = struct {
    io: std.Io,
    a: std.process.Child,
    b: std.process.Child,

    fn start(io: std.Io, paths: *const RtmpPaths) !Receivers {
        var a = try spawnReceiver(io, paths.url_a, paths.rec_a, paths.log_a);
        errdefer killReceiver(io, &a);
        const b = try spawnReceiver(io, paths.url_b, paths.rec_b, paths.log_b);
        return .{ .io = io, .a = a, .b = b };
    }

    fn deinit(self: *Receivers) void {
        killReceiver(self.io, &self.a);
        killReceiver(self.io, &self.b);
    }

    /// Disturb receiver B: disconnect it (SIGKILL), freeze it (SIGSTOP), or replace it with a fresh
    /// listener on the same URL so the sink has something to reconnect to.
    fn disturbB(self: *Receivers, scenario: Scenario, paths: *const RtmpPaths) !void {
        switch (scenario) {
            .delivery => {},
            .disconnect => killReceiver(self.io, &self.b),
            .stall => try std.posix.kill(self.b.id.?, .STOP),
            .reconnect => {
                killReceiver(self.io, &self.b);
                sleepMs(200);
                self.b = try spawnReceiver(self.io, paths.url_b, paths.rec_b, paths.log_b);
                sleepMs(1000);
            },
        }
    }
};

fn collectResult(io: std.Io, fanout: *const MuxFanout, paths: *const RtmpPaths, video_sent: u64) !ScenarioResult {
    return .{
        .video_sent = video_sent,
        .stats = .{ fanout.sinkStats(0), fanout.sinkStats(1), fanout.sinkStats(2) },
        .failed = fanout.failedCount(),
        .frames_a = try videoPackets(io, paths.rec_a, paths.log_v),
        .frames_b = try videoPackets(io, paths.rec_b, paths.log_v),
    };
}

/// One fan-out session over [archive.mp4, rtmp A, rtmp B]; receiver B is optionally disturbed mid-stream.
fn runRtmpScenario(scenario: Scenario, mux_opts: []const common.AvOption) !ScenarioResult {
    if (!ffmpegAvailable()) return error.SkipZigTest;

    const prev_log = c.av_log_get_level();
    c.av_log_set_level(c.AV_LOG_QUIET);
    defer c.av_log_set_level(prev_log);

    var threaded = std.Io.Threaded.init(std.testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var codecs = try TestCodecs.init();
    defer codecs.deinit();
    var paths = try RtmpPaths.init(io);
    defer paths.deinit();
    var receivers = try Receivers.start(io, &paths);
    defer receivers.deinit();
    sleepMs(1000);

    const targets = [_][]const u8{ paths.mp4, paths.url_a, paths.url_b };
    var fanout = try MuxFanout.init(std.testing.allocator, &targets);
    defer fanout.deinit();
    try fanout.openStreams(codecs.video, codecs.audio, mux_opts);

    const plan = planFor(scenario);
    try sendBurst(&fanout, 0, warmup_packets, 20);
    sleepMs(300);
    try receivers.disturbB(scenario, &paths);
    sleepMs(200);
    try sendBurst(&fanout, 10_000, plan.count, plan.gap_ms);
    sleepMs(300);
    try fanout.finish();

    waitForSummary(paths.log_a);
    if (scenario == .delivery or scenario == .reconnect) waitForSummary(paths.log_b);
    var result = try collectResult(io, &fanout, &paths, warmup_packets + plan.count);
    result.archive_frames = try videoPackets(io, paths.mp4, paths.log_v);
    return result;
}

fn expectFullDelivery(st: sink.MuxStats, video_sent: u64) !void {
    try std.testing.expectEqual(video_sent * 2, st.packets_written);
    try std.testing.expectEqual(@as(u64, 0), st.packets_dropped);
}

/// Receiver B misbehaves; the archive and receiver A must still get every packet.
fn expectSiblingsUnaffected(scenario: Scenario) !void {
    const r = try runRtmpScenario(scenario, &.{});
    try expectFullDelivery(r.stats[0], r.video_sent);
    try expectFullDelivery(r.stats[1], r.video_sent);
    try std.testing.expectEqual(@as(?u64, r.video_sent), r.frames_a);
    try std.testing.expect(r.stats[2].packets_dropped > 0);
    try std.testing.expectEqual(@as(?u64, r.video_sent), r.archive_frames);
    try std.testing.expectEqual(@as(usize, 0), r.failed);
}

test "MuxFanout delivers to a container and multiple reachable RTMP endpoints" {
    const r = try runRtmpScenario(.delivery, &.{});
    for (r.stats) |st| try expectFullDelivery(st, r.video_sent);
    try std.testing.expectEqual(@as(?u64, r.video_sent), r.frames_a);
    try std.testing.expectEqual(@as(?u64, r.video_sent), r.frames_b);
    try std.testing.expectEqual(@as(?u64, r.video_sent), r.archive_frames);
    try std.testing.expectEqual(@as(usize, 0), r.failed);
}

test "MuxFanout isolates an RTMP endpoint that disconnects mid-stream" {
    try expectSiblingsUnaffected(.disconnect);
}

test "MuxFanout isolates an RTMP endpoint that stalls mid-stream" {
    try expectSiblingsUnaffected(.stall);
}

test "MuxFanout reconnects an RTMP endpoint without disturbing its siblings" {
    const mux_opts = [_]common.AvOption{.{ .key = "flush_packets", .value = "1" }};
    const r = try runRtmpScenario(.reconnect, &mux_opts);
    try expectFullDelivery(r.stats[0], r.video_sent);
    try expectFullDelivery(r.stats[1], r.video_sent);
    try std.testing.expectEqual(@as(?u64, r.video_sent), r.frames_a);
    try std.testing.expect(r.stats[2].reconnects >= 1);
    try std.testing.expectEqual(@as(?u64, r.video_sent), r.archive_frames);
    try std.testing.expect((r.frames_b orelse 0) > 0);
    try std.testing.expectEqual(@as(usize, 0), r.failed);
}
