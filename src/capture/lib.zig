pub const dmabuf = @import("dmabuf.zig");
pub const toplevel = @import("toplevel.zig");
pub const session = @import("session.zig");

pub const DmabufBuffer = dmabuf.DmabufBuffer;
pub const DmaPlane = dmabuf.DmaPlane;
pub const CaptureTarget = toplevel.CaptureTarget;
pub const WaylandToplevelInfo = toplevel.WaylandToplevelInfo;
pub const listWaylandToplevels = toplevel.listWaylandToplevels;
pub const CopyCaptureSession = session.CopyCaptureSession;
pub const SessionOptions = session.SessionOptions;
pub const CursorEventKind = session.CursorEventKind;
pub const CursorEvent = session.CursorEvent;
pub const CursorSink = session.CursorSink;
pub const FormatModifierPair = session.FormatModifierPair;
pub const WaylandCapabilities = session.WaylandCapabilities;
pub const WaylandOutputInfo = session.WaylandOutputInfo;
pub const probeWaylandCapabilities = session.probeWaylandCapabilities;
pub const listWaylandOutputs = session.listWaylandOutputs;
pub const CaptureError = session.CaptureError;

test {
    @import("std").testing.refAllDecls(@This());
}
