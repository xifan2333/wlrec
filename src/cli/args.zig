const std = @import("std");
const common = @import("../common/lib.zig");
const capture = @import("../capture/lib.zig");
const audio = @import("../audio/lib.zig");
const camera = @import("../camera/lib.zig");

pub const Subcommand = enum {
    doctor,
    record,
    audio_list,
    camera_list,
    source_list,
    help,
    version,
};

/// Upper bound on --output targets. Set at build time with `zig build -Dmax-outputs=N` (default 16).
pub const max_output_targets: usize = @import("build_options").max_outputs;
/// Upper bound for `--keyint`; anything longer than this is a typo, not a stream cadence.
pub const max_keyint_secs: u32 = 60;
const default_outputs = [_][]const u8{"output.h264"};

pub const RecordOptions = struct {
    output_paths: [max_output_targets][]const u8 = @splat(""),
    output_count: usize = 0,
    source: capture.CaptureTarget = .default_output,
    fps: u32 = 60,
    qp: u8 = 23,
    qp_explicit: bool = false,
    bitrate: ?u32 = null,
    audio_sources: [common.max_audio_sources][]const u8 = @splat(""),
    audio_source_count: usize = 0,
    audio_bitrate: u32 = audio.default_bitrate_bps,
    keyint_secs: u32 = 0,
    cfr: bool = false,
    duration_secs: u64 = 0,
    paint_cursors: bool = true,
    track_path: ?[]const u8 = null,
    camera_device: ?[]const u8 = null,
    camera_output: ?[]const u8 = null,
    video_opts: [common.max_av_options]common.AvOption = @splat(.{ .key = "", .value = "" }),
    video_opt_count: usize = 0,
    audio_opts: [common.max_av_options]common.AvOption = @splat(.{ .key = "", .value = "" }),
    audio_opt_count: usize = 0,
    mux_opts: [common.max_av_options]common.AvOption = @splat(.{ .key = "", .value = "" }),
    mux_opt_count: usize = 0,

    pub fn outputs(self: *const RecordOptions) []const []const u8 {
        if (self.output_count == 0) return &default_outputs;
        return self.output_paths[0..self.output_count];
    }

    pub fn audioSources(self: *const RecordOptions) []const []const u8 {
        return self.audio_sources[0..self.audio_source_count];
    }

    pub fn videoOpts(self: *const RecordOptions) []const common.AvOption {
        return self.video_opts[0..self.video_opt_count];
    }

    pub fn audioOpts(self: *const RecordOptions) []const common.AvOption {
        return self.audio_opts[0..self.audio_opt_count];
    }

    pub fn muxOpts(self: *const RecordOptions) []const common.AvOption {
        return self.mux_opts[0..self.mux_opt_count];
    }

    pub fn cameraTrack(self: *const RecordOptions) ?camera.CameraTrackSpec {
        const dev = self.camera_device orelse return null;
        const out = self.camera_output orelse return null;
        return .{ .device = dev, .output = out };
    }
};

pub const ListOptions = struct {
    json: bool = false,
};

pub const CliOptions = struct {
    subcommand: Subcommand = .help,
    record: RecordOptions = .{},
    list: ListOptions = .{},
};

pub const CliError = error{
    UnknownSubcommand,
    UnknownOption,
    MissingOptionValue,
    InvalidNumber,
    InvalidAudioSource,
    InvalidCaptureSource,
    IncompleteCameraOptions,
    TooManyAudioSources,
    TooManyOutputs,
    TooManyAvOptions,
} || common.AvOptionError;

const FlagHandler = *const fn (*RecordOptions, []const u8) CliError!void;

fn setOutput(opts: *RecordOptions, val: []const u8) CliError!void {
    if (opts.output_count >= max_output_targets) return error.TooManyOutputs;
    opts.output_paths[opts.output_count] = val;
    opts.output_count += 1;
}

