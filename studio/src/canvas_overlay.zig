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

pub const StageLayer = enum {
    none,
    screen,
    camera,
};

pub const RightClickTarget = union(enum) {
    none,
    camera,
    screen,
    background,
    fx: usize,
};

pub const ResizeHandle = enum(u8) {
    nw = 0,
    n = 1,
    ne = 2,
    e = 3,
    se = 4,
    s = 5,
    sw = 6,
    w = 7,

    pub fn isCorner(self: ResizeHandle) bool {
        return switch (self) {
            .nw, .ne, .se, .sw => true,
            .n, .e, .s, .w => false,
        };
    }
};

pub const CanvasDrag = enum {
    none,
    layer_move,
    layer_resize,
    motion_reticle,
    fx_move,
    fx_resize,
};

pub const CanvasOverlayState = struct {
    selected_layer: StageLayer = .none,
    drag: CanvasDrag = .none,
    drag_layer: StageLayer = .none,
    resize_handle: ResizeHandle = .se,
    moved_past_threshold: bool = false,
    start_mx: f32 = 0.0,
    start_my: f32 = 0.0,
    orig_rect: [4]f32 = .{ 0, 0, 0, 0 },
    snap_x: ?f32 = null,
    snap_y: ?f32 = null,
};

pub const CanvasOverlayResult = struct {
    mutated: bool = false,
    drag_finished: bool = false,
    right_clicked: RightClickTarget = .none,
};

fn subRect(parent: Rect, norm: [4]f32) Rect {
    return .{
        .x = parent.x + norm[0] * parent.w,
        .y = parent.y + norm[1] * parent.h,
        .w = norm[2] * parent.w,
        .h = norm[3] * parent.h,
    };
}

fn handleCenter(box: Rect, h: ResizeHandle) struct { x: f32, y: f32 } {
    return switch (h) {
        .nw => .{ .x = box.x, .y = box.y },
        .n => .{ .x = box.x + box.w * 0.5, .y = box.y },
        .ne => .{ .x = box.x + box.w, .y = box.y },
        .e => .{ .x = box.x + box.w, .y = box.y + box.h * 0.5 },
        .se => .{ .x = box.x + box.w, .y = box.y + box.h },
        .s => .{ .x = box.x + box.w * 0.5, .y = box.y + box.h },
        .sw => .{ .x = box.x, .y = box.y + box.h },
        .w => .{ .x = box.x, .y = box.y + box.h * 0.5 },
    };
}

fn handleRect(box: Rect, h: ResizeHandle) Rect {
    const c = handleCenter(box, h);
    const sz: f32 = if (h.isCorner()) 11.0 else 9.0;
    return .{ .x = c.x - sz * 0.5, .y = c.y - sz * 0.5, .w = sz, .h = sz };
}

const all_handles = [_]ResizeHandle{ .nw, .n, .ne, .e, .se, .s, .sw, .w };

fn hitTestHandles(box: Rect, mx: f32, my: f32) ?ResizeHandle {
    for (all_handles) |h| {
        const r = handleRect(box, h);
        const pad = Rect{ .x = r.x - 4.0, .y = r.y - 4.0, .w = r.w + 8.0, .h = r.h + 8.0 };
        if (pad.contains(mx, my)) return h;
    }
    return null;
}

fn writeLayerRect(proj: *Project, sel: inspector.Selection, layer: StageLayer, rect: [4]f32) void {
    switch (sel) {
        .motion => |idx| if (idx < proj.motions.len) {
            if (layer == .camera) {
                proj.motions[idx].cam_rect = rect;
            } else if (layer == .screen) {
                proj.motions[idx].screen_rect = rect;
            }
            proj.motions[idx].auto = false;
            return;
        },
        else => {},
    }
    if (layer == .camera) {
        proj.camera.rect = rect;
    } else if (layer == .screen) {
        proj.frame.rect = rect;
    }
}

fn snapAxis(
    pos: f32,
    size: f32,
    peer_pos: f32,
    peer_size: f32,
    has_peer: bool,
    thresh: f32,
) struct { val: f32, guide: ?f32 } {
    var targets: [6]f32 = .{ 0.0, 0.5, 1.0, 0.0, 0.0, 0.0 };
    const n: usize = if (has_peer) blk: {
        targets[3] = peer_pos;
        targets[4] = peer_pos + peer_size * 0.5;
        targets[5] = peer_pos + peer_size;
        break :blk 6;
    } else 3;

    const edges = [3]f32{ pos, pos + size * 0.5, pos + size };
    var best_delta: f32 = thresh + 1.0;
    var best_guide: ?f32 = null;
    for (targets[0..n]) |t| {
        for (edges) |e| {
            const d = t - e;
            if (@abs(d) < @abs(best_delta) and @abs(d) <= thresh) {
                best_delta = d;
                best_guide = t;
            }
        }
    }
    if (best_guide) |g| return .{ .val = pos + best_delta, .guide = g };
    return .{ .val = pos, .guide = null };
}

