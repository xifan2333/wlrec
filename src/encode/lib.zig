pub const vaapi_device = @import("vaapi_device.zig");
pub const filter_graph = @import("filter_graph.zig");
pub const encoder = @import("encoder.zig");

pub const VaapiDevice = vaapi_device.VaapiDevice;
pub const VaapiProbeReport = vaapi_device.VaapiProbeReport;
pub const probeVaapi = vaapi_device.probeVaapi;
pub const resolveDrmDevice = vaapi_device.resolveDrmDevice;
pub const default_drm_device = vaapi_device.default_drm_device;
pub const ExportedSurface = vaapi_device.ExportedSurface;
pub const SurfacePlane = vaapi_device.SurfacePlane;
pub const VaapiError = vaapi_device.VaapiError;

pub const VaapiFilterGraph = filter_graph.VaapiFilterGraph;
pub const FilteredFrame = filter_graph.FilteredFrame;
pub const FilterError = filter_graph.FilterError;

pub const VaapiEncoder = encoder.VaapiEncoder;
pub const EncodedPacket = encoder.EncodedPacket;
pub const EncoderError = encoder.EncoderError;

test {
    @import("std").testing.refAllDecls(@This());
}
