const std = @import("std");
const engine = @import("engine");
const theme = @import("theme.zig");
const gpu_ui = @import("gpu_ui.zig");

pub const Rect = theme.Rect;
pub const Color = theme.Color;
pub const GpuUi = gpu_ui.GpuUi;

pub const UiInput = struct {
    mouse_x: f32 = 0.0,
    mouse_y: f32 = 0.0,
    mouse_down: bool = false,
    mouse_pressed: bool = false,
    mouse_released: bool = false,
    rmb_pressed: bool = false,
    shift_down: bool = false,
    ctrl_down: bool = false,
    wheel_y: f32 = 0.0,
    active_id: u32 = 0,
    text_buf: [16]u8 = @splat(0),
    text_len: usize = 0,
    backspace: bool = false,
    enter: bool = false,

    pub fn pushText(self: *UiInput, bytes: []const u8) void {
        const space = self.text_buf.len - self.text_len;
        const n = @min(space, bytes.len);
        if (n > 0) {
            @memcpy(self.text_buf[self.text_len..][0..n], bytes[0..n]);
            self.text_len += n;
        }
    }

    pub fn endFrame(self: *UiInput) void {
        if (self.mouse_released or !self.mouse_down) self.active_id = 0;
        self.mouse_pressed = false;
        self.mouse_released = false;
        self.rmb_pressed = false;
        self.wheel_y = 0.0;
        self.text_len = 0;
        self.backspace = false;
        self.enter = false;
    }

    pub fn isHovered(self: *const UiInput, r: Rect) bool {
        return r.contains(self.mouse_x, self.mouse_y);
    }

    pub fn clicked(self: *const UiInput, r: Rect) bool {
        return self.active_id == 0 and self.mouse_pressed and r.contains(self.mouse_x, self.mouse_y);
    }

    pub fn rightClicked(self: *const UiInput, r: Rect) bool {
        return self.active_id == 0 and self.rmb_pressed and r.contains(self.mouse_x, self.mouse_y);
    }
};

pub const ButtonStyle = enum {
    default,
    primary,
    ghost,
    selected,
    violet,
    amber,
    danger,
};

const ButtonColors = struct {
    bg: Color,
    hover: Color,
    border: Color,
    fg: Color,
};

fn buttonColors(style: ButtonStyle) ButtonColors {
    return switch (style) {
        .default => .{
            .bg = theme.palette.surface,
            .hover = theme.palette.surface_hover,
            .border = theme.palette.border,
            .fg = theme.palette.fg_secondary,
        },
        .primary => .{
            .bg = theme.palette.primary_bg,
            .hover = theme.palette.primary_hover,
            .border = theme.palette.primary_bg,
            .fg = theme.palette.primary_fg,
        },
        .ghost => .{
            .bg = theme.palette.transparent,
            .hover = theme.palette.surface_hover,
            .border = theme.palette.transparent,
            .fg = theme.palette.muted,
        },
        .selected => .{
            .bg = theme.palette.surface_hover,
            .hover = theme.palette.surface_hover,
            .border = theme.palette.border_strong,
            .fg = theme.palette.fg,
        },
        .violet => .{
            .bg = theme.palette.violet_soft,
            .hover = theme.hex("8b5cf6", 0.32),
            .border = theme.palette.violet_border,
            .fg = theme.palette.violet_text,
        },
        .amber => .{
            .bg = theme.palette.amber_soft,
            .hover = theme.hex("f59e0b", 0.30),
            .border = theme.palette.amber_border,
            .fg = theme.palette.amber_text,
        },
        .danger => .{
            .bg = theme.palette.danger_bg,
            .hover = theme.palette.danger_hover,
            .border = theme.palette.danger_border,
            .fg = theme.palette.danger_text,
        },
    };
}

pub fn cardBox(ui: *GpuUi, r: Rect, border_col: Color) void {
    ui.rect(r, theme.palette.panel, 8.0, border_col, 1.0, 0.0);
}

