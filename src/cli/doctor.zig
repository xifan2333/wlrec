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

fn writeProbeLine(writer: anytype, label: []const u8, ok: bool, fail_status: []const u8, hint: []const u8) !void {
    try writer.print("  {s}{s}\n", .{ label, if (ok) "OK" else fail_status });
    if (!ok) {
        try writer.print("    hint: {s}\n", .{hint});
    }
}

fn writeWaylandText(wl: *const capture.WaylandCapabilities, writer: anytype) !void {
    try writer.writeAll("[Wayland Display]\n");
    if (!wl.wayland_ok) {
        try writer.writeAll("  FAIL: Cannot connect to $WAYLAND_DISPLAY\n");
        try writer.writeAll("    hint: Run inside a wlroots-based Wayland session (river/sway/labwc/hyprland) with $WAYLAND_DISPLAY set.\n");
        return;
    }
    try writer.writeAll("  OK: Connected to $WAYLAND_DISPLAY\n");
    try writeProbeLine(
        writer,
        "ext_image_copy_capture_manager_v1:        ",
        wl.copy_capture_ok,
        "FAIL",
        "wlrec requires a wlroots-based compositor with ext-image-copy-capture-v1 (river, sway, labwc, hyprland).",
    );
    try writeProbeLine(
        writer,
        "ext_output_image_capture_source_manager_v1: ",
        wl.source_mgr_ok,
        "FAIL",
        "Update your compositor to a wlroots release exposing ext-image-capture-source-v1.",
    );
    try writeProbeLine(
        writer,
        "zwp_linux_dmabuf_v1:                       ",
        wl.dmabuf_ok,
        "FAIL",
        "Ensure your compositor and GPU driver expose zwp_linux_dmabuf_v1 v2+ for zero-copy DMA-BUF.",
    );
    try writeProbeLine(
        writer,
        "ext_foreign_toplevel_list_v1:              ",
        wl.windowCaptureOk(),
        "WARN",
        "Optional: window capture requires ext-foreign-toplevel-list-v1 and ext-foreign-toplevel-image-capture-source-manager-v1.",
    );
}

fn writeVaapiText(va: *const encode.VaapiProbeReport, device_path: []const u8, writer: anytype) !void {
    try writer.writeAll("\n[VAAPI & GPU Acceleration]\n");
    if (!va.available) {
        try writer.print("  FAIL: Cannot initialize VA-API on {s}\n", .{device_path});
        try writer.writeAll("    hint: Install intel-media-driver / libva-intel-driver / mesa-va-drivers and verify WLREC_DRM_DEVICE.\n");
        return;
    }
    try writer.print("  OK: {s} (VA-API {}.{})\n", .{ device_path, va.va_major, va.va_minor });
    try writer.print("  Driver: {s}\n", .{va.driverName()});
    try writeProbeLine(
        writer,
        "H.264 Hardware Encode: ",
        va.h264_encode_ok,
        "FAIL",
        "H.264 VA-API encode is required; verify your GPU driver supports VAProfileH264Main.",
    );
    try writeProbeLine(
        writer,
        "HEVC Hardware Encode:  ",
        va.hevc_encode_ok,
        "WARN",
        "Optional: HEVC encode unavailable on this GPU (H.264 remains usable).",
    );
    try writeProbeLine(
        writer,
        "AV1 Hardware Encode:   ",
        va.av1_encode_ok,
        "WARN",
        "Optional: AV1 encode unavailable on this GPU (H.264 remains usable).",
    );
    try writeProbeLine(
        writer,
        "VideoProc (GPU Scaling): ",
        va.vpp_ok,
        "FAIL",
        "VA-API VideoProc is required for GPU color conversion and scaling.",
    );
}

fn writeAudioSourceLine(writer: anytype, label: []const u8, ok: bool, name: []const u8, hint: []const u8) !void {
    const shown = if (name.len > 0) name else "none";
    try writer.print("  {s}{s} ({s})\n", .{ label, if (ok) "OK" else "WARN", shown });
    if (!ok) {
        try writer.print("    hint: {s}\n", .{hint});
    }
}

