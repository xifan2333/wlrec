const std = @import("std");
const c = @import("c");
const capture = @import("../capture/lib.zig");
const audio = @import("../audio/lib.zig");

pub const default_drm_device: []const u8 = "/dev/dri/renderD128";

/// Resolve the DRM render node from `WLREC_DRM_DEVICE`, falling back to `/dev/dri/renderD128`.
pub fn resolveDrmDevice() []const u8 {
    if (c.getenv("WLREC_DRM_DEVICE")) |raw| {
        const val = std.mem.span(raw);
        if (val.len > 0) return val;
    }
    return default_drm_device;
}

pub const DoctorResult = struct {
    wayland_ok: bool = false,
    copy_capture_ok: bool = false,
    source_mgr_ok: bool = false,
    dmabuf_ok: bool = false,

    vaapi_ok: bool = false,
    va_major: c_int = 0,
    va_minor: c_int = 0,
    h264_encode_ok: bool = false,
    vpp_ok: bool = false,
    driver_name: [64]u8 = @splat(0),
    driver_name_len: usize = 0,

    audio_ok: bool = false,
    audio_monitor_ok: bool = false,
    audio_mic_ok: bool = false,
    audio_server: [64]u8 = @splat(0),
    audio_server_len: usize = 0,
    audio_sink: [128]u8 = @splat(0),
    audio_sink_len: usize = 0,
    audio_source: [128]u8 = @splat(0),
    audio_source_len: usize = 0,

    pub fn isReady(self: *const DoctorResult) bool {
        return self.wayland_ok and self.copy_capture_ok and self.source_mgr_ok and
            self.dmabuf_ok and self.vaapi_ok and self.h264_encode_ok and self.vpp_ok;
    }

    pub fn driverName(self: *const DoctorResult) []const u8 {
        return self.driver_name[0..self.driver_name_len];
    }

    pub fn audioServer(self: *const DoctorResult) []const u8 {
        return self.audio_server[0..self.audio_server_len];
    }

    pub fn audioSink(self: *const DoctorResult) []const u8 {
        return self.audio_sink[0..self.audio_sink_len];
    }

    pub fn audioSource(self: *const DoctorResult) []const u8 {
        return self.audio_source[0..self.audio_source_len];
    }
};

fn copyTruncated(dst: []u8, src: []const u8) usize {
    const n = @min(dst.len, src.len);
    @memcpy(dst[0..n], src[0..n]);
    return n;
}

fn checkH264Encode(va_dpy: c.VADisplay) bool {
    var entrypoints: [16]c.VAEntrypoint = undefined;
    var num_entrypoints: c_int = 0;
    const q_st = c.vaQueryConfigEntrypoints(va_dpy, c.VAProfileH264Main, &entrypoints[0], &num_entrypoints);
    if (q_st != c.VA_STATUS_SUCCESS) return false;

    const count: usize = @intCast(num_entrypoints);
    for (entrypoints[0..count]) |ep| {
        if (ep == c.VAEntrypointEncSlice or ep == c.VAEntrypointEncSliceLP) return true;
    }
    return false;
}

fn checkVpp(va_dpy: c.VADisplay) bool {
    var vpp_entries: [16]c.VAEntrypoint = undefined;
    var num_vpp: c_int = 0;
    const vpp_st = c.vaQueryConfigEntrypoints(va_dpy, c.VAProfileNone, &vpp_entries[0], &num_vpp);
    if (vpp_st != c.VA_STATUS_SUCCESS) return false;

    const count: usize = @intCast(num_vpp);
    for (vpp_entries[0..count]) |ep| {
        if (ep == c.VAEntrypointVideoProc) return true;
    }
    return false;
}

fn collectWayland(result: *DoctorResult) void {
    const caps = capture.probeWaylandCapabilities(null);
    if (!caps.wayland_ok) return;
    result.wayland_ok = true;
    result.copy_capture_ok = caps.copy_capture_ok;
    result.source_mgr_ok = caps.source_mgr_ok;
    result.dmabuf_ok = caps.dmabuf_ok;
}

fn collectVaapi(allocator: std.mem.Allocator, device_path: []const u8, result: *DoctorResult) void {
    const dev_z = allocator.dupeSentinel(u8, device_path, 0) catch return;
    defer allocator.free(dev_z);

    const drm_fd = c.open(dev_z.ptr, c.O_RDWR);
    if (drm_fd < 0) return;
    defer _ = c.close(drm_fd);

    const va_dpy = c.vaGetDisplayDRM(drm_fd);
    var va_maj: c_int = 0;
    var va_min: c_int = 0;
    if (c.vaInitialize(va_dpy, &va_maj, &va_min) != c.VA_STATUS_SUCCESS) return;
    defer _ = c.vaTerminate(va_dpy);

    result.vaapi_ok = true;
    result.va_major = va_maj;
    result.va_minor = va_min;

    const vendor = c.vaQueryVendorString(va_dpy);
    const vendor_span = if (vendor != null) std.mem.span(vendor) else "Unknown";
    result.driver_name_len = copyTruncated(&result.driver_name, vendor_span);
    result.h264_encode_ok = checkH264Encode(va_dpy);
    result.vpp_ok = checkVpp(va_dpy);
}

