const std = @import("std");
const common = @import("../common/lib.zig");

var active_stop_fd: std.atomic.Value(i32) = std.atomic.Value(i32).init(-1);
var stop_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn handleStopSignal(_: std.posix.SIG) callconv(.c) void {
    stop_requested.store(true, .release);
    common.EventSignal.notifyFd(active_stop_fd.load(.acquire));
}

/// Installs async-signal-safe SIGINT/SIGTERM handlers that wake a Linux eventfd so recording
/// exits its capture loop and flushes container trailers cleanly.
pub const SignalStopGuard = struct {
    wake: common.EventFd,
    fd: std.posix.fd_t,
    prev_int: std.posix.Sigaction,
    prev_term: std.posix.Sigaction,

    pub fn init() error{SignalSetupFailed}!SignalStopGuard {
        const wake = common.EventFd.init() catch return error.SignalSetupFailed;

        stop_requested.store(false, .release);
        active_stop_fd.store(wake.fd, .release);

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
            .wake = wake,
            .fd = wake.fd,
            .prev_int = prev_int,
            .prev_term = prev_term,
        };
    }

    pub fn deinit(self: *SignalStopGuard) void {
        std.posix.sigaction(.INT, &self.prev_int, null);
        std.posix.sigaction(.TERM, &self.prev_term, null);
        active_stop_fd.store(-1, .release);
        self.wake.deinit();
        self.fd = -1;
    }
};

test "SignalStopGuard translates SIGINT into readable eventfd without killing process" {
    var guard = try SignalStopGuard.init();
    defer guard.deinit();

    try std.testing.expect(!stop_requested.load(.acquire));
    try std.posix.kill(std.os.linux.getpid(), .INT);
    try std.testing.expect(stop_requested.load(.acquire));
    try std.testing.expect(guard.wake.isSignaled());
}
