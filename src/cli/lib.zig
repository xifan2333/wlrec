pub const doctor = @import("doctor.zig");
pub const args = @import("args.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