fn setSource(opts: *RecordOptions, val: []const u8) CliError!void {
    if (std.mem.startsWith(u8, val, "output:")) {
        const name = val["output:".len..];
        if (name.len == 0) return error.InvalidCaptureSource;
        opts.source = .{ .output = name };
        return;
    }
    if (std.mem.startsWith(u8, val, "window:")) {
        const id = val["window:".len..];
        if (id.len == 0) return error.InvalidCaptureSource;
        opts.source = .{ .window = id };
        return;
    }
    return error.InvalidCaptureSource;
}

fn setQp(opts: *RecordOptions, val: []const u8) CliError!void {
    opts.qp = std.fmt.parseInt(u8, val, 10) catch return error.InvalidNumber;
    opts.qp_explicit = true;
    opts.bitrate = null;
}

fn setBitrate(opts: *RecordOptions, val: []const u8) CliError!void {
    const br = std.fmt.parseInt(u32, val, 10) catch return error.InvalidNumber;
    if (br == 0) return error.InvalidNumber;
    opts.bitrate = br;
}

fn setKeyint(opts: *RecordOptions, val: []const u8) CliError!void {
    const secs = std.fmt.parseInt(u32, val, 10) catch return error.InvalidNumber;
    if (secs == 0 or secs > max_keyint_secs) return error.InvalidNumber;
    opts.keyint_secs = secs;
}

fn setFps(opts: *RecordOptions, val: []const u8) CliError!void {
    opts.fps = std.fmt.parseInt(u32, val, 10) catch return error.InvalidNumber;
}

fn setDuration(opts: *RecordOptions, val: []const u8) CliError!void {
    opts.duration_secs = std.fmt.parseInt(u64, val, 10) catch return error.InvalidNumber;
}

fn setTrack(opts: *RecordOptions, val: []const u8) CliError!void {
    if (val.len == 0) return error.MissingOptionValue;
    opts.track_path = val;
}

fn setCamera(opts: *RecordOptions, val: []const u8) CliError!void {
    if (val.len == 0) return error.MissingOptionValue;
    opts.camera_device = val;
}

fn setCameraOutput(opts: *RecordOptions, val: []const u8) CliError!void {
    if (val.len == 0) return error.MissingOptionValue;
    opts.camera_output = val;
}

fn setAudio(opts: *RecordOptions, val: []const u8) CliError!void {
    const valid = common.validateAudioSource(val) catch return error.InvalidAudioSource;
    if (opts.audio_source_count >= common.max_audio_sources) return error.TooManyAudioSources;
    opts.audio_sources[opts.audio_source_count] = valid;
    opts.audio_source_count += 1;
}

fn appendAvOption(storage: []common.AvOption, count: *usize, val: []const u8) CliError!void {
    const parsed = try common.parseAvOption(val);
    if (count.* >= storage.len) return error.TooManyAvOptions;
    storage[count.*] = parsed;
    count.* += 1;
}

fn setVideoOpt(opts: *RecordOptions, val: []const u8) CliError!void {
    return appendAvOption(&opts.video_opts, &opts.video_opt_count, val);
}

fn setAudioOpt(opts: *RecordOptions, val: []const u8) CliError!void {
    return appendAvOption(&opts.audio_opts, &opts.audio_opt_count, val);
}

fn setMuxOpt(opts: *RecordOptions, val: []const u8) CliError!void {
    return appendAvOption(&opts.mux_opts, &opts.mux_opt_count, val);
}

fn setAudioBitrate(opts: *RecordOptions, val: []const u8) CliError!void {
    const abr = std.fmt.parseInt(u32, val, 10) catch return error.InvalidNumber;
    if (abr < audio.encoder.min_bitrate_bps or abr > audio.encoder.max_bitrate_bps) {
        return error.InvalidNumber;
    }
    opts.audio_bitrate = abr;
}

