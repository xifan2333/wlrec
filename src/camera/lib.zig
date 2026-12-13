pub const v4l2 = @import("v4l2.zig");

pub const V4l2Error = v4l2.V4l2Error;
pub const PixelFormat = v4l2.PixelFormat;
pub const CameraMode = v4l2.CameraMode;
pub const CameraInfo = v4l2.CameraInfo;
pub const CapturedFrame = v4l2.CapturedFrame;
pub const V4l2Capture = v4l2.V4l2Capture;
pub const listCameras = v4l2.listCameras;

test {
    @import("std").testing.refAllDecls(@This());
}
