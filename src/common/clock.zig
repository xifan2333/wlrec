const std = @import("std");

/// Nanoseconds on the monotonic clock. Never returns 0, so callers can keep 0 as "unset".
pub fn monotonicNs() u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 1;
    const sec: u64 = @intCast(@max(@as(isize, 0), ts.sec));
    const nsec: u64 = @intCast(@max(@as(isize, 0), ts.nsec));
    return @max(@as(u64, 1), sec * std.time.ns_per_s + nsec);
}

/// Milliseconds on the monotonic clock.
pub fn monotonicMs() u64 {
    return monotonicNs() / std.time.ns_per_ms;
}

test "monotonic clock never goes backwards and both units agree" {
    const ns_a = monotonicNs();
    const ms = monotonicMs();
    const ns_b = monotonicNs();
    try std.testing.expect(ns_a > 0);
    try std.testing.expect(ns_b >= ns_a);
    try std.testing.expect(ms >= ns_a / std.time.ns_per_ms);
    try std.testing.expect(ms <= ns_b / std.time.ns_per_ms);
}
