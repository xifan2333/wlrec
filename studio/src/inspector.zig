const std = @import("std");
const engine = @import("engine");
const theme = @import("theme.zig");
const layout = @import("layout.zig");
const gpu_ui = @import("gpu_ui.zig");
const icons = @import("icons.zig");
const document = @import("document.zig");
const widgets = @import("widgets.zig");

const Rect = theme.Rect;
const GpuUi = gpu_ui.GpuUi;
const UiInput = widgets.UiInput;
const Project = engine.project.Project;

pub const GlobalTab = enum(usize) {
    bg = 0,
    cam = 1,
    cur = 2,
    aud = 3,
};

pub const Selection = union(enum) {
    none,
    motion: usize,
    fx: usize,
    clip: usize,
};

pub const InspectorAction = enum {
    none,
    delete_selected,
    split_clip,
    pick_bg_image,
};

pub const InspectorResult = struct {
    mutated: bool = false,
    action: InspectorAction = .none,
};

pub const InspectorState = struct {
    active_tab: GlobalTab = .bg,
    selection: Selection = .none,
    active_stop: u8 = 0,
    hsv: theme.Hsv = .{ .h = 242.0, .s = 0.62, .v = 0.50 },
    hex_field: widgets.HexField = .{},
    callout_focused: bool = false,
    hsv_synced: bool = false,
    scroll_y: f32 = 0.0,

    pub fn isTextFocused(self: *const InspectorState) bool {
        return self.hex_field.focused or self.callout_focused;
    }

    pub fn blurText(self: *InspectorState) void {
        self.hex_field.focused = false;
        self.callout_focused = false;
    }

    pub fn syncHsvFromProject(self: *InspectorState, bg: engine.project.BackgroundSpec) void {
        const col = if (self.active_stop == 0) bg.color_start else bg.color_end;
        self.hsv = theme.rgbToHsv(col);
        self.hex_field.syncFromRgb(col);
        self.hsv_synced = true;
    }
};

fn fmtBuf(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, fmt, args) catch "";
}

fn drawContextHeader(
    ui: *GpuUi,
    in: *const UiInput,
    hdr: Rect,
    st: *InspectorState,
    proj: *const Project,
) void {
    ui.rect(hdr, theme.hex("18181b", 0.72), 0.0, theme.palette.border, 0.0, 0.0);
    ui.rect(.{ .x = hdr.x, .y = hdr.y + hdr.h - 1.0, .w = hdr.w, .h = 1.0 }, theme.palette.border, 0.0, theme.palette.transparent, 0.0, 0.0);

    var title_buf: [48]u8 = undefined;
    var dot_col = theme.palette.violet;
    const title: []const u8 = switch (st.selection) {
        .none => "",
        .motion => "动作",
        .fx => |idx| blk: {
            dot_col = theme.palette.amber;
            if (idx >= proj.fx.len) break :blk "效果";
            break :blk switch (proj.fx[idx].kind) {
                .spotlight => "聚光灯",
                .blur => "模糊",
                .callout => "标注",
            };
        },
        .clip => |idx| blk: {
            dot_col = theme.palette.sky;
            break :blk fmtBuf(&title_buf, "片段 #{}", .{idx + 1});
        },
    };

    const cy = hdr.y + hdr.h * 0.5;
    ui.rect(.{ .x = hdr.x + 14.0, .y = cy - 4.0, .w = 8.0, .h = 8.0 }, dot_col, 4.0, theme.palette.transparent, 0.0, 0.0);
    ui.text(hdr.x + 28.0, cy - 7.0, 13, title, theme.palette.fg);

    const close_btn = Rect{ .x = hdr.x + hdr.w - 34.0, .y = cy - 12.0, .w = 24.0, .h = 24.0 };
    if (widgets.iconButton(ui, in, close_btn, icons.close, 14, .ghost)) {
        st.selection = .none;
        st.scroll_y = 0.0;
    }
}

fn drawGlobalTabsHeader(ui: *GpuUi, in: *const UiInput, hdr: Rect, st: *InspectorState) void {
    ui.rect(.{ .x = hdr.x, .y = hdr.y + hdr.h - 1.0, .w = hdr.w, .h = 1.0 }, theme.palette.border, 0.0, theme.palette.transparent, 0.0, 0.0);
    const tab_labels = [_][]const u8{ "背景", "摄像头", "光标", "音频" };
    const bar = hdr.inset(10.0, 10.0);
    if (widgets.segmentedRow(ui, in, bar, &tab_labels, @backingInt(st.active_tab), false)) |picked| {
        st.active_tab = @fromBackingInt(@intCast(picked));
        st.scroll_y = 0.0;
    }
}

