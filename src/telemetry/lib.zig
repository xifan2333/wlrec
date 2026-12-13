pub const writer = @import("writer.zig");

pub const schema_version = writer.schema_version;
pub const TelemetryError = writer.TelemetryError;
pub const CursorEventKind = writer.CursorEventKind;
pub const RawCursorEvent = writer.RawCursorEvent;
pub const TelemetryWriter = writer.TelemetryWriter;
pub const normalizeCoord = writer.normalizeCoord;
pub const offsetMs = writer.offsetMs;
pub const formatMeta = writer.formatMeta;
pub const formatCursorEvent = writer.formatCursorEvent;
pub const formatStop = writer.formatStop;

test {
    @import("std").testing.refAllDecls(@This());
}
