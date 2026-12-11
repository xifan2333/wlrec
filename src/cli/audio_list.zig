const std = @import("std");
const audio = @import("../audio/lib.zig");
const doctor = @import("doctor.zig");

fn formatRole(src: *const audio.AudioSourceInfo) []const u8 {
    if (src.is_default_monitor) return "default-monitor";
    if (src.is_default_source) return "default-input";
    if (src.is_monitor) return "monitor";
    return "input";
}

pub fn writeAudioListText(sources: []const audio.AudioSourceInfo, writer: anytype) !void {
    if (sources.len == 0) {
        try writer.writeAll("No PulseAudio/PipeWire audio sources found.\n");
        return;
    }
    try writer.writeAll("NAME\tROLE\tDESCRIPTION\n");
    for (sources) |*src| {
        try writer.print("{s}\t{s}\t{s}\n", .{
            src.nameSlice(),
            formatRole(src),
            src.descriptionSlice(),
        });
    }
}

pub fn writeAudioListJson(sources: []const audio.AudioSourceInfo, writer: anytype) !void {
    try writer.writeByte('[');
    for (sources, 0..) |*src, idx| {
        if (idx > 0) try writer.writeByte(',');
        try writer.writeAll("{\"name\":");
        try doctor.writeJsonString(writer, src.nameSlice());
        try writer.writeAll(",\"description\":");
        try doctor.writeJsonString(writer, src.descriptionSlice());
        try writer.print(",\"monitor\":{},\"default_monitor\":{},\"default_input\":{}}}", .{
            src.is_monitor,
            src.is_default_monitor,
            src.is_default_source,
        });
    }
    try writer.writeAll("]\n");
}

pub fn runAudioList(allocator: std.mem.Allocator, json: bool, writer: anytype) !void {
    const sources = try audio.listPulseAudioSources(allocator);
    defer allocator.free(sources);

    if (json) {
        try writeAudioListJson(sources, writer);
    } else {
        try writeAudioListText(sources, writer);
    }
}

test "writeAudioListText and writeAudioListJson format sources cleanly" {
    var s0 = audio.AudioSourceInfo{ .is_monitor = true, .is_default_monitor = true };
    s0.name.setFromCStr("alsa_output.pci.monitor");
    s0.description.setFromCStr("Built-in Audio");

    var s1 = audio.AudioSourceInfo{ .is_default_source = true };
    s1.name.setFromCStr("alsa_input.usb-mic");
    s1.description.setFromCStr("USB \"Mic\"");

    const items = [_]audio.AudioSourceInfo{ s0, s1 };

    var txt_buf: [512]u8 = undefined;
    var txt_w = std.Io.Writer.fixed(&txt_buf);
    try writeAudioListText(&items, &txt_w);
    const txt = txt_w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, txt, "alsa_output.pci.monitor\tdefault-monitor\tBuilt-in Audio\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, txt, "alsa_input.usb-mic\tdefault-input\tUSB \"Mic\"\n") != null);

    var json_buf: [512]u8 = undefined;
    var json_w = std.Io.Writer.fixed(&json_buf);
    try writeAudioListJson(&items, &json_w);
    const js = json_w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, js, "\"default_monitor\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, js, "\"description\":\"USB \\\"Mic\\\"\"") != null);
}