fn drawStopSelector(
    ui: *GpuUi,
    in: *const UiInput,
    x: f32,
    y: f32,
    w: f32,
    st: *InspectorState,
    bg: *engine.project.BackgroundSpec,
    mutated: *bool,
) void {
    const b0 = Rect{ .x = x, .y = y, .w = 54.0, .h = 26.0 };
    const b1 = Rect{ .x = x + 60.0, .y = y, .w = 54.0, .h = 26.0 };
    if (widgets.button(ui, in, b0, "   1", if (st.active_stop == 0) .selected else .default)) {
        st.active_stop = 0;
        st.syncHsvFromProject(bg.*);
    }
    ui.rect(.{ .x = b0.x + 8.0, .y = b0.y + 6.0, .w = 14.0, .h = 14.0 }, theme.fromRgb(bg.color_start, 1.0), 3.0, theme.palette.white_hairline, 1.0, 0.0);

    if (widgets.button(ui, in, b1, "   2", if (st.active_stop == 1) .selected else .default)) {
        st.active_stop = 1;
        st.syncHsvFromProject(bg.*);
    }
    ui.rect(.{ .x = b1.x + 8.0, .y = b1.y + 6.0, .w = 14.0, .h = 14.0 }, theme.fromRgb(bg.color_end, 1.0), 3.0, theme.palette.white_hairline, 1.0, 0.0);

    const swap_r = Rect{ .x = x + w - 28.0, .y = y, .w = 28.0, .h = 26.0 };
    if (widgets.iconButton(ui, in, swap_r, icons.swap, 13, .ghost)) {
        const tmp = bg.color_start;
        bg.color_start = bg.color_end;
        bg.color_end = tmp;
        st.syncHsvFromProject(bg.*);
        mutated.* = true;
    }
}

fn drawPresetSwatches(
    ui: *GpuUi,
    in: *const UiInput,
    x: f32,
    y: f32,
    w: f32,
    st: *InspectorState,
    bg: *engine.project.BackgroundSpec,
    mutated: *bool,
) void {
    const gap: f32 = 6.0;
    const sw_w = (w - gap * 5.0) / 6.0;
    for (theme.bg_presets, 0..) |preset, i| {
        const fi: f32 = @floatFromInt(i);
        const r = Rect{ .x = x + fi * (sw_w + gap), .y = y, .w = sw_w, .h = 22.0 };
        ui.gradientRect(r, theme.fromRgb(preset.c0, 1.0), theme.fromRgb(preset.c1, 1.0), 5.0, theme.palette.white_hairline, 1.0);
        if (in.clicked(r)) {
            bg.color_start = preset.c0;
            bg.color_end = preset.c1;
            st.syncHsvFromProject(bg.*);
            mutated.* = true;
        }
    }
}

fn drawBgColorCard(
    ui: *GpuUi,
    in: *UiInput,
    x: f32,
    y: f32,
    w: f32,
    st: *InspectorState,
    bg: *engine.project.BackgroundSpec,
    mutated: *bool,
) f32 {
    const is_grad = bg.mode == .gradient;
    const card_h: f32 = if (is_grad) 304.0 else 224.0;
    widgets.cardBox(ui, .{ .x = x, .y = y, .w = w, .h = card_h }, theme.palette.border);

    var cy = y + 12.0;
    const ix = x + 12.0;
    const iw = w - 24.0;

    if (is_grad) {
        drawStopSelector(ui, in, ix, cy, iw, st, bg, mutated);
        cy += 34.0;
    } else {
        st.active_stop = 0;
    }

    if (!st.hsv_synced) st.syncHsvFromProject(bg.*);
    const active_rgb = if (st.active_stop == 0) &bg.color_start else &bg.color_end;
    cy += widgets.colorPicker2D(ui, in, 100, 101, ix, cy, iw, &st.hsv, &st.hex_field, active_rgb, mutated);
    drawPresetSwatches(ui, in, ix, cy + 4.0, iw, st, bg, mutated);
    cy += 34.0;

    if (is_grad) {
        var buf: [16]u8 = undefined;
        const txt = fmtBuf(&buf, "{d:.0}°", .{bg.angle_deg});
        if (widgets.sliderRow(ui, in, 102, .{ .x = ix, .y = cy, .w = iw, .h = 34.0 }, "角度", txt, &bg.angle_deg, 0.0, 360.0, theme.palette.fg)) {
            mutated.* = true;
        }
    }
    return card_h;
}