fn drawButtonChrome(ui: *GpuUi, in: *const UiInput, r: Rect, style: ButtonStyle) Color {
    const pal = buttonColors(style);
    const hovered = in.isHovered(r);
    const bw: f32 = if (pal.border[3] > 0.0) 1.0 else 0.0;
    ui.rect(r, if (hovered) pal.hover else pal.bg, 6.0, pal.border, bw, 0.0);
    return if (hovered and style == .ghost) theme.palette.fg else pal.fg;
}

pub fn button(ui: *GpuUi, in: *const UiInput, r: Rect, label: []const u8, style: ButtonStyle) bool {
    const fg = drawButtonChrome(ui, in, r, style);
    if (label.len > 0) ui.textCentered(r, 12, label, fg);
    return in.clicked(r);
}

pub fn iconButton(ui: *GpuUi, in: *const UiInput, r: Rect, cp: u21, icon_px: u16, style: ButtonStyle) bool {
    const fg = drawButtonChrome(ui, in, r, style);
    ui.iconCentered(r, icon_px, cp, fg);
    return in.clicked(r);
}

pub fn iconTextButton(
    ui: *GpuUi,
    in: *const UiInput,
    r: Rect,
    cp: u21,
    icon_col: Color,
    label: []const u8,
    style: ButtonStyle,
) bool {
    const fg = drawButtonChrome(ui, in, r, style);
    const icon_px: u16 = 13;
    const tw = ui.font.measureWidth(label, 12);
    const gap: f32 = 5.0;
    const total_w = @as(f32, @floatFromInt(icon_px)) + gap + tw;
    const sx = @round(r.x + (r.w - total_w) * 0.5);
    ui.icon(sx, @round(r.y + (r.h - @as(f32, @floatFromInt(icon_px))) * 0.5), icon_px, cp, icon_col);
    ui.text(sx + @as(f32, @floatFromInt(icon_px)) + gap, @round(r.y + (r.h - 12.0) * 0.5), 12, label, fg);
    return in.clicked(r);
}

fn drawSegmentCell(ui: *GpuUi, cell: Rect, lbl: []const u8, is_on: bool, hovered: bool, primary_pill: bool) void {
    if (is_on) {
        const pill_bg = if (primary_pill) theme.palette.primary_bg else theme.palette.surface_hover;
        const pill_fg = if (primary_pill) theme.palette.primary_fg else theme.palette.fg;
        ui.rect(cell, pill_bg, 5.0, theme.palette.transparent, 0.0, 0.0);
        ui.textCentered(cell, 12, lbl, pill_fg);
        return;
    }
    if (hovered) ui.rect(cell, theme.hex("27272a", 0.45), 5.0, theme.palette.transparent, 0.0, 0.0);
    ui.textCentered(cell, 12, lbl, if (hovered) theme.palette.fg_secondary else theme.palette.muted);
}

pub fn segmentedRow(
    ui: *GpuUi,
    in: *const UiInput,
    r: Rect,
    labels: []const []const u8,
    active_idx: usize,
    primary_pill: bool,
) ?usize {
    if (labels.len == 0) return null;
    ui.rect(r, theme.palette.bg, 7.0, theme.palette.border, 1.0, 0.0);

    const pad: f32 = 2.0;
    const gap: f32 = 2.0;
    const count_f: f32 = @floatFromInt(labels.len);
    const cell_w = (r.w - pad * 2.0 - gap * (count_f - 1.0)) / count_f;
    const cell_h = @max(1.0, r.h - pad * 2.0);

    var clicked_idx: ?usize = null;
    for (labels, 0..) |lbl, i| {
        const fi: f32 = @floatFromInt(i);
        const cell = Rect{
            .x = r.x + pad + fi * (cell_w + gap),
            .y = r.y + pad,
            .w = cell_w,
            .h = cell_h,
        };
        drawSegmentCell(ui, cell, lbl, i == active_idx, in.isHovered(cell), primary_pill);
        if (in.clicked(cell)) clicked_idx = i;
    }
    return clicked_idx;
}

