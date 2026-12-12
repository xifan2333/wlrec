const std = @import("std");
const c = @import("c");

var active_stop_fd: std.atomic.Value(i32) = std.atomic.Value(i32).init(-1);
var stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn handleStopSignal(_: std.posix.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
    const fd = active_stop_fd.load(.acquire);
    if (fd >= 0) {
        const val: u64 = 1;
        _ = c.write(fd, &val, @sizeOf(u64));
    }
}

/// Installs async-signal-safe SIGINT/SIGTERM handlers that wake a Linux eventfd so recording
/// exits its capture loop and flushes container trailers cleanly.
pub const SignalStopGuard = struct {
    fd: std.posix.fd_t,
    prev_int: std.posix.Sigaction,
    prev_term: std.posix.Sigaction,

    pub fn init() error{SignalSetupFailed}!SignalStopGuard {
        const fd = c.eventfd(0, c.EFD_NONBLOCK | c.EFD_CLOEXEC);
        if (fd < 0) return error.SignalSetupFailed;

        stop_requested.store(false, .release);
        active_stop_fd.store(fd, .release);

        const act = std.posix.Sigaction{
            .handler = .{ .handler = handleStopSignal },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        var prev_int: std.posix.Sigaction = undefined;
        var prev_term: std.posix.Sigaction = undefined;
        std.posix.sigaction(.INT, &act, &prev_int);
        std.posix.sigaction(.TERM, &act, &prev_term);

        return .{
            .fd = fd,
            .prev_int = prev_int,
            .prev_term = prev_term,
        };
    }

    pub fn deinit(self: *SignalStopGuard) void {
        std.posix.sigaction(.INT, &self.prev_int, null);
        std.posix.sigaction(.TERM, &self.prev_term, null);
        active_stop_fd.store(-1, .release);
        _ = c.close(self.fd);
        self.fd = -1;
    }
};

test "SignalStopGuard translates SIGINT into readable eventfd without killing process" {
    var guard = try SignalStopGuard.init();
    defer guard.deinit();

    try std.testing.expect(!stop_requested.load(.acquire));
    try std.posix.kill(c.getpid(), .INT);
    try std.testing.expect(stop_requested.load(.acquire));

    var pfd = [_]std.posix.pollfd{
        .{ .fd = guard.fd, .events = std.posix.POLL.IN, .revents = 0 },
    };
    const ready = try std.posix.poll(&pfd, 0);
    try std.testing.expectEqual(@as(usize, 1), ready);
    try std.testing.expect((pfd[0].revents & std.posix.POLL.IN) != 0);
}