pub fn drawBgPanel(ui: *GpuUi, in: *UiInput, x: f32, y0: f32, w: f32, st: *InspectorState, proj: *Project, res: *InspectorResult) f32 {
    var y = y0;
    const modes = [_][]const u8{ "渐变", "纯色", "图片", "无" };
    const mode_idx: usize = @backingInt(proj.background.mode);
    if (widgets.segmentedRow(ui, in, .{ .x = x, .y = y, .w = w, .h = 30.0 }, &modes, mode_idx, false)) |picked| {
        proj.background.mode = @fromBackingInt(@intCast(picked));
        st.syncHsvFromProject(proj.background);
        res.mutated = true;
    }
    y += 42.0;

    if (proj.background.mode == .gradient or proj.background.mode == .solid) {
        y += drawBgColorCard(ui, in, x, y, w, st, &proj.background, &res.mutated) + 12.0;
    } else if (proj.background.mode == .image) {
        widgets.cardBox(ui, .{ .x = x, .y = y, .w = w, .h = 100.0 }, theme.palette.border);
        const ix = x + 12.0;
        const iw = w - 24.0;
        const img_lbl = if (proj.background.image) |p| std.fs.path.basename(p) else "选择图片…";
        if (widgets.iconTextButton(ui, in, .{ .x = ix, .y = y + 10.0, .w = iw, .h = 28.0 }, icons.image, theme.palette.sky, img_lbl, .default)) {
            res.action = .pick_bg_image;
        }
        var buf: [16]u8 = undefined;
        const txt = fmtBuf(&buf, "{d:.0} px", .{proj.background.blur_px});
        if (widgets.sliderRow(ui, in, 103, .{ .x = ix, .y = y + 48.0, .w = iw, .h = 36.0 }, "模糊", txt, &proj.background.blur_px, 0.0, 64.0, theme.palette.fg)) {
            res.mutated = true;
        }
        y += 112.0;
    }

    // Frame card
    widgets.cardBox(ui, .{ .x = x, .y = y, .w = w, .h = 124.0 }, theme.palette.border);
    const ix = x + 12.0;
    const iw = w - 24.0;
    ui.text(ix, y + 12.0, 11, "框架", theme.palette.muted);

    var b2: [16]u8 = undefined;
    var b3: [16]u8 = undefined;
    const rad_t = fmtBuf(&b2, "{d:.0} px", .{proj.frame.radius});
    if (widgets.sliderRow(ui, in, 105, .{ .x = ix, .y = y + 32.0, .w = iw, .h = 34.0 }, "圆角", rad_t, &proj.frame.radius, 0.0, 44.0, theme.palette.fg)) {
        res.mutated = true;
    }
    const sh_t = fmtBuf(&b3, "{d:.0}%", .{proj.frame.shadow * 100.0});
    if (widgets.sliderRow(ui, in, 106, .{ .x = ix, .y = y + 74.0, .w = iw, .h = 34.0 }, "投影", sh_t, &proj.frame.shadow, 0.0, 1.0, theme.palette.fg)) {
        res.mutated = true;
    }
    return (y + 124.0) - y0;
}

fn drawToggleCard(ui: *GpuUi, in: *const UiInput, x: f32, y: f32, w: f32, label: []const u8, checked: *bool, mutated: *bool) f32 {
    widgets.cardBox(ui, .{ .x = x, .y = y, .w = w, .h = 44.0 }, theme.palette.border);
    if (widgets.switchRow(ui, in, .{ .x = x + 12.0, .y = y + 10.0, .w = w - 24.0, .h = 24.0 }, label, checked)) {
        mutated.* = true;
    }
    return 56.0;
}

pub fn drawCurPanel(ui: *GpuUi, in: *UiInput, x: f32, y0: f32, w: f32, proj: *Project, mutated: *bool) f32 {
    const ix = x + 12.0;
    const iw = w - 24.0;
    const y = y0 + drawToggleCard(ui, in, x, y0, w, "显示", &proj.cursor.enabled, mutated);

    widgets.cardBox(ui, .{ .x = x, .y = y, .w = w, .h = 138.0 }, theme.palette.border);
    const styles = [_][]const u8{ "箭头", "圆点" };
    if (widgets.segmentedRow(ui, in, .{ .x = ix, .y = y + 12.0, .w = iw, .h = 30.0 }, &styles, @backingInt(proj.cursor.style), false)) |picked| {
        proj.cursor.style = @fromBackingInt(@intCast(picked));
        mutated.* = true;
    }

    var b1: [16]u8 = undefined;
    const sz_t = fmtBuf(&b1, "{d:.1}×", .{proj.cursor.size});
    if (widgets.sliderRow(ui, in, 301, .{ .x = ix, .y = y + 52.0, .w = iw, .h = 34.0 }, "大小", sz_t, &proj.cursor.size, 0.8, 2.8, theme.palette.fg)) {
        mutated.* = true;
    }

    var smooth_f: f32 = @floatCast(proj.cursor.smooth_ms);
    var b2: [16]u8 = undefined;
    const sm_t = fmtBuf(&b2, "{d:.0} ms", .{smooth_f});
    if (widgets.sliderRow(ui, in, 302, .{ .x = ix, .y = y + 94.0, .w = iw, .h = 34.0 }, "平滑", sm_t, &smooth_f, 0.0, 200.0, theme.palette.fg)) {
        proj.cursor.smooth_ms = smooth_f;
        mutated.* = true;
    }
    return (y + 138.0) - y0;
}