fn writeAudioText(au: *const audio.AudioProbeReport, writer: anytype) !void {
    try writer.writeAll("\n[Audio (PulseAudio / PipeWire)]\n");
    if (!au.available) {
        try writer.writeAll("  WARN: No PulseAudio/PipeWire-Pulse daemon reachable (audio optional)\n");
        try writer.writeAll("    hint: Install or start pipewire-pulse / pulseaudio if you need --audio.\n");
        return;
    }
    const srv = if (au.serverName().len > 0) au.serverName() else "Unknown";
    try writer.print("  OK: {s}\n", .{srv});
    try writeAudioSourceLine(
        writer,
        "@DEFAULT_MONITOR@: ",
        au.monitor_available,
        au.defaultSink(),
        "No default output monitor found; inspect sources with 'wlrec audio list'.",
    );
    try writeAudioSourceLine(
        writer,
        "@DEFAULT_SOURCE@:  ",
        au.mic_available,
        au.defaultSource(),
        "No default input source found; inspect sources with 'wlrec audio list'.",
    );
}

pub fn writeJson(result: *const DoctorResult, device_path: []const u8, writer: anytype) !void {
    try writer.print(
        "{{\"ready\":{},\"wayland\":{{\"connected\":{},\"copy_capture\":{},\"source_manager\":{},\"dmabuf\":{},\"toplevel_list\":{}}},\"vaapi\":{{\"ok\":{},\"device\":",
        .{
            result.isReady(),
            result.wayland.wayland_ok,
            result.wayland.copy_capture_ok,
            result.wayland.source_mgr_ok,
            result.wayland.dmabuf_ok,
            result.wayland.windowCaptureOk(),
            result.vaapi.available,
        },
    );
    try std.json.Stringify.encodeJsonString(device_path, .{}, writer);
    try writer.writeAll(",\"driver\":");
    try std.json.Stringify.encodeJsonString(result.vaapi.driverName(), .{}, writer);
    try writer.print(
        ",\"h264_encode\":{},\"hevc_encode\":{},\"av1_encode\":{},\"vpp\":{}}},\"audio\":{{\"ok\":{},\"monitor\":{},\"mic\":{}}}}}\n",
        .{
            result.vaapi.h264_encode_ok,
            result.vaapi.hevc_encode_ok,
            result.vaapi.av1_encode_ok,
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
    res.vaapi.driver.set("Intel \"i965\"\x01");
    try std.testing.expect(res.isReady());

    var buf: [512]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    try writeJson(&res, "/dev/dri/renderD128", &fbs);
    const out = fbs.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "\"ready\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"driver\":\"Intel \\\"i965\\\"\\u0001\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"toplevel_list\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"hevc_encode\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"av1_encode\":false") != null);
}

test "doctor text output emits actionable hints for FAIL and WARN probes" {
    var res = DoctorResult{
        .wayland = .{
            .wayland_ok = true,
            .copy_capture_ok = false,
            .source_mgr_ok = true,
            .dmabuf_ok = true,
            .toplevel_list_ok = false,
        },
        .vaapi = .{
            .available = true,
            .va_major = 1,
            .va_minor = 22,
            .h264_encode_ok = true,
            .hevc_encode_ok = false,
            .av1_encode_ok = false,
            .vpp_ok = true,
        },
        .audio = .{ .available = false },
    };
    res.vaapi.driver.set("Intel i965");

    var buf: [2048]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    try writeWaylandText(&res.wayland, &fbs);
    try writeVaapiText(&res.vaapi, "/dev/dri/renderD128", &fbs);
    try writeAudioText(&res.audio, &fbs);
    const out = fbs.buffered();

    try std.testing.expect(std.mem.indexOf(u8, out, "wlroots-based compositor") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ext_foreign_toplevel_list_v1:") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "HEVC Hardware Encode:  WARN") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "AV1 Hardware Encode:   WARN") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "pipewire-pulse") != null);
}
