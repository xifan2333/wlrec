const std = @import("std");
const engine = @import("engine");

const Project = engine.project.Project;
const Clip = engine.project.Clip;
const Motion = engine.project.Motion;
const FxItem = engine.project.FxItem;
const FxKind = engine.project.FxKind;

const max_history: usize = 64;

pub const TextSlot = struct {
    buf: [256]u8 = @splat(0),
    len: usize = 0,

    pub fn set(self: *TextSlot, src: []const u8) void {
        const n = @min(self.buf.len, src.len);
        if (n > 0) @memcpy(self.buf[0..n], src[0..n]);
        self.len = n;
    }

    pub fn slice(self: *const TextSlot) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Mutable non-destructive project document owning editable `clips`, `motions`, and `fx` lists.
pub const Document = struct {
    allocator: std.mem.Allocator,
    proj: Project,
    clips: std.ArrayList(Clip) = .empty,
    motions: std.ArrayList(Motion) = .empty,
    fx: std.ArrayList(FxItem) = .empty,
    fx_texts: std.ArrayList(TextSlot) = .empty,

    pub fn initFromJson(allocator: std.mem.Allocator, json_bytes: []const u8, base_dir: ?[]const u8) !Document {
        var parsed = try engine.project.parseProjectJson(allocator, json_bytes, base_dir);
        errdefer parsed.deinit();

        var doc = Document{
            .allocator = allocator,
            .proj = parsed,
        };
        errdefer doc.deinit();
        try doc.populateListsFromParsed();
        return doc;
    }

    fn populateListsFromParsed(self: *Document) !void {
        self.clips.clearRetainingCapacity();
        self.motions.clearRetainingCapacity();
        self.fx.clearRetainingCapacity();
        self.fx_texts.clearRetainingCapacity();

        try self.clips.appendSlice(self.allocator, self.proj.clips);
        try self.motions.appendSlice(self.allocator, self.proj.motions);
        for (self.proj.fx) |item| {
            var slot = TextSlot{};
            slot.set(item.text);
            try self.fx_texts.append(self.allocator, slot);
            try self.fx.append(self.allocator, item);
        }
        self.syncView();
    }

    pub fn deinit(self: *Document) void {
        self.clips.deinit(self.allocator);
        self.motions.deinit(self.allocator);
        self.fx.deinit(self.allocator);
        self.fx_texts.deinit(self.allocator);
        self.proj.deinit();
    }

    /// Re-bind `self.proj` slices to live `ArrayList` storage so `engine` & `inspector` see current edits.
    pub fn syncView(self: *Document) void {
        for (self.fx.items, 0..) |*item, i| {
            item.text = self.fx_texts.items[i].slice();
        }
        self.proj.clips = self.clips.items;
        self.proj.motions = self.motions.items;
        self.proj.fx = self.fx.items;
    }

    pub fn serializeJson(self: *Document, allocator: std.mem.Allocator) ![]u8 {
        self.syncView();
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        try engine.project.writeProjectJson(&out.writer, &self.proj);
        return out.toOwnedSlice();
    }

    pub fn restoreFromJson(self: *Document, json_bytes: []const u8) !void {
        var next = try engine.project.parseProjectJson(self.allocator, json_bytes, null);
        errdefer next.deinit();

        // Pre-reserve all list capacities before transferring `next` ownership so no OOM can double-free.
        try self.clips.ensureTotalCapacity(self.allocator, next.clips.len);
        try self.motions.ensureTotalCapacity(self.allocator, next.motions.len);
        try self.fx.ensureTotalCapacity(self.allocator, next.fx.len);
        try self.fx_texts.ensureTotalCapacity(self.allocator, next.fx.len);

        self.proj.deinit();
        self.proj = next;
        self.clips.clearRetainingCapacity();
        self.motions.clearRetainingCapacity();
        self.fx.clearRetainingCapacity();
        self.fx_texts.clearRetainingCapacity();
        self.clips.appendSliceAssumeCapacity(self.proj.clips);
        self.motions.appendSliceAssumeCapacity(self.proj.motions);
        for (self.proj.fx) |item| {
            var slot = TextSlot{};
            slot.set(item.text);
            self.fx_texts.appendAssumeCapacity(slot);
            self.fx.appendAssumeCapacity(item);
        }
        self.syncView();
    }

    pub fn ensureInitialClip(self: *Document, src_dur_ms: f64) !void {
        if (self.clips.items.len > 0 or src_dur_ms <= 0.0) return;
        try self.clips.append(self.allocator, .{ .start_ms = 0.0, .end_ms = src_dur_ms, .speed = 1.0 });
        self.syncView();
    }

    pub fn splitClipAt(self: *Document, t_out_ms: f64, src_dur_ms: f64) !?usize {
        if (src_dur_ms < 200.0) return null;
        if (self.clips.items.len == 0) {
            try self.clips.append(self.allocator, .{ .start_ms = 0.0, .end_ms = src_dur_ms, .speed = 1.0 });
        }
        var acc: f64 = 0.0;
        for (self.clips.items, 0..) |cl, idx| {
            const speed: f64 = @max(0.5, @as(f64, cl.speed));
            const out_len = @max(0.0, cl.end_ms - cl.start_ms) / speed;
            if (t_out_ms >= acc and t_out_ms <= acc + out_len) {
                const t_src = cl.start_ms + (t_out_ms - acc) * speed;
                if (t_src > cl.start_ms + 50.0 and t_src < cl.end_ms - 50.0) {
                    const right = Clip{ .start_ms = t_src, .end_ms = cl.end_ms, .speed = cl.speed };
                    self.clips.items[idx].end_ms = t_src;
                    try self.clips.insert(self.allocator, idx + 1, right);
                    self.syncView();
                    return idx + 1;
                }
                return null;
            }
            acc += out_len;
        }
        return null;
    }

    pub fn splitClipByIndex(self: *Document, idx: usize, t_out_ms: f64, src_dur_ms: f64) !?usize {
        if (try self.splitClipAt(t_out_ms, src_dur_ms)) |next| return next;
        if (idx >= self.clips.items.len) return null;
        const cl = self.clips.items[idx];
        if (cl.end_ms - cl.start_ms < 120.0) return null;
        const mid = (cl.start_ms + cl.end_ms) * 0.5;
        const right = Clip{ .start_ms = mid, .end_ms = cl.end_ms, .speed = cl.speed };
        self.clips.items[idx].end_ms = mid;
        try self.clips.insert(self.allocator, idx + 1, right);
        self.syncView();
        return idx + 1;
    }

    pub fn trimClipLeftAt(self: *Document, t_out_ms: f64, src_dur_ms: f64) !?f64 {
        if (src_dur_ms < 200.0) return null;
        if (self.clips.items.len == 0) {
            try self.clips.append(self.allocator, .{ .start_ms = 0.0, .end_ms = src_dur_ms, .speed = 1.0 });
        }
        var acc: f64 = 0.0;
        for (self.clips.items) |*cl| {
            const speed: f64 = @max(0.5, @as(f64, cl.speed));
            const out_len = @max(0.0, cl.end_ms - cl.start_ms) / speed;
            if (t_out_ms >= acc and t_out_ms <= acc + out_len) {
                const t_src = cl.start_ms + (t_out_ms - acc) * speed;
                if (t_src > cl.start_ms + 50.0 and t_src < cl.end_ms - 50.0) {
                    cl.start_ms = t_src;
                    self.syncView();
                    return acc;
                }
                return null;
            }
            acc += out_len;
        }
        return null;
    }

    pub fn trimClipRightAt(self: *Document, t_out_ms: f64, src_dur_ms: f64) !?f64 {
        if (src_dur_ms < 200.0) return null;
        if (self.clips.items.len == 0) {
            try self.clips.append(self.allocator, .{ .start_ms = 0.0, .end_ms = src_dur_ms, .speed = 1.0 });
        }
        var acc: f64 = 0.0;
        for (self.clips.items) |*cl| {
            const speed: f64 = @max(0.5, @as(f64, cl.speed));
            const out_len = @max(0.0, cl.end_ms - cl.start_ms) / speed;
            if (t_out_ms >= acc and t_out_ms <= acc + out_len) {
                const t_src = cl.start_ms + (t_out_ms - acc) * speed;
                if (t_src > cl.start_ms + 50.0 and t_src < cl.end_ms - 50.0) {
                    cl.end_ms = t_src;
                    const new_len = (cl.end_ms - cl.start_ms) / speed;
                    self.syncView();
                    return acc + new_len;
                }
                return null;
            }
            acc += out_len;
        }
        return null;
    }

    pub fn deleteClip(self: *Document, idx: usize) bool {
        if (self.clips.items.len <= 1 or idx >= self.clips.items.len) return false;
        _ = self.clips.orderedRemove(idx);
        self.syncView();
        return true;
    }

    pub fn addMotion(
        self: *Document,
        t_src_ms: f64,
        src_dur_ms: f64,
        scale: f32,
        tilt_deg: f32,
        ease: engine.project.EaseKind,
    ) !usize {
        const dur: f64 = 2000.0;
        const max_start = @max(0.0, src_dur_ms - 400.0);
        const start = std.math.clamp(t_src_ms, 0.0, max_start);
        const end = @min(@max(start + 400.0, src_dur_ms), start + dur);
        try self.motions.append(self.allocator, .{
            .start_ms = start,
            .end_ms = end,
            .scale = scale,
            .tilt_deg = tilt_deg,
            .ease = ease,
            .auto = false,
        });
        self.syncView();
        return self.motions.items.len - 1;
    }

    pub fn deleteMotion(self: *Document, idx: usize) bool {
        if (idx >= self.motions.items.len) return false;
        _ = self.motions.orderedRemove(idx);
        self.syncView();
        return true;
    }

    pub fn applyAutoMotions(self: *Document, events: []const engine.project.TrackEvent, src_dur_ms: f64) !void {
        const generated = try engine.eval.generateAutoMotions(self.allocator, events, src_dur_ms);
        defer self.allocator.free(generated);
        self.motions.clearRetainingCapacity();
        try self.motions.appendSlice(self.allocator, generated);
        self.syncView();
    }

    pub fn addFx(self: *Document, kind: FxKind, t_src_ms: f64, src_dur_ms: f64) !usize {
        const dur: f64 = @min(1500.0, @max(400.0, src_dur_ms * 0.35));
        const max_start = @max(0.0, src_dur_ms - dur);
        const start = std.math.clamp(t_src_ms, 0.0, max_start);
        const end = @min(@max(start + 200.0, src_dur_ms), start + dur);

        var slot = TextSlot{};
        if (kind == .callout) slot.set("标注");
        try self.fx_texts.append(self.allocator, slot);
        try self.fx.append(self.allocator, .{
            .kind = kind,
            .start_ms = start,
            .end_ms = end,
            .x = 0.28,
            .y = if (kind == .callout) 0.14 else 0.26,
            .w = 0.36,
            .h = if (kind == .callout) 0.11 else 0.28,
            .strength = if (kind == .blur) 0.85 else 0.75,
            .fade_ms = 200.0,
            .text = "",
        });
        self.syncView();
        return self.fx.items.len - 1;
    }

    pub fn deleteFx(self: *Document, idx: usize) bool {
        if (idx >= self.fx.items.len) return false;
        _ = self.fx.orderedRemove(idx);
        _ = self.fx_texts.orderedRemove(idx);
        self.syncView();
        return true;
    }

    pub fn fxTextSlot(self: *Document, idx: usize) ?*TextSlot {
        if (idx >= self.fx_texts.items.len) return null;
        return &self.fx_texts.items[idx];
    }
};

/// Bounded JSON snapshot Undo/Redo stack (`max_history` entries).
pub const HistoryStack = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList([]u8) = .empty,
    cursor: usize = 0,

    pub fn init(allocator: std.mem.Allocator, doc: *Document) !HistoryStack {
        var self = HistoryStack{ .allocator = allocator };
        errdefer self.deinit();
        const snap = try doc.serializeJson(allocator);
        errdefer allocator.free(snap);
        try self.entries.append(allocator, snap);
        return self;
    }

    pub fn deinit(self: *HistoryStack) void {
        for (self.entries.items) |buf| self.allocator.free(buf);
        self.entries.deinit(self.allocator);
    }

    pub fn canUndo(self: *const HistoryStack) bool {
        return self.cursor > 0;
    }

    pub fn canRedo(self: *const HistoryStack) bool {
        return self.entries.items.len > 0 and self.cursor + 1 < self.entries.items.len;
    }

    pub fn push(self: *HistoryStack, doc: *Document) !void {
        const snap = try doc.serializeJson(self.allocator);
        errdefer self.allocator.free(snap);

        if (self.entries.items.len > 0 and std.mem.eql(u8, self.entries.items[self.cursor], snap)) {
            self.allocator.free(snap);
            return;
        }
        // Drop redo branch beyond cursor
        while (self.entries.items.len > self.cursor + 1) {
            self.allocator.free(self.entries.pop().?);
        }
        if (self.entries.items.len >= max_history) {
            self.allocator.free(self.entries.orderedRemove(0));
            if (self.cursor > 0) self.cursor -= 1;
        }
        try self.entries.append(self.allocator, snap);
        self.cursor = self.entries.items.len - 1;
    }

    pub fn undo(self: *HistoryStack, doc: *Document) !bool {
        if (!self.canUndo()) return false;
        self.cursor -= 1;
        try doc.restoreFromJson(self.entries.items[self.cursor]);
        return true;
    }

    pub fn redo(self: *HistoryStack, doc: *Document) !bool {
        if (!self.canRedo()) return false;
        self.cursor += 1;
        try doc.restoreFromJson(self.entries.items[self.cursor]);
        return true;
    }
};