fn drawAudioCard(
    ui: *GpuUi,
    in: *UiInput,
    id: u32,
    x: f32,
    y: f32,
    w: f32,
    icon_cp: u21,
    label: []const u8,
    accent: theme.Color,
    track: *engine.project.AudioTrackGain,
    mutated: *bool,
) void {
    widgets.cardBox(ui, .{ .x = x, .y = y, .w = w, .h = 88.0 }, theme.palette.border);
    const ix = x + 12.0;
    const iw = w - 24.0;

    ui.icon(ix, y + 12.0, 14, icon_cp, accent);
    ui.text(ix + 20.0, y + 12.0, 12, label, theme.palette.fg);

    const mute_r = Rect{ .x = ix + iw - 28.0, .y = y + 8.0, .w = 28.0, .h = 24.0 };
    const mute_icon = if (track.muted) icons.volume_off else icons.volume_on;
    if (widgets.iconButton(ui, in, mute_r, mute_icon, 14, if (track.muted) .danger else .default)) {
        track.muted = !track.muted;
        mutated.* = true;
    }

    var buf: [16]u8 = undefined;
    const db_t = if (track.gain_db > 0.05) fmtBuf(&buf, "+{d:.0} dB", .{track.gain_db}) else fmtBuf(&buf, "{d:.0} dB", .{track.gain_db});
    if (widgets.sliderRow(ui, in, id, .{ .x = ix, .y = y + 42.0, .w = iw, .h = 34.0 }, "增益", db_t, &track.gain_db, -24.0, 12.0, accent)) {
        mutated.* = true;
    }
}

pub fn drawAudPanel(ui: *GpuUi, in: *UiInput, x: f32, y0: f32, w: f32, proj: *Project, mutated: *bool) f32 {
    drawAudioCard(ui, in, 401, x, y0, w, icons.mic, "麦克风", theme.palette.emerald, &proj.audio.mic, mutated);
    drawAudioCard(ui, in, 402, x, y0 + 100.0, w, icons.monitor, "系统声", theme.palette.sky, &proj.audio.system, mutated);
    return 188.0;
}

fn applyMotionTemplate(m: *engine.project.Motion, tpl: usize, is_portrait: bool) void {
    m.auto = false;
    switch (tpl) {
        0 => { // 默认画布
            m.screen_rect = null;
            m.cam_rect = null;
            m.screen_alpha = null;
            m.cam_alpha = null;
        },
        1 => { // 全屏人像
            m.screen_rect = null;
            m.cam_rect = .{ 0.04, 0.04, 0.92, 0.92 };
            m.screen_alpha = 0.0;
            m.cam_alpha = 1.0;
        },
        2 => { // 分屏（横屏左右 / 竖屏上下）
            if (is_portrait) {
                m.screen_rect = .{ 0.04, 0.04, 0.92, 0.36 };
                m.cam_rect = .{ 0.04, 0.42, 0.92, 0.54 };
            } else {
                m.screen_rect = .{ 0.04, 0.14, 0.58, 0.72 };
                m.cam_rect = .{ 0.64, 0.14, 0.32, 0.72 };
            }
            m.screen_alpha = 1.0;
            m.cam_alpha = 1.0;
        },
        else => { // 纯屏（隐藏人像）
            m.screen_rect = null;
            m.cam_rect = null;
            m.screen_alpha = 1.0;
            m.cam_alpha = 0.0;
        },
    }
}

