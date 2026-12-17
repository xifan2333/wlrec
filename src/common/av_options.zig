const std = @import("std");

/// Maximum number of passthrough options accepted per FFmpeg option group.
pub const max_av_options: usize = 32;
/// Maximum byte length (excluding NUL) for a single FFmpeg option key or value.
pub const max_option_len: usize = 255;

pub const AvOption = struct {
    key: []const u8,
    value: []const u8,
};

pub const AvOptionError = error{
    InvalidOptionFormat,
    OptionTooLong,
};

/// Parse a `key=value` FFmpeg option string; rejects missing `=`, empty keys, NUL bytes, or overly long fields.
pub fn parseAvOption(raw: []const u8) AvOptionError!AvOption {
    const eq = std.mem.indexOfScalar(u8, raw, '=') orelse return AvOptionError.InvalidOptionFormat;
    const key = raw[0..eq];
    const value = raw[eq + 1 ..];
    if (key.len == 0) return AvOptionError.InvalidOptionFormat;
    if (std.mem.indexOfScalar(u8, key, 0) != null or std.mem.indexOfScalar(u8, value, 0) != null) {
        return AvOptionError.InvalidOptionFormat;
    }
    if (key.len > max_option_len or value.len > max_option_len) return AvOptionError.OptionTooLong;
    return .{ .key = key, .value = value };
}

test "parseAvOption accepts valid key=value pairs and rejects malformed input" {
    const simple = try parseAvOption("profile=high");
    try std.testing.expectEqualStrings("profile", simple.key);
    try std.testing.expectEqualStrings("high", simple.value);

    const with_eq = try parseAvOption("x264-params=keyint=60:scenecut=0");
    try std.testing.expectEqualStrings("x264-params", with_eq.key);
    try std.testing.expectEqualStrings("keyint=60:scenecut=0", with_eq.value);

    const empty_val = try parseAvOption("movflags=");
    try std.testing.expectEqualStrings("movflags", empty_val.key);
    try std.testing.expectEqualStrings("", empty_val.value);

    try std.testing.expectError(AvOptionError.InvalidOptionFormat, parseAvOption("profile"));
    try std.testing.expectError(AvOptionError.InvalidOptionFormat, parseAvOption("=high"));
    try std.testing.expectError(AvOptionError.InvalidOptionFormat, parseAvOption("a\x00b=1"));
    try std.testing.expectError(AvOptionError.InvalidOptionFormat, parseAvOption("a=1\x002"));

    var long_buf: [max_option_len + 3]u8 = @splat('a');
    long_buf[0] = 'k';
    long_buf[1] = '=';
    try std.testing.expectError(AvOptionError.OptionTooLong, parseAvOption(&long_buf));
}
