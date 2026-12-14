const std = @import("std");
const engine = @import("engine");
const theme = @import("theme.zig");
const gpu_ui = @import("gpu_ui.zig");
const widgets = @import("widgets.zig");
const inspector = @import("inspector.zig");

const Rect = theme.Rect;
const GpuUi = gpu_ui.GpuUi;
const UiInput = widgets.UiInput;
const Project = engine.project.Project;

pub const CanvasDrag = enum {
    none,
    cam_pos,
    cam_resize,
    motion_reticle,
    fx_move,
    fx_resize,
};

pub const CanvasOverlayState = struct {
    drag: CanvasDrag = .none,
    start_mx: f32 = 0.0,
    start_my: f32 = 0.0,
    orig_a: f32 = 0.0,
    orig_b: f32 = 0.0,
    orig_w: f32 = 0.0,
    orig_h: f32 = 0.0,
};

pub const CanvasOverlayResult = struct {
    mutated: bool = false,
    drag_finished: bool = false,
};

fn subRect(parent: Rect, norm: [4]f32) Rect {
    return .{
        .x = parent.x + norm[0] * parent.w,
        .y = parent.y + norm[1] * parent.h,
        .w = norm[2] * parent.w,
        .h = norm[3] * parent.h,
    };
}

fn drawSnapGuides(ui: *GpuUi, canvas: Rect) void {
    const col = theme.hex("38bdf8", 0.35);
    ui.rect(.{ .x = canvas.x + canvas.w * 0.5, .y = canvas.y, .w = 1.0, .h = canvas.h }, col, 0.0, theme.palette.transparent, 0.0, 0.0);
    ui.rect(.{ .x = canvas.x, .y = canvas.y + canvas.h * 0.5, .w = canvas.w, .h = 1.0 }, col, 0.0, theme.palette.transparent, 0.0, 0.0);
}

fn snapGridCell(canvas: Rect, mx: f32, my: f32) u8 {
    const fx = std.math.clamp((mx - canvas.x) / @max(canvas.w, 1.0), 0.0, 1.0);
    const fy = std.math.clamp((my - canvas.y) / @max(canvas.h, 1.0), 0.0, 1.0);
    const col: u8 = @min(@as(u8, 2), @as(u8, @intFromFloat(@floor(fx * 3.0))));
    const row: u8 = @min(@as(u8, 2), @as(u8, @intFromFloat(@floor(fy * 3.0))));
    return row * 3 + col;
}

fn applyCameraDrag(ui: *GpuUi, in: *const UiInput, canvas: Rect, st: *const CanvasOverlayState, proj: *Project, res: *CanvasOverlayResult) void {
    if (!in.mouse_down) return;
    if (st.drag == .cam_pos) {
        drawSnapGuides(ui, canvas);
        const next_pos = snapGridCell(canvas, in.mouse_x, in.mouse_y);
        if (next_pos != proj.camera.pos) {
            proj.camera.pos = next_pos;
            res.mutated = true;
        }
    } else if (st.drag == .cam_resize) {
        const next_sz = std.math.clamp(st.orig_a + (in.mouse_x - st.start_mx) / @max(canvas.w, 1.0), 0.10, 0.40);
        if (@abs(next_sz - proj.camera.size) > 0.001) {
            proj.camera.size = next_sz;
            res.mutated = true;
        }
    }
}