pub fn drawMotionCtxPanel(
    ui: *GpuUi,
    in: *UiInput,
    x: f32,
    y0: f32,
    w: f32,
    m: *engine.project.Motion,
    is_portrait: bool,
    res: *InspectorResult,
) f32 {
    var y = y0;
    const ix = x + 12.0;
    const iw = w - 24.0;

    // 1. One-click layout templates (populate freeform rects, still freely draggable)
    widgets.cardBox(ui, .{ .x = x, .y = y, .w = w, .h = 104.0 }, theme.palette.violet_border);
    ui.text(ix, y + 10.0, 11, "排版模板", theme.palette.violet_text);
    if (m.auto) {
        const tag = Rect{ .x = ix + iw - 44.0, .y = y + 8.0, .w = 44.0, .h = 18.0 };
        ui.rect(tag, theme.palette.violet_soft, 4.0, theme.palette.transparent, 0.0, 0.0);
        ui.textCentered(tag, 10, "自动", theme.palette.violet_text);
    }

    const tpl_labels = [_][]const u8{ "默认", "全屏人像", "分屏", "纯屏" };
    const bw = (iw - 6.0) * 0.5;
    for (tpl_labels, 0..) |lbl, i| {
        const col: f32 = @floatFromInt(i % 2);
        const row: f32 = @floatFromInt(i / 2);
        const br = Rect{ .x = ix + col * (bw + 6.0), .y = y + 30.0 + row * 34.0, .w = bw, .h = 28.0 };
        if (widgets.button(ui, in, br, lbl, .default)) {
            applyMotionTemplate(m, i, is_portrait);
            res.mutated = true;
        }
    }
    y += 116.0;

    // 2. Camera lens card
    widgets.cardBox(ui, .{ .x = x, .y = y, .w = w, .h = 172.0 }, theme.palette.border);
    ui.text(ix, y + 10.0, 11, "镜头", theme.palette.muted);
    var b1: [16]u8 = undefined;
    const sc_t = fmtBuf(&b1, "{d:.1}×", .{m.scale});
    if (widgets.sliderRow(ui, in, 501, .{ .x = ix, .y = y + 30.0, .w = iw, .h = 34.0 }, "缩放", sc_t, &m.scale, 1.0, 3.5, theme.palette.violet)) {
        m.auto = false;
        res.mutated = true;
    }
    var b2: [16]u8 = undefined;
    const ti_t = fmtBuf(&b2, "{d:.0}°", .{m.tilt_deg});
    if (widgets.sliderRow(ui, in, 502, .{ .x = ix, .y = y + 72.0, .w = iw, .h = 34.0 }, "倾斜", ti_t, &m.tilt_deg, -16.0, 16.0, theme.palette.violet)) {
        m.auto = false;
        res.mutated = true;
    }

    ui.text(ix, y + 114.0, 11, "焦点", theme.palette.muted);
    const focus_opts = [_][]const u8{ "跟随", "定点" };
    const is_manual: usize = if (m.x != null and m.y != null) 1 else 0;
    if (widgets.segmentedRow(ui, in, .{ .x = ix, .y = y + 132.0, .w = iw, .h = 28.0 }, &focus_opts, is_manual, false)) |picked| {
        if (picked == 0) {
            m.x = null;
            m.y = null;
        } else {
            m.x = m.x orelse 0.5;
            m.y = m.y orelse 0.5;
        }
        res.mutated = true;
    }
    y += 184.0;

    // 3. Easing card
    widgets.cardBox(ui, .{ .x = x, .y = y, .w = w, .h = 68.0 }, theme.palette.border);
    ui.text(ix, y + 10.0, 11, "缓动", theme.palette.muted);
    var b3: [24]u8 = undefined;
    const dur_t = fmtBuf(&b3, "{d:.0} ms", .{@max(0.0, m.end_ms - m.start_ms)});
    ui.text(ix + iw - ui.font.measureWidth(dur_t, 11), y + 10.0, 11, dur_t, theme.palette.fg_secondary);
    const eases = [_][]const u8{ "弹簧", "丝滑", "利落", "线性" };
    if (widgets.segmentedRow(ui, in, .{ .x = ix, .y = y + 30.0, .w = iw, .h = 26.0 }, &eases, @backingInt(m.ease), false)) |picked| {
        m.ease = @fromBackingInt(@intCast(picked));
        res.mutated = true;
    }
    y += 80.0;

    if (widgets.iconTextButton(ui, in, .{ .x = x, .y = y, .w = w, .h = 32.0 }, icons.trash, theme.palette.danger_text, "删除", .danger)) {
        res.action = .delete_selected;
    }
    return (y + 32.0) - y0;
}

fn popUtf8Char(slot: *document.TextSlot) bool {
    if (slot.len == 0) return false;
    slot.len -= 1;
    while (slot.len > 0 and (slot.buf[slot.len] & 0xC0) == 0x80) : (slot.len -= 1) {}
    return true;
}

fn applyCalloutInput(in: *const UiInput, st: *InspectorState, slot: *document.TextSlot, f: *engine.project.FxItem, res: *InspectorResult) void {
    if (!st.callout_focused) return;
    if (in.backspace and popUtf8Char(slot)) res.mutated = true;
    if (in.text_len > 0 and slot.len + in.text_len <= slot.buf.len) {
        @memcpy(slot.buf[slot.len..][0..in.text_len], in.text_buf[0..in.text_len]);
        slot.len += in.text_len;
        res.mutated = true;
    }
    if (in.enter) st.callout_focused = false;
    f.text = slot.slice();
}