fn collectAudio(result: *DoctorResult) void {
    const report = audio.probePulseAudio();
    if (!report.available) return;

    result.audio_ok = true;
    result.audio_monitor_ok = report.monitor_available;
    result.audio_mic_ok = report.mic_available;
    result.audio_server_len = copyTruncated(&result.audio_server, report.serverName());
    result.audio_sink_len = copyTruncated(&result.audio_sink, report.defaultSink());
    result.audio_source_len = copyTruncated(&result.audio_source, report.defaultSource());
}

fn writeWaylandText(result: *const DoctorResult, writer: anytype) !void {
    try writer.writeAll("[Wayland Display]\n");
    if (!result.wayland_ok) {
        try writer.writeAll("  FAIL: Cannot connect to $WAYLAND_DISPLAY\n");
        return;
    }
    try writer.writeAll("  OK: Connected to $WAYLAND_DISPLAY\n");
    try writer.print("  ext_image_copy_capture_manager_v1:        {s}\n", .{if (result.copy_capture_ok) "OK" else "FAIL"});
    try writer.print("  ext_output_image_capture_source_manager_v1: {s}\n", .{if (result.source_mgr_ok) "OK" else "FAIL"});
    try writer.print("  zwp_linux_dmabuf_v1:                       {s}\n", .{if (result.dmabuf_ok) "OK" else "FAIL"});
}

fn writeVaapiText(result: *const DoctorResult, device_path: []const u8, writer: anytype) !void {
    try writer.writeAll("\n[VAAPI & GPU Acceleration]\n");
    if (!result.vaapi_ok) {
        try writer.print("  FAIL: Cannot initialize VA-API on {s}\n", .{device_path});
        return;
    }
    try writer.print("  OK: {s} (VA-API {}.{})\n", .{ device_path, result.va_major, result.va_minor });
    try writer.print("  Driver: {s}\n", .{result.driverName()});
    try writer.print("  H.264 Hardware Encode: {s}\n", .{if (result.h264_encode_ok) "OK" else "FAIL"});
    try writer.print("  VideoProc (GPU Scaling): {s}\n", .{if (result.vpp_ok) "OK" else "FAIL"});
}

fn writeAudioText(result: *const DoctorResult, writer: anytype) !void {
    try writer.writeAll("\n[Audio (PulseAudio / PipeWire)]\n");
    if (!result.audio_ok) {
        try writer.writeAll("  WARN: No PulseAudio/PipeWire-Pulse daemon reachable (audio optional)\n");
        return;
    }
    const srv = if (result.audioServer().len > 0) result.audioServer() else "Unknown";
    const sink_name = if (result.audioSink().len > 0) result.audioSink() else "none";
    const src_name = if (result.audioSource().len > 0) result.audioSource() else "none";
    try writer.print("  OK: {s}\n", .{srv});
    try writer.print("  @DEFAULT_MONITOR@: {s} ({s})\n", .{ if (result.audio_monitor_ok) "OK" else "WARN", sink_name });
    try writer.print("  @DEFAULT_SOURCE@:  {s} ({s})\n", .{ if (result.audio_mic_ok) "OK" else "WARN", src_name });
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
            result.wayland_ok,
            result.copy_capture_ok,
            result.source_mgr_ok,
            result.dmabuf_ok,
            result.vaapi_ok,
        },
    );
    try writeJsonString(writer, device_path);
    try writer.writeAll(",\"driver\":");
    try writeJsonString(writer, result.driverName());
    try writer.print(
        ",\"h264_encode\":{},\"vpp\":{}}},\"audio\":{{\"ok\":{},\"monitor\":{},\"mic\":{}}}}}\n",
        .{
            result.h264_encode_ok,
            result.vpp_ok,
            result.audio_ok,
            result.audio_monitor_ok,
            result.audio_mic_ok,
        },
    );
}

/// Run system environment and hardware acceleration diagnostics.
pub fn runDoctor(allocator: std.mem.Allocator, json: bool, writer: anytype) !DoctorResult {
    const device_path = resolveDrmDevice();
    var result = DoctorResult{};
    collectWayland(&result);
    collectVaapi(allocator, device_path, &result);
    collectAudio(&result);

    if (json) {
        try writeJson(&result, device_path, writer);
        return result;
    }

    try writer.writeAll("=== wlrec Doctor ===\n\n");
    try writeWaylandText(&result, writer);
    try writeVaapiText(&result, device_path, writer);
    try writeAudioText(&result, writer);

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

    res.wayland_ok = true;
    res.copy_capture_ok = true;
    res.source_mgr_ok = true;
    res.dmabuf_ok = true;
    res.vaapi_ok = true;
    res.h264_encode_ok = true;
    res.vpp_ok = true;
    res.driver_name_len = copyTruncated(&res.driver_name, "Intel \"i965\"");
    try std.testing.expect(res.isReady());

    var buf: [512]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&buf);
    try writeJson(&res, "/dev/dri/renderD128", &fbs);
    const out = fbs.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "\"ready\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\"driver\":\"Intel \\\"i965\\\"\"") != null);
}
