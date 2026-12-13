const std = @import("std");
const capture = @import("../capture/lib.zig");

pub fn writeSourceListText(
    outputs: []const capture.WaylandOutputInfo,
    toplevels: []const capture.WaylandToplevelInfo,
    writer: anytype,
) !void {
    if (outputs.len == 0 and toplevels.len == 0) {
        try writer.writeAll("No Wayland capture sources found.\n");
        return;
    }
    try writer.writeAll("SOURCE\tDETAILS\tDESCRIPTION\n");
    for (outputs) |*out| {
        try writer.print("output:{s}\t{}x{}\t{s}\n", .{
            out.nameSlice(),
            out.width,
            out.height,
            out.descriptionSlice(),
        });
    }
    for (toplevels) |*tl| {
        const app = if (tl.appIdSlice().len > 0) tl.appIdSlice() else "-";
        try writer.print("window:{s}\t{s}\t{s}\n", .{
            tl.idSlice(),
            app,
            tl.titleSlice(),
        });
    }
}

fn writeOutputJson(out: *const capture.WaylandOutputInfo, writer: anytype) !void {
    try writer.writeAll("{\"type\":\"output\",\"name\":");
    try std.json.Stringify.encodeJsonString(out.nameSlice(), .{}, writer);
    try writer.writeAll(",\"description\":");
    try std.json.Stringify.encodeJsonString(out.descriptionSlice(), .{}, writer);
    try writer.print(",\"width\":{},\"height\":{}}}", .{ out.width, out.height });
}

fn writeToplevelJson(tl: *const capture.WaylandToplevelInfo, writer: anytype) !void {
    try writer.writeAll("{\"type\":\"window\",\"id\":");
    try std.json.Stringify.encodeJsonString(tl.idSlice(), .{}, writer);
    try writer.writeAll(",\"app_id\":");
    try std.json.Stringify.encodeJsonString(tl.appIdSlice(), .{}, writer);
    try writer.writeAll(",\"title\":");
    try std.json.Stringify.encodeJsonString(tl.titleSlice(), .{}, writer);
    try writer.writeByte('}');
}

pub fn writeSourceListJson(
    outputs: []const capture.WaylandOutputInfo,
    toplevels: []const capture.WaylandToplevelInfo,
    writer: anytype,
) !void {
    try writer.writeByte('[');
    var first = true;
    for (outputs) |*out| {
        if (!first) try writer.writeByte(',');
        first = false;
        try writeOutputJson(out, writer);
    }
    for (toplevels) |*tl| {
        if (!first) try writer.writeByte(',');
        first = false;
        try writeToplevelJson(tl, writer);
    }
    try writer.writeAll("]\n");
}

pub fn runSourceList(allocator: std.mem.Allocator, json: bool, writer: anytype) !void {
    const outputs = try capture.listWaylandOutputs(allocator, null);
    defer allocator.free(outputs);
    const toplevels = try capture.listWaylandToplevels(allocator, null);
    defer allocator.free(toplevels);

    if (json) {
        try writeSourceListJson(outputs, toplevels, writer);
    } else {
        try writeSourceListText(outputs, toplevels, writer);
    }
}

test "writeSourceListText and writeSourceListJson format outputs and windows cleanly" {
    var o0 = capture.WaylandOutputInfo{ .width = 1920, .height = 1080 };
    o0.name.set("DP-1");
    o0.description.set("Dell \"UltraSharp\"");

    var w0 = capture.WaylandToplevelInfo{};
    w0.identifier.set("abc123def456");
    w0.app_id.set("ftty");
    w0.title.set("archlinux: wlrec");

    const outs = [_]capture.WaylandOutputInfo{o0};
    const wins = [_]capture.WaylandToplevelInfo{w0};

    var txt_buf: [512]u8 = undefined;
    var txt_w = std.Io.Writer.fixed(&txt_buf);
    try writeSourceListText(&outs, &wins, &txt_w);
    try std.testing.expect(std.mem.indexOf(u8, txt_w.buffered(), "output:DP-1\t1920x1080\tDell \"UltraSharp\"\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, txt_w.buffered(), "window:abc123def456\tftty\tarchlinux: wlrec\n") != null);

    var json_buf: [512]u8 = undefined;
    var json_w = std.Io.Writer.fixed(&json_buf);
    try writeSourceListJson(&outs, &wins, &json_w);
    try std.testing.expect(std.mem.indexOf(u8, json_w.buffered(), "\"name\":\"DP-1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_w.buffered(), "\"type\":\"window\",\"id\":\"abc123def456\",\"app_id\":\"ftty\",\"title\":\"archlinux: wlrec\"") != null);
}
