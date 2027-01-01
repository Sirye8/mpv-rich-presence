//!PARAM rp_left
//!TYPE float
0.0
//!PARAM rp_top
//!TYPE float
0.0
//!PARAM rp_right
//!TYPE float
0.0
//!PARAM rp_bottom
//!TYPE float
0.0
//!PARAM rp_radius
//!TYPE float
0.0
//!PARAM rp2_left
//!TYPE float
0.0
//!PARAM rp2_top
//!TYPE float
0.0
//!PARAM rp2_right
//!TYPE float
0.0
//!PARAM rp2_bottom
//!TYPE float
0.0
//!PARAM rp2_radius
//!TYPE float
0.0
//!PARAM rp2_shadow
//!TYPE float
0.0
//!PARAM rp3_left
//!TYPE float
0.0
//!PARAM rp3_top
//!TYPE float
0.0
//!PARAM rp3_right
//!TYPE float
0.0
//!PARAM rp3_bottom
//!TYPE float
0.0
//!PARAM rp3_radius
//!TYPE float
0.0
//!PARAM rp3_shadow
//!TYPE float
0.0
//!PARAM rp4_left
//!TYPE float
0.0
//!PARAM rp4_top
//!TYPE float
0.0
//!PARAM rp4_right
//!TYPE float
0.0
//!PARAM rp4_bottom
//!TYPE float
0.0
//!PARAM rp4_radius
//!TYPE float
0.0
//!PARAM rp4_shadow
//!TYPE float
0.0
//!PARAM rp_shadow
//!TYPE float
1.0
//!PARAM rp_depth
//!TYPE float
1.0
//!PARAM rp_film_w
//!TYPE float
0.0
//!PARAM rp_film_h
//!TYPE float
0.0
//!PARAM rp_strength
//!TYPE float
6.0
//!PARAM rp_method
//!TYPE float
0.0

//!HOOK OUTPUT
//!BIND HOOKED
//!DESC Rich Presence panel blur

// How far a point is outside the rounded box, negative inside it.
float outside(vec2 p, vec4 box, float radius) {
    if (radius <= 0.0)
        return 1e6;
    vec2 q = abs(p - (box.xy + box.zw) * 0.5) - (box.zw - box.xy) * 0.5 + radius;
    return length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - radius;
}

vec4 hook() {
    // mpv also runs this for screenshots, which have the size of the film. The panel is not in those.
    if (all(lessThan(abs(HOOKED_size - vec2(rp_film_w, rp_film_h)), vec2(0.5))))
        return HOOKED_tex(HOOKED_pos);
    vec2 p = HOOKED_pos * HOOKED_size;
    // How much of the blur shows here. It fades with the panel.
    float cover = 0.0;
    cover = max(cover, rp_shadow * smoothstep(0.0, 2.0, -outside(p, vec4(rp_left, rp_top, rp_right, rp_bottom), rp_radius)));
    cover = max(cover, rp2_shadow * smoothstep(0.0, 2.0, -outside(p, vec4(rp2_left, rp2_top, rp2_right, rp2_bottom), rp2_radius)));
    cover = max(cover, rp3_shadow * smoothstep(0.0, 2.0, -outside(p, vec4(rp3_left, rp3_top, rp3_right, rp3_bottom), rp3_radius)));
    cover = max(cover, rp4_shadow * smoothstep(0.0, 2.0, -outside(p, vec4(rp4_left, rp4_top, rp4_right, rp4_bottom), rp4_radius)));
    vec4 original = HOOKED_tex(HOOKED_pos);
    if (cover <= 0.0)
        return original;

    // Samples spread over a disk along a golden-angle spiral. A fixed grid stretched to a large
    // radius showed separate copies of the picture; the spiral leaves no repeated offsets.
    // Classic weights the centre most, Gaussian falls off smoothly, Box weights all samples equally.
    float radius = clamp(rp_strength, 2.0, 32.0);
    vec4 effect = vec4(0.0);
    float total = 0.0;
    for (int i = 0; i < 32; ++i) {
        float r = sqrt((float(i) + 0.5) / 32.0);
        float angle = float(i) * 2.39996323;
        float weight = rp_method >= 1.5 ? 1.0 : rp_method >= 0.5 ? exp(-4.5 * r * r) : 1.0 - 0.75 * r;
        effect += weight * HOOKED_tex(HOOKED_pos + vec2(cos(angle), sin(angle)) * r * radius * HOOKED_pt);
        total += weight;
    }
    effect /= total;
    return mix(original, effect, cover);
}