fn editCalloutTextField(
    ui: *GpuUi,
    in: *const UiInput,
    box: Rect,
    st: *InspectorState,
    slot: *document.TextSlot,
    f: *engine.project.FxItem,
    res: *InspectorResult,
) void {
    if (in.mouse_pressed) st.callout_focused = box.contains(in.mouse_x, in.mouse_y);
    applyCalloutInput(in, st, slot, f, res);
    const border = if (st.callout_focused) theme.palette.amber else theme.palette.border;
    ui.rect(box, theme.palette.input_bg, 5.0, border, 1.0, 0.0);
    const display = if (f.text.len > 0) f.text else if (st.callout_focused) "" else "标注";
    ui.text(box.x + 8.0, box.y + 6.0, 12, display, if (f.text.len > 0) theme.palette.fg else theme.palette.dim);
    if (st.callout_focused) {
        const cx = box.x + 9.0 + ui.font.measureWidth(f.text, 12);
        ui.rect(.{ .x = cx, .y = box.y + 4.0, .w = 1.5, .h = 16.0 }, theme.palette.fg, 0.0, theme.palette.transparent, 0.0, 0.0);
    }
}

fn drawCalloutStyleControls(
    ui: *GpuUi,
    in: *UiInput,
    ix: f32,
    cy: *f32,
    iw: f32,
    f: *engine.project.FxItem,
    res: *InspectorResult,
) void {
    var fs_buf: [16]u8 = undefined;
    const fs_t = fmtBuf(&fs_buf, "{d:.0} px", .{f.font_size});
    if (widgets.sliderRow(ui, in, 603, .{ .x = ix, .y = cy.*, .w = iw, .h = 34.0 }, "字号", fs_t, &f.font_size, 16.0, 96.0, theme.palette.amber)) {
        res.mutated = true;
    }
    cy.* += 40.0;

    const fam_opts = [_][]const u8{ "无衬线", "等宽", "衬线" };
    if (widgets.segmentedRow(ui, in, .{ .x = ix, .y = cy.*, .w = iw, .h = 26.0 }, &fam_opts, @backingInt(f.font_family), false)) |picked| {
        f.font_family = @fromBackingInt(@intCast(@as(u8, @intCast(picked))));
        res.mutated = true;
    }
    cy.* += 34.0;

    const bg_opts = [_][]const u8{ "深色底", "浅色底", "无底" };
    if (widgets.segmentedRow(ui, in, .{ .x = ix, .y = cy.*, .w = iw, .h = 26.0 }, &bg_opts, @backingInt(f.bg_style), false)) |picked| {
        f.bg_style = @fromBackingInt(@intCast(@as(u8, @intCast(picked))));
        res.mutated = true;
    }
    cy.* += 34.0;

    const swatches = [_]engine.project.RgbColor{
        .{ .r = 0.98, .g = 0.98, .b = 0.98 }, // 白
        .{ .r = 0.08, .g = 0.09, .b = 0.11 }, // 黑
        .{ .r = 0.98, .g = 0.75, .b = 0.14 }, // 琥珀黄
        .{ .r = 0.22, .g = 0.74, .b = 0.97 }, // 天蓝
        .{ .r = 0.20, .g = 0.83, .b = 0.60 }, // 翡翠绿
        .{ .r = 0.98, .g = 0.44, .b = 0.52 }, // 玫红
    };
    const gap: f32 = 6.0;
    const sw = (iw - gap * 5.0) / 6.0;
    for (swatches, 0..) |col, i| {
        const fi: f32 = @floatFromInt(i);
        const r = Rect{ .x = ix + fi * (sw + gap), .y = cy.*, .w = sw, .h = 20.0 };
        ui.rect(r, theme.fromRgb(col, 1.0), 4.0, theme.palette.white_hairline, 1.0, 0.0);
        if (in.clicked(r)) {
            f.text_color = col;
            res.mutated = true;
        }
    }
    cy.* += 28.0;
}