fn handleCameraPip(
    ui: *GpuUi,
    in: *UiInput,
    canvas: Rect,
    st: *CanvasOverlayState,
    proj: *Project,
    uniforms: *const engine.eval.FrameUniforms,
    res: *CanvasOverlayResult,
) void {
    if (!proj.camera.enabled or uniforms.cam_rect[2] <= 0.001) return;
    if (uniforms.motion.fullcam >= 0.2 or uniforms.motion.split >= 0.2) return;

    const cam_box = subRect(canvas, uniforms.cam_rect);
    const knob = Rect{ .x = cam_box.x + cam_box.w - 7.0, .y = cam_box.y + cam_box.h - 7.0, .w = 14.0, .h = 14.0 };
    const hovered = in.isHovered(cam_box) or in.isHovered(knob);

    if (in.active_id == 0 and in.mouse_pressed) {
        if (knob.contains(in.mouse_x, in.mouse_y)) {
            in.active_id = 950;
            st.drag = .cam_resize;
            st.start_mx = in.mouse_x;
            st.orig_a = proj.camera.size;
        } else if (cam_box.contains(in.mouse_x, in.mouse_y)) {
            in.active_id = 950;
            st.drag = .cam_pos;
        }
    }

    applyCameraDrag(ui, in, canvas, st, proj, res);

    if (hovered or st.drag == .cam_pos or st.drag == .cam_resize) {
        const rad: f32 = if (proj.camera.shape == .circle) cam_box.w * 0.5 else proj.camera.radius * (canvas.w / 1280.0);
        ui.rect(cam_box, theme.palette.transparent, rad, theme.palette.sky, 2.0, 0.0);
        ui.rect(knob, theme.palette.fg, 7.0, theme.palette.sky, 2.0, 4.0);
    }
}

fn handleMotionReticle(
    ui: *GpuUi,
    in: *UiInput,
    canvas: Rect,
    st: *CanvasOverlayState,
    sel: inspector.Selection,
    proj: *Project,
    uniforms: *const engine.eval.FrameUniforms,
    res: *CanvasOverlayResult,
) void {
    const idx = switch (sel) {
        .motion => |i| i,
        else => return,
    };
    if (idx >= proj.motions.len) return;
    const m = &proj.motions[idx];
    if (m.x == null or m.y == null) return;

    const scr = subRect(canvas, uniforms.screen_rect);
    const rx = scr.x + m.x.? * scr.w;
    const ry = scr.y + m.y.? * scr.h;
    const hit = Rect{ .x = rx - 16.0, .y = ry - 16.0, .w = 32.0, .h = 32.0 };

    if (in.active_id == 0 and in.mouse_pressed and hit.contains(in.mouse_x, in.mouse_y)) {
        in.active_id = 951;
        st.drag = .motion_reticle;
    }
    if (st.drag == .motion_reticle and in.mouse_down) {
        m.x = std.math.clamp((in.mouse_x - scr.x) / @max(scr.w, 1.0), 0.05, 0.95);
        m.y = std.math.clamp((in.mouse_y - scr.y) / @max(scr.h, 1.0), 0.05, 0.95);
        res.mutated = true;
    }

    ui.rect(hit, theme.hex("8b5cf6", 0.22), 16.0, theme.palette.violet, 2.0, 10.0);
    ui.rect(.{ .x = rx - 3.0, .y = ry - 3.0, .w = 6.0, .h = 6.0 }, theme.palette.fg, 3.0, theme.palette.transparent, 0.0, 0.0);
}

