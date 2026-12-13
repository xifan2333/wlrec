const std = @import("std");
const linux = std.os.linux;
const common = @import("../common/lib.zig");

pub const schema_version: u32 = 1;

pub const TelemetryError = error{
    OpenFailed,
    WriteFailed,
    OutOfMemory,
};

pub const CursorEventKind = enum {
    enter,
    leave,
    move,
    hotspot,
};

/// Raw protocol-level cursor event captured from `ext_image_copy_capture_cursor_session_v1`.
pub const RawCursorEvent = struct {
    kind: CursorEventKind,
    time_ns: u64,
    x: i32 = 0,
    y: i32 = 0,
};

/// Normalize a pixel coordinate to capture-source `[0.0, 1.0]` space.
/// Values outside `[0.0, 1.0]` are preserved verbatim when the cursor hotspot sits outside
/// the captured bounds while its image still intersects the capture area.
pub fn normalizeCoord(px: i32, extent: u32) f64 {
    if (extent == 0) return 0.0;
    return @as(f64, @floatFromInt(px)) / @as(f64, @floatFromInt(extent));
}

/// Convert a monotonic nanosecond timestamp into non-negative milliseconds relative to `origin_ns`.
pub fn offsetMs(time_ns: u64, origin_ns: u64) f64 {
    if (time_ns <= origin_ns) return 0.0;
    return @as(f64, @floatFromInt(time_ns - origin_ns)) / @as(f64, std.time.ns_per_ms);
}

pub fn formatMeta(writer: anytype, width: u32, height: u32, fps: u32) !void {
    try writer.print(
        "{{\"kind\":\"meta\",\"version\":{},\"width\":{},\"height\":{},\"fps\":{}}}\n",
        .{ schema_version, width, height, fps },
    );
}

pub fn formatCursorEvent(
    writer: anytype,
    ev: RawCursorEvent,
    origin_ns: u64,
    width: u32,
    height: u32,
) !void {
    const t_ms = offsetMs(ev.time_ns, origin_ns);
    switch (ev.kind) {
        .enter => try writer.print("{{\"kind\":\"enter\",\"t_ms\":{d:.3}}}\n", .{t_ms}),
        .leave => try writer.print("{{\"kind\":\"leave\",\"t_ms\":{d:.3}}}\n", .{t_ms}),
        .move => try writer.print(
            "{{\"kind\":\"move\",\"t_ms\":{d:.3},\"x\":{d:.6},\"y\":{d:.6},\"px\":{},\"py\":{}}}\n",
            .{ t_ms, normalizeCoord(ev.x, width), normalizeCoord(ev.y, height), ev.x, ev.y },
        ),
        .hotspot => try writer.print(
            "{{\"kind\":\"hotspot\",\"t_ms\":{d:.3},\"hx\":{},\"hy\":{}}}\n",
            .{ t_ms, ev.x, ev.y },
        ),
    }
}

pub fn formatStop(writer: anytype, time_ns: u64, origin_ns: u64) !void {
    try writer.print("{{\"kind\":\"stop\",\"t_ms\":{d:.3}}}\n", .{offsetMs(time_ns, origin_ns)});
}

fn writeAllFd(fd: std.posix.fd_t, data: []const u8) bool {
    var written: usize = 0;
    while (written < data.len) {
        const rc = linux.write(fd, data[written..].ptr, data.len - written);
        const err = linux.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS or rc == 0) return false;
        written += rc;
    }
    return true;
}

const Point = struct {
    x: i32,
    y: i32,
};