pub fn drawFxCtxPanel(
    ui: *GpuUi,
    in: *UiInput,
    x: f32,
    y0: f32,
    w: f32,
    st: *InspectorState,
    f: *engine.project.FxItem,
    maybe_slot: ?*document.TextSlot,
    res: *InspectorResult,
) f32 {
    const ix = x + 12.0;
    const iw = w - 24.0;
    const has_text = f.kind == .callout;
    const card_h: f32 = if (has_text) 280.0 else 104.0;
    widgets.cardBox(ui, .{ .x = x, .y = y0, .w = w, .h = card_h }, theme.palette.amber_border);

    var cy = y0 + 12.0;
    if (has_text) {
        ui.text(ix, cy, 11, "文字", theme.palette.muted);
        const box = Rect{ .x = ix, .y = cy + 16.0, .w = iw, .h = 24.0 };
        if (maybe_slot) |slot| {
            editCalloutTextField(ui, in, box, st, slot, f, res);
        } else {
            ui.rect(box, theme.palette.input_bg, 5.0, theme.palette.border, 1.0, 0.0);
            ui.text(box.x + 8.0, box.y + 6.0, 12, if (f.text.len > 0) f.text else "标注", theme.palette.fg);
        }
        cy += 46.0;
        drawCalloutStyleControls(ui, in, ix, &cy, iw, f, res);
    }

    const strength_lbl: []const u8 = switch (f.kind) {
        .spotlight => "压暗",
        .blur => "强度",
        .callout => "不透明",
    };
    var b1: [16]u8 = undefined;
    const st_t = fmtBuf(&b1, "{d:.0}%", .{f.strength * 100.0});
    if (widgets.sliderRow(ui, in, 601, .{ .x = ix, .y = cy, .w = iw, .h = 34.0 }, strength_lbl, st_t, &f.strength, 0.2, 1.0, theme.palette.amber)) {
        res.mutated = true;
    }

    var fade_f: f32 = @floatCast(f.fade_ms);
    var b2: [16]u8 = undefined;
    const fd_t = fmtBuf(&b2, "{d:.0} ms", .{fade_f});
    if (widgets.sliderRow(ui, in, 602, .{ .x = ix, .y = cy + 42.0, .w = iw, .h = 34.0 }, "过渡", fd_t, &fade_f, 0.0, 600.0, theme.palette.amber)) {
        f.fade_ms = fade_f;
        res.mutated = true;
    }

    const del_y = y0 + card_h + 12.0;
    if (widgets.iconTextButton(ui, in, .{ .x = x, .y = del_y, .w = w, .h = 32.0 }, icons.trash, theme.palette.danger_text, "删除", .danger)) {
        res.action = .delete_selected;
    }
    return (del_y + 32.0) - y0;
}

pub fn drawClipCtxPanel(
    ui: *GpuUi,
    in: *UiInput,
    x: f32,
    y0: f32,
    w: f32,
    cl: *engine.project.Clip,
    res: *InspectorResult,
) f32 {
    const ix = x + 12.0;
    const iw = w - 24.0;
    widgets.cardBox(ui, .{ .x = x, .y = y0, .w = w, .h = 94.0 }, theme.palette.sky_border);

    ui.text(ix, y0 + 12.0, 12, "区间", theme.palette.muted);
    var buf: [32]u8 = undefined;
    const range_t = fmtBuf(&buf, "{d:.1}s – {d:.1}s", .{ cl.start_ms / 1000.0, cl.end_ms / 1000.0 });
    ui.text(ix + iw - ui.font.measureWidth(range_t, 12), y0 + 12.0, 12, range_t, theme.palette.fg);

    ui.text(ix, y0 + 38.0, 11, "倍速", theme.palette.muted);
    const speeds = [_]f32{ 0.5, 1.0, 1.5, 2.0, 4.0 };
    const labels = [_][]const u8{ "0.5×", "1×", "1.5×", "2×", "4×" };
    var active_idx: usize = 1;
    for (speeds, 0..) |s, i| {
        if (@abs(cl.speed - s) < 0.05) active_idx = i;
    }
    if (widgets.segmentedRow(ui, in, .{ .x = ix, .y = y0 + 56.0, .w = iw, .h = 28.0 }, &labels, active_idx, false)) |picked| {
        cl.speed = speeds[picked];
        res.mutated = true;
    }

    const by = y0 + 106.0;
    const half_w = (w - 8.0) * 0.5;
    if (widgets.iconTextButton(ui, in, .{ .x = x, .y = by, .w = half_w, .h = 32.0 }, icons.scissors, theme.palette.sky, "切分", .default)) {
        res.action = .split_clip;
    }
    if (widgets.iconTextButton(ui, in, .{ .x = x + half_w + 8.0, .y = by, .w = half_w, .h = 32.0 }, icons.trash, theme.palette.danger_text, "删除", .danger)) {
        res.action = .delete_selected;
    }
    return (by + 32.0) - y0;
}

fn validateSelection(st: *InspectorState, proj: *const Project) void {
    switch (st.selection) {
        .none => {},
        .motion => |idx| if (idx >= proj.motions.len) {
            st.selection = .none;
        },
        .fx => |idx| if (idx >= proj.fx.len) {
            st.selection = .none;
        },
        .clip => |idx| if (idx >= proj.clips.len) {
            st.selection = .none;
        },
    }
}

