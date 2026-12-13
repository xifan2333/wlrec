const std = @import("std");
const camera = @import("../camera/lib.zig");

pub fn writeCameraListText(cameras: []const camera.CameraInfo, writer: anytype) !void {
    if (cameras.len == 0) {
        try writer.writeAll("No V4L2 camera devices found.\n");
        return;
    }
    try writer.writeAll("DEVICE\tFORMAT\tMODE\tNAME\n");
    for (cameras) |*cam| {
        try writer.print("{s}\t{s}\t{}x{}@{}fps\t{s}\n", .{
            cam.deviceSlice(),
            cam.pixel_format.name(),
            cam.width,
            cam.height,
            cam.fps,
            cam.nameSlice(),
        });
    }
}

fn writeCameraJson(cam: *const camera.CameraInfo, writer: anytype) !void {
    try writer.writeAll("{\"device\":");
    try std.json.Stringify.encodeJsonString(cam.deviceSlice(), .{}, writer);
    try writer.writeAll(",\"name\":");
    try std.json.Stringify.encodeJsonString(cam.nameSlice(), .{}, writer);
    try writer.writeAll(",\"driver\":");
    try std.json.Stringify.encodeJsonString(cam.driverSlice(), .{}, writer);
    try writer.writeAll(",\"format\":");
    try std.json.Stringify.encodeJsonString(cam.pixel_format.name(), .{}, writer);
    try writer.print(",\"width\":{},\"height\":{},\"fps\":{}}}", .{
        cam.width,
        cam.height,
        cam.fps,
    });
}

pub fn writeCameraListJson(cameras: []const camera.CameraInfo, writer: anytype) !void {
    try writer.writeByte('[');
    for (cameras, 0..) |*cam, idx| {
        if (idx > 0) try writer.writeByte(',');
        try writeCameraJson(cam, writer);
    }
    try writer.writeAll("]\n");
}

pub fn runCameraList(allocator: std.mem.Allocator, json: bool, writer: anytype) !void {
    const cameras = try camera.listCameras(allocator);
    defer allocator.free(cameras);

    if (json) {
        try writeCameraListJson(cameras, writer);
    } else {
        try writeCameraListText(cameras, writer);
    }
}

test "writeCameraListText and writeCameraListJson format cameras and empty list cleanly" {
    var empty_buf: [128]u8 = undefined;
    var empty_w = std.Io.Writer.fixed(&empty_buf);
    try writeCameraListText(&.{}, &empty_w);
    try std.testing.expectEqualStrings("No V4L2 camera devices found.\n", empty_w.buffered());

    var c0 = camera.CameraInfo{ .pixel_format = .mjpg, .width = 1280, .height = 720, .fps = 30 };
    c0.device.set("/dev/video0");
    c0.name.set("UGREEN \"2K\" Cam");
    c0.driver.set("uvcvideo");

    var c1 = camera.CameraInfo{ .pixel_format = .yuyv, .width = 640, .height = 480, .fps = 30 };
    c1.device.set("/dev/video2");
    c1.name.set("Integrated Camera");
    c1.driver.set("uvcvideo");

    const items = [_]camera.CameraInfo{ c0, c1 };

    var txt_buf: [512]u8 = undefined;
    var txt_w = std.Io.Writer.fixed(&txt_buf);
    try writeCameraListText(&items, &txt_w);
    try std.testing.expect(std.mem.indexOf(u8, txt_w.buffered(), "/dev/video0\tMJPG\t1280x720@30fps\tUGREEN \"2K\" Cam\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, txt_w.buffered(), "/dev/video2\tYUYV\t640x480@30fps\tIntegrated Camera\n") != null);

    var json_buf: [512]u8 = undefined;
    var json_w = std.Io.Writer.fixed(&json_buf);
    try writeCameraListJson(&items, &json_w);
    try std.testing.expect(std.mem.indexOf(u8, json_w.buffered(), "\"device\":\"/dev/video0\",\"name\":\"UGREEN \\\"2K\\\" Cam\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_w.buffered(), "\"format\":\"YUYV\",\"width\":640,\"height\":480,\"fps\":30") != null);
}
