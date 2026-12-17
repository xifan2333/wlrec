const std = @import("std");

pub const RateControlError = error{ InvalidBitrate, InvalidBufSize, InvalidQp };

/// Built-in choices before applying any encoder overrides.
pub const RateControlProfile = union(enum) {
    cqp: u8,
    vbr_kbps: u32,

    pub fn validate(self: RateControlProfile) RateControlError!void {
        switch (self) {
            .cqp => |qp| if (qp > 51) return error.InvalidQp,
            .vbr_kbps => |kbps| {
                if (kbps == 0) return error.InvalidBitrate;
                if (self.bufferBits() > std.math.maxInt(i32)) return error.InvalidBufSize;
            },
        }
    }

    /// Preserve whole-kilobit rounding for the peak and whole-kilobyte buffer.
    pub fn peakKbps(self: RateControlProfile) u64 {
        return @as(u64, self.vbr_kbps) + @max(1, self.vbr_kbps / 2);
    }

    pub fn bufferBits(self: RateControlProfile) u64 {
        return @as(u64, @max(1, self.vbr_kbps / 4)) * 8000;
    }
};

test "CQP accepts the H.264 quantizer range" {
    try (RateControlProfile{ .cqp = 51 }).validate();
    try std.testing.expectError(error.InvalidQp, (RateControlProfile{ .cqp = 52 }).validate());
}

test "VBR rounds small bitrates without losing the buffer" {
    const small = RateControlProfile{ .vbr_kbps = 1 };
    try small.validate();
    try std.testing.expectEqual(@as(u64, 2), small.peakKbps());
    try std.testing.expectEqual(@as(u64, 8000), small.bufferBits());
    try std.testing.expectError(error.InvalidBitrate, (RateControlProfile{ .vbr_kbps = 0 }).validate());
}

test "VBR buffer fits the encoder signed bit count" {
    const overflow = (std.math.maxInt(i32) / 8000 + 1) * 4;
    try (RateControlProfile{ .vbr_kbps = overflow - 1 }).validate();
    try std.testing.expectError(error.InvalidBufSize, (RateControlProfile{ .vbr_kbps = overflow }).validate());
}