const flag_map = std.StaticStringMap(FlagHandler).initComptime(.{
    .{ "-o", setOutput },
    .{ "--output", setOutput },
    .{ "--source", setSource },
    .{ "-q", setQp },
    .{ "--qp", setQp },
    .{ "-b", setBitrate },
    .{ "--bitrate", setBitrate },
    .{ "-f", setFps },
    .{ "--fps", setFps },
    .{ "--duration", setDuration },
    .{ "--track", setTrack },
    .{ "--camera", setCamera },
    .{ "--camera-output", setCameraOutput },
    .{ "--audio", setAudio },
    .{ "--audio-bitrate", setAudioBitrate },
    .{ "--video-opt", setVideoOpt },
    .{ "--audio-opt", setAudioOpt },
    .{ "--mux-opt", setMuxOpt },
    .{ "--keyint", setKeyint },
});

const SplitArg = struct {
    flag: []const u8,
    inline_val: ?[]const u8,
};

fn splitFlagValue(arg: []const u8) SplitArg {
    if (std.mem.startsWith(u8, arg, "--")) {
        if (std.mem.indexOfScalar(u8, arg, '=')) |eq| {
            return .{ .flag = arg[0..eq], .inline_val = arg[eq + 1 ..] };
        }
    }
    return .{ .flag = arg, .inline_val = null };
}

fn isHelpFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help");
}

fn consumeFlagValue(part: SplitArg, args: []const []const u8, index: *usize) CliError![]const u8 {
    if (part.inline_val) |val| {
        if (val.len == 0) return error.MissingOptionValue;
        index.* += 1;
        return val;
    }
    if (index.* + 1 >= args.len) return error.MissingOptionValue;
    const val = args[index.* + 1];
    index.* += 2;
    return val;
}

fn parseRecordFlag(opts: *RecordOptions, flag: []const u8, val: []const u8) !void {
    const handler = flag_map.get(flag) orelse return error.UnknownOption;
    try handler(opts, val);
}

fn parseRecordArgs(opts: *RecordOptions, args: []const []const u8) !bool {
    var i: usize = 0;
    while (i < args.len) {
        if (isHelpFlag(args[i])) return true;
        if (std.mem.eql(u8, args[i], "--no-cursor")) {
            opts.paint_cursors = false;
            i += 1;
            continue;
        }
        if (std.mem.eql(u8, args[i], "--cfr")) {
            opts.cfr = true;
            i += 1;
            continue;
        }
        const part = splitFlagValue(args[i]);
        const val = try consumeFlagValue(part, args, &i);
        try parseRecordFlag(opts, part.flag, val);
    }
    return false;
}

fn parseListArgs(opts: *ListOptions, args: []const []const u8) !bool {
    for (args) |arg| {
        if (isHelpFlag(arg)) return true;
        if (std.mem.eql(u8, arg, "--json")) {
            opts.json = true;
        } else {
            return error.UnknownOption;
        }
    }
    return false;
}

fn parseListResourceCommand(subcmd: Subcommand, rest: []const []const u8) !CliOptions {
    if (rest.len == 0 or isHelpFlag(rest[0])) return CliOptions{ .subcommand = .help };
    if (!std.mem.eql(u8, rest[0], "list")) return error.UnknownSubcommand;
    var opts = CliOptions{ .subcommand = subcmd };
    if (rest.len > 1 and try parseListArgs(&opts.list, rest[1..])) {
        return CliOptions{ .subcommand = .help };
    }
    return opts;
}

fn parseDoctorCommand(rest: []const []const u8) !CliOptions {
    var opts = CliOptions{ .subcommand = .doctor };
    if (rest.len > 0 and try parseListArgs(&opts.list, rest)) {
        return CliOptions{ .subcommand = .help };
    }
    return opts;
}

fn parseRecordCommand(rest: []const []const u8) !CliOptions {
    var opts = CliOptions{ .subcommand = .record };
    if (rest.len > 0 and try parseRecordArgs(&opts.record, rest)) {
        return CliOptions{ .subcommand = .help };
    }
    if ((opts.record.camera_device != null) != (opts.record.camera_output != null)) {
        return error.IncompleteCameraOptions;
    }
    return opts;
}