fn handleFxBox(
    ui: *GpuUi,
    in: *UiInput,
    canvas: Rect,
    st: *CanvasOverlayState,
    sel: inspector.Selection,
    proj: *Project,
    uniforms: *const engine.eval.FrameUniforms,
    res: *CanvasOverlayResult,
) void {
    const idx = switch (sel) {
        .fx => |i| i,
        else => return,
    };
    if (idx >= proj.fx.len) return;
    const f = &proj.fx[idx];

    const base = if (f.kind == .callout) canvas else subRect(canvas, uniforms.screen_rect);
    const box = subRect(base, .{ f.x, f.y, f.w, f.h });
    const knob = Rect{ .x = box.x + box.w - 7.0, .y = box.y + box.h - 7.0, .w = 14.0, .h = 14.0 };

    if (in.active_id == 0 and in.mouse_pressed) {
        if (knob.contains(in.mouse_x, in.mouse_y)) {
            in.active_id = 952;
            st.drag = .fx_resize;
            st.start_mx = in.mouse_x;
            st.start_my = in.mouse_y;
            st.orig_w = f.w;
            st.orig_h = f.h;
        } else if (box.contains(in.mouse_x, in.mouse_y)) {
            in.active_id = 952;
            st.drag = .fx_move;
            st.start_mx = in.mouse_x;
            st.start_my = in.mouse_y;
            st.orig_a = f.x;
            st.orig_b = f.y;
        }
    }

    if (st.drag == .fx_move and in.mouse_down) {
        const dx = (in.mouse_x - st.start_mx) / @max(base.w, 1.0);
        const dy = (in.mouse_y - st.start_my) / @max(base.h, 1.0);
        f.x = std.math.clamp(st.orig_a + dx, 0.0, @max(0.0, 1.0 - f.w));
        f.y = std.math.clamp(st.orig_b + dy, 0.0, @max(0.0, 1.0 - f.h));
        res.mutated = true;
    } else if (st.drag == .fx_resize and in.mouse_down) {
        const dx = (in.mouse_x - st.start_mx) / @max(base.w, 1.0);
        const dy = (in.mouse_y - st.start_my) / @max(base.h, 1.0);
        f.w = std.math.clamp(st.orig_w + dx, 0.08, @max(0.08, 1.0 - f.x));
        f.h = std.math.clamp(st.orig_h + dy, 0.06, @max(0.06, 1.0 - f.y));
        res.mutated = true;
    }

    ui.rect(box, theme.hex("f59e0b", 0.07), 8.0, theme.palette.amber, 2.0, 0.0);
    ui.rect(knob, theme.palette.fg, 7.0, theme.palette.amber, 2.0, 4.0);
}

/// Draw direct stage manipulation overlays (Camera 9-point drag/resize, Motion reticle, FX region box).
pub fn drawCanvasOverlay(
    ui: *GpuUi,
    in: *UiInput,
    canvas: Rect,
    st: *CanvasOverlayState,
    sel: inspector.Selection,
    proj: *Project,
    uniforms: *const engine.eval.FrameUniforms,
) CanvasOverlayResult {
    var res = CanvasOverlayResult{};
    if (st.drag != .none and !in.mouse_down) {
        st.drag = .none;
        res.drag_finished = true;
    }
    handleCameraPip(ui, in, canvas, st, proj, uniforms, &res);
    handleMotionReticle(ui, in, canvas, st, sel, proj, uniforms, &res);
    handleFxBox(ui, in, canvas, st, sel, proj, uniforms, &res);
    return res;
}

test "canvas_overlay snaps camera PiP to 9-point grid and drags FX regions headlessly" {
    const json =
        \\{"version":"wlrec.project/v1","output":{"width":1280,"height":720,"fps":30},"sources":{"screen":"a.mp4","camera":"c.mp4"},"fx":[{"type":"callout","start_ms":0,"end_ms":2000,"x":0.2,"y":0.2,"w":0.3,"h":0.1,"text":"Hi"}]}
    ;
    var proj = try engine.project.parseProjectJson(std.testing.allocator, json, null);
    defer proj.deinit();

    var ui = try GpuUi.initHeadless(std.testing.allocator);
    defer ui.deinit();

    const canvas = Rect{ .x = 100, .y = 60, .w = 800, .h = 450 };
    const uniforms = engine.eval.evalFrame(&proj, &.{}, 2000.0, 1280, 720, 1280, 720, 500.0).?;
    var st = CanvasOverlayState{};

    // Drag callout FX box right by 80px (+0.10 normalized)
    var in = UiInput{ .mouse_x = 100 + 0.3 * 800, .mouse_y = 60 + 0.25 * 450, .mouse_down = true, .mouse_pressed = true };
    ui.beginFrame(1280, 720);
    _ = drawCanvasOverlay(&ui, &in, canvas, &st, .{ .fx = 0 }, &proj, &uniforms);
    try std.testing.expectEqual(CanvasDrag.fx_move, st.drag);

    in.mouse_pressed = false;
    in.mouse_x += 80.0;
    const r2 = drawCanvasOverlay(&ui, &in, canvas, &st, .{ .fx = 0 }, &proj, &uniforms);
    try std.testing.expect(r2.mutated);
    try std.testing.expectApproxEqAbs(@as(f32, 0.30), proj.fx[0].x, 1e-3);
}
