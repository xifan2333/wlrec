#version 300 es
precision highp float;

// Shared Screen Studio compositor fragment shader for both WebGL2 (studio/)
// and headless GBM/EGL/GLES3 (renderer/).
//
// Coordinate contract:
//   v_uv in [0..1] with TOP-LEFT origin (v_uv.y = 0 at top, 1 at bottom).
//   Hosts adapt Y-axis solely in their 5-line vertex shader; this file stays
//   byte-for-byte identical across preview and native export.

in vec2 v_uv;
out vec4 fragColor;

uniform vec2 u_resolution;  // output canvas (width, height) in px
uniform vec3 u_bg_top;      // sRGB [0..1] top gradient color
uniform vec3 u_bg_bottom;   // sRGB [0..1] bottom gradient color
uniform vec4 u_screen_rect; // (x, y, w, h) normalized [0..1], top-left origin
uniform float u_radius;     // display corner radius in px
uniform float u_shadow;     // drop shadow intensity [0..1]
uniform vec3 u_zoom;        // (scale >= 1.0, focus_x [0..1], focus_y [0..1])
uniform vec4 u_cam_rect;    // (x, y, w, h) normalized [0..1]; w <= 0 disables PiP
uniform float u_cam_radius; // camera PiP corner radius in px
uniform vec3 u_cursor;      // (x, y) in screen [0..1], radius_px (<= 0 disables)

uniform sampler2D u_screen_tex;
uniform sampler2D u_cam_tex;

float sdRoundBox(vec2 p, vec2 half_extents, float r) {
    vec2 q = abs(p) - half_extents + vec2(r);
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

vec3 applyDropShadow(vec3 bg, vec2 px, vec2 center, vec2 half_extents, float r, float y_offset, float decay, float strength) {
    if (u_shadow <= 0.0) return bg;
    float d_sh = sdRoundBox(px - (center + vec2(0.0, y_offset)), half_extents, r);
    float sh = exp(-max(d_sh, 0.0) * decay) * strength * u_shadow;
    return mix(bg, vec3(0.0), sh);
}

vec3 compositeRoundedCard(vec3 bg, vec3 card_col, float sdf_d, float border_alpha) {
    float alpha = 1.0 - smoothstep(-0.75, 0.75, sdf_d);
    if (alpha <= 0.001) return bg;
    float border = smoothstep(-1.75, -0.5, sdf_d) * (1.0 - smoothstep(-0.5, 0.75, sdf_d));
    vec3 edged = mix(card_col, vec3(1.0), border * border_alpha);
    return mix(bg, edged, alpha);
}

vec3 sampleScreenWithCursor(vec2 px, vec2 scr_pos, vec2 scr_size) {
    vec2 local_uv = (px - scr_pos) / max(scr_size, vec2(1.0));
    float z = max(u_zoom.x, 1.0);
    vec2 half_span = vec2(0.5 / z);
    vec2 focus = clamp(u_zoom.yz, half_span, 1.0 - half_span);
    vec2 sample_uv = clamp(focus + (local_uv - 0.5) / z, vec2(0.0), vec2(1.0));
    vec3 col = texture(u_screen_tex, sample_uv).rgb;

    if (u_cursor.z > 0.0) {
        vec2 cur_local = (u_cursor.xy - focus) * z + 0.5;
        vec2 cur_px = scr_pos + cur_local * scr_size;
        float dc = length(px - cur_px);
        float r = u_cursor.z;
        float fill = 1.0 - smoothstep(r - 1.0, r + 0.5, dc);
        float ring = (1.0 - smoothstep(r + 1.5, r + 3.0, dc)) * (1.0 - fill);
        col = mix(col, vec3(0.04), ring * 0.85);
        col = mix(col, vec3(1.0), fill);
    }
    return col;
}

void main() {
    vec2 px = v_uv * u_resolution;

    // 1. Background gradient
    vec3 col = mix(u_bg_top, u_bg_bottom, clamp(v_uv.y, 0.0, 1.0));

    // 2. Display card (drop shadow + rounded screen + hairline border)
    if (u_screen_rect.z > 0.0 && u_screen_rect.w > 0.0) {
        vec2 scr_pos = u_screen_rect.xy * u_resolution;
        vec2 scr_size = u_screen_rect.zw * u_resolution;
        vec2 scr_half = scr_size * 0.5;
        vec2 scr_center = scr_pos + scr_half;
        float r_scr = clamp(u_radius, 0.0, min(scr_half.x, scr_half.y));
        float d_scr = sdRoundBox(px - scr_center, scr_half, r_scr);

        col = applyDropShadow(col, px, scr_center, scr_half, r_scr, 14.0, 0.045, 0.45);
        if (d_scr < 0.75) {
            col = compositeRoundedCard(col, sampleScreenWithCursor(px, scr_pos, scr_size), d_scr, 0.12);
        }
    }

    // 3. Optional Camera PiP bubble
    if (u_cam_rect.z > 0.0 && u_cam_rect.w > 0.0) {
        vec2 cam_pos = u_cam_rect.xy * u_resolution;
        vec2 cam_size = u_cam_rect.zw * u_resolution;
        vec2 cam_half = cam_size * 0.5;
        vec2 cam_center = cam_pos + cam_half;
        float r_cam = clamp(u_cam_radius, 0.0, min(cam_half.x, cam_half.y));
        float d_cam = sdRoundBox(px - cam_center, cam_half, r_cam);

        col = applyDropShadow(col, px, cam_center, cam_half, r_cam, 8.0, 0.07, 0.35);
        if (d_cam < 0.75) {
            vec2 cam_uv = clamp((px - cam_pos) / max(cam_size, vec2(1.0)), vec2(0.0), vec2(1.0));
            col = compositeRoundedCard(col, texture(u_cam_tex, cam_uv).rgb, d_cam, 0.18);
        }
    }

    fragColor = vec4(col, 1.0);
}