pub fn switchRow(ui: *GpuUi, in: *const UiInput, r: Rect, label: []const u8, checked: *bool) bool {
    const sw_w: f32 = 34.0;
    const sw_h: f32 = 19.0;
    const sw = Rect{
        .x = r.x + r.w - sw_w,
        .y = @round(r.y + (r.h - sw_h) * 0.5),
        .w = sw_w,
        .h = sw_h,
    };
    const ty = @round(r.y + (r.h - 12.0) * 0.5);
    ui.text(r.x, ty, 12, label, theme.palette.fg_secondary);

    const on = checked.*;
    const track_col = if (on) theme.palette.primary_bg else theme.palette.surface_hover;
    ui.rect(sw, track_col, sw_h * 0.5, theme.palette.white_hairline, 1.0, 0.0);

    const knob_d: f32 = 13.0;
    const knob_x = if (on) sw.x + sw.w - knob_d - 3.0 else sw.x + 3.0;
    const knob = Rect{ .x = knob_x, .y = sw.y + 3.0, .w = knob_d, .h = knob_d };
    ui.rect(knob, if (on) theme.palette.bg else theme.palette.muted, knob_d * 0.5, theme.palette.transparent, 0.0, 0.0);

    if (in.clicked(r)) {
        checked.* = !checked.*;
        return true;
    }
    return false;
}

pub fn sliderRow(
    ui: *GpuUi,
    in: *UiInput,
    id: u32,
    r: Rect,
    label: []const u8,
    val_text: []const u8,
    val: *f32,
    min_v: f32,
    max_v: f32,
    accent: Color,
) bool {
    ui.text(r.x, r.y, 12, label, theme.palette.muted);
    const val_w = ui.font.measureWidth(val_text, 12);
    ui.text(r.x + r.w - val_w, r.y, 12, val_text, theme.palette.fg_secondary);

    const track_y = r.y + 22.0;
    const track = Rect{ .x = r.x, .y = track_y, .w = r.w, .h = 5.0 };
    const hit = Rect{ .x = r.x - 4.0, .y = track_y - 8.0, .w = r.w + 8.0, .h = 21.0 };

    if (in.active_id == 0 and in.mouse_pressed and hit.contains(in.mouse_x, in.mouse_y)) {
        in.active_id = id;
    }

    var changed = false;
    if (in.active_id == id and in.mouse_down) {
        const span = @max(1e-5, max_v - min_v);
        const frac = std.math.clamp((in.mouse_x - track.x) / @max(track.w, 1.0), 0.0, 1.0);
        const next = min_v + frac * span;
        if (@abs(next - val.*) > 1e-5) {
            val.* = next;
            changed = true;
        }
    }

    const norm = std.math.clamp((val.* - min_v) / @max(1e-5, max_v - min_v), 0.0, 1.0);
    ui.rect(track, theme.palette.surface_hover, 2.5, theme.palette.transparent, 0.0, 0.0);
    if (norm > 0.005) {
        ui.rect(.{ .x = track.x, .y = track.y, .w = track.w * norm, .h = track.h }, accent, 2.5, theme.palette.transparent, 0.0, 0.0);
    }

    const thumb_d: f32 = 14.0;
    const tx = track.x + norm * track.w - thumb_d * 0.5;
    const ty = track.y + track.h * 0.5 - thumb_d * 0.5;
    ui.rect(.{ .x = tx, .y = ty, .w = thumb_d, .h = thumb_d }, theme.palette.fg, thumb_d * 0.5, theme.palette.bg, 2.0, 4.0);
    return changed;
}

pub const HexField = struct {
    focused: bool = false,
    buf: [7]u8 = "#000000".*,
    len: usize = 7,

    pub fn syncFromRgb(self: *HexField, rgb: engine.project.RgbColor) void {
        self.buf = rgb.toHex();
        self.len = 7;
    }

    fn commitHex(self: *HexField, hsv: *theme.Hsv, rgb: *engine.project.RgbColor, blur: bool) bool {
        if (blur) self.focused = false;
        if (self.len != 7) return false;
        const parsed = engine.project.RgbColor.parseHex(self.buf[0..7]) catch return false;
        rgb.* = parsed;
        hsv.* = theme.rgbToHsv(parsed);
        return true;
    }

    pub fn applyInput(self: *HexField, in: *const UiInput, hsv: *theme.Hsv, rgb: *engine.project.RgbColor) bool {
        if (!self.focused) return false;
        if (in.backspace and self.len > 1) self.len -= 1;
        for (in.text_buf[0..in.text_len]) |ch| {
            if (std.ascii.isHex(ch) and self.len < 7) {
                self.buf[self.len] = std.ascii.toLower(ch);
                self.len += 1;
            }
        }
        if (in.enter or in.text_len > 0) return self.commitHex(hsv, rgb, in.enter);
        return false;
    }
};