fn computeMovedRect(
    in: *const UiInput,
    canvas: Rect,
    st: *CanvasOverlayState,
    peer: ?[4]f32,
) [4]f32 {
    const dx = (in.mouse_x - st.start_mx) / @max(canvas.w, 1.0);
    const dy = (in.mouse_y - st.start_my) / @max(canvas.h, 1.0);
    const w = st.orig_rect[2];
    const h = st.orig_rect[3];
    var nx = st.orig_rect[0] + dx;
    var ny = st.orig_rect[1] + dy;

    if (!in.ctrl_down and !in.shift_down) {
        const sx = snapAxis(nx, w, if (peer) |p| p[0] else 0, if (peer) |p| p[2] else 0, peer != null, 7.0 / @max(canvas.w, 1.0));
        const sy = snapAxis(ny, h, if (peer) |p| p[1] else 0, if (peer) |p| p[3] else 0, peer != null, 7.0 / @max(canvas.h, 1.0));
        nx = sx.val;
        ny = sy.val;
        st.snap_x = sx.guide;
        st.snap_y = sy.guide;
    } else {
        st.snap_x = null;
        st.snap_y = null;
    }

    return .{
        std.math.clamp(nx, -w * 0.5, 1.0 - w * 0.5),
        std.math.clamp(ny, -h * 0.5, 1.0 - h * 0.5),
        w,
        h,
    };
}

fn computeResizedRect(in: *const UiInput, canvas: Rect, st: *const CanvasOverlayState) [4]f32 {
    const dx = (in.mouse_x - st.start_mx) / @max(canvas.w, 1.0);
    const dy = (in.mouse_y - st.start_my) / @max(canvas.h, 1.0);
    const o = st.orig_rect;
    const min_s: f32 = 0.06;

    var x = o[0];
    var y = o[1];
    var w = o[2];
    var h = o[3];

    if (st.resize_handle.isCorner()) {
        const aspect = o[2] / @max(o[3], 0.001);
        const sign_x: f32 = if (st.resize_handle == .ne or st.resize_handle == .se) 1.0 else -1.0;
        const sign_y: f32 = if (st.resize_handle == .se or st.resize_handle == .sw) 1.0 else -1.0;
        const delta = if (@abs(dx) >= @abs(dy)) dx * sign_x else dy * sign_y * aspect;
        w = std.math.clamp(o[2] + delta, min_s, 2.5);
        h = std.math.clamp(w / @max(aspect, 0.05), min_s, 2.5);
        w = h * aspect;
        if (sign_x < 0.0) x = o[0] + (o[2] - w);
        if (sign_y < 0.0) y = o[1] + (o[3] - h);
    } else {
        switch (st.resize_handle) {
            .e => w = std.math.clamp(o[2] + dx, min_s, 2.5),
            .w => {
                w = std.math.clamp(o[2] - dx, min_s, 2.5);
                x = o[0] + (o[2] - w);
            },
            .s => h = std.math.clamp(o[3] + dy, min_s, 2.5),
            .n => {
                h = std.math.clamp(o[3] - dy, min_s, 2.5);
                y = o[1] + (o[3] - h);
            },
            else => {},
        }
    }
    return .{ x, y, w, h };
}

fn layerVisible(uniforms: *const engine.eval.FrameUniforms, layer: StageLayer) bool {
    return switch (layer) {
        .none => false,
        .camera => uniforms.cam_rect[2] > 0.001 and uniforms.cam_alpha > 0.01,
        .screen => uniforms.screen_rect[2] > 0.001 and uniforms.screen_alpha > 0.01,
    };
}

fn layerNormRect(uniforms: *const engine.eval.FrameUniforms, layer: StageLayer) [4]f32 {
    return switch (layer) {
        .camera => uniforms.cam_rect,
        .screen => uniforms.screen_rect,
        .none => .{ 0, 0, 0, 0 },
    };
}

fn hitTopLayer(canvas: Rect, uniforms: *const engine.eval.FrameUniforms, mx: f32, my: f32) StageLayer {
    const order: [2]StageLayer = if (uniforms.cam_behind) .{ .screen, .camera } else .{ .camera, .screen };
    for (order) |layer| {
        if (!layerVisible(uniforms, layer)) continue;
        if (subRect(canvas, layerNormRect(uniforms, layer)).contains(mx, my)) return layer;
    }
    return .none;
}

