//!PARAM rp_scale
//!TYPE float
1.0
//!PARAM rp_blur
//!TYPE float
1.0
//!PARAM rp_sat
//!TYPE float
1.5
//!PARAM rp_limit
//!TYPE float
0.54
//!PARAM rp_depth
//!TYPE float
0.8
//!PARAM rp_bend
//!TYPE float
0.0
//!PARAM rp_fringe
//!TYPE float
0.0
//!PARAM rp_soft
//!TYPE float
1.0
//!PARAM rp_film_w
//!TYPE float
0.0
//!PARAM rp_film_h
//!TYPE float
0.0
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
//!PARAM rp_shadow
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

//!HOOK OUTPUT
//!BIND HOOKED
//!SAVE RPG_SMALL
//!WIDTH HOOKED.w 8 /
//!HEIGHT HOOKED.h 8 /
//!DESC Rich Presence shared glass (shrink)

// The glass of a panel that follows the look of mpv-aura-osd. The tint and the line around it are drawn with the panel.
// A copy with an eighth of the width and height is enough for a wide blur. Away from the panels nothing is read.
bool near(vec2 p, vec4 box, float shown) {
    float reach = 80.0 * max(rp_blur, 1.0) + 50.0 * rp_bend * rp_scale;
    return shown > 0.0 && all(greaterThan(p, box.xy - reach)) && all(lessThan(p, box.zw + reach));
}

vec4 hook() {
    vec2 p = HOOKED_pos * HOOKED_size;
    if (!near(p, vec4(rp_left, rp_top, rp_right, rp_bottom), rp_shadow)
        && !near(p, vec4(rp2_left, rp2_top, rp2_right, rp2_bottom), rp2_shadow)
        && !near(p, vec4(rp3_left, rp3_top, rp3_right, rp3_bottom), rp3_shadow)
        && !near(p, vec4(rp4_left, rp4_top, rp4_right, rp4_bottom), rp4_shadow))
        return vec4(0.0);
    vec4 sum = vec4(0.0);
    for (int i = 0; i < 16; ++i)
        sum += HOOKED_tex(HOOKED_pos + (vec2(float(i % 4), float(i / 4)) * 2.0 - 3.0) * HOOKED_pt);
    return sum / 16.0;
}

//!HOOK OUTPUT
//!BIND RPG_SMALL
//!SAVE RPG_ACROSS
//!WIDTH RPG_SMALL.w
//!HEIGHT RPG_SMALL.h
//!DESC Rich Presence shared glass (across)

vec4 hook() {
    vec4 sum = vec4(0.0);
    float total = 0.0;
    for (int i = -8; i <= 8; ++i) {
        float weight = exp(-float(i * i) / 26.0);
        sum += weight * RPG_SMALL_tex(RPG_SMALL_pos + vec2(float(i) * rp_blur, 0.0) * RPG_SMALL_pt);
        total += weight;
    }
    return sum / total;
}

//!HOOK OUTPUT
//!BIND RPG_ACROSS
//!SAVE RPG_SOFT
//!WIDTH RPG_ACROSS.w
//!HEIGHT RPG_ACROSS.h
//!DESC Rich Presence shared glass (down)

vec4 hook() {
    vec4 sum = vec4(0.0);
    float total = 0.0;
    for (int i = -8; i <= 8; ++i) {
        float weight = exp(-float(i * i) / 26.0);
        sum += weight * RPG_ACROSS_tex(RPG_ACROSS_pos + vec2(0.0, float(i) * rp_blur) * RPG_ACROSS_pt);
        total += weight;
    }
    return sum / total;
}

//!HOOK OUTPUT
//!BIND HOOKED
//!BIND RPG_SOFT
//!DESC Rich Presence shared glass

const vec3 luma = vec3(0.2126, 0.7152, 0.0722);

// How far a point is outside the rounded box, negative inside it.
float outside(vec2 p, vec4 box, float radius) {
    vec2 q = abs(p - (box.xy + box.zw) * 0.5) - (box.zw - box.xy) * 0.5 + radius;
    return length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - radius;
}