/// Exclusive OwningHandle for writing normalized JSONL cursor telemetry records to a sidecar file.
pub const TelemetryWriter = struct {
    fd: std.posix.fd_t = -1,
    origin_ns: u64 = 0,
    width: u32 = 0,
    height: u32 = 0,
    events_written: u64 = 0,
    write_failed: bool = false,
    finished: bool = false,
    last_move: ?Point = null,
    last_hotspot: ?Point = null,
    buf_len: usize = 0,
    buf: [4096]u8 = undefined,

    pub fn init(allocator: std.mem.Allocator, path: []const u8) TelemetryError!TelemetryWriter {
        const path_z = allocator.dupeSentinel(u8, path, 0) catch return TelemetryError.OutOfMemory;
        defer allocator.free(path_z);

        const flags: linux.O = .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .TRUNC = true,
            .CLOEXEC = true,
        };
        const rc = linux.open(path_z.ptr, flags, 0o644);
        if (linux.errno(rc) != .SUCCESS) return TelemetryError.OpenFailed;

        return .{
            .fd = @intCast(rc),
            .origin_ns = common.clock.monotonicNs(),
        };
    }

    pub fn setOriginNs(self: *TelemetryWriter, origin_ns: u64) void {
        self.origin_ns = origin_ns;
    }

    /// Record capture dimensions (initial setup or runtime output resize) and emit a `meta` line.
    pub fn setDimensions(self: *TelemetryWriter, width: u32, height: u32, fps: u32) void {
        if (width == 0 or height == 0) return;
        if (self.width == width and self.height == height) return;
        self.width = width;
        self.height = height;

        var line_buf: [256]u8 = undefined;
        var fbs = std.Io.Writer.fixed(&line_buf);
        formatMeta(&fbs, width, height, fps) catch {
            self.write_failed = true;
            return;
        };
        self.appendBytes(fbs.buffered());
    }

    fn isDuplicateCursorEvent(self: *TelemetryWriter, ev: RawCursorEvent) bool {
        const pt = Point{ .x = ev.x, .y = ev.y };
        switch (ev.kind) {
            .enter => return false,
            .leave => {
                self.last_move = null;
                self.last_hotspot = null;
                return false;
            },
            .move => {
                if (self.last_move) |prev| {
                    if (prev.x == pt.x and prev.y == pt.y) return true;
                }
                self.last_move = pt;
                return false;
            },
            .hotspot => {
                if (self.last_hotspot) |prev| {
                    if (prev.x == pt.x and prev.y == pt.y) return true;
                }
                self.last_hotspot = pt;
                return false;
            },
        }
    }

    /// Format and buffer one protocol cursor event without blocking or aborting the recording loop.
    pub fn recordCursor(self: *TelemetryWriter, ev: RawCursorEvent) void {
        if (self.fd < 0 or self.write_failed) return;
        if (self.isDuplicateCursorEvent(ev)) return;
        var line_buf: [256]u8 = undefined;
        var fbs = std.Io.Writer.fixed(&line_buf);
        formatCursorEvent(&fbs, ev, self.origin_ns, self.width, self.height) catch {
            self.write_failed = true;
            return;
        };
        self.appendBytes(fbs.buffered());
        if (!self.write_failed) self.events_written += 1;
    }

    /// Emit the trailing `stop` record and flush buffered bytes to disk.
    pub fn finish(self: *TelemetryWriter, stop_time_ns: u64) void {
        if (self.fd < 0 or self.finished) return;
        self.finished = true;
        if (!self.write_failed) {
            var line_buf: [128]u8 = undefined;
            var fbs = std.Io.Writer.fixed(&line_buf);
            if (formatStop(&fbs, stop_time_ns, self.origin_ns)) |_| {
                self.appendBytes(fbs.buffered());
            } else |_| {
                self.write_failed = true;
            }
        }
        self.flush();
    }

    pub fn flush(self: *TelemetryWriter) void {
        if (self.fd < 0 or self.buf_len == 0) return;
        if (!self.write_failed and !writeAllFd(self.fd, self.buf[0..self.buf_len])) {
            self.write_failed = true;
        }
        self.buf_len = 0;
    }

    pub fn deinit(self: *TelemetryWriter) void {
        if (self.fd >= 0) {
            self.flush();
            _ = linux.close(self.fd);
            self.fd = -1;
        }
    }

    fn appendBytes(self: *TelemetryWriter, bytes: []const u8) void {
        if (self.fd < 0 or self.write_failed or bytes.len == 0) return;
        if (bytes.len > self.buf.len - self.buf_len) {
            self.flush();
            if (self.write_failed) return;
        }
        if (bytes.len >= self.buf.len) {
            if (!writeAllFd(self.fd, bytes)) self.write_failed = true;
            return;
        }
        @memcpy(self.buf[self.buf_len..][0..bytes.len], bytes);
        self.buf_len += bytes.len;
    }
};

test "normalizeCoord and offsetMs handle boundaries and sub-millisecond offsets" {
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), normalizeCoord(960, 1920), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, -0.1), normalizeCoord(-100, 1000), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), normalizeCoord(50, 0), 1e-9);

    try std.testing.expectApproxEqAbs(@as(f64, 0.0), offsetMs(100, 200), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 12.345), offsetMs(1_012_345_000, 1_000_000_000), 1e-6);
}

