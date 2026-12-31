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
24.0

//!PARAM rp_shadow
//!TYPE float
1.0

//!HOOK OUTPUT
//!BIND HOOKED
//!SAVE RP_SMALL
//!WIDTH HOOKED.w 8 /
//!HEIGHT HOOKED.h 8 /
//!DESC Rich Presence frosted glass (shrink)

// The picture behind the panel is blurred as a copy with an eighth of its width and height, so a
// wide blur needs few samples. Everything away from the panel is skipped.
vec4 hook() {
    vec2 p = HOOKED_pos * HOOKED_size;
    float reach = 3.0 * rp_strength + 16.0;
    if (p.x < rp_left - reach || p.x > rp_right + reach || p.y < rp_top - reach || p.y > rp_bottom + reach)
        return vec4(0.0);
    vec4 sum = vec4(0.0);
    for (int x = 0; x < 2; ++x)
        for (int y = 0; y < 2; ++y)
            sum += HOOKED_tex(HOOKED_pos + (vec2(x, y) * 4.0 - 2.0) * HOOKED_pt);
    return sum * 0.25;
}

//!HOOK OUTPUT
//!BIND RP_SMALL
//!SAVE RP_ACROSS
//!WIDTH RP_SMALL.w
//!HEIGHT RP_SMALL.h
//!DESC Rich Presence frosted glass (across)

vec4 hook() {
    vec4 sum = vec4(0.0);
    float total = 0.0;
    for (int i = -6; i <= 6; ++i) {
        float weight = exp(-float(i * i) / 16.0);
        sum += weight * RP_SMALL_tex(RP_SMALL_pos + vec2(float(i) * rp_strength / 24.0, 0.0) * RP_SMALL_pt);
        total += weight;
    }
    return sum / total;
}

//!HOOK OUTPUT
//!BIND HOOKED
//!BIND RP_ACROSS
//!DESC Rich Presence frosted glass (down)

vec4 hook() {
    vec2 p = HOOKED_pos * HOOKED_size;
    vec2 center = vec2(rp_left + rp_right, rp_top + rp_bottom) * 0.5;
    vec2 extent = vec2(rp_right - rp_left, rp_bottom - rp_top) * 0.5;
    vec2 q = abs(p - center) - extent + rp_radius;
    float edge = length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - rp_radius;
    vec4 original = HOOKED_tex(HOOKED_pos);
    if (rp_radius <= 0.0 || edge > 4.0 * rp_radius)
        return original;
    // The shadow falls a little downwards and fades with the distance to the panel.
    q = abs(p - center - vec2(0.0, 0.35 * rp_radius)) - extent + rp_radius;
    float away = max(length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - rp_radius, 0.0) / rp_radius;
    original.rgb *= 1.0 - 0.42 * rp_shadow * exp(-1.6 * away * away) * smoothstep(4.0, 3.0, away);
    if (edge >= 0.0)
        return original;
    vec4 sum = vec4(0.0);
    float total = 0.0;
    for (int i = -6; i <= 6; ++i) {
        float weight = exp(-float(i * i) / 16.0);
        sum += weight * RP_ACROSS_tex(RP_ACROSS_pos + vec2(0.0, float(i) * rp_strength / 24.0) * RP_ACROSS_pt);
        total += weight;
    }
    vec4 glass = sum / total;
    // Blurring washes colors out, so some of it is put back. Bright areas are held down for the text on top.
    float light = dot(glass.rgb, vec3(0.2126, 0.7152, 0.0722));
    glass.rgb = mix(vec3(light), glass.rgb, 1.35) * mix(1.0, 0.8, smoothstep(0.5, 1.0, light));
    return mix(original, glass, smoothstep(0.0, 1.5, -edge));
}