fn drawHexInputRow(
    ui: *GpuUi,
    in: *const UiInput,
    x: f32,
    y: f32,
    w: f32,
    hex_field: *HexField,
    hsv: *theme.Hsv,
    rgb: *engine.project.RgbColor,
    changed: *bool,
) void {
    const sw = Rect{ .x = x, .y = y, .w = 26.0, .h = 26.0 };
    ui.rect(sw, theme.fromRgb(rgb.*, 1.0), 5.0, theme.palette.white_hairline, 1.0, 0.0);

    const hex_box = Rect{ .x = x + 34.0, .y = y, .w = w - 34.0, .h = 26.0 };
    if (in.mouse_pressed) {
        const hit = hex_box.contains(in.mouse_x, in.mouse_y);
        if (hit and !hex_field.focused) {
            hex_field.syncFromRgb(rgb.*);
            hex_field.focused = true;
        } else if (!hit and hex_field.focused) {
            hex_field.focused = false;
            hex_field.syncFromRgb(rgb.*);
        }
    }
    if (hex_field.applyInput(in, hsv, rgb)) changed.* = true;
    if (!hex_field.focused) hex_field.syncFromRgb(rgb.*);

    const border = if (hex_field.focused) theme.palette.border_strong else theme.palette.border;
    ui.rect(hex_box, theme.palette.input_bg, 5.0, border, 1.0, 0.0);
    const slice = hex_field.buf[0..hex_field.len];
    ui.text(hex_box.x + 8.0, hex_box.y + 7.0, 12, slice, theme.palette.fg);
    if (hex_field.focused) {
        const caret_x = hex_box.x + 9.0 + ui.font.measureWidth(slice, 12);
        ui.rect(.{ .x = caret_x, .y = hex_box.y + 5.0, .w = 1.5, .h = 16.0 }, theme.palette.fg, 0.0, theme.palette.transparent, 0.0, 0.0);
    }
}

/// Interactive 2D HSV Saturation-Value square + Rainbow Hue bar + editable Hex input.
/// Returns total vertical height consumed.
pub fn colorPicker2D(
    ui: *GpuUi,
    in: *UiInput,
    sv_id: u32,
    hue_id: u32,
    box_x: f32,
    box_y: f32,
    w: f32,
    hsv: *theme.Hsv,
    hex_field: *HexField,
    rgb: *engine.project.RgbColor,
    changed: *bool,
) f32 {
    const sv_box = Rect{ .x = box_x, .y = box_y, .w = w, .h = 104.0 };
    ui.hsvSvBox(sv_box, hsv.h, 6.0);

    if (in.active_id == 0 and in.mouse_pressed and sv_box.contains(in.mouse_x, in.mouse_y)) {
        in.active_id = sv_id;
        hex_field.focused = false;
    }
    if (in.active_id == sv_id and in.mouse_down) {
        hsv.s = std.math.clamp((in.mouse_x - sv_box.x) / @max(sv_box.w, 1.0), 0.0, 1.0);
        hsv.v = 1.0 - std.math.clamp((in.mouse_y - sv_box.y) / @max(sv_box.h, 1.0), 0.0, 1.0);
        rgb.* = theme.hsvToRgb(hsv.*);
        changed.* = true;
    }

    const cx = sv_box.x + std.math.clamp(hsv.s, 0.0, 1.0) * sv_box.w;
    const cy = sv_box.y + (1.0 - std.math.clamp(hsv.v, 0.0, 1.0)) * sv_box.h;
    ui.rect(.{ .x = cx - 6.0, .y = cy - 6.0, .w = 12.0, .h = 12.0 }, theme.palette.transparent, 6.0, theme.palette.fg, 2.0, 3.0);

    const hue_box = Rect{ .x = box_x, .y = box_y + 114.0, .w = w, .h = 12.0 };
    const hue_hit = Rect{ .x = box_x - 2.0, .y = hue_box.y - 4.0, .w = w + 4.0, .h = 20.0 };
    ui.hsvHueBar(hue_box);

    if (in.active_id == 0 and in.mouse_pressed and hue_hit.contains(in.mouse_x, in.mouse_y)) {
        in.active_id = hue_id;
        hex_field.focused = false;
    }
    if (in.active_id == hue_id and in.mouse_down) {
        hsv.h = std.math.clamp((in.mouse_x - hue_box.x) / @max(hue_box.w, 1.0), 0.0, 0.999) * 360.0;
        rgb.* = theme.hsvToRgb(hsv.*);
        changed.* = true;
    }

    const hx = hue_box.x + std.math.clamp(hsv.h / 360.0, 0.0, 1.0) * hue_box.w;
    ui.rect(.{ .x = hx - 7.0, .y = hue_box.y - 1.0, .w = 14.0, .h = 14.0 }, theme.palette.fg, 7.0, theme.palette.bg, 2.0, 3.0);

    drawHexInputRow(ui, in, box_x, box_y + 136.0, w, hex_field, hsv, rgb, changed);
    return 168.0;
}

