#version 300 es
precision highp float;

// Generic single-layer alpha-over compositor fragment shader.
// Composites arbitrary numbers of solid, gradient, video, image, or text layers
// bottom-to-top using standard GL_SRC_ALPHA / GL_ONE_MINUS_SRC_ALPHA blending.

in vec2 v_uv;
out vec4 fragColor;

uniform vec2 u_resolution;  // canvas (width, height) in px
uniform int u_mode;         // 0=solid, 1=gradient, 2=texture
uniform vec4 u_rect;        // normalized (x, y, w, h), top-left origin
uniform vec4 u_style;       // (radius_px, alpha, mirror 0/1, src_aspect w/h)
uniform vec3 u_color0;      // solid / gradient start sRGB
uniform vec3 u_color1;      // gradient end sRGB
uniform vec2 u_grad_dir;    // unit gradient direction
uniform sampler2D u_tex;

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

void main() {
    if (u_rect.z <= 0.0 || u_rect.w <= 0.0 || u_style.y <= 0.001) discard;

    vec2 px = v_uv * u_resolution;
    vec2 pos = u_rect.xy * u_resolution;
    vec2 size = u_rect.zw * u_resolution;
    vec2 half_ext = size * 0.5;
    vec2 center = pos + half_ext;

    float r = clamp(u_style.x, 0.0, min(half_ext.x, half_ext.y));
    float d = sdRoundBox(px - center, half_ext, r);
    float cov = 1.0 - smoothstep(-0.75, 0.75, d);
    if (cov <= 0.001) discard;

    vec2 local_uv = clamp((px - pos) / max(size, vec2(1.0)), vec2(0.0), vec2(1.0));
    vec4 src = vec4(u_color0, 1.0);
    if (u_mode == 1) {
        float t = clamp(dot(local_uv - 0.5, u_grad_dir) + 0.5, 0.0, 1.0);
        src = vec4(mix(u_color0, u_color1, t), 1.0);
    } else if (u_mode == 2) {
        vec2 uv = local_uv;
        if (u_style.z > 0.5) uv.x = 1.0 - uv.x;
        vec2 suv = coverUv(uv, size.x / max(size.y, 1.0), u_style.w);
        src = texture(u_tex, suv);
    }

    fragColor = vec4(src.rgb, src.a * cov * u_style.y);
}
