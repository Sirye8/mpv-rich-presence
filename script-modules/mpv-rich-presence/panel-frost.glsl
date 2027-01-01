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
24.0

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
//!PARAM rp_method
//!TYPE float
0.0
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
bool near(vec2 p, vec4 box, float radius, float reach) {
    return radius > 0.0 && all(greaterThan(p, box.xy - reach)) && all(lessThan(p, box.zw + reach));
}

vec4 hook() {
    vec2 p = HOOKED_pos * HOOKED_size;
    float reach = 3.0 * rp_strength + 16.0;
    if (!near(p, vec4(rp_left, rp_top, rp_right, rp_bottom), rp_radius, reach)
        && !near(p, vec4(rp2_left, rp2_top, rp2_right, rp2_bottom), rp2_radius, reach)
        && !near(p, vec4(rp3_left, rp3_top, rp3_right, rp3_bottom), rp3_radius, reach)
        && !near(p, vec4(rp4_left, rp4_top, rp4_right, rp4_bottom), rp4_radius, reach))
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

// How far a point is outside the rounded box, negative inside it.
float outside(vec2 p, vec4 box, float radius) {
    vec2 q = abs(p - (box.xy + box.zw) * 0.5) - (box.zw - box.xy) * 0.5 + radius;
    return length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - radius;
}

// The shadow falls a little downwards and fades with the distance.
float shade(vec2 p, vec4 box, float radius, float strength) {
    float away = max(outside(p - vec2(0.0, 0.35 * radius), box, radius), 0.0) / radius;
    return 1.0 - 0.42 * rp_depth * strength * exp(-1.6 * away * away) * smoothstep(4.0, 3.0, away);
}

vec4 hook() {
    vec2 p = HOOKED_pos * HOOKED_size;
    vec4 original = HOOKED_tex(HOOKED_pos);
    // mpv also runs this for screenshots, which have the size of the film. The panel is not in those.
    if (all(lessThan(abs(HOOKED_size - vec2(rp_film_w, rp_film_h)), vec2(0.5))))
        return original;
    // How much of the blur shows here. It fades with the panel, like the shadow.
    float cover = 0.0;
    if (rp_radius > 0.0) {
        vec4 box = vec4(rp_left, rp_top, rp_right, rp_bottom);
        cover = max(cover, rp_shadow * smoothstep(0.0, 1.5, -outside(p, box, rp_radius)));
        original.rgb *= shade(p, box, rp_radius, rp_shadow);
    }
    if (rp2_radius > 0.0) {
        vec4 box = vec4(rp2_left, rp2_top, rp2_right, rp2_bottom);
        cover = max(cover, rp2_shadow * smoothstep(0.0, 1.5, -outside(p, box, rp2_radius)));
        original.rgb *= shade(p, box, rp2_radius, rp2_shadow);
    }
    if (rp3_radius > 0.0) {
        vec4 box = vec4(rp3_left, rp3_top, rp3_right, rp3_bottom);
        cover = max(cover, rp3_shadow * smoothstep(0.0, 1.5, -outside(p, box, rp3_radius)));
        original.rgb *= shade(p, box, rp3_radius, rp3_shadow);
    }
    if (rp4_radius > 0.0) {
        vec4 box = vec4(rp4_left, rp4_top, rp4_right, rp4_bottom);
        cover = max(cover, rp4_shadow * smoothstep(0.0, 1.5, -outside(p, box, rp4_radius)));
        original.rgb *= shade(p, box, rp4_radius, rp4_shadow);
    }
    if (cover <= 0.0)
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
    // A light panel (method 3) has dark text, so there the dark areas are lifted instead.
    glass.rgb = mix(vec3(light), glass.rgb, 1.35);
    if (rp_method > 2.5)
        glass.rgb = mix(glass.rgb, vec3(1.0), 0.45 * smoothstep(0.6, 0.0, light));
    else
        glass.rgb *= mix(1.0, 0.8, smoothstep(0.5, 1.0, light));
    return mix(original, glass, cover);
}
