const std = @import("std");
pub const c = @import("c");
pub const common = @import("common/lib.zig");
pub const capture = @import("capture/lib.zig");
pub const encode = @import("encode/lib.zig");
pub const audio = @import("audio/lib.zig");
pub const camera = @import("camera/lib.zig");
pub const mux = @import("mux/lib.zig");
pub const telemetry = @import("telemetry/lib.zig");
pub const record = @import("record/lib.zig");
pub const cli = @import("cli/lib.zig");

fn printStringList(items: []const []const u8, stdout: anytype) !void {
    for (items, 0..) |item, idx| {
        if (idx > 0) try stdout.writeAll(", ");
        try stdout.writeAll(item);
    }
}

fn printRecordOptionalBanner(rec_opts: cli.args.RecordOptions, stdout: anytype) !void {
    const audio_srcs = rec_opts.audioSources();
    if (audio_srcs.len > 0) {
        try stdout.writeAll(", audio: ");
        try printStringList(audio_srcs, stdout);
        try stdout.print(" @ {} bps", .{rec_opts.audio_bitrate});
    }
    if (rec_opts.cameraTrack()) |cam| {
        try stdout.print(", camera: {s} -> {s}", .{ cam.device, cam.output });
    }
    if (rec_opts.track_path) |tpath| {
        try stdout.print(", track: {s}", .{tpath});
    }
}

fn printRecordStartBanner(rec_opts: cli.args.RecordOptions, device_path: []const u8, stdout: anytype) !void {
    try stdout.writeAll("Recording screen to ");
    try printStringList(rec_opts.outputs(), stdout);
    if (rec_opts.bitrate) |br| {
        try stdout.print(" (device: {s}, fps: {}, bitrate: {} bps", .{
            device_path,
            rec_opts.fps,
            br,
        });
    } else {
        try stdout.print(" (device: {s}, fps: {}, qp: {}", .{
            device_path,
            rec_opts.fps,
            rec_opts.qp,
        });
    }
    try printRecordOptionalBanner(rec_opts, stdout);
    try stdout.writeAll(")...\n");
    try stdout.flush();
}

fn printCameraSummary(rec_opts: cli.args.RecordOptions, stats: record.engine.RecordStats, stdout: anytype) !void {
    if (rec_opts.cameraTrack() == null) return;
    try stdout.print(", camera: {} frames captured, {} encoded", .{
        stats.camera_frames_captured,
        stats.camera_frames_encoded,
    });
    if (stats.camera_frames_dropped > 0) {
        try stdout.print(" ({} dropped)", .{stats.camera_frames_dropped});
    }
    if (stats.camera_failed) {
        try stdout.writeAll(" [isolated fault]");
    }
}

fn printDropSummary(stats: record.engine.RecordStats, stdout: anytype) !void {
    if (stats.packets_dropped == 0 and stats.reconnects == 0 and stats.outputs_failed == 0 and
        stats.audio_packets_dropped == 0 and stats.audio_frames_dropped == 0)
    {
        return;
    }
    try stdout.print(" ({} video/mux dropped, {} audio pkts dropped, {} pcm frames dropped, {} reconnects, {} outputs failed)", .{
        stats.packets_dropped,
        stats.audio_packets_dropped,
        stats.audio_frames_dropped,
        stats.reconnects,
        stats.outputs_failed,
    });
}

fn printRecordSummary(
    rec_opts: cli.args.RecordOptions,
    stats: record.engine.RecordStats,
    stdout: anytype,
) !void {
    try stdout.print("Recording complete: {} frames captured, {} encoded, {} bytes written", .{
        stats.frames_captured,
        stats.frames_encoded,
        stats.bytes_written,
    });
    if (stats.outputs_count > 1) {
        try stdout.print(" across {} outputs", .{stats.outputs_count});
    }
    if (rec_opts.audioSources().len > 0) {
        try stdout.print(", audio: {} frames captured, {} encoded", .{
            stats.audio_frames_captured,
            stats.audio_frames_encoded,
        });
    }
    try printCameraSummary(rec_opts, stats, stdout);
    if (rec_opts.track_path != null) {
        try stdout.print(", track: {} events", .{stats.telemetry_events});
    }
    try printDropSummary(stats, stdout);
    try stdout.writeAll("\n");
}

