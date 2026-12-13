# wlrec Project Format (`wlrec.project/v1`)

This document specifies the minimal declarative project file consumed identically by:

- **`studio/`** — browser WebGL2 preview & non-destructive editor
- **`renderer/` (`wlrec-render`)** — headless GBM/EGL/GLES3 native exporter

Both hosts execute the exact same fragment shader (`shaders/compose.frag`) and deterministic evaluator rules below so preview and export remain structurally identical.

---

## 1. Design Contract

1. **Non-destructive**: Source recordings (`screen.mp4`, `camera.mp4`, `track.jsonl`) stay read-only.
2. **Shared clock origin**: `screen`, `camera`, and `track` all share `VfrClock` `t0 = 0` (`CLOCK_MONOTONIC` milliseconds) produced by `wlrec record`.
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
  "style": {
    "bg_top": "#1e293b",
    "bg_bottom": "#0f172a",
    "padding": 0.06,
    "radius": 18,
    "shadow": 0.85
  },
  "clips": [
    { "start_ms": 500, "end_ms": 12000 },
    { "start_ms": 15000, "end_ms": 28000 }
  ],
  "zooms": [
    { "start_ms": 2000, "end_ms": 6000, "scale": 1.8, "transition_ms": 320 }
  ],
  "camera": {
    "enabled": true,
    "corner": "bottom-right",
    "size": 0.2,
    "radius": 20,
    "margin": 0.035
  },
  "cursor": {
    "enabled": true,
    "size": 10,
    "smooth_ms": 60
  }
}
```

Relative paths under `sources` resolve against the directory containing `project.json`.

---

## 3. Deterministic Evaluation Rules

Both `studio/` and `renderer/` evaluate every frame purely as a function of output timestamp `t_out_ms`:

### 3.1 Output-to-Source Time Mapping (`clips`)
- Every clip must satisfy `end_ms > start_ms` (invalid/empty clips are rejected at load time).
- If `clips` is omitted or empty, treat it as a single clip `[{ start_ms: 0, end_ms: source_duration_ms }]`.
- Total output duration is `sum(clip.end_ms - clip.start_ms)`.
- Walk clips in order accumulating `acc`: the clip where `t_out_ms < acc + len` maps to `t_src_ms = clip.start_ms + (t_out_ms - acc)`.

### 3.2 Layout Rectangles (`u_screen_rect`, `u_cam_rect`)
- All rectangles use normalized `[0..1]` coordinates with **top-left origin** (`x`, `y`, `w`, `h`).
- **Display card (`u_screen_rect`)**: fit `screen_w / screen_h` inside `(1 - 2*padding) * output_w` by `(1 - 2*padding) * output_h`, centered on the canvas.
- **Camera PiP (`u_cam_rect`)**: disabled (`0,0,0,0`) when `!camera.enabled` or no camera source exists. Otherwise `w_px = camera.size * output_w`, `h_px = w_px * (cam_h / cam_w)`, placed at `camera.corner` inset by `margin * min(output_w, output_h)` from both edges.

### 3.3 Smoothed Cursor (`u_cursor`)
- Parse `move` (`t_ms`, `x`, `y`), `enter`, and `leave` events from `sources.track`.
- Track visibility from `enter`/`leave` events up to `t_src_ms` (initial `move` implies visible if no prior `enter` was seen).
- When `cursor.smooth_ms > 0`: walk ordered `move` samples with `t_ms <= t_src_ms`, updating `pos += (sample - pos) * (1 - exp(-dt_ms / smooth_ms))`, then apply one **final settle step** over `dt_tail = max(0, t_src_ms - last_move.t_ms)` toward `last_move` so stationary cursors settle smoothly despite deduplicated telemetry events.
- When `cursor.smooth_ms == 0`, use the latest raw `move` sample at or before `t_src_ms`.
- When `!cursor.enabled`, no track is loaded, or cursor is outside (`leave`), pass `u_cursor = (0, 0, 0)` (`radius_px <= 0` disables drawing).

### 3.4 Zoom Evaluation (`u_zoom` `vec3(scale, cx, cy)`)
- Every zoom interval must satisfy `end_ms > start_ms`. Zooms are anchored in **source milliseconds** (`t_src_ms`) so trimming earlier clips does not desync later zooms.
- For each active zoom with `start_ms <= t_src_ms <= end_ms` and effective `tr = min(transition_ms, (end_ms - start_ms) / 2)`:
  - If `tr <= 0`, `p = 1.0`.
  - Otherwise `p = clamp((t_src_ms - start_ms) / tr, 0, 1)` on entry and `p = clamp((end_ms - t_src_ms) / tr, 0, 1)` on exit (`min` of both ramps).
  - Ease with cubic smoothstep `e = p * p * (3 - 2 * p)`.
  - Effective scale `s = 1 + (zoom.scale - 1) * e`.
- If multiple zooms overlap at `t_src_ms`, the zoom with the **largest effective scale `s`** wins (tie-broken by the later array index).
- Focus point `(cx, cy)` uses `(zoom.x, zoom.y)` when both are non-null, otherwise follows the smoothed cursor position (falling back to `(0.5, 0.5)` when unavailable).

---

## 4. Shared Shader Coordinate Contract (`shaders/compose.frag`)

`shaders/compose.frag` uses `#version 300 es` with **top-left UV origin** (`v_uv.y = 0` at top, `1` at bottom) and **zero `#ifdef` branches**. Each host adapts its render-target Y convention solely in a 5-line vertex shader:

- **Native headless FBO (`renderer/`, row 0 in VAAPI/video memory = top)**:
  ```glsl
  v_uv = pos * 0.5 + 0.5;
  ```
- **Browser WebGL2 `<canvas>` (`studio/`, `gl_Position.y = +1` = top, `UNPACK_FLIP_Y_WEBGL = false`)**:
  ```glsl
  v_uv = vec2(pos.x * 0.5 + 0.5, 0.5 - pos.y * 0.5);
  ```