test "Document edits clips, motions, FX, and HistoryStack undoes/redoes cleanly" {
    const base_json =
        \\{"version":"wlrec.project/v1","output":{"width":1280,"height":720,"fps":30},"sources":{"screen":"screen.mp4"}}
    ;
    var doc = try Document.initFromJson(std.testing.allocator, base_json, "/tmp/demo");
    defer doc.deinit();

    var hist = try HistoryStack.init(std.testing.allocator, &doc);
    defer hist.deinit();
    try std.testing.expect(!hist.canUndo());

    // Split implicit full clip at 1500ms -> 2 clips, then split second clip again -> 3 clips
    const split_idx = (try doc.splitClipAt(1500.0, 4000.0)).?;
    try std.testing.expectEqual(@as(usize, 1), split_idx);
    const split_idx2 = (try doc.splitClipAt(2500.0, 4000.0)).?;
    try std.testing.expectEqual(@as(usize, 2), split_idx2);
    try std.testing.expectEqual(@as(usize, 3), doc.proj.clips.len);
    try std.testing.expect(doc.deleteClip(2));

    // CapCut Q/W ripple trims on clips
    const q_pos = (try doc.trimClipLeftAt(500.0, 4000.0)).?;
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), q_pos, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f64, 500.0), doc.proj.clips[0].start_ms, 1e-4);

    const w_pos = (try doc.trimClipRightAt(1500.0, 4000.0)).?;
    try std.testing.expect(w_pos > 1000.0);
    try std.testing.expectApproxEqAbs(@as(f64, 2000.0), doc.proj.clips[1].end_ms, 1e-4);
    try std.testing.expectEqual(@as(usize, 2), doc.proj.clips.len);
    try hist.push(&doc);

    // Add Motion & Callout FX
    _ = try doc.addMotion(800.0, 4000.0, 1.85, -6.0, .spring);
    const fx_idx = try doc.addFx(.callout, 1200.0, 4000.0);
    doc.fxTextSlot(fx_idx).?.set("Zero-Copy 零拷贝");
    doc.syncView();
    try std.testing.expectEqualStrings("Zero-Copy 零拷贝", doc.proj.fx[0].text);
    try hist.push(&doc);

    // Undo restores 2 clips, 0 motions, 0 fx
    try std.testing.expect(try hist.undo(&doc));
    try std.testing.expectEqual(@as(usize, 2), doc.proj.clips.len);
    try std.testing.expectEqual(@as(usize, 0), doc.proj.motions.len);
    try std.testing.expectEqual(@as(usize, 0), doc.proj.fx.len);

    // Redo brings back Motion + UTF-8 Callout text
    try std.testing.expect(try hist.redo(&doc));
    try std.testing.expectEqual(@as(usize, 1), doc.proj.motions.len);
    try std.testing.expectEqualStrings("Zero-Copy 零拷贝", doc.proj.fx[0].text);

    // Auto motions + delete guard (never delete last clip)
    try doc.applyAutoMotions(&.{}, 4000.0);
    try std.testing.expectEqual(@as(usize, 1), doc.proj.motions.len);
    try std.testing.expect(doc.deleteClip(1));
    try std.testing.expect(!doc.deleteClip(0));
}