const CommandHandler = *const fn ([]const []const u8) CliError!CliOptions;

fn parseHelpCommand(_: []const []const u8) CliError!CliOptions {
    return .{ .subcommand = .help };
}

fn parseVersionCommand(_: []const []const u8) CliError!CliOptions {
    return .{ .subcommand = .version };
}

fn parseAudioCommand(rest: []const []const u8) CliError!CliOptions {
    return parseListResourceCommand(.audio_list, rest);
}

fn parseCameraCommand(rest: []const []const u8) CliError!CliOptions {
    return parseListResourceCommand(.camera_list, rest);
}

fn parseSourceCommand(rest: []const []const u8) CliError!CliOptions {
    return parseListResourceCommand(.source_list, rest);
}

const command_map = std.StaticStringMap(CommandHandler).initComptime(.{
    .{ "-h", parseHelpCommand },
    .{ "--help", parseHelpCommand },
    .{ "help", parseHelpCommand },
    .{ "-v", parseVersionCommand },
    .{ "--version", parseVersionCommand },
    .{ "version", parseVersionCommand },
    .{ "doctor", parseDoctorCommand },
    .{ "audio", parseAudioCommand },
    .{ "camera", parseCameraCommand },
    .{ "source", parseSourceCommand },
    .{ "record", parseRecordCommand },
});

pub fn parseFromSlice(args: []const []const u8) !CliOptions {
    if (args.len <= 1) return CliOptions{ .subcommand = .help };
    const handler = command_map.get(args[1]) orelse return error.UnknownSubcommand;
    return handler(args[2..]);
}

pub fn printUsage(writer: anytype) !void {
    try writer.writeAll(
        \\wlrec - Zero-copy Wayland screen recording & streaming engine
        \\
        \\Usage:
        \\  wlrec <subcommand> [options]
        \\
        \\Subcommands:
        \\  doctor              Inspect Wayland, VAAPI, and audio environment
        \\  record              Record screen using Wayland copy capture & VAAPI
        \\  source list         List available Wayland capture sources
        \\  audio list          List available PulseAudio/PipeWire audio sources
        \\  camera list         List available V4L2 camera devices
        \\  help, -h, --help    Show this help message
        \\  version, -v         Show version information
        \\
        \\Doctor / List Options:
        \\  --json                 Emit machine-readable JSON output
        \\
        \\Record Options:
        \\  -o, --output <path>    Output file (.mp4/.mkv/.flv/.h264) or rtmp:// URL; repeatable (default: output.h264)
        \\  --source <spec>        Capture source: output:<name> or window:<id> (see `wlrec source list`)
        \\  -f, --fps <num>        Capture framerate (default: 60)
        \\  -q, --qp <num>          H.264 CQP quantization parameter (default: 23; forces CQP even with rtmp targets)
        \\  -b, --bitrate <num>     Target VBR bitrate in bps (overrides --qp)
        \\  --audio <source>        PulseAudio/PipeWire audio source name; repeatable up to 2 (omit for no audio)
        \\  --audio-bitrate <bps>   Audio AAC bitrate in bps, 32000-512000 (default: 128000)
        \\  --video-opt <k=v>       FFmpeg video encoder option; repeatable (overrides defaults, rejects unknown keys)
        \\  --audio-opt <k=v>       FFmpeg audio encoder option; repeatable (overrides defaults, rejects unknown keys)
        \\  --mux-opt <k=v>         FFmpeg muxer/container header option; repeatable (kept across RTMP reconnects)
        \\  --keyint <seconds>      H.264 keyframe interval in seconds; gop_size = fps * seconds (default: encoder)
        \\  --cfr                   Emit a constant-frame-rate stream, repeating the last frame on idle screens
        \\  --camera <device>       V4L2 camera device path (see `wlrec camera list`; requires --camera-output)
        \\  --camera-output <path>  Independent synced webcam output file (.mp4/.mkv/.flv/.h264; requires --camera)
        \\  --duration <seconds>    Recording duration limit in seconds (0 = unlimited)
        \\  --no-cursor             Omit cursor from captured video frames (default: paint cursor)
        \\  --track <path>          Write protocol-native cursor trajectory JSONL sidecar
        \\
    );
}

