# wlrec Project Format (`wlrec.project/v1`)

This document specifies the declarative project file consumed identically by:

- **`renderer/` (`wlrec-render`)** — headless GBM/EGL/GLES3 native exporter and shared core library
- **`studio/` (`wlrec-studio`)** — native Zig + SDL3 + GLES 3.0 GPU desktop editor sharing `renderer/` in-process

Both hosts execute the exact same fragment shader (`shaders/compose.frag`), FreeType callout rasterizer, and deterministic Zig evaluator so live preview and hardware export remain byte-for-byte consistent.

---

## 1. Design Contract

1. **Non-destructive**: Source recordings (`screen.mp4`, `camera.mp4`, `track.jsonl`, background images) stay read-only.
2. **Shared clock origin**: `screen`, `camera`, and `track` share `VfrClock` `t0 = 0` (`CLOCK_MONOTONIC` milliseconds) produced by `wlrec record`.
3. **Strict schema**: Validated by `schemas/project.v1.schema.json` (`additionalProperties: false` on every object).

---

## 2. Example `project.json`

```json
{
  "version": "wlrec.project/v1",
  "output": { "width": 1920, "height": 1080, "fps": 60 },
  "sources": {
    "screen": "screen.mp4",
    "camera": "camera.mp4",
    "track": "cursor.jsonl"
  },
  "background": {
    "mode": "gradient",
    "color_start": "#312e81",
    "color_end": "#0f172a",
    "angle_deg": 135,
    "image": null,
    "blur_px": 0
  },
  "frame": {
    "padding": 0.06,
    "radius": 18,
    "shadow": 0.85
  },
  "clips": [
    { "start_ms": 0, "end_ms": 4800, "speed": 1.0 },
    { "start_ms": 5100, "end_ms": 9000, "speed": 1.5 }
  ],
  "motions": [
    { "start_ms": 0, "end_ms": 420, "layout": "fullcam", "scale": 1.0, "tilt_deg": 0, "ease": "spring", "auto": true },
    { "start_ms": 1500, "end_ms": 2050, "layout": "pip", "scale": 1.85, "tilt_deg": -6, "ease": "spring", "auto": true },
    { "start_ms": 6000, "end_ms": 6550, "layout": "split", "scale": 1.0, "tilt_deg": 0, "ease": "spring", "auto": true },
    { "start_ms": 7800, "end_ms": 8250, "layout": "pip", "scale": 1.0, "tilt_deg": 0, "ease": "smooth", "auto": true }
  ],
  "fx": [
    { "type": "spotlight", "start_ms": 2150, "end_ms": 3750, "x": 0.2, "y": 0.22, "w": 0.34, "h": 0.46, "strength": 0.72, "fade_ms": 220 },
    { "type": "blur", "start_ms": 4550, "end_ms": 5900, "x": 0.54, "y": 0.23, "w": 0.36, "h": 0.14, "strength": 0.85, "fade_ms": 180 },
    { "type": "callout", "start_ms": 6500, "end_ms": 8100, "x": 0.56, "y": 0.14, "w": 0.34, "h": 0.12, "strength": 0.9, "fade_ms": 200, "text": "VA-API Zero-Copy" }
  ],
  "camera": {
    "enabled": true,
    "shape": "circle",
    "pos": 8,
    "size": 0.21,
    "radius": 20,
    "margin": 0.035,
    "mirror": true,
    "shrink_on_zoom": true
  },
  "cursor": {
    "enabled": true,
    "style": "arrow",
    "size": 1.4,
    "smooth_ms": 60
  },
  "audio": {
    "system": { "muted": false, "gain_db": -3 },
    "mic": { "muted": false, "gain_db": 0 }
  }
}
```

Relative paths under `sources` and `background.image` resolve against the directory containing `project.json`.

---

## 3. Deterministic Evaluation Rules

Every frame is evaluated purely as a function of output timestamp `t_out_ms`:

### 3.1 Output-to-Source Time Mapping (`clips`)
- Every clip satisfies `end_ms > start_ms` and `0.5 <= speed <= 4.0`.
- If `clips` is empty, treat it as one clip `[{ start_ms: 0, end_ms: source_duration_ms, speed: 1.0 }]`.
- Clip output duration is `(end_ms - start_ms) / speed`; total output duration is their sum.
- Walk clips accumulating `acc`: where `t_out_ms < acc + out_len`, `t_src_ms = clip.start_ms + (t_out_ms - acc) * clip.speed`.

### 3.2 Motion Action Chain (`motions`)
- Actions are evaluated in ascending `start_ms` order starting from the base state `{ layout: pip, scale: 1.0, tilt_deg: 0.0, focus: cursor, weights: { fullcam: 0, split: 0, cam_alpha: 1 } }`.
- For each action with `start_ms < t_src_ms`:
  - `p = 1.0` when `t_src_ms >= end_ms`, else `ease((t_src_ms - start_ms) / (end_ms - start_ms), action.ease)`.
  - Easing curves: `linear(t) = t`, `smooth(t) = t^2(3 - 2t)`, `snap(t) = 1 - (1 - t)^4`, `spring(t) = 1 - exp(-6.5t) * cos(10.5t) * (1 - 0.5t)` with exact `0` / `1` endpoints.
  - Interpolate `scale`, `tilt_deg`, focus `(x, y)` (manual when both `x` and `y` are non-null, otherwise smoothed cursor or `(0.5, 0.5)`), and layout weights (`fullcam`, `split`, `cam_alpha`).
- Display card and camera rectangles morph smoothly across `pip`, `split` (64% screen / 36% camera), `fullcam` (screen fades out, camera fills card), and `screen` (`cam_alpha -> 0`).

### 3.3 Timed FX Blocks (`fx`)
- Active when `start_ms <= t_src_ms <= end_ms`.
- Fade envelope: `fade = min(fade_ms, (end_ms - start_ms) / 2)`; `alpha = min(1, (t_src_ms - start_ms) / fade, (end_ms - t_src_ms) / fade)` (or `1` if `fade <= 0`).
- `spotlight` and `blur` operate inside zoomed screen-card coordinates (up to 8 active per frame in `shaders/compose.frag`).
- `callout` operates in canvas `[0..1]` coordinates and is rasterized with FreeType + Fontconfig onto the shared RGBA overlay texture (`u_overlay_tex`).

### 3.4 Camera & Smoothed Cursor
- Camera PiP snaps to the 3×3 grid `pos` (`col = pos % 3`, `row = pos / 3`), shapes `circle` / `square` (1:1) / `rect` (source camera aspect), optional X-axis `mirror`, and `0.72×` PiP size scaling when `shrink_on_zoom` is enabled and `scale > 1.05`.
- Cursor smoothing walks `enter` / `leave` / `move` events from `sources.track` with causal exponential smoothing `1 - exp(-dt_ms / smooth_ms)` plus a final settle step over tail time.

### 3.5 Audio Tracks (`audio`)
- Multi-track audio streams from `sources.screen` map by stream metadata (`title`/`handler_name` matching `"mic"` vs `"desktop"`) with positional fallback (audio stream 0 = `system`, stream 1 = `mic`).
- When clips have `speed != 1.0`, `atempo` filters (chained for `speed > 2.0`) time-scale audio cleanly; non-zero `gain_db` applies FFmpeg `volume=<dB>dB`; `muted: true` outputs silence or omits audible signal while preserving track count.

---

## 4. Shared Shader Coordinate Contract (`shaders/compose.frag`)

`shaders/compose.frag` uses `#version 300 es` with **top-left UV origin** (`v_uv.y = 0` at top, `1` at bottom) and **zero `#ifdef` branches**. Each host adapts its render-target Y convention solely in its vertex shader:

- **Headless FBO (`renderer/`, row 0 in video/VA-API memory = top)**: `v_uv = pos * 0.5 + 0.5;`
- **Window surface (`studio/`, GL bottom-left = `(0,0)`)**: `v_uv = vec2(pos.x * 0.5 + 0.5, 0.5 - pos.y * 0.5);`
