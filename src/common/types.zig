const std = @import("std");

/// Visual surface dimensions in pixels.
pub const Dimensions = struct {
    width: u32,
    height: u32,

    pub fn isZero(self: Dimensions) bool {
        return self.width == 0 or self.height == 0;
    }

    pub fn pixelCount(self: Dimensions) u64 {
        return @as(u64, self.width) * @as(u64, self.height);
    }
};

/// Advertised DRM pixel format and format modifier pair.
pub const drm_mod_linear: u64 = 0;
pub const drm_mod_invalid: u64 = 0x00ffffffffffffff;

pub const FormatModifierPair = struct {
    format: u32,
    modifier: u64,
};

/// Non-owning descriptor for a single DMA-BUF memory plane.
pub const DmabufPlane = struct {
    fd: std.posix.fd_t,
    offset: u32,
    pitch: u32,
    modifier: u64,
};

/// Capture source target type.
pub const CaptureSourceType = enum {
    output,
    toplevel,
};

/// Multiplexer sink target type.
pub const MuxSinkType = enum {
    file,
    rtmp,
};

pub const max_audio_sources: usize = 2;

pub const AudioSourceParseError = error{
    InvalidAudioSource,
};

/// Fixed-capacity UTF-8/ASCII string buffer truncating safely on overflow.
pub fn BoundedString(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        buf: [capacity]u8 = @splat(0),
        len: usize = 0,

        pub fn set(self: *Self, src: []const u8) void {
            const n = @min(self.buf.len, src.len);
            @memcpy(self.buf[0..n], src[0..n]);
            self.len = n;
        }

        pub fn setFromCStr(self: *Self, raw: [*c]const u8) void {
            if (raw == null) {
                self.len = 0;
                return;
            }
            self.set(std.mem.span(raw));
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }
    };
}

/// Validate a PulseAudio/PipeWire audio source name (non-empty, no embedded NUL).
pub fn validateAudioSource(spec: []const u8) AudioSourceParseError![]const u8 {
    if (spec.len == 0 or std.mem.indexOfScalar(u8, spec, 0) != null) {
        return AudioSourceParseError.InvalidAudioSource;
    }
    return spec;
}

/// Aggregate recording session metrics returned upon completion.
pub const SessionStats = struct {
    frames_captured: u64 = 0,
    frames_encoded: u64 = 0,
    frames_dropped: u64 = 0,
    bytes_written: u64 = 0,
    duration_ms: u64 = 0,

    pub fn averageFps(self: SessionStats) f64 {
        if (self.duration_ms == 0) return 0.0;
        const dur_s = @as(f64, @floatFromInt(self.duration_ms)) / 1000.0;
        return @as(f64, @floatFromInt(self.frames_encoded)) / dur_s;
    }
};

test "SessionStats averageFps calculation" {
    const stats = SessionStats{
        .frames_captured = 300,
        .frames_encoded = 300,
        .duration_ms = 10_000,
    };
    try std.testing.expectEqual(@as(f64, 30.0), stats.averageFps());
}

test "validateAudioSource accepts explicit source names and rejects empty or NUL" {
    const mon = try validateAudioSource("@DEFAULT_MONITOR@");
    try std.testing.expectEqualStrings("@DEFAULT_MONITOR@", mon);

    const custom = try validateAudioSource("alsa_input.usb-mic.mono-fallback");
    try std.testing.expectEqualStrings("alsa_input.usb-mic.mono-fallback", custom);

    try std.testing.expectError(AudioSourceParseError.InvalidAudioSource, validateAudioSource(""));
    const nul_spec = [_]u8{ 'b', 'a', 'd', 0, 's', 'r', 'c' };
    try std.testing.expectError(AudioSourceParseError.InvalidAudioSource, validateAudioSource(&nul_spec));

    var bs = BoundedString(4){};
    bs.set("abcdef");
    try std.testing.expectEqualStrings("abcd", bs.slice());
    bs.setFromCStr(null);
    try std.testing.expectEqualStrings("", bs.slice());
}