test "formatMeta, formatCursorEvent, and formatStop emit expected JSONL lines" {
    var buf: [512]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    const origin: u64 = 1_000_000_000;

    try formatMeta(&fbs, 1920, 1080, 60);
    try formatCursorEvent(&fbs, .{ .kind = .enter, .time_ns = origin + 1_500_000 }, origin, 1920, 1080);
    try formatCursorEvent(&fbs, .{ .kind = .move, .time_ns = origin + 16_000_000, .x = 960, .y = 540 }, origin, 1920, 1080);
    try formatCursorEvent(&fbs, .{ .kind = .hotspot, .time_ns = origin + 17_000_000, .x = 4, .y = 8 }, origin, 1920, 1080);
    try formatCursorEvent(&fbs, .{ .kind = .leave, .time_ns = origin + 50_000_000 }, origin, 1920, 1080);
    try formatStop(&fbs, origin + 100_000_000, origin);

    const expected =
        "{\"kind\":\"meta\",\"version\":1,\"width\":1920,\"height\":1080,\"fps\":60}\n" ++
        "{\"kind\":\"enter\",\"t_ms\":1.500}\n" ++
        "{\"kind\":\"move\",\"t_ms\":16.000,\"x\":0.500000,\"y\":0.500000,\"px\":960,\"py\":540}\n" ++
        "{\"kind\":\"hotspot\",\"t_ms\":17.000,\"hx\":4,\"hy\":8}\n" ++
        "{\"kind\":\"leave\",\"t_ms\":50.000}\n" ++
        "{\"kind\":\"stop\",\"t_ms\":100.000}\n";
    try std.testing.expectEqualStrings(expected, fbs.buffered());
}

test "TelemetryWriter writes buffered JSONL sidecar to file and flushes on finish" {
    const path = "/tmp/wlrec-telemetry-unit-test.jsonl";
    defer _ = linux.unlink(path);

    {
        var writer = try TelemetryWriter.init(std.testing.allocator, path);
        defer writer.deinit();

        const origin: u64 = 5_000_000_000;
        writer.setOriginNs(origin);
        writer.setDimensions(1280, 720, 30);
        writer.setDimensions(1280, 720, 30); // duplicate dimensions should not emit a second meta line
        writer.recordCursor(.{ .kind = .enter, .time_ns = origin + 2_000_000 });
        writer.recordCursor(.{ .kind = .move, .time_ns = origin + 10_000_000, .x = 320, .y = 180 });
        writer.recordCursor(.{ .kind = .move, .time_ns = origin + 11_000_000, .x = 320, .y = 180 }); // duplicate suppressed
        writer.recordCursor(.{ .kind = .hotspot, .time_ns = origin + 12_000_000, .x = 3, .y = 1 });
        writer.recordCursor(.{ .kind = .hotspot, .time_ns = origin + 13_000_000, .x = 3, .y = 1 }); // duplicate suppressed
        writer.recordCursor(.{ .kind = .leave, .time_ns = origin + 15_000_000 });
        writer.recordCursor(.{ .kind = .enter, .time_ns = origin + 18_000_000 });
        writer.recordCursor(.{ .kind = .hotspot, .time_ns = origin + 19_000_000, .x = 3, .y = 1 }); // emitted again after leave
        writer.finish(origin + 25_000_000);

        try std.testing.expect(!writer.write_failed);
        try std.testing.expectEqual(@as(u64, 6), writer.events_written);
    }

    const rfd_rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    try std.testing.expect(linux.errno(rfd_rc) == .SUCCESS);
    const rfd: std.posix.fd_t = @intCast(rfd_rc);
    defer _ = linux.close(rfd);

    var read_buf: [512]u8 = undefined;
    const n = linux.read(rfd, &read_buf, read_buf.len);
    try std.testing.expect(linux.errno(n) == .SUCCESS);
    const content = read_buf[0..n];

    try std.testing.expect(std.mem.indexOf(u8, content, "\"kind\":\"meta\",\"version\":1,\"width\":1280,\"height\":720,\"fps\":30") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"kind\":\"move\",\"t_ms\":10.000,\"x\":0.250000,\"y\":0.250000,\"px\":320,\"py\":180") != null);
    try std.testing.expect(std.mem.indexOf(u8, content, "\"kind\":\"stop\",\"t_ms\":25.000") != null);
}
