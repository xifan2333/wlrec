const std = @import("std");
pub const c = @import("c");
pub const project = @import("project.zig");
pub const eval = @import("eval.zig");
pub const decoder = @import("decoder.zig");
pub const callout_raster = @import("callout_raster.zig");
pub const gl_compositor = @import("gl_compositor.zig");
pub const audio_clip = @import("audio_clip.zig");
pub const exporter = @import("exporter.zig");

pub const CliError = error{
    MissingProjectPath,
    MissingOutputPath,
    MissingOptionValue,
    UnknownOption,
    InvalidEncoder,
    InvalidQp,
};

pub const ParsedCli = union(enum) {
    help,
    render: exporter.ExportOptions,
};

fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help");
}

fn nextValue(args: []const []const u8, i: *usize) CliError![]const u8 {
    if (i.* + 1 >= args.len) return CliError.MissingOptionValue;
    const val = args[i.* + 1];
    if (val.len == 0) return CliError.MissingOptionValue;
    i.* += 2;
    return val;
}

const ParseState = struct {
    project_path: ?[]const u8 = null,
    output_path: ?[]const u8 = null,
    encoder: exporter.EncoderChoice = .auto,
    qp: u8 = 23,
};

const FlagSetter = *const fn (*ParseState, []const u8) CliError!void;

fn setOutput(st: *ParseState, val: []const u8) CliError!void {
    st.output_path = val;
}

fn setEncoder(st: *ParseState, val: []const u8) CliError!void {
    st.encoder = exporter.EncoderChoice.parse(val) orelse return CliError.InvalidEncoder;
}

fn setQp(st: *ParseState, val: []const u8) CliError!void {
    const parsed = std.fmt.parseInt(u8, val, 10) catch return CliError.InvalidQp;
    if (parsed > 51) return CliError.InvalidQp;
    st.qp = parsed;
}

const flag_map = std.StaticStringMap(FlagSetter).initComptime(.{
    .{ "-o", setOutput },
    .{ "--output", setOutput },
    .{ "--encoder", setEncoder },
    .{ "-q", setQp },
    .{ "--qp", setQp },
});

pub fn parseArgs(args: []const []const u8) CliError!ParsedCli {
    if (args.len <= 1) return .help;
    var st = ParseState{};

    var i: usize = 1;
    while (i < args.len) {
        const arg = args[i];
        if (isHelp(arg)) return .help;
        if (flag_map.get(arg)) |setter| {
            const val = try nextValue(args, &i);
            try setter(&st, val);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "-") or st.project_path != null) return CliError.UnknownOption;
        st.project_path = arg;
        i += 1;
    }

    return .{ .render = .{
        .project_path = st.project_path orelse return CliError.MissingProjectPath,
        .output_path = st.output_path orelse return CliError.MissingOutputPath,
        .encoder = st.encoder,
        .qp = st.qp,
    } };
}

pub fn printUsage(writer: anytype) !void {
    try writer.writeAll(
        \\wlrec-render - Headless GBM/EGL/GLES3 renderer for wlrec.project/v1
        \\
        \\Usage:
        \\  wlrec-render <project.json> -o <output.mp4> [options]
        \\
        \\Options:
        \\  -o, --output <path>        Output video file (.mp4/.mkv) (required)
        \\  --encoder <mode>           Encoder backend: auto | vaapi | libx264 (default: auto)
        \\  -q, --qp <num>             H.264 CQP/CRF quality 0-51 (default: 23)
        \\  -h, --help                 Show this help message
        \\
    );
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var stderr_buf: [1024]u8 = undefined;
    var stderr_w = std.Io.File.stderr().writer(init.io, &stderr_buf);
    const stderr = &stderr_w.interface;

    var stdout_buf: [1024]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writer(init.io, &stdout_buf);
    const stdout = &stdout_w.interface;

    const parsed = parseArgs(args) catch |err| {
        try stderr.print("Error: {s}\n\n", .{@errorName(err)});
        try printUsage(stderr);
        try stderr.flush();
        std.process.exit(2);
    };

    switch (parsed) {
        .help => {
            try printUsage(stdout);
            try stdout.flush();
            return;
        },
        .render => |opts| {
            const stats = try exporter.exportProject(arena, opts);
            try stdout.print(
                "Rendered {} frames ({} packets, {} audio tracks, backend: {s}) -> {s}\n",
                .{ stats.frames_rendered, stats.packets_written, stats.audio_tracks, stats.backend, opts.output_path },
            );
            try stdout.flush();
        },
    }
}

test "parseArgs handles help, valid render options, and usage errors" {
    const help_args = [_][]const u8{ "wlrec-render", "--help" };
    try std.testing.expectEqual(ParsedCli.help, try parseArgs(&help_args));

    const ok_args = [_][]const u8{
        "wlrec-render", "project.json", "-o", "out.mp4", "--encoder", "libx264", "--qp", "18",
    };
    const res = try parseArgs(&ok_args);
    try std.testing.expectEqualStrings("project.json", res.render.project_path);
    try std.testing.expectEqualStrings("out.mp4", res.render.output_path);
    try std.testing.expectEqual(exporter.EncoderChoice.libx264, res.render.encoder);
    try std.testing.expectEqual(@as(u8, 18), res.render.qp);

    const no_out = [_][]const u8{ "wlrec-render", "project.json" };
    try std.testing.expectError(CliError.MissingOutputPath, parseArgs(&no_out));

    const bad_enc = [_][]const u8{ "wlrec-render", "project.json", "-o", "a.mp4", "--encoder", "bogus" };
    try std.testing.expectError(CliError.InvalidEncoder, parseArgs(&bad_enc));

    const bad_qp = [_][]const u8{ "wlrec-render", "project.json", "-o", "a.mp4", "--qp", "99" };
    try std.testing.expectError(CliError.InvalidQp, parseArgs(&bad_qp));
}

test {
    std.testing.refAllDecls(@This());
}