fn handleRecordSubcommand(allocator: std.mem.Allocator, rec_opts: cli.args.RecordOptions, stdout: anytype) !void {
    const device_path = encode.resolveDrmDevice();
    try printRecordStartBanner(rec_opts, device_path, stdout);

    const dev_z = try allocator.dupeSentinel(u8, device_path, 0);
    defer allocator.free(dev_z);

    var sig_guard = try cli.signal.SignalStopGuard.init();
    defer sig_guard.deinit();

    const config = record.engine.RecordConfig{
        .output_paths = rec_opts.outputs(),
        .source = rec_opts.source,
        .device_path = dev_z.ptr,
        .fps = rec_opts.fps,
        .qp = rec_opts.qp,
        .qp_explicit = rec_opts.qp_explicit,
        .bitrate = rec_opts.bitrate,
        .keyint_secs = rec_opts.keyint_secs,
        .cfr = rec_opts.cfr,
        .audio_sources = rec_opts.audioSources(),
        .audio_bitrate = rec_opts.audio_bitrate,
        .video_opts = rec_opts.videoOpts(),
        .audio_opts = rec_opts.audioOpts(),
        .mux_opts = rec_opts.muxOpts(),
        .paint_cursors = rec_opts.paint_cursors,
        .track_path = rec_opts.track_path,
        .camera = rec_opts.cameraTrack(),
        .duration_secs = rec_opts.duration_secs,
        .stop_fd = sig_guard.fd,
    };

    const stats = try record.engine.runRecording(allocator, config);
    try printRecordSummary(rec_opts, stats, stdout);
}

fn handleDoctorSubcommand(allocator: std.mem.Allocator, json: bool, stdout: anytype) !u8 {
    const res = try cli.doctor.runDoctor(allocator, json, stdout);
    return if (res.isReady()) 0 else 1;
}

fn dispatchSubcommand(allocator: std.mem.Allocator, opts: cli.args.CliOptions, stdout: anytype) !u8 {
    return switch (opts.subcommand) {
        .help => {
            try cli.args.printUsage(stdout);
            return 0;
        },
        .version => {
            try stdout.print("wlrec {s} (Wayland zero-copy VAAPI recorder)\n", .{@import("build_options").version});
            return 0;
        },
        .doctor => try handleDoctorSubcommand(allocator, opts.list.json, stdout),
        .audio_list => {
            try cli.audio_list.runAudioList(allocator, opts.list.json, stdout);
            return 0;
        },
        .camera_list => {
            try cli.camera_list.runCameraList(allocator, opts.list.json, stdout);
            return 0;
        },
        .source_list => {
            try cli.source_list.runSourceList(allocator, opts.list.json, stdout);
            return 0;
        },
        .record => {
            try handleRecordSubcommand(allocator, opts.record, stdout);
            return 0;
        },
    };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var stderr_buf: [1024]u8 = undefined;
    var stderr_writer = std.Io.File.stderr().writer(init.io, &stderr_buf);
    const stderr = &stderr_writer.interface;

    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buf);
    const stdout = &stdout_writer.interface;

    const opts = cli.args.parseFromSlice(args) catch |err| {
        try stderr.print("Error: {s}\n\n", .{@errorName(err)});
        try cli.args.printUsage(stderr);
        try stderr.flush();
        std.process.exit(2);
    };

    const exit_code = try dispatchSubcommand(arena, opts, stdout);
    try stdout.flush();
    if (exit_code != 0) std.process.exit(exit_code);
}

test {
    std.testing.refAllDecls(@This());
}
