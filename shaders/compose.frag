#version 300 es
precision highp float;

// Shared Screen Studio compositor fragment shader executed identically by
// headless GBM/EGL/GLES3 (renderer/) and native SDL3/GLES3 (studio/).
//
// Coordinate contract:
//   v_uv in [0..1] with TOP-LEFT origin (v_uv.y = 0 at top, 1 at bottom).
//   Hosts adapt Y-axis solely in their vertex shader; this file stays
//   #ifdef-free and byte-for-byte identical across live preview and export.

in vec2 v_uv;
out vec4 fragColor;

uniform vec2 u_resolution;   // output canvas (width, height) in px
uniform int u_bg_mode;       // 0=gradient, 1=solid, 2=image, 3=none
uniform vec3 u_bg_start;     // sRGB [0..1]
uniform vec3 u_bg_end;       // sRGB [0..1]
uniform vec2 u_bg_dir;       // unit gradient vector in UV space
uniform vec2 u_bg_img_size;  // background image (w, h) in px; <= 0 disables image sampling
uniform float u_bg_blur;     // background image blur radius in px [0..64]

uniform vec4 u_screen_rect;  // (x, y, w, h) normalized [0..1], top-left origin
uniform vec4 u_screen_style; // (radius_px, shadow [0..1], alpha [0..1], tilt_rad)
uniform float u_screen_aspect; // source screen aspect w/h for cover-fit crop
uniform vec3 u_zoom;         // (scale >= 1.0, focus_x [0..1], focus_y [0..1])

uniform vec4 u_cam_rect;     // (x, y, w, h) normalized [0..1]; w <= 0 disables
uniform vec4 u_cam_style;    // (radius_px, alpha [0..1], mirror 0/1, cam_aspect w/h)
uniform int u_cam_behind;    // 0 = camera above screen, 1 = camera behind screen

uniform vec4 u_cursor;       // (x, y) in screen [0..1], scale_mult (<= 0 disables), style (0=arrow, 1=dot)

uniform int u_fx_count;      // number of active in-screen FX slots [0..8]
uniform vec4 u_fx_rect[8];   // (x, y, w, h) normalized [0..1] in zoomed screen coordinates
uniform vec4 u_fx_meta[8];   // (type: 0=spotlight 1=blur, strength [0..1], alpha [0..1], unused)

uniform float u_has_overlay; // > 0.5 blends u_overlay_tex over final canvas

uniform sampler2D u_screen_tex;
uniform sampler2D u_cam_tex;
uniform sampler2D u_bg_tex;
uniform sampler2D u_overlay_tex;