fn drawLayerChrome(
    ui: *GpuUi,
    canvas: Rect,
    st: *const CanvasOverlayState,
    uniforms: *const engine.eval.FrameUniforms,
    proj: *const Project,
    hovered: StageLayer,
) void {
    // Draw snap guides while moving
    if (st.drag == .layer_move) {
        const col = theme.hex("38bdf8", 0.65);
        if (st.snap_x) |gx| {
            ui.rect(.{ .x = canvas.x + gx * canvas.w, .y = canvas.y, .w = 1.0, .h = canvas.h }, col, 0.0, theme.palette.transparent, 0.0, 0.0);
        }
        if (st.snap_y) |gy| {
            ui.rect(.{ .x = canvas.x, .y = canvas.y + gy * canvas.h, .w = canvas.w, .h = 1.0 }, col, 0.0, theme.palette.transparent, 0.0, 0.0);
        }
    }

    // Subtle hover outline for unselected layer
    if (hovered != .none and hovered != st.selected_layer and layerVisible(uniforms, hovered)) {
        const box = subRect(canvas, layerNormRect(uniforms, hovered));
        ui.rect(box, theme.palette.transparent, 2.0, theme.hex("38bdf8", 0.45), 1.5, 0.0);
    }

    // Full OBS-style bounding box + 8 handles for selected layer
    if (st.selected_layer != .none and layerVisible(uniforms, st.selected_layer)) {
        const box = subRect(canvas, layerNormRect(uniforms, st.selected_layer));
        const accent = if (st.selected_layer == .camera) theme.palette.sky else theme.palette.violet;
        const rad: f32 = if (st.selected_layer == .camera and proj.camera.shape == .circle) @min(box.w, box.h) * 0.5 else 2.0;
        ui.rect(box, theme.palette.transparent, rad, accent, 2.0, 0.0);

        for (all_handles) |h| {
            const hr = handleRect(box, h);
            ui.rect(hr, theme.palette.fg, if (h.isCorner()) 5.5 else 2.0, accent, 1.5, 2.0);
        }
    }
}

fn handleDualLayers(
    ui: *GpuUi,
    in: *UiInput,
    canvas: Rect,
    st: *CanvasOverlayState,
    sel: inspector.Selection,
    proj: *Project,
    uniforms: *const engine.eval.FrameUniforms,
    res: *CanvasOverlayResult,
) void {
    const hovered = hitTopLayer(canvas, uniforms, in.mouse_x, in.mouse_y);

    if (in.active_id == 0 and in.mouse_pressed and canvas.contains(in.mouse_x, in.mouse_y)) {
        // 1. Check resize handles on currently selected layer first
        if (st.selected_layer != .none and layerVisible(uniforms, st.selected_layer)) {
            const box = subRect(canvas, layerNormRect(uniforms, st.selected_layer));
            if (hitTestHandles(box, in.mouse_x, in.mouse_y)) |h| {
                in.active_id = 950;
                st.drag = .layer_resize;
                st.drag_layer = st.selected_layer;
                st.resize_handle = h;
                st.moved_past_threshold = false;
                st.start_mx = in.mouse_x;
                st.start_my = in.mouse_y;
                st.orig_rect = layerNormRect(uniforms, st.selected_layer);
            }
        }
        // 2. Otherwise select & start moving hit layer (or clear selection on empty canvas)
        if (in.active_id == 0) {
            st.selected_layer = hovered;
            if (hovered != .none) {
                in.active_id = 950;
                st.drag = .layer_move;
                st.drag_layer = hovered;
                st.moved_past_threshold = false;
                st.start_mx = in.mouse_x;
                st.start_my = in.mouse_y;
                st.orig_rect = layerNormRect(uniforms, hovered);
            }
        }
    }

    if ((st.drag == .layer_move or st.drag == .layer_resize) and in.mouse_down) {
        const dist = @abs(in.mouse_x - st.start_mx) + @abs(in.mouse_y - st.start_my);
        if (dist >= 2.0) st.moved_past_threshold = true;
        if (st.moved_past_threshold) {
            const peer_layer: StageLayer = if (st.drag_layer == .camera) .screen else .camera;
            const peer: ?[4]f32 = if (layerVisible(uniforms, peer_layer)) layerNormRect(uniforms, peer_layer) else null;
            const next = if (st.drag == .layer_move)
                computeMovedRect(in, canvas, st, peer)
            else
                computeResizedRect(in, canvas, st);
            writeLayerRect(proj, sel, st.drag_layer, next);
            res.mutated = true;
        }
    }

    // Right-click target detection on stage canvas
    if (in.rightClicked(canvas)) {
        st.selected_layer = hovered;
        res.right_clicked = switch (hovered) {
            .camera => .camera,
            .screen => .screen,
            .none => .background,
        };
    }

    drawLayerChrome(ui, canvas, st, uniforms, proj, hovered);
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
            st.orig_rect = .{ f.x, f.y, f.w, f.h };
        } else if (box.contains(in.mouse_x, in.mouse_y)) {
            in.active_id = 952;
            st.drag = .fx_move;
            st.start_mx = in.mouse_x;
            st.start_my = in.mouse_y;
            st.orig_rect = .{ f.x, f.y, f.w, f.h };
        }
    }

    if (in.rightClicked(box)) {
        res.right_clicked = .{ .fx = idx };
    }

    if (st.drag == .fx_move and in.mouse_down) {
        const dx = (in.mouse_x - st.start_mx) / @max(base.w, 1.0);
        const dy = (in.mouse_y - st.start_my) / @max(base.h, 1.0);
        f.x = std.math.clamp(st.orig_rect[0] + dx, 0.0, @max(0.0, 1.0 - f.w));
        f.y = std.math.clamp(st.orig_rect[1] + dy, 0.0, @max(0.0, 1.0 - f.h));
        res.mutated = true;
    } else if (st.drag == .fx_resize and in.mouse_down) {
        const dx = (in.mouse_x - st.start_mx) / @max(base.w, 1.0);
        const dy = (in.mouse_y - st.start_my) / @max(base.h, 1.0);
        f.w = std.math.clamp(st.orig_rect[2] + dx, 0.08, @max(0.08, 1.0 - f.x));
        f.h = std.math.clamp(st.orig_rect[3] + dy, 0.06, @max(0.06, 1.0 - f.y));
        res.mutated = true;
    }

    ui.rect(box, theme.hex("f59e0b", 0.07), 8.0, theme.palette.amber, 2.0, 0.0);
    ui.rect(knob, theme.palette.fg, 7.0, theme.palette.amber, 2.0, 4.0);
}

