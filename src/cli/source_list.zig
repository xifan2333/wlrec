const std = @import("std");
const capture = @import("../capture/lib.zig");
const doctor = @import("doctor.zig");

pub fn writeSourceListText(outputs: []const capture.WaylandOutputInfo, writer: anytype) !void {
    if (outputs.len == 0) {
        try writer.writeAll("No Wayland capture sources found.\n");
        return;
    }
    try writer.writeAll("SOURCE\tRESOLUTION\tDESCRIPTION\n");
    for (outputs) |*out| {
        try writer.print("output:{s}\t{}x{}\t{s}\n", .{
            out.nameSlice(),
            out.width,
            out.height,
            out.descriptionSlice(),
        });
    }
}

pub fn writeSourceListJson(outputs: []const capture.WaylandOutputInfo, writer: anytype) !void {
    try writer.writeByte('[');
    for (outputs, 0..) |*out, idx| {
        if (idx > 0) try writer.writeByte(',');
        try writer.writeAll("{\"type\":\"output\",\"name\":");
        try doctor.writeJsonString(writer, out.nameSlice());
        try writer.writeAll(",\"description\":");
        try doctor.writeJsonString(writer, out.descriptionSlice());
        try writer.print(",\"width\":{},\"height\":{}}}", .{ out.width, out.height });
    }
    try writer.writeAll("]\n");
}

pub fn runSourceList(allocator: std.mem.Allocator, json: bool, writer: anytype) !void {
    const outputs = try capture.listWaylandOutputs(allocator, null);
    defer allocator.free(outputs);

    if (json) {
        try writeSourceListJson(outputs, writer);
    } else {
        try writeSourceListText(outputs, writer);
    }
}

test "writeSourceListText and writeSourceListJson format outputs cleanly" {
    var o0 = capture.WaylandOutputInfo{ .width = 1920, .height = 1080 };
    const name = "DP-1";
    @memcpy(o0.name_buf[0..name.len], name);
    o0.name_len = name.len;
    const desc = "Dell \"UltraSharp\"";
    @memcpy(o0.desc_buf[0..desc.len], desc);
    o0.desc_len = desc.len;

    const items = [_]capture.WaylandOutputInfo{o0};

    var txt_buf: [256]u8 = undefined;
    var txt_w = std.Io.Writer.fixed(&txt_buf);
    try writeSourceListText(&items, &txt_w);
    try std.testing.expect(std.mem.indexOf(u8, txt_w.buffered(), "output:DP-1\t1920x1080\tDell \"UltraSharp\"\n") != null);

    var json_buf: [256]u8 = undefined;
    var json_w = std.Io.Writer.fixed(&json_buf);
    try writeSourceListJson(&items, &json_w);
    try std.testing.expect(std.mem.indexOf(u8, json_w.buffered(), "\"name\":\"DP-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_w.buffered(), "\"width\":1920,\"height\":1080") != null);
}