/// Render the full Right Inspector (Global 4-Tab <-> Contextual Selection Override) and mutate `proj`.
pub fn drawInspector(
    ui: *GpuUi,
    in: *UiInput,
    sh: layout.ShellLayout,
    st: *InspectorState,
    proj: *Project,
    fx_slot: ?*document.TextSlot,
) InspectorResult {
    validateSelection(st, proj);
    var res = InspectorResult{};

    ui.rect(sh.inspector, theme.palette.card, 0.0, theme.palette.transparent, 0.0, 0.0);
    ui.rect(.{ .x = sh.inspector.x, .y = sh.inspector.y, .w = 1.0, .h = sh.inspector.h }, theme.palette.border, 0.0, theme.palette.transparent, 0.0, 0.0);

    if (st.selection == .none) {
        drawGlobalTabsHeader(ui, in, sh.inspector_header, st);
    } else {
        drawContextHeader(ui, in, sh.inspector_header, st, proj);
    }

    if (in.isHovered(sh.inspector_body) and @abs(in.wheel_y) > 0.01) {
        st.scroll_y = @max(0.0, st.scroll_y - in.wheel_y * 28.0);
    }

    ui.setScissor(sh.inspector_body);
    const pad: f32 = 14.0;
    const bx = sh.inspector_body.x + pad;
    const bw = @max(80.0, sh.inspector_body.w - pad * 2.0);
    const by = sh.inspector_body.y + pad - st.scroll_y;

    const content_h: f32 = switch (st.selection) {
        .none => switch (st.active_tab) {
            .bg => drawBgPanel(ui, in, bx, by, bw, st, proj, &res),
            .cam => 0.0,
            .cur => drawCurPanel(ui, in, bx, by, bw, proj, &res.mutated),
            .aud => drawAudPanel(ui, in, bx, by, bw, proj, &res.mutated),
        },
        .motion => |idx| drawMotionCtxPanel(ui, in, bx, by, bw, &proj.motions[idx], proj.output.height > proj.output.width, &res),
        .fx => |idx| drawFxCtxPanel(ui, in, bx, by, bw, st, &proj.fx[idx], fx_slot, &res),
        .clip => |idx| drawClipCtxPanel(ui, in, bx, by, bw, &proj.clips[idx], &res),
    };
    ui.setScissor(null);

    const max_scroll = @max(0.0, content_h + pad * 2.0 - sh.inspector_body.h);
    st.scroll_y = std.math.clamp(st.scroll_y, 0.0, max_scroll);
    return res;
}

test "drawInspector renders all 4 global tabs and 3 contextual selection panels headlessly" {
    const json =
        \\{
        \\  "version": "wlrec.project/v1",
        \\  "output": { "width": 1280, "height": 720, "fps": 30 },
        \\  "sources": { "screen": "a.mp4" },
        \\  "clips": [{ "start_ms": 0, "end_ms": 3000, "speed": 1.0 }],
        \\  "motions": [{ "start_ms": 500, "end_ms": 2000, "scale": 1.8, "auto": true }],
        \\  "fx": [{ "type": "callout", "start_ms": 1000, "end_ms": 2000, "x": 0.2, "y": 0.2, "w": 0.3, "h": 0.1, "text": "Hi" }]
        \\}
    ;
    var proj = try engine.project.parseProjectJson(std.testing.allocator, json, null);
    defer proj.deinit();

    var ui = try GpuUi.initHeadless(std.testing.allocator);
    defer ui.deinit();
    const sh = layout.computeShell(1280, 720, 1280, 720);

    var st = InspectorState{};
    var in = UiInput{};
    for ([_]GlobalTab{ .bg, .cam, .cur, .aud }) |tab| {
        st.selection = .none;
        st.active_tab = tab;
        ui.beginFrame(1280, 720);
        _ = drawInspector(&ui, &in, sh, &st, &proj, null);
        ui.flushBatches();
        try std.testing.expect(ui.total_rects > 4);
        try std.testing.expect(ui.total_glyphs > 4);
    }

    for ([_]Selection{ .{ .motion = 0 }, .{ .fx = 0 }, .{ .clip = 0 } }) |sel| {
        st.selection = sel;
        ui.beginFrame(1280, 720);
        _ = drawInspector(&ui, &in, sh, &st, &proj, null);
        ui.flushBatches();
        try std.testing.expect(ui.total_rects > 4);
    }

    // Clicking contextual close button returns to global tabs
    st.selection = .{ .motion = 0 };
    in = .{ .mouse_x = sh.inspector_header.x + sh.inspector_header.w - 22.0, .mouse_y = sh.inspector_header.y + sh.inspector_header.h * 0.5, .mouse_down = true, .mouse_pressed = true };
    ui.beginFrame(1280, 720);
    _ = drawInspector(&ui, &in, sh, &st, &proj, null);
    try std.testing.expectEqual(Selection.none, st.selection);
}