/// 3x3 magnetic camera position grid (`0..8`, row-major).
pub fn posGrid3x3(ui: *GpuUi, in: *const UiInput, r: Rect, pos: *u8) bool {
    ui.rect(r, theme.palette.bg, 8.0, theme.palette.border, 1.0, 0.0);
    const pad: f32 = 8.0;
    const gap: f32 = 6.0;
    const cw = (r.w - pad * 2.0 - gap * 2.0) / 3.0;
    const ch = (r.h - pad * 2.0 - gap * 2.0) / 3.0;

    var changed = false;
    for (0..9) |idx| {
        const col: f32 = @floatFromInt(idx % 3);
        const row: f32 = @floatFromInt(idx / 3);
        const cell = Rect{
            .x = r.x + pad + col * (cw + gap),
            .y = r.y + pad + row * (ch + gap),
            .w = cw,
            .h = ch,
        };
        const selected = pos.* == @as(u8, @intCast(idx));
        const hovered = in.isHovered(cell);
        const bg = if (selected) theme.palette.primary_bg else if (hovered) theme.palette.surface_hover else theme.palette.surface;
        const border = if (selected) theme.palette.primary_bg else theme.palette.border;
        ui.rect(cell, bg, 5.0, border, 1.0, 0.0);

        const dot = Rect{ .x = cell.x + cw * 0.5 - 3.0, .y = cell.y + ch * 0.5 - 3.0, .w = 6.0, .h = 6.0 };
        ui.rect(dot, if (selected) theme.palette.bg else theme.palette.dim, 3.0, theme.palette.transparent, 0.0, 0.0);

        if (in.clicked(cell)) {
            pos.* = @intCast(idx);
            changed = true;
        }
    }
    return changed;
}