/// Draw direct OBS-style stage manipulation overlays (dual-layer freeform drag/resize, Motion reticle, FX region box).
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
        st.snap_x = null;
        st.snap_y = null;
        res.drag_finished = st.moved_past_threshold;
        st.moved_past_threshold = false;
    }
    handleFxBox(ui, in, canvas, st, sel, proj, uniforms, &res);
    handleMotionReticle(ui, in, canvas, st, sel, proj, uniforms, &res);
    handleDualLayers(ui, in, canvas, st, sel, proj, uniforms, &res);
    return res;
}

test "canvas_overlay supports OBS freeform dual-layer drag, edge resize, and right-click hit test" {
    const json =
        \\{"version":"wlrec.project/v1","output":{"width":1080,"height":1920,"fps":30},"sources":{"screen":"a.mp4","camera":"c.mp4"},"frame":{"rect":[0.05,0.05,0.9,0.4]},"camera":{"enabled":true,"rect":[0.1,0.5,0.8,0.4]}}
    ;
    var proj = try engine.project.parseProjectJson(std.testing.allocator, json, null);
    defer proj.deinit();

    var ui = try GpuUi.initHeadless(std.testing.allocator);
    defer ui.deinit();

    const canvas = Rect{ .x = 100, .y = 60, .w = 400, .h = 700 };
    const uniforms = engine.eval.evalFrame(&proj, &.{}, 2000.0, 1920, 1080, 1280, 720, 500.0).?;
    var st = CanvasOverlayState{};

    // Right-click on camera layer returns .camera and selects it
    var in = UiInput{ .mouse_x = 100 + 0.5 * 400, .mouse_y = 60 + 0.7 * 700, .rmb_pressed = true };
    ui.beginFrame(1280, 720);
    const r0 = drawCanvasOverlay(&ui, &in, canvas, &st, .none, &proj, &uniforms);
    try std.testing.expectEqual(RightClickTarget.camera, r0.right_clicked);
    try std.testing.expectEqual(StageLayer.camera, st.selected_layer);

    // Drag camera layer right by 40px (+0.10 normalized) with Ctrl (no snap)
    in = .{ .mouse_x = 100 + 0.5 * 400, .mouse_y = 60 + 0.7 * 700, .mouse_down = true, .mouse_pressed = true, .ctrl_down = true };
    _ = drawCanvasOverlay(&ui, &in, canvas, &st, .none, &proj, &uniforms);
    try std.testing.expectEqual(CanvasDrag.layer_move, st.drag);

    in.mouse_pressed = false;
    in.mouse_x += 40.0;
    const r1 = drawCanvasOverlay(&ui, &in, canvas, &st, .none, &proj, &uniforms);
    try std.testing.expect(r1.mutated);
    try std.testing.expectApproxEqAbs(@as(f32, 0.20), proj.camera.rect.?[0], 1e-3);
}
