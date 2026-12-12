const std = @import("std");
const linux = std.os.linux;

pub const EventFdError = error{
    EventFdCreateFailed,
};

/// Non-owning wake signaler referencing an `EventFd` descriptor. Async-signal-safe.
pub const EventSignal = struct {
    fd: std.posix.fd_t = -1,

    pub fn notify(self: EventSignal) void {
        notifyFd(self.fd);
    }

    pub fn notifyFd(fd: std.posix.fd_t) void {
        if (fd < 0) return;
        const inc: u64 = 1;
        _ = linux.write(fd, @ptrCast(&inc), @sizeOf(u64));
    }
};

/// Non-blocking poll check for whether an arbitrary `eventfd` / wake descriptor is readable.
pub fn isFdSignaled(maybe_fd: ?std.posix.fd_t) bool {
    const fd = maybe_fd orelse return false;
    if (fd < 0) return false;
    var pfd = [_]std.posix.pollfd{
        .{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 },
    };
    const ready = std.posix.poll(&pfd, 0) catch return false;
    return ready > 0 and (pfd[0].revents & std.posix.POLL.IN) != 0;
}

/// Exclusive OwningHandle around a non-blocking, close-on-exec Linux `eventfd`.
pub const EventFd = struct {
    fd: std.posix.fd_t,

    pub fn init() EventFdError!EventFd {
        const flags: u32 = linux.EFD.NONBLOCK | linux.EFD.CLOEXEC;
        const rc = linux.eventfd(0, flags);
        if (linux.errno(rc) != .SUCCESS) return EventFdError.EventFdCreateFailed;
        return .{ .fd = @intCast(rc) };
    }

    pub fn signaler(self: *const EventFd) EventSignal {
        return .{ .fd = self.fd };
    }

    pub fn notify(self: *const EventFd) void {
        EventSignal.notifyFd(self.fd);
    }

    pub fn clear(self: *const EventFd) void {
        if (self.fd < 0) return;
        var val: u64 = 0;
        _ = linux.read(self.fd, @ptrCast(&val), @sizeOf(u64));
    }

    pub fn isSignaled(self: *const EventFd) bool {
        return isFdSignaled(self.fd);
    }

    /// Block until signaled or `timeout_ms` elapses (does not clear the counter).
    pub fn poll(self: *const EventFd, timeout_ms: i32) void {
        if (self.fd < 0) return;
        var pfd = [_]std.posix.pollfd{
            .{ .fd = self.fd, .events = std.posix.POLL.IN, .revents = 0 },
        };
        _ = std.posix.poll(&pfd, timeout_ms) catch return;
    }

    /// Block until signaled or `timeout_ms` elapses, draining the counter when woken.
    pub fn wait(self: *const EventFd, timeout_ms: i32) void {
        if (self.fd < 0) return;
        var pfd = [_]std.posix.pollfd{
            .{ .fd = self.fd, .events = std.posix.POLL.IN, .revents = 0 },
        };
        const ready = std.posix.poll(&pfd, timeout_ms) catch return;
        if (ready > 0) self.clear();
    }

    pub fn deinit(self: *EventFd) void {
        if (self.fd >= 0) {
            _ = linux.close(self.fd);
            self.fd = -1;
        }
    }
};

test "EventFd notify, isSignaled, clear, and wait roundtrip" {
    var ev = try EventFd.init();
    defer ev.deinit();

    try std.testing.expect(!ev.isSignaled());
    ev.signaler().notify();
    try std.testing.expect(ev.isSignaled());
    try std.testing.expect(isFdSignaled(ev.fd));

    ev.wait(0);
    try std.testing.expect(!ev.isSignaled());

    ev.notify();
    try std.testing.expect(ev.isSignaled());
    ev.clear();
    try std.testing.expect(!ev.isSignaled());
}