/// Floating dropdown popover positioned above `anchor`.
pub fn popoverMenu(
    ui: *GpuUi,
    in: *const UiInput,
    anchor: Rect,
    items: []const []const u8,
    open: *bool,
) ?usize {
    if (!open.* or items.len == 0) return null;
    // Flush prior scene batches so floating popover always paints above underlying text.
    ui.flushBatches();
    const item_h: f32 = 28.0;
    const pad: f32 = 4.0;
    const menu_w: f32 = 112.0;
    const menu_h = @as(f32, @floatFromInt(items.len)) * item_h + pad * 2.0;
    const menu = Rect{
        .x = anchor.x,
        .y = anchor.y - menu_h - 6.0,
        .w = menu_w,
        .h = menu_h,
    };
    ui.rect(menu, theme.palette.surface, 8.0, theme.palette.border_strong, 1.0, 14.0);

    var picked: ?usize = null;
    for (items, 0..) |lbl, i| {
        const ir = Rect{
            .x = menu.x + pad,
            .y = menu.y + pad + @as(f32, @floatFromInt(i)) * item_h,
            .w = menu.w - pad * 2.0,
            .h = item_h,
        };
        if (in.isHovered(ir)) {
            ui.rect(ir, theme.palette.surface_hover, 5.0, theme.palette.transparent, 0.0, 0.0);
        }
        ui.text(ir.x + 10.0, ir.y + 8.0, 12, lbl, theme.palette.fg);
        if (in.clicked(ir)) {
            picked = i;
            open.* = false;
        }
    }
    if (in.mouse_pressed and !menu.contains(in.mouse_x, in.mouse_y) and !anchor.contains(in.mouse_x, in.mouse_y)) {
        open.* = false;
    }
    return picked;
}

test "widgets handle clicks, toggles, slider drag capture, 2D HSV picker, and 3x3 snap grid headlessly" {
    var ui = try GpuUi.initHeadless(std.testing.allocator);
    defer ui.deinit();
    ui.beginFrame(1280, 720);

    // 1. Switch toggle
    var checked = false;
    var in = UiInput{ .mouse_x = 120, .mouse_y = 20, .mouse_down = true, .mouse_pressed = true };
    try std.testing.expect(switchRow(&ui, &in, .{ .x = 10, .y = 10, .w = 200, .h = 24 }, "镜像", &checked));
    try std.testing.expect(checked);

    // 2. Slider drag capture
    var val: f32 = 0.0;
    in = .{ .mouse_x = 110, .mouse_y = 72, .mouse_down = true, .mouse_pressed = true };
    try std.testing.expect(sliderRow(&ui, &in, 42, .{ .x = 10, .y = 50, .w = 200, .h = 34 }, "缩放", "1.0x", &val, 1.0, 3.0, theme.palette.violet));
    try std.testing.expectEqual(@as(u32, 42), in.active_id);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), val, 0.02);

    // 3. 2D HSV picker SV drag + editable Hex input updates RGB cleanly
    var hsv = theme.Hsv{ .h = 0.0, .s = 0.0, .v = 0.0 };
    var hex_field = HexField{};
    var rgb = engine.project.RgbColor{ .r = 0, .g = 0, .b = 0 };
    var color_changed = false;
    in = .{ .mouse_x = 209, .mouse_y = 100, .mouse_down = true, .mouse_pressed = true };
    const h_used = colorPicker2D(&ui, &in, 100, 101, 10, 100, 200, &hsv, &hex_field, &rgb, &color_changed);
    try std.testing.expect(h_used > 160.0);
    try std.testing.expect(color_changed);
    try std.testing.expect(rgb.r > 0.95);

    hex_field.focused = true;
    hex_field.len = 1; // keep leading '#'
    in = .{};
    in.pushText("00ff80");
    in.enter = true;
    try std.testing.expect(hex_field.applyInput(&in, &hsv, &rgb));
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), rgb.g, 1e-3);
    try std.testing.expect(!hex_field.focused);

    // 4. 3x3 snap grid click selects top-left (0)
    var pos: u8 = 8;
    in = .{ .mouse_x = 28, .mouse_y = 318, .mouse_down = true, .mouse_pressed = true };
    try std.testing.expect(posGrid3x3(&ui, &in, .{ .x = 10, .y = 300, .w = 144, .h = 108 }, &pos));
    try std.testing.expectEqual(@as(u8, 0), pos);

    // 5. Popover click selects option and closes menu
    var open = true;
    const opts = [_][]const u8{ "聚光灯", "模糊", "标注" };
    const anchor = Rect{ .x = 50, .y = 500, .w = 60, .h = 24 };
    in = .{ .mouse_x = 80, .mouse_y = 420, .mouse_down = true, .mouse_pressed = true };
    const picked = popoverMenu(&ui, &in, anchor, &opts, &open);
    try std.testing.expectEqual(@as(?usize, 0), picked);
    try std.testing.expect(!open);
}
