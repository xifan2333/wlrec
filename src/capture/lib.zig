pub const source = @import("source.zig");
pub const dmabuf = @import("dmabuf.zig");
pub const session = @import("session.zig");

pub const CaptureSource = source.CaptureSource;
pub const CaptureSourceConfig = source.CaptureSourceConfig;
pub const DmabufBuffer = dmabuf.DmabufBuffer;
pub const DmaPlane = dmabuf.DmaPlane;
pub const CopyCaptureSession = session.CopyCaptureSession;
pub const FormatModifierPair = session.FormatModifierPair;
pub const WaylandCapabilities = session.WaylandCapabilities;
pub const WaylandOutputInfo = session.WaylandOutputInfo;
pub const probeWaylandCapabilities = session.probeWaylandCapabilities;
pub const listWaylandOutputs = session.listWaylandOutputs;
pub const CaptureError = session.CaptureError;

test {
    @import("std").testing.refAllDecls(@This());
}
