pub const v4l2 = @import("v4l2.zig");
pub const pipeline = @import("pipeline.zig");

pub const V4l2Error = v4l2.V4l2Error;
pub const PixelFormat = v4l2.PixelFormat;
pub const CameraMode = v4l2.CameraMode;
pub const CameraInfo = v4l2.CameraInfo;
pub const CapturedFrame = v4l2.CapturedFrame;
pub const V4l2Capture = v4l2.V4l2Capture;
pub const listCameras = v4l2.listCameras;

pub const CameraPipelineError = pipeline.CameraPipelineError;
pub const CameraTrackSpec = pipeline.CameraTrackSpec;
pub const CameraConfig = pipeline.CameraConfig;
pub const CameraStats = pipeline.CameraStats;
pub const CameraTimestampAligner = pipeline.CameraTimestampAligner;
pub const CameraPipeline = pipeline.CameraPipeline;

test {
    @import("std").testing.refAllDecls(@This());
}