test "parseFromSlice help and version" {
    const help_args = [_][]const u8{ "wlrec", "--help" };
    const help_opts = try parseFromSlice(&help_args);
    try std.testing.expectEqual(Subcommand.help, help_opts.subcommand);

    const ver_args = [_][]const u8{ "wlrec", "-v" };
    const ver_opts = try parseFromSlice(&ver_args);
    try std.testing.expectEqual(Subcommand.version, ver_opts.subcommand);

    const empty_args = [_][]const u8{"wlrec"};
    const default_opts = try parseFromSlice(&empty_args);
    try std.testing.expectEqual(Subcommand.help, default_opts.subcommand);
}

test "parseFromSlice doctor" {
    const doctor_args = [_][]const u8{ "wlrec", "doctor" };
    const opts = try parseFromSlice(&doctor_args);
    try std.testing.expectEqual(Subcommand.doctor, opts.subcommand);
}

test "parseFromSlice record defaults and options" {
    const rec_default = [_][]const u8{ "wlrec", "record" };
    const d_opts = try parseFromSlice(&rec_default);
    try std.testing.expectEqual(Subcommand.record, d_opts.subcommand);
    try std.testing.expectEqual(@as(usize, 1), d_opts.record.outputs().len);
    try std.testing.expectEqualStrings("output.h264", d_opts.record.outputs()[0]);
    try std.testing.expectEqual(@as(u32, 60), d_opts.record.fps);
    try std.testing.expectEqual(@as(u8, 23), d_opts.record.qp);
    try std.testing.expectEqual(false, d_opts.record.qp_explicit);
    try std.testing.expectEqual(@as(?u32, null), d_opts.record.bitrate);

    const rec_custom = [_][]const u8{
        "wlrec",      "record",
        "-o",         "rec.h264",
        "-f",         "30",
        "-q",         "18",
        "-b",         "8000000",
        "--duration", "10",
        "--keyint",   "2",
        "--cfr",
    };
    const c_opts = try parseFromSlice(&rec_custom);
    try std.testing.expectEqual(Subcommand.record, c_opts.subcommand);
    try std.testing.expectEqual(@as(usize, 1), c_opts.record.outputs().len);
    try std.testing.expectEqualStrings("rec.h264", c_opts.record.outputs()[0]);
    try std.testing.expectEqual(@as(u32, 30), c_opts.record.fps);
    try std.testing.expectEqual(@as(u8, 18), c_opts.record.qp);
    try std.testing.expectEqual(@as(?u32, 8_000_000), c_opts.record.bitrate);
    try std.testing.expectEqual(@as(u64, 10), c_opts.record.duration_secs);
    try std.testing.expectEqual(@as(u32, 2), c_opts.record.keyint_secs);
    try std.testing.expect(c_opts.record.cfr);

    const rec_multi = [_][]const u8{
        "wlrec",    "record",
        "-o",       "archive.mp4",
        "--output", "rtmp://live.a.test/app/key1",
        "-o",       "rtmp://live.b.test/app/key2",
    };
    const m_opts = try parseFromSlice(&rec_multi);
    try std.testing.expectEqual(@as(usize, 3), m_opts.record.outputs().len);
    try std.testing.expectEqualStrings("archive.mp4", m_opts.record.outputs()[0]);
    try std.testing.expectEqualStrings("rtmp://live.a.test/app/key1", m_opts.record.outputs()[1]);
    try std.testing.expectEqualStrings("rtmp://live.b.test/app/key2", m_opts.record.outputs()[2]);

    const cqp_override = [_][]const u8{ "wlrec", "record", "-b", "8000000", "-q", "20" };
    const q_opts = try parseFromSlice(&cqp_override);
    try std.testing.expectEqual(@as(?u32, null), q_opts.record.bitrate);
    try std.testing.expectEqual(@as(u8, 20), q_opts.record.qp);
    try std.testing.expectEqual(true, q_opts.record.qp_explicit);
}

