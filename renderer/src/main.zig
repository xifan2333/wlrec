const std = @import("std");
pub const c = @import("c");
pub const project = @import("project.zig");
pub const eval = @import("eval.zig");
pub const decoder = @import("decoder.zig");
pub const gl_compositor = @import("gl_compositor.zig");

pub const compose_frag_source: [:0]const u8 = @embedFile("compose_frag");

pub fn main() void {}

test {
    std.testing.refAllDecls(@This());
    try std.testing.expect(std.mem.indexOf(u8, compose_frag_source, "#version 300 es") != null);
}
