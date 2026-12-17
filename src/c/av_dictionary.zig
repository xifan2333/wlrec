const std = @import("std");
const c = @import("c");
const common = @import("../common/lib.zig");

pub const AvDictionaryError = common.AvOptionError || error{
    DictSetFailed,
    DictCopyFailed,
    UnknownOption,
};

/// Owning FFmpeg `AVDictionary` handle. Callers pass validated domain options in and never touch
/// the raw C pointer; `deinit()` releases any entries FFmpeg did not consume.
pub const AvDictionary = struct {
    raw: ?*c.AVDictionary = null,

    /// Build an FFmpeg option dictionary from validated `AvOption` pairs.
    pub fn init(opts: []const common.AvOption) AvDictionaryError!AvDictionary {
        var self = AvDictionary{};
        errdefer self.deinit();

        var key_buf: [common.max_option_len + 1]u8 = undefined;
        var val_buf: [common.max_option_len + 1]u8 = undefined;
        for (opts) |opt| {
            const key_z = try copyToZBuf(&key_buf, opt.key);
            const val_z = try copyToZBuf(&val_buf, opt.value);
            if (c.av_dict_set(&self.raw, key_z.ptr, val_z.ptr, 0) < 0) {
                return AvDictionaryError.DictSetFailed;
            }
        }
        return self;
    }

    /// Clone the retained option set, used to apply fresh per-connection copies during reconnects.
    pub fn clone(self: *const AvDictionary) AvDictionaryError!AvDictionary {
        var copy = AvDictionary{};
        if (c.av_dict_copy(&copy.raw, self.raw, 0) < 0) {
            return AvDictionaryError.DictCopyFailed;
        }
        return copy;
    }

    pub fn deinit(self: *AvDictionary) void {
        c.av_dict_free(&self.raw);
    }

    pub fn count(self: *const AvDictionary) c_int {
        return c.av_dict_count(self.raw);
    }

    /// Open a codec, mutating the dictionary as FFmpeg consumes recognized options.
    pub fn openCodec(self: *AvDictionary, ctx: *c.AVCodecContext, codec: *const c.AVCodec) bool {
        return c.avcodec_open2(ctx, codec, &self.raw) >= 0;
    }

    /// Write a container header, mutating the dictionary as FFmpeg consumes recognized options.
    pub fn writeHeader(self: *AvDictionary, ctx: *c.AVFormatContext) bool {
        return c.avformat_write_header(ctx, &self.raw) >= 0;
    }

    /// Verify that FFmpeg consumed every entry. Logs any leftover keys and returns `UnknownOption`.
    pub fn ensureAllConsumed(self: *const AvDictionary, scope: []const u8) AvDictionaryError!void {
        if (self.raw == null) return;
        var entry: ?*c.AVDictionaryEntry = null;
        var found = false;
        while (nextEntry(self.raw, entry)) |next| {
            entry = next;
            found = true;
            std.log.warn("unknown {s} option: {s}={s}", .{
                scope,
                std.mem.span(next.*.key),
                std.mem.span(next.*.value),
            });
        }
        if (found) return AvDictionaryError.UnknownOption;
    }

    /// Validate dictionary keys against an FFmpeg output context (including muxer private options)
    /// before opening an output or starting an asynchronous worker.
    pub fn validateFormat(self: *const AvDictionary, ctx: *c.AVFormatContext) AvDictionaryError!void {
        if (self.raw == null) return;
        var entry: ?*c.AVDictionaryEntry = null;
        while (nextEntry(self.raw, entry)) |next| {
            entry = next;
            if (c.av_opt_find(ctx, next.*.key, null, 0, c.AV_OPT_SEARCH_CHILDREN) == null) {
                std.log.warn("unknown mux option: {s}={s}", .{
                    std.mem.span(next.*.key),
                    std.mem.span(next.*.value),
                });
                return AvDictionaryError.UnknownOption;
            }
        }
    }
};

fn copyToZBuf(buf: *[common.max_option_len + 1]u8, slice: []const u8) common.AvOptionError![:0]const u8 {
    if (slice.len > common.max_option_len) return common.AvOptionError.OptionTooLong;
    @memcpy(buf[0..slice.len], slice);
    buf[slice.len] = 0;
    return buf[0..slice.len :0];
}

fn nextEntry(dict: ?*c.AVDictionary, previous: ?*c.AVDictionaryEntry) ?*c.AVDictionaryEntry {
    return c.av_dict_get(dict, "", previous, c.AV_DICT_IGNORE_SUFFIX);
}

test "AvDictionary populates entries, clones, and ensureAllConsumed detects leftovers" {
    var empty = try AvDictionary.init(&.{});
    defer empty.deinit();
    try std.testing.expectEqual(@as(c_int, 0), empty.count());
    try empty.ensureAllConsumed("video");

    const opts = [_]common.AvOption{
        .{ .key = "profile", .value = "high" },
        .{ .key = "compression_level", .value = "1" },
    };
    var dict = try AvDictionary.init(&opts);
    defer dict.deinit();
    try std.testing.expectEqual(@as(c_int, 2), dict.count());
    var copy = try dict.clone();
    defer copy.deinit();
    try std.testing.expectEqual(@as(c_int, 2), copy.count());
    try std.testing.expectError(AvDictionaryError.UnknownOption, dict.ensureAllConsumed("video"));
}

test "AvDictionary.validateFormat accepts muxer options and rejects unknown keys" {
    var ctx: ?*c.AVFormatContext = null;
    try std.testing.expectEqual(@as(c_int, 0), c.avformat_alloc_output_context2(&ctx, null, "mp4", "/tmp/probe.mp4"));
    try std.testing.expect(ctx != null);
    defer c.avformat_free_context(ctx);

    var valid = try AvDictionary.init(&.{.{ .key = "movflags", .value = "faststart" }});
    defer valid.deinit();
    try valid.validateFormat(ctx.?);

    var invalid = try AvDictionary.init(&.{.{ .key = "wlrec_unknown_mux_opt", .value = "1" }});
    defer invalid.deinit();
    try std.testing.expectError(AvDictionaryError.UnknownOption, invalid.validateFormat(ctx.?));
}