float sdRoundBox(vec2 p, vec2 half_extents, float r) {
    vec2 q = abs(p) - half_extents + vec2(r);
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

vec2 coverUv(vec2 uv, float dst_aspect, float src_aspect) {
    if (src_aspect <= 0.001 || dst_aspect <= 0.001) return uv;
    vec2 centered = uv - 0.5;
    if (dst_aspect > src_aspect) {
        centered.y *= src_aspect / dst_aspect;
    } else {
        centered.x *= dst_aspect / src_aspect;
    }
    return clamp(centered + 0.5, vec2(0.0), vec2(1.0));
}

vec3 sampleBackground(vec2 uv) {
    if (u_bg_mode == 3) return vec3(0.0);
    if (u_bg_mode == 1) return u_bg_start;
    if (u_bg_mode == 2 && u_bg_img_size.x > 0.5 && u_bg_img_size.y > 0.5) {
        float out_aspect = u_resolution.x / max(u_resolution.y, 1.0);
        float img_aspect = u_bg_img_size.x / u_bg_img_size.y;
        vec2 buv = coverUv(uv, out_aspect, img_aspect);
        if (u_bg_blur <= 0.5) return texture(u_bg_tex, buv).rgb;

        vec2 step_uv = vec2(u_bg_blur) / max(u_resolution, vec2(1.0));
        vec3 acc = texture(u_bg_tex, buv).rgb * 0.24;
        acc += texture(u_bg_tex, clamp(buv + vec2( step_uv.x,  0.0), 0.0, 1.0)).rgb * 0.12;
        acc += texture(u_bg_tex, clamp(buv + vec2(-step_uv.x,  0.0), 0.0, 1.0)).rgb * 0.12;
        acc += texture(u_bg_tex, clamp(buv + vec2( 0.0,  step_uv.y), 0.0, 1.0)).rgb * 0.12;
        acc += texture(u_bg_tex, clamp(buv + vec2( 0.0, -step_uv.y), 0.0, 1.0)).rgb * 0.12;
        vec2 diag = step_uv * 0.7071;
        acc += texture(u_bg_tex, clamp(buv + vec2( diag.x,  diag.y), 0.0, 1.0)).rgb * 0.07;
        acc += texture(u_bg_tex, clamp(buv + vec2(-diag.x,  diag.y), 0.0, 1.0)).rgb * 0.07;
        acc += texture(u_bg_tex, clamp(buv + vec2( diag.x, -diag.y), 0.0, 1.0)).rgb * 0.07;
        acc += texture(u_bg_tex, clamp(buv + vec2(-diag.x, -diag.y), 0.0, 1.0)).rgb * 0.07;
        return acc;
    }
    float t = clamp(dot(uv - 0.5, u_bg_dir) + 0.5, 0.0, 1.0);
    return mix(u_bg_start, u_bg_end, t);
}

vec3 applyDropShadow(
    vec3 bg,
    vec2 p,
    vec2 half_extents,
    float r,
    float y_offset,
    float decay,
    float strength,
    float layer_alpha
) {
    float sh_intensity = u_screen_style.y;
    if (sh_intensity <= 0.001 || layer_alpha <= 0.001) return bg;
    float d_sh = sdRoundBox(p - vec2(0.0, y_offset), half_extents, r);
    float sh = exp(-max(d_sh, 0.0) * decay) * strength * sh_intensity * layer_alpha;
    return mix(bg, vec3(0.0), sh);
}

vec3 compositeRoundedCard(vec3 bg, vec3 card_col, float sdf_d, float border_alpha, float layer_alpha) {
    float alpha = (1.0 - smoothstep(-0.75, 0.75, sdf_d)) * layer_alpha;
    if (alpha <= 0.001) return bg;
    float border = smoothstep(-1.75, -0.5, sdf_d) * (1.0 - smoothstep(-0.5, 0.75, sdf_d));
    vec3 edged = mix(card_col, vec3(1.0), border * border_alpha);
    return mix(bg, edged, alpha);
}

// Signed distance to a 7-vertex classic pointer arrow (tip at origin, height ~25 units).
float sdArrowPointer(vec2 p) {
    vec2 v[7];
    v[0] = vec2(0.0, 0.0);
    v[1] = vec2(0.0, 22.0);
    v[2] = vec2(5.5, 17.0);
    v[3] = vec2(10.0, 25.0);
    v[4] = vec2(13.0, 23.5);
    v[5] = vec2(8.8, 15.5);
    v[6] = vec2(15.5, 15.5);

    float d = dot(p - v[0], p - v[0]);
    float s = 1.0;
    for (int i = 0, j = 6; i < 7; j = i, i++) {
        vec2 e = v[j] - v[i];
        vec2 w = p - v[i];
        vec2 b = w - e * clamp(dot(w, e) / dot(e, e), 0.0, 1.0);
        d = min(d, dot(b, b));
        bvec3 cond = bvec3(p.y >= v[i].y, p.y < v[j].y, e.x * w.y > e.y * w.x);
        if (all(cond) || all(not(cond))) s = -s;
    }
    return s * sqrt(d);
}

vec3 drawCursorOverlay(vec3 col, vec2 p_card, vec2 scr_size, vec2 focus, float z) {
    if (u_cursor.z <= 0.001) return col;
    vec2 cur_local = (u_cursor.xy - focus) * z + 0.5;
    vec2 cur_px = cur_local * scr_size;
    float scale = u_cursor.z * (scr_size.x / 960.0);

    if (u_cursor.w > 0.5) {
        // Dot cursor
        float r = 8.0 * scale;
        float dc = length(p_card - cur_px);
        float fill = 1.0 - smoothstep(r - 1.0, r + 0.5, dc);
        float ring = (1.0 - smoothstep(r + 1.4 * scale, r + 2.6 * scale, dc)) * (1.0 - fill);
        col = mix(col, vec3(0.04), ring * 0.88);
        return mix(col, vec3(1.0), fill);
    }

    // Vector SDF arrow cursor
    vec2 ap = (p_card - cur_px) / max(scale, 0.1);
    float d = sdArrowPointer(ap) * scale;
    float fill = 1.0 - smoothstep(-0.75, 0.45, d);
    float outline = (1.0 - smoothstep(0.45, 2.0 * scale, d)) * (1.0 - fill);
    col = mix(col, vec3(0.035), outline * 0.92);
    return mix(col, vec3(1.0), fill);
}

vec3 sampleBlurredScreen(vec2 sample_uv, float strength) {
    float cells = mix(42.0, 14.0, clamp(strength, 0.0, 1.0));
    vec2 grid = vec2(cells, cells * (u_resolution.y / max(u_resolution.x, 1.0)));
    vec2 q = (floor(sample_uv * grid) + 0.5) / grid;
    vec2 d = 0.65 / grid;
    vec3 c = texture(u_screen_tex, clamp(q, 0.0, 1.0)).rgb * 0.4;
    c += texture(u_screen_tex, clamp(q + vec2( d.x,  0.0), 0.0, 1.0)).rgb * 0.15;
    c += texture(u_screen_tex, clamp(q + vec2(-d.x,  0.0), 0.0, 1.0)).rgb * 0.15;
    c += texture(u_screen_tex, clamp(q + vec2( 0.0,  d.y), 0.0, 1.0)).rgb * 0.15;
    c += texture(u_screen_tex, clamp(q + vec2( 0.0, -d.y), 0.0, 1.0)).rgb * 0.15;
    return c;
}

vec3 sampleScreenWithFx(vec2 p_card, vec2 scr_size) {
    vec2 raw_local_uv = p_card / max(scr_size, vec2(1.0));
    vec2 local_uv = coverUv(raw_local_uv, scr_size.x / max(scr_size.y, 1.0), u_screen_aspect);
    float z = max(u_zoom.x, 1.0);
    vec2 half_span = vec2(0.5 / z);
    vec2 focus = clamp(u_zoom.yz, half_span, 1.0 - half_span);
    vec2 sample_uv = clamp(focus + (local_uv - 0.5) / z, vec2(0.0), vec2(1.0));

    vec3 col = texture(u_screen_tex, sample_uv).rgb;

    // 1. Privacy blur FX blocks (inside screen space)
    for (int i = 0; i < 8; i++) {
        if (i >= u_fx_count) break;
        vec4 meta = u_fx_meta[i];
        if (meta.x < 0.5 || meta.z <= 0.001) continue;
        vec4 r = u_fx_rect[i];
        vec2 fp = sample_uv * scr_size;
        vec2 fc = (r.xy + r.zw * 0.5) * scr_size;
        vec2 fh = r.zw * scr_size * 0.5;
        float rad = min(8.0, min(fh.x, fh.y));
        float d = sdRoundBox(fp - fc, fh, rad);
        if (d < 1.5) {
            float cov = (1.0 - smoothstep(-0.75, 0.75, d)) * meta.z;
            vec3 blurred = sampleBlurredScreen(sample_uv, meta.y);
            float edge = smoothstep(-1.5, -0.4, d) * (1.0 - smoothstep(-0.4, 0.75, d)) * meta.z;
            col = mix(col, blurred, cov);
            col = mix(col, vec3(1.0), edge * 0.18);
        }
    }

    // 2. Spotlight FX blocks (dim exterior, luminous rim)
    for (int i = 0; i < 8; i++) {
        if (i >= u_fx_count) break;
        vec4 meta = u_fx_meta[i];
        if (meta.x >= 0.5 || meta.z <= 0.001) continue;
        vec4 r = u_fx_rect[i];
        vec2 fp = sample_uv * scr_size;
        vec2 fc = (r.xy + r.zw * 0.5) * scr_size;
        vec2 fh = r.zw * scr_size * 0.5;
        float rad = min(12.0, min(fh.x, fh.y));
        float d = sdRoundBox(fp - fc, fh, rad);
        float outside = smoothstep(-0.75, 0.75, d);
        col = mix(col, vec3(0.0), outside * meta.y * meta.z);
        float rim = smoothstep(-2.0, -0.5, d) * (1.0 - smoothstep(-0.5, 1.0, d)) * meta.z;
        col = mix(col, vec3(1.0), rim * 0.35);
    }

    // 3. Cursor overlay (kept crisp above spotlight dimming)
    col = drawCursorOverlay(col, p_card, scr_size, focus, z);

    return col;
}

vec2 applyInverseTilt(vec2 rel, vec2 scr_size, float tilt_rad) {
    if (abs(tilt_rad) < 0.001) return rel;
    float cos_t = max(cos(tilt_rad * 0.55), 0.5);
    float rx = rel.x / cos_t;
    float persp = 1.0 + (rx / max(scr_size.x, 1.0)) * sin(tilt_rad) * 0.24;
    return vec2(rx, rel.y / max(persp, 0.65));
}

vec3 compositeScreenLayer(vec3 col, vec2 px) {
    float scr_alpha = u_screen_style.z;
    if (u_screen_rect.z <= 0.0 || u_screen_rect.w <= 0.0 || scr_alpha <= 0.005) return col;
    vec2 scr_pos = u_screen_rect.xy * u_resolution;
    vec2 scr_size = u_screen_rect.zw * u_resolution;
    vec2 scr_half = scr_size * 0.5;
    vec2 scr_center = scr_pos + scr_half;
    vec2 p_rel = applyInverseTilt(px - scr_center, scr_size, u_screen_style.w);
    float r_scr = clamp(u_screen_style.x, 0.0, min(scr_half.x, scr_half.y));
    float d_scr = sdRoundBox(p_rel, scr_half, r_scr);

    col = applyDropShadow(col, p_rel, scr_half, r_scr, 14.0, 0.045, 0.45, scr_alpha);
    if (d_scr < 0.75) {
        vec3 scr_col = sampleScreenWithFx(p_rel + scr_half, scr_size);
        col = compositeRoundedCard(col, scr_col, d_scr, 0.14, scr_alpha);
    }
    return col;
}

vec3 compositeCameraLayer(vec3 col, vec2 px) {
    float cam_alpha = u_cam_style.y;
    if (u_cam_rect.z <= 0.0 || u_cam_rect.w <= 0.0 || cam_alpha <= 0.005) return col;
    vec2 cam_pos = u_cam_rect.xy * u_resolution;
    vec2 cam_size = u_cam_rect.zw * u_resolution;
    vec2 cam_half = cam_size * 0.5;
    vec2 cam_center = cam_pos + cam_half;
    vec2 c_rel = px - cam_center;
    float r_cam = clamp(u_cam_style.x, 0.0, min(cam_half.x, cam_half.y));
    float d_cam = sdRoundBox(c_rel, cam_half, r_cam);

    col = applyDropShadow(col, c_rel, cam_half, r_cam, 8.0, 0.07, 0.35, cam_alpha);
    if (d_cam < 0.75) {
        vec2 raw_uv = clamp((px - cam_pos) / max(cam_size, vec2(1.0)), vec2(0.0), vec2(1.0));
        if (u_cam_style.z > 0.5) raw_uv.x = 1.0 - raw_uv.x;
        vec2 cam_uv = coverUv(raw_uv, cam_size.x / max(cam_size.y, 1.0), u_cam_style.w);
        col = compositeRoundedCard(col, texture(u_cam_tex, cam_uv).rgb, d_cam, 0.20, cam_alpha);
    }
    return col;
}

void main() {
    vec2 px = v_uv * u_resolution;

    // 1. Background
    vec3 col = sampleBackground(v_uv);

    // 2 & 3. Screen & Camera layers in configurable Z-order
    if (u_cam_behind != 0) {
        col = compositeCameraLayer(col, px);
        col = compositeScreenLayer(col, px);
    } else {
        col = compositeScreenLayer(col, px);
        col = compositeCameraLayer(col, px);
    }

    // 4. Callout text pill overlay (pre-rasterized RGBA via FreeType)
    if (u_has_overlay > 0.5) {
        vec4 ov = texture(u_overlay_tex, v_uv);
        col = mix(col, ov.rgb, ov.a);
    }

    fragColor = vec4(col, 1.0);
}
