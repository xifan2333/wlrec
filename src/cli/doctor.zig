const std = @import("std");
const capture = @import("../capture/lib.zig");
const encode = @import("../encode/lib.zig");
const audio = @import("../audio/lib.zig");

pub const DoctorResult = struct {
    wayland: capture.WaylandCapabilities = .{},
    vaapi: encode.VaapiProbeReport = .{},
    audio: audio.AudioProbeReport = .{},

    pub fn isReady(self: *const DoctorResult) bool {
        return self.wayland.wayland_ok and self.wayland.copy_capture_ok and
            self.wayland.source_mgr_ok and self.wayland.dmabuf_ok and
            self.vaapi.available and self.vaapi.h264_encode_ok and self.vaapi.vpp_ok;
    }
};

fn writeWaylandText(wl: *const capture.WaylandCapabilities, writer: anytype) !void {
    try writer.writeAll("[Wayland Display]\n");
    if (!wl.wayland_ok) {
        try writer.writeAll("  FAIL: Cannot connect to $WAYLAND_DISPLAY\n");
        return;
    }
    try writer.writeAll("  OK: Connected to $WAYLAND_DISPLAY\n");
    try writer.print("  ext_image_copy_capture_manager_v1:        {s}\n", .{if (wl.copy_capture_ok) "OK" else "FAIL"});
    try writer.print("  ext_output_image_capture_source_manager_v1: {s}\n", .{if (wl.source_mgr_ok) "OK" else "FAIL"});
    try writer.print("  zwp_linux_dmabuf_v1:                       {s}\n", .{if (wl.dmabuf_ok) "OK" else "FAIL"});
}

fn writeVaapiText(va: *const encode.VaapiProbeReport, device_path: []const u8, writer: anytype) !void {
    try writer.writeAll("\n[VAAPI & GPU Acceleration]\n");
    if (!va.available) {
        try writer.print("  FAIL: Cannot initialize VA-API on {s}\n", .{device_path});
        return;
    }
    try writer.print("  OK: {s} (VA-API {}.{})\n", .{ device_path, va.va_major, va.va_minor });
    try writer.print("  Driver: {s}\n", .{va.driverName()});
    try writer.print("  H.264 Hardware Encode: {s}\n", .{if (va.h264_encode_ok) "OK" else "FAIL"});
    try writer.print("  VideoProc (GPU Scaling): {s}\n", .{if (va.vpp_ok) "OK" else "FAIL"});
}

fn writeAudioText(au: *const audio.AudioProbeReport, writer: anytype) !void {
    try writer.writeAll("\n[Audio (PulseAudio / PipeWire)]\n");
    if (!au.available) {
        try writer.writeAll("  WARN: No PulseAudio/PipeWire-Pulse daemon reachable (audio optional)\n");
        return;
    }
    const srv = if (au.serverName().len > 0) au.serverName() else "Unknown";
    const sink_name = if (au.defaultSink().len > 0) au.defaultSink() else "none";
    const src_name = if (au.defaultSource().len > 0) au.defaultSource() else "none";
    try writer.print("  OK: {s}\n", .{srv});
    try writer.print("  @DEFAULT_MONITOR@: {s} ({s})\n", .{ if (au.monitor_available) "OK" else "WARN", sink_name });
    try writer.print("  @DEFAULT_SOURCE@:  {s} ({s})\n", .{ if (au.mic_available) "OK" else "WARN", src_name });
}

fn escapeJsonChar(ch: u8) ?[]const u8 {
    return switch (ch) {
        '"' => "\\\"",
        '\\' => "\\\\",
        '\n' => "\\n",
        '\r' => "\\r",
        '\t' => "\\t",
        else => null,
    };
}

pub fn writeJsonString(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |ch| {
        if (escapeJsonChar(ch)) |esc| {
            try writer.writeAll(esc);
        } else {
            try writer.writeByte(ch);
        }
    }
    try writer.writeByte('"');
}

pub fn writeJson(result: *const DoctorResult, device_path: []const u8, writer: anytype) !void {
    try writer.print(
        "{{\"ready\":{},\"wayland\":{{\"connected\":{},\"copy_capture\":{},\"source_manager\":{},\"dmabuf\":{}}},\"vaapi\":{{\"ok\":{},\"device\":",
        .{
            result.isReady(),
            result.wayland.wayland_ok,
            result.wayland.copy_capture_ok,
            result.wayland.source_mgr_ok,
            result.wayland.dmabuf_ok,
            result.vaapi.available,
        },
    );
    try writeJsonString(writer, device_path);
    try writer.writeAll(",\"driver\":");
    try writeJsonString(writer, result.vaapi.driverName());
    try writer.print(
        ",\"h264_encode\":{},\"vpp\":{}}},\"audio\":{{\"ok\":{},\"monitor\":{},\"mic\":{}}}}}\n",
        .{
            result.vaapi.h264_encode_ok,
            result.vaapi.vpp_ok,
            result.audio.available,
            result.audio.monitor_available,
            result.audio.mic_available,
        },
    );
}

/// Run system environment and hardware acceleration diagnostics.
pub fn runDoctor(allocator: std.mem.Allocator, json: bool, writer: anytype) !DoctorResult {
    const device_path = encode.resolveDrmDevice();
    const result = DoctorResult{
        .wayland = capture.probeWaylandCapabilities(null),
        .vaapi = encode.probeVaapi(allocator, device_path),
        .audio = audio.probePulseAudio(),
    };

    if (json) {
        try writeJson(&result, device_path, writer);
        return result;
    }

    try writer.writeAll("=== wlrec Doctor ===\n\n");
    try writeWaylandText(&result.wayland, writer);
    try writeVaapiText(&result.vaapi, device_path, writer);
    try writeAudioText(&result.audio, writer);

    try writer.writeAll("\n[Verdict]\n");
    if (result.isReady()) {
        try writer.writeAll("  PASS: System supports zero-copy Wayland capture & VAAPI hardware encoding.\n");
    } else {
        try writer.writeAll("  FAIL: One or more required prerequisites are missing. See details above.\n");
    }
    return result;
}

test "DoctorResult readiness and JSON output" {
    var res = DoctorResult{};
    try std.testing.expect(!res.isReady());

    res.wayland = .{
        .wayland_ok = true,
        .copy_capture_ok = true,
        .source_mgr_ok = true,
        .dmabuf_ok = true,
    };
    res.vaapi = .{
        .available = true,
        .h264_encode_ok = true,
        .vpp_ok = true,
    };
    res.vaapi.driver.set("Intel \"i965\"");
    try std.testing.expect(res.isReady());

    var buf: [512]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    try writeJson(&res, "/dev/dri/renderD128", &fbs);
    const out = fbs.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "\"ready\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"driver\":\"Intel \\\"i965\\\"\"") != null);
}