test "parseFromSlice error handling" {
    const bad_subcmd = [_][]const u8{ "wlrec", "invalid" };
    try std.testing.expectError(error.UnknownSubcommand, parseFromSlice(&bad_subcmd));

    const bad_opt = [_][]const u8{ "wlrec", "record", "--invalid", "foo" };
    try std.testing.expectError(error.UnknownOption, parseFromSlice(&bad_opt));

    const missing_val = [_][]const u8{ "wlrec", "record", "-o" };
    try std.testing.expectError(error.MissingOptionValue, parseFromSlice(&missing_val));

    const bad_num = [_][]const u8{ "wlrec", "record", "-f", "not_a_number" };
    try std.testing.expectError(error.InvalidNumber, parseFromSlice(&bad_num));

    const zero_bitrate = [_][]const u8{ "wlrec", "record", "-b", "0" };
    try std.testing.expectError(error.InvalidNumber, parseFromSlice(&zero_bitrate));

    const bad_audio = [_][]const u8{ "wlrec", "record", "--audio", "" };
    try std.testing.expectError(error.InvalidAudioSource, parseFromSlice(&bad_audio));

    const bad_abr = [_][]const u8{ "wlrec", "record", "--audio-bitrate", "8000" };
    try std.testing.expectError(error.InvalidNumber, parseFromSlice(&bad_abr));

    const zero_keyint = [_][]const u8{ "wlrec", "record", "--keyint", "0" };
    try std.testing.expectError(error.InvalidNumber, parseFromSlice(&zero_keyint));

    const huge_keyint = [_][]const u8{ "wlrec", "record", "--keyint", "61" };
    try std.testing.expectError(error.InvalidNumber, parseFromSlice(&huge_keyint));

    var overflow_args: [2 + (max_output_targets + 1) * 2][]const u8 = undefined;
    overflow_args[0] = "wlrec";
    overflow_args[1] = "record";
    for (0..max_output_targets + 1) |i| {
        overflow_args[2 + i * 2] = "-o";
        overflow_args[2 + i * 2 + 1] = "out.mp4";
    }
    try std.testing.expectError(error.TooManyOutputs, parseFromSlice(&overflow_args));
}

test "parseFromSlice audio options" {
    const rec_audio = [_][]const u8{
        "wlrec",           "record",
        "-o",              "out.mp4",
        "--audio",         "@DEFAULT_MONITOR@",
        "--audio",         "@DEFAULT_SOURCE@",
        "--audio-bitrate", "192000",
    };
    const opts = try parseFromSlice(&rec_audio);
    try std.testing.expectEqual(@as(usize, 2), opts.record.audioSources().len);
    try std.testing.expectEqualStrings("@DEFAULT_MONITOR@", opts.record.audioSources()[0]);
    try std.testing.expectEqualStrings("@DEFAULT_SOURCE@", opts.record.audioSources()[1]);
    try std.testing.expectEqual(@as(u32, 192_000), opts.record.audio_bitrate);

    const too_many = [_][]const u8{
        "wlrec",   "record",
        "--audio", "src1",
        "--audio", "src2",
        "--audio", "src3",
    };
    try std.testing.expectError(error.TooManyAudioSources, parseFromSlice(&too_many));
}

