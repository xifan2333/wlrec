//! Shared Screen Studio engine library consumed by both `wlrec-render` CLI
//! and native `wlrec-studio` desktop workstation in-process.

pub const c = @import("c");
pub const project = @import("project.zig");
pub const draft = @import("draft.zig");
pub const eval = @import("eval.zig");
pub const decoder = @import("decoder.zig");
pub const callout_raster = @import("callout_raster.zig");
pub const gl_compositor = @import("gl_compositor.zig");
pub const layer_compositor = @import("layer_compositor.zig");
pub const audio_clip = @import("audio_clip.zig");
pub const exporter = @import("exporter.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
