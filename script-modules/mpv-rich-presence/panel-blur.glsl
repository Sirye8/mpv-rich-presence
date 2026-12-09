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
//!PARAM rp_strength
//!TYPE float
6.0
//!PARAM rp_method
//!TYPE float
0.0

//!HOOK OUTPUT
//!BIND HOOKED
//!DESC Rich Presence panel blur

vec4 hook() {
    vec2 p = HOOKED_pos * HOOKED_size;
    vec2 center = vec2(rp_left + rp_right, rp_top + rp_bottom) * 0.5;
    vec2 extent = vec2(rp_right - rp_left, rp_bottom - rp_top) * 0.5;
    vec2 q = abs(p - center) - extent + rp_radius;
    float edge = length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - rp_radius;
    vec4 original = HOOKED_tex(HOOKED_pos);
    if (rp_radius <= 0.0 || edge >= 0.0)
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
    return mix(original, effect, smoothstep(0.0, 2.0, -edge));
}