test "parseFromSlice collects repeatable FFmpeg passthrough options" {
    const passthrough_args = [_][]const u8{
        "wlrec",                                        "record",
        "--video-opt",                                  "rc_mode=cbr",
        "--video-opt=x264-params=keyint=60:scenecut=0", "--audio-opt",
        "aac_coder=fast",                               "--mux-opt=movflags=faststart",
        "--mux-opt",                                    "flvflags=no_duration_filesize",
    };
    const opts = try parseFromSlice(&passthrough_args);
    try std.testing.expectEqual(@as(usize, 2), opts.record.videoOpts().len);
    try std.testing.expectEqualStrings("rc_mode", opts.record.videoOpts()[0].key);
    try std.testing.expectEqualStrings("cbr", opts.record.videoOpts()[0].value);
    try std.testing.expectEqualStrings("x264-params", opts.record.videoOpts()[1].key);
    try std.testing.expectEqualStrings("keyint=60:scenecut=0", opts.record.videoOpts()[1].value);
    try std.testing.expectEqual(@as(usize, 1), opts.record.audioOpts().len);
    try std.testing.expectEqualStrings("aac_coder", opts.record.audioOpts()[0].key);
    try std.testing.expectEqualStrings("fast", opts.record.audioOpts()[0].value);
    try std.testing.expectEqual(@as(usize, 2), opts.record.muxOpts().len);
    try std.testing.expectEqualStrings("movflags", opts.record.muxOpts()[0].key);
    try std.testing.expectEqualStrings("faststart", opts.record.muxOpts()[0].value);
    try std.testing.expectEqualStrings("flvflags", opts.record.muxOpts()[1].key);
    try std.testing.expectEqualStrings("no_duration_filesize", opts.record.muxOpts()[1].value);

    const bad_format_args = [_][]const u8{ "wlrec", "record", "--video-opt", "profile" };
    try std.testing.expectError(common.AvOptionError.InvalidOptionFormat, parseFromSlice(&bad_format_args));

    const empty_key_args = [_][]const u8{ "wlrec", "record", "--audio-opt", "=fast" };
    try std.testing.expectError(common.AvOptionError.InvalidOptionFormat, parseFromSlice(&empty_key_args));

    const empty_inline_args = [_][]const u8{ "wlrec", "record", "--mux-opt=" };
    try std.testing.expectError(error.MissingOptionValue, parseFromSlice(&empty_inline_args));

    var too_many_args: [2 + (common.max_av_options + 1) * 2][]const u8 = undefined;
    too_many_args[0] = "wlrec";
    too_many_args[1] = "record";
    for (0..common.max_av_options + 1) |i| {
        too_many_args[2 + i * 2] = "--video-opt";
        too_many_args[2 + i * 2 + 1] = "aq_mode=1";
    }
    try std.testing.expectError(error.TooManyAvOptions, parseFromSlice(&too_many_args));
}