// The film behind the glass. Its colors get back what the blur took, and what is too bright for light text, or too
// dark for dark text, is brought closer to a limit.
// Above zero rp_limit is how far that is below white, and below zero it is the limit for dark parts. Zero is no limit,
// so that dark glass can turn into light glass without a jump.
vec3 behind(vec3 film) {
    film = clamp(mix(vec3(dot(film, luma)), film, rp_sat), 0.0, 1.0);
    float light = dot(film, luma);
    float most = 1.0 - rp_limit;
    if (rp_limit > 0.0)
        return film * mix(1.0, most / max(light, 0.001), smoothstep(0.6 * most, 1.0, light));
    return mix(film, vec3(1.0), clamp((-rp_limit - light) / max(1.0 - light, 0.001), 0.0, 1.0));
}

vec3 glass(vec3 under, vec2 p, vec4 box, float radius, float shown) {
    if (shown <= 0.0)
        return under;
    float reach = 26.0 * rp_scale;
    float away = outside(p, box, radius);
    if (away > 2.0 * reach)
        return under;
    float cover = clamp(0.5 - away, 0.0, 1.0);
    if (cover < 1.0) {
        // One wide shadow that falls a little, and a narrow one along the edge.
        float fallen = outside(p - vec2(0.0, 0.18 * reach), box, radius);
        float dark = 0.62 * pow(1.0 - clamp(fallen / reach + 0.12, 0.0, 1.0), 3.0)
            + 0.20 * pow(1.0 - clamp(away / (0.22 * reach), 0.0, 1.0), 2.0);
        under *= 1.0 - clamp(dark * rp_depth, 0.0, 1.0) * shown * (1.0 - cover);
    }
    if (cover <= 0.0)
        return under;
    vec3 film;
    float band = min(20.0 * rp_scale, radius);
    if (rp_bend > 0.0 && away > -band) {
        // Thick glass pulls in what is further out near its edge, each color by a little more.
        vec2 slope = vec2(outside(p + vec2(1.0, 0.0), box, radius) - outside(p - vec2(1.0, 0.0), box, radius),
            outside(p + vec2(0.0, 1.0), box, radius) - outside(p - vec2(0.0, 1.0), box, radius));
        float lean = pow(1.0 + away / band, 2.0);
        vec2 pull = slope / max(length(slope), 0.001) * lean * rp_bend * 46.0 * rp_scale;
        float split = 0.45 * rp_fringe;
        film = behind(vec3(RPG_SOFT_tex((p + pull * (1.0 - split)) / HOOKED_size).r,
            RPG_SOFT_tex((p + pull) / HOOKED_size).g,
            RPG_SOFT_tex((p + pull * (1.0 + split)) / HOOKED_size).b)) * (1.0 + 0.35 * rp_bend * lean);
    } else {
        film = behind(RPG_SOFT_tex(RPG_SOFT_pos).rgb);
    }
    // On the way between blurred and clear glass it is a part of each.
    return mix(under, film, cover * shown * rp_soft);
}

vec4 hook() {
    vec4 pixel = HOOKED_tex(HOOKED_pos);
    // mpv also runs this for screenshots, which have the size of the film. The panel is not in those.
    if (all(lessThan(abs(HOOKED_size - vec2(rp_film_w, rp_film_h)), vec2(0.5))))
        return pixel;
    vec2 p = HOOKED_pos * HOOKED_size;
    pixel.rgb = glass(pixel.rgb, p, vec4(rp_left, rp_top, rp_right, rp_bottom), rp_radius, rp_shadow);
    pixel.rgb = glass(pixel.rgb, p, vec4(rp2_left, rp2_top, rp2_right, rp2_bottom), rp2_radius, rp2_shadow);
    pixel.rgb = glass(pixel.rgb, p, vec4(rp3_left, rp3_top, rp3_right, rp3_bottom), rp3_radius, rp3_shadow);
    pixel.rgb = glass(pixel.rgb, p, vec4(rp4_left, rp4_top, rp4_right, rp4_bottom), rp4_radius, rp4_shadow);
    return pixel;
}
