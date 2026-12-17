const std = @import("std");
const c = @import("c");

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
    DictSetFailed,
    UnknownOption,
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

fn copyToZBuf(buf: *[max_option_len + 1]u8, slice: []const u8) AvOptionError![:0]const u8 {
    if (slice.len > max_option_len) return AvOptionError.OptionTooLong;
    @memcpy(buf[0..slice.len], slice);
    buf[slice.len] = 0;
    return buf[0..slice.len :0];
}

/// Build an FFmpeg `AVDictionary` from validated `AvOption` pairs. Caller owns the returned dictionary
/// and must free it with `c.av_dict_free(&dict)`.
pub fn buildAvDictionary(opts: []const AvOption) AvOptionError!?*c.AVDictionary {
    var dict: ?*c.AVDictionary = null;
    errdefer c.av_dict_free(&dict);

    var key_buf: [max_option_len + 1]u8 = undefined;
    var val_buf: [max_option_len + 1]u8 = undefined;
    for (opts) |opt| {
        const key_z = try copyToZBuf(&key_buf, opt.key);
        const val_z = try copyToZBuf(&val_buf, opt.value);
        if (c.av_dict_set(&dict, key_z.ptr, val_z.ptr, 0) < 0) {
            return AvOptionError.DictSetFailed;
        }
    }
    return dict;
}

/// Verify that FFmpeg consumed every entry in `dict`. Logs any leftover keys and returns `UnknownOption`.
pub fn ensureAllConsumed(dict: ?*c.AVDictionary, scope: []const u8) AvOptionError!void {
    if (dict == null) return;
    var entry: ?*c.AVDictionaryEntry = null;
    var found = false;
    while (c.av_dict_get(dict, "", entry, c.AV_DICT_IGNORE_SUFFIX)) |next| {
        entry = next;
        found = true;
        std.log.warn("unknown {s} option: {s}={s}", .{
            scope,
            std.mem.span(next.*.key),
            std.mem.span(next.*.value),
        });
    }
    if (found) return AvOptionError.UnknownOption;
}

/// Validate dictionary keys against an FFmpeg output context (including muxer private options)
/// before opening an output or starting an asynchronous worker.
pub fn validateFormatOptions(ctx: *c.AVFormatContext, dict: ?*c.AVDictionary) AvOptionError!void {
    if (dict == null) return;
    var entry: ?*c.AVDictionaryEntry = null;
    while (c.av_dict_get(dict, "", entry, c.AV_DICT_IGNORE_SUFFIX)) |next| {
        entry = next;
        if (c.av_opt_find(ctx, next.*.key, null, 0, c.AV_OPT_SEARCH_CHILDREN) == null) {
            std.log.warn("unknown mux option: {s}={s}", .{
                std.mem.span(next.*.key),
                std.mem.span(next.*.value),
            });
            return AvOptionError.UnknownOption;
        }
    }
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

test "buildAvDictionary populates entries and ensureAllConsumed detects leftovers" {
    var empty = try buildAvDictionary(&.{});
    defer c.av_dict_free(&empty);
    try std.testing.expect(empty == null);
    try ensureAllConsumed(empty, "video");

    const opts = [_]AvOption{
        .{ .key = "profile", .value = "high" },
        .{ .key = "compression_level", .value = "1" },
    };
    var dict = try buildAvDictionary(&opts);
    defer c.av_dict_free(&dict);
    try std.testing.expectEqual(@as(c_int, 2), c.av_dict_count(dict));
    try std.testing.expectError(AvOptionError.UnknownOption, ensureAllConsumed(dict, "video"));
}

test "validateFormatOptions accepts muxer options and rejects unknown keys" {
    var ctx: ?*c.AVFormatContext = null;
    try std.testing.expectEqual(@as(c_int, 0), c.avformat_alloc_output_context2(&ctx, null, "mp4", "/tmp/probe.mp4"));
    try std.testing.expect(ctx != null);
    defer c.avformat_free_context(ctx);

    var valid = try buildAvDictionary(&.{.{ .key = "movflags", .value = "faststart" }});
    defer c.av_dict_free(&valid);
    try validateFormatOptions(ctx.?, valid);

    var invalid = try buildAvDictionary(&.{.{ .key = "wlrec_unknown_mux_opt", .value = "1" }});
    defer c.av_dict_free(&invalid);
    try std.testing.expectError(AvOptionError.UnknownOption, validateFormatOptions(ctx.?, invalid));
}