test "parseFromSlice supports --flag=value, bare booleans, and universal --help" {
    const eq_args = [_][]const u8{
        "wlrec",          "record",
        "--output=a.mp4", "--fps=30",
    };
    const eq_opts = try parseFromSlice(&eq_args);
    try std.testing.expectEqualStrings("a.mp4", eq_opts.record.outputs()[0]);
    try std.testing.expectEqual(@as(u32, 30), eq_opts.record.fps);

    const rec_help = [_][]const u8{ "wlrec", "record", "-o", "a.mp4", "--help" };
    const rh_opts = try parseFromSlice(&rec_help);
    try std.testing.expectEqual(Subcommand.help, rh_opts.subcommand);

    const doc_args = [_][]const u8{ "wlrec", "doctor", "--json" };
    const doc_opts = try parseFromSlice(&doc_args);
    try std.testing.expectEqual(Subcommand.doctor, doc_opts.subcommand);
    try std.testing.expectEqual(true, doc_opts.list.json);

    const al_args = [_][]const u8{ "wlrec", "audio", "list", "--json" };
    const al_opts = try parseFromSlice(&al_args);
    try std.testing.expectEqual(Subcommand.audio_list, al_opts.subcommand);
    try std.testing.expectEqual(true, al_opts.list.json);

    const sl_args = [_][]const u8{ "wlrec", "source", "list", "--json" };
    const sl_opts = try parseFromSlice(&sl_args);
    try std.testing.expectEqual(Subcommand.source_list, sl_opts.subcommand);
    try std.testing.expectEqual(true, sl_opts.list.json);

    const al_help = [_][]const u8{ "wlrec", "audio", "list", "--help" };
    const alh_opts = try parseFromSlice(&al_help);
    try std.testing.expectEqual(Subcommand.help, alh_opts.subcommand);

    const src_args = [_][]const u8{ "wlrec", "record", "--source=output:DP-1" };
    const src_opts = try parseFromSlice(&src_args);
    try std.testing.expectEqualStrings("DP-1", src_opts.record.source.output);

    const win_args = [_][]const u8{ "wlrec", "record", "--source", "window:a2230f38" };
    const win_opts = try parseFromSlice(&win_args);
    try std.testing.expectEqualStrings("a2230f38", win_opts.record.source.window);

    const bad_src = [_][]const u8{ "wlrec", "record", "--source", "DP-1" };
    try std.testing.expectError(error.InvalidCaptureSource, parseFromSlice(&bad_src));

    const empty_src = [_][]const u8{ "wlrec", "record", "--source", "output:" };
    try std.testing.expectError(error.InvalidCaptureSource, parseFromSlice(&empty_src));

    const empty_win = [_][]const u8{ "wlrec", "record", "--source", "window:" };
    try std.testing.expectError(error.InvalidCaptureSource, parseFromSlice(&empty_win));

    const trk_args = [_][]const u8{ "wlrec", "record", "--no-cursor", "--track", "/tmp/cursor.jsonl" };
    const trk_opts = try parseFromSlice(&trk_args);
    try std.testing.expectEqual(false, trk_opts.record.paint_cursors);
    try std.testing.expectEqualStrings("/tmp/cursor.jsonl", trk_opts.record.track_path.?);

    const trk_eq = [_][]const u8{ "wlrec", "record", "--track=/tmp/c2.jsonl" };
    const trk_eq_opts = try parseFromSlice(&trk_eq);
    try std.testing.expectEqual(true, trk_eq_opts.record.paint_cursors);
    try std.testing.expectEqualStrings("/tmp/c2.jsonl", trk_eq_opts.record.track_path.?);

    const trk_empty = [_][]const u8{ "wlrec", "record", "--track=" };
    try std.testing.expectError(error.MissingOptionValue, parseFromSlice(&trk_empty));

    const bad_no_cur = [_][]const u8{ "wlrec", "record", "--no-cursor=true" };
    try std.testing.expectError(error.UnknownOption, parseFromSlice(&bad_no_cur));

    const cl_args = [_][]const u8{ "wlrec", "camera", "list", "--json" };
    const cl_opts = try parseFromSlice(&cl_args);
    try std.testing.expectEqual(Subcommand.camera_list, cl_opts.subcommand);
    try std.testing.expectEqual(true, cl_opts.list.json);

    const cam_pair = [_][]const u8{
        "wlrec",           "record",
        "--camera",        "/dev/video0",
        "--camera-output", "/tmp/cam.mp4",
    };
    const cam_opts = try parseFromSlice(&cam_pair);
    try std.testing.expectEqualStrings("/dev/video0", cam_opts.record.camera_device.?);
    try std.testing.expectEqualStrings("/tmp/cam.mp4", cam_opts.record.camera_output.?);

    const cam_only = [_][]const u8{ "wlrec", "record", "--camera", "/dev/video0" };
    try std.testing.expectError(error.IncompleteCameraOptions, parseFromSlice(&cam_only));

    const cam_out_only = [_][]const u8{ "wlrec", "record", "--camera-output=/tmp/cam.mp4" };
    try std.testing.expectError(error.IncompleteCameraOptions, parseFromSlice(&cam_out_only));

    const cam_help = [_][]const u8{ "wlrec", "record", "--camera", "/dev/video0", "--help" };
    const cam_help_opts = try parseFromSlice(&cam_help);
    try std.testing.expectEqual(Subcommand.help, cam_help_opts.subcommand);
}
