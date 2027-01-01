#include "Common.h"

// MARK: Glow building blocks

/// Keeps light above a soft threshold. p: threshold 0...1, softness 0...1, from alpha
FX(fxBrightPass) {
    float4 c = src.sample(sClamp, TEXEL);
    float l = p[2] > 0.5 ? c.a : max3(c.r, c.g, c.b);
    float knee = max(p[1] * 0.5, 1e-3), w = smoothstep(p[0] - knee, p[0] + knee, l);
    dst.write(float4(max(toLinear(c.rgb), 0.0) * w, c.a * w), gid);
}

/// One step up the glow pyramid. src = wider level, aux = this level, p: weight of the wider level
FX(fxGlowUp) {
    float2 t = 1 / float2(src.get_width(), src.get_height()), uv = TEXEL;
    // Nine tap tent keeps the enlarged light free of blocks.
    float4 s = src.sample(sClamp, uv) * 4;
    s += (src.sample(sClamp, uv + float2(t.x, 0)) + src.sample(sClamp, uv - float2(t.x, 0)) + src.sample(sClamp, uv + float2(0, t.y)) + src.sample(sClamp, uv - float2(0, t.y))) * 2;
    s += src.sample(sClamp, uv + t) + src.sample(sClamp, uv - t) + src.sample(sClamp, uv + float2(t.x, -t.y)) + src.sample(sClamp, uv + float2(-t.x, t.y));
    dst.write(aux.sample(sClamp, uv) + s / 16 * p[0], gid);
}

/// Final deep glow mix. aux = light, p: exposure, tint rgb a, tint amount, chroma, saturation, glow only, screen
FX(fxDeepGlowMix) {
    float2 uv = TEXEL, d = (uv - 0.5) * p[6] / 100 * 0.06;
    float4 a = src.sample(sClamp, uv);
    float3 g = float3(aux.sample(sClamp, uv - d).r, aux.sample(sClamp, uv).g, aux.sample(sClamp, uv + d).b);
    float l = luma(g);
    g = max(mix(float3(l), g, p[7] / 100), 0.0);
    g = mix(g, l * toLinear(float3(p[1], p[2], p[3])) / max(luma(toLinear(float3(p[1], p[2], p[3]))), 0.05), p[5] / 100) * p[0];
    float3 base = p[8] > 0.5 ? float3(0) : max(toLinear(a.rgb), 0.0);
    float3 r = p[9] > 0.5 ? 1 - (1 - min(base, 1.0)) * exp(-g) : base + g;
    // Light outside the subject still has to be visible over other layers.
    float cover = saturate(max3(g.r, g.g, g.b));
    dst.write(float4(toGamma(r), max(p[8] > 0.5 ? 0.0 : a.a, sqrt(cover))), gid);
}

FX(fxEdgeDetect) {
    float2 uv = TEXEL, t = max(u.scale, 1.0) * p[0] / u.size;
    float3 x = 0, y = 0;
    for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) {
        float4 s = src.sample(sClamp, uv + float2(i, j) * t);
        float3 c = s.rgb;
        x += c * float(i) * (j == 0 ? 2 : 1); y += c * float(j) * (i == 0 ? 2 : 1);
    }
    float3 g = sqrt(x * x + y * y);
    float e = smoothstep(p[1], p[1] + 0.35, max3(g.r, g.g, g.b));
    float4 c = src.sample(sClamp, uv);
    dst.write(float4(toLinear(max(c.rgb, 0.15 * c.a)) * e, e), gid);
}

// aux = light, p: color rgba, use source color, intensity, darken base
FX(fxEdgeGlowMix) {
    float4 a = src.sample(sClamp, TEXEL), g = aux.sample(sClamp, TEXEL);
    float3 light = p[4] > 0.5 ? g.rgb : toLinear(float3(p[0], p[1], p[2])) * g.a;
    float3 r = toLinear(a.rgb) * (1 - p[6] / 100) + light * p[5] / 100 * 3;
    dst.write(float4(toGamma(r), max(a.a, saturate(max3(light.r, light.g, light.b) * p[5] / 40))), gid);
}

// MARK: Lens and film light

// aux = wide blur, p: amount, warmth, threshold
FX(fxHalationMix) {
    float4 a = src.sample(sClamp, TEXEL), b = aux.sample(sClamp, TEXEL);
    // Red light reaches deepest into the film base and comes back widest.
    float3 tint = mix(float3(1, 0.35, 0.12), float3(1, 0.12, 0.02), p[1] / 100);
    float3 base = toLinear(a.rgb), extra = max(b.rgb - base * 0.5, 0.0);
    dst.write(float4(toGamma(base + luma(extra) * tint * p[0] / 100 * 2.5), a.a), gid);
}

// aux = blur, p: amount, highlights, contrast
FX(fxDiffusionMix) {
    float4 a = src.sample(sClamp, TEXEL), b = aux.sample(sClamp, TEXEL);
    float3 x = toLinear(a.rgb), y = toLinear(b.rgb);
    float w = p[0] / 100 * mix(1.0, smoothstep(0.1, 0.9, luma(b.rgb)), p[1] / 100);
    float3 r = max(x, mix(x, y, w)) * (1 - w * 0.25) + y * w * 0.35;
    r = mix(r, x * r * 2, p[2] / 100 * 0.4);
    dst.write(float4(toGamma(r), a.a), gid);
}

// center, length, intensity, threshold, decay, color rgba, shimmer, rays only
FX(fxLightRays) {
    float2 c = pointParam(p, 0, u), at = layerPoint(gid, u), v = c - at;
    float4 base = src.sample(sClamp, TEXEL);
    const int n = 72;
    float reach = p[2] / 100, jitter = interleaved(gid);
    float3 sum = 0;
    float ang = atan2(v.y, v.x);
    float shimmer = mix(1.0, 0.5 + 0.8 * abs(noise3(float3(cos(ang) * 9, sin(ang) * 9, u.time * 0.8))) * 2, p[10] / 100);
    for (int i = 0; i < n; i++) {
        float t = (float(i) + jitter) / float(n);
        float4 s = src.sample(sClamp, rasterUV(at + v * t * reach, u));
        float l = luma(s.rgb);
        sum += toLinear(s.rgb) * smoothstep(p[4] / 100, p[4] / 100 + 0.15, l) * exp(-t * p[5] / 100 * 4);
    }
    float3 rays = sum / float(n) * p[3] / 100 * 5 * toLinear(float3(p[6], p[7], p[8])) * shimmer;
    float3 r = p[11] > 0.5 ? rays : toLinear(base.rgb) + rays;
    float cover = saturate(max3(rays.r, rays.g, rays.b));
    dst.write(float4(toGamma(r), max(p[11] > 0.5 ? 0.0 : base.a, sqrt(cover))), gid);
}

/// Repeated passes at four times the spacing build a long star streak from few samples.
/// p: dx, dy (raster px), pass scale, attenuation, chroma
FX(fxStreakPass) {
    float2 uv = TEXEL, d = float2(p[0], p[1]) * p[2] / u.size;
    float4 sum = 0;
    for (int i = 0; i < 4; i++) {
        float w = pow(p[3], p[2] * float(i));
        float4 s = src.sample(sZero, uv + d * float(i));
        float3 tint = mix(float3(1), saturate(1.2 - abs(float3(0.0, 0.5, 1.0) - float(i) / 3) * 1.4), p[4]);
        sum += float4(s.rgb * tint, s.a) * w;
    }
    dst.write(sum * (1 - pow(p[3], p[2])) / max(1 - pow(p[3], p[2] * 4), 1e-4), gid);
}

FX(fxAddImages) { dst.write(src.sample(sClamp, TEXEL) + aux.sample(sClamp, TEXEL) * p[0], gid); }

// aux = streaks (linear), p: tint rgba, intensity
FX(fxTintedAdd) {
    float4 a = src.sample(sClamp, TEXEL);
    float3 l = aux.sample(sClamp, TEXEL).rgb * toLinear(float3(p[0], p[1], p[2])) * p[4];
    dst.write(float4(toGamma(toLinear(a.rgb) + l), max(a.a, sqrt(saturate(max3(l.r, l.g, l.b))))), gid);
}

// MARK: Lens flare

static float ringShape(float d, float r, float w) { return exp(-pow((d - r) / w, 2.0)); }
static float3 spectrum(float x) { return saturate(float3(1.5 - abs(4 * x - 3), 1.5 - abs(4 * x - 2), 1.5 - abs(4 * x - 1))); }
static float polygonDistance(float2 v, float n, float rot) {
    float a = atan2(v.y, v.x) + rot, seg = 2 * M_PI_F / n;
    return length(v) * cos(fmod(a + 20 * M_PI_F, seg) - seg / 2) / cos(seg / 2);
}

// source, intensity, scale, color rgba, style, ghosts, streak, rays, dirt, flicker, seed, hide when covered
FX(fxLensFlare) {
    float ref = min(u.layerSize.x, u.layerSize.y);
    float2 l = (pointParam(p, 0, u) - u.layerSize / 2) / ref, x = (layerPoint(gid, u) - u.layerSize / 2) / ref, v = x - l;
    float k = p[3] / 100, d = length(v) / k, a = atan2(v.y, v.x);
    float3 tint = toLinear(float3(p[4], p[5], p[6]));
    int style = int(p[8]);
    float seed = p[14];
    // Core and glow with inverse square falloff.
    float3 f = tint * (0.0009 / (d * d + 0.0007)) + tint * exp(-d * 7) * 0.35;
    // Fine rays with uneven lengths.
    float ray = 0;
    for (int i = 0; i < 3; i++) ray += pow(abs(sin(a * (5 + i * 4) + hash1(seed + i) * 6.28 + noise3(float3(a * 3, u.time * 0.3, float(i) + seed)))), 24.0) * exp(-d * (5 + i * 3));
    f += tint * ray * p[11] / 100 * 0.6;
    // Horizontal streak: blue for the anamorphic style.
    float3 streakTint = style == 1 ? float3(0.15, 0.4, 1.0) : tint;
    f += streakTint * exp(-abs(v.y) / k * (style == 1 ? 130 : 90)) * exp(-abs(v.x) / k * (style == 1 ? 1.1 : 3.2)) * p[10] / 100 * 1.4;
    // Ghosts are images of the aperture mirrored through the optical centre.
    float ghosts = p[9] / 100;
    for (int i = 0; i < 9 && ghosts > 0; i++) {
        float h = hash1(seed * 17 + i * 3.1), pos = mix(-1.4, 1.3, (float(i) + h) / 9), size = mix(0.025, 0.16, hash1(seed * 5 + i * 7.7)) * k;
        float2 g = x - l * pos;
        float q = style == 2 ? length(g) : polygonDistance(g, style == 1 ? 6 : 7, 0.4);
        float body = smoothstep(size, size * 0.86, q) * mix(0.25, 1.0, smoothstep(0.0, size, q)) + ringShape(q, size * 0.95, size * 0.05) * 0.8;
        f += spectrum(hash1(seed * 3 + i * 1.9)) * body * 0.07 * ghosts;
    }
    // Rainbow halo.
    float halo = length(x - l * 0.05);
    float band = (halo - 0.42 * k) / (0.05 * k);
    if (style != 2 && abs(band) < 1) f += spectrum(band * 0.5 + 0.5) * (1 - band * band) * 0.09 * ghosts * (0.4 + 0.6 * pow(abs(sin(atan2(x.y, x.x) * 8 + seed)), 2.0));
    // Smudges on the glass light up near the source.
    if (p[12] > 0) {
        float n = saturate(fbm(float3(x * 14, seed), 3) * 1.4) + smoothstep(0.62, 0.7, noise3(float3(x * 26, seed + 9)) * 0.5 + 0.5) * 0.7;
        f += tint * n * exp(-length(v) * 2.4) * p[12] / 100 * 0.35;
    }
    float flick = 1 - p[13] / 100 * (0.5 + 0.5 * noise3(float3(u.time * 11, seed, 3)));
    float open = 1;
    if (p[15] > 0.5) {
        // The flare fades when something dark or opaque passes in front of its source.
        float s = 0;
        for (int i = 0; i < 16; i++) { float an = i * 2.399, r = sqrt((i + 0.5) / 16) * 0.012 * ref; s += luma(src.sample(sClamp, rasterUV(pointParam(p, 0, u) + float2(cos(an), sin(an)) * r, u)).rgb); }
        open = smoothstep(0.35, 0.75, s / 16);
    }
    f *= p[2] / 100 * flick * open;
    float4 b = src.sample(sClamp, TEXEL);
    dst.write(float4(toGamma(toLinear(b.rgb) + f), max(b.a, sqrt(saturate(max3(f.r, f.g, f.b))))), gid);
}

// MARK: Light on the picture

// intensity, speed, scale, color1 rgba, color2 rgba, seed, position
FX(fxLightLeak) {
    float2 uv = layerUV(gid, u);
    float t = u.time * p[1] / 100, z = p[2] / 100;
    float a = fbm(float3(uv / z * 1.1 + float2(t * 0.35, p[11] * 7), t * 0.25), 3), b = fbm(float3(uv.yx / z * 0.8 - t * 0.22, t * 0.2 + p[11]), 3);
    // Light enters from the border and thins out towards the middle.
    float2 e = min(uv, 1 - uv);
    float border = exp(-min(e.x * 1.4, e.y) * mix(9.0, 1.5, p[12] / 100));
    float m1 = saturate(a * 1.6 + 0.35) * border, m2 = saturate(b * 1.8 + 0.2) * border;
    float3 l = toLinear(float3(p[3], p[4], p[5])) * m1 * m1 * 2 + toLinear(float3(p[7], p[8], p[9])) * m2 * m2 * 1.4;
    float4 c = src.sample(sClamp, TEXEL);
    dst.write(float4(toGamma(1 - (1 - min(toLinear(c.rgb), 1.0)) * exp(-l * p[0] / 100 * 2)), c.a), gid);
}

// amount, speed, randomness, color shift, seed
FX(fxFlicker) {
    float t = u.time * p[1];
    float n = noise3(float3(t, p[4] * 3.3, 0)) * 1.4, r = hash1(u.frame + p[4] * 977) * 2 - 1;
    float e = mix(n, r, p[2] / 100) * p[0] / 100;
    float3 shift = 1 + float3(noise3(float3(t, 1, p[4])), noise3(float3(t, 2, p[4])), noise3(float3(t, 3, p[4]))) * p[3] / 100 * 0.6;
    float4 c = src.sample(sClamp, TEXEL);
    dst.write(float4(toGamma(toLinear(c.rgb) * exp2(e * 1.6) * shift), c.a), gid);
}

// rate per second, duty, color rgba, opacity, mode (0 color, 1 invert, 2 hide), random, seed
FX(fxStrobe) {
    float4 c = src.sample(sClamp, TEXEL);
    float phase = u.time * p[0], cell = floor(phase);
    bool on = fract(phase) < p[1] / 100 && hash1(cell + p[9] * 131) >= p[8] / 100;
    if (on) {
        int mode = int(p[7]);
        float4 f = mode == 0 ? float4(float3(p[2], p[3], p[4]) * c.a, c.a) : mode == 1 ? float4(c.a - c.rgb, c.a) : float4(0);
        c = mix(c, f, p[6] / 100);
    }
    dst.write(c, gid);
}

// threshold, density, size, brightness, color rgba, twinkle, points, seed
FX(fxSparkle) {
    float cell = max(p[2] * 0.9, 4.0);
    float2 at = layerPoint(gid, u), id = floor(at / cell);
    float4 base = src.sample(sClamp, TEXEL);
    float3 sum = 0;
    for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++) {
        float2 c = id + float2(x, y), h = hash22(c + p[10] * 31), q = (c + h) * cell;
        if (hash2(c + 77 + p[10]) > p[1] / 100) continue;
        float3 s = src.sample(sClamp, rasterUV(q, u)).rgb;
        float lit = smoothstep(p[0] / 100, p[0] / 100 + 0.12, luma(s));
        if (lit <= 0) continue;
        float tw = mix(1.0, pow(0.5 + 0.5 * sin(u.time * (3 + 6 * h.x) + h.y * 6.28), 3.0), p[8] / 100), size = p[2] * (0.4 + 0.9 * h.y) * tw + 0.01;
        float2 v = (at - q) / size;
        float d = length(v), star = 0, arms = max(2.0, p[9] / 2);
        for (int a = 0; a < int(arms); a++) { float2 r = rotate2(v, M_PI_F * float(a) / arms); star += exp(-abs(r.y) * 28) * exp(-abs(r.x) * 3.2); }
        sum += (star * 1.2 + exp(-d * d * 60) * 2) * lit * tw * mix(float3(1), toLinear(s) * 2, 0.35);
    }
    sum *= toLinear(float3(p[4], p[5], p[6])) * p[3] / 100 * 2;
    dst.write(float4(toGamma(toLinear(base.rgb) + sum), max(base.a, sqrt(saturate(max3(sum.r, sum.g, sum.b))))), gid);
}

// position, target, cone, feather, intensity, ambient, color rgba, height
FX(fxSpotlight) {
    float ref = max(u.layerSize.x, u.layerSize.y);
    float3 l = float3(pointParam(p, 0, u) / ref, p[12] / 100), t = float3(pointParam(p, 2, u) / ref, 0), x = float3(layerPoint(gid, u) / ref, 0);
    float3 axis = normalize(t - l), d = x - l;
    float dist = length(d), c = dot(d / dist, axis), outer = cos(deg(p[4] / 2)), inner = cos(deg(p[4] / 2 * (1 - p[5] / 100)));
    float w = smoothstep(outer, max(inner, outer + 1e-4), c) * pow(length(t - l) / dist, 2.0) * saturate(-(d / dist).z * 1.6);
    float4 s = src.sample(sClamp, TEXEL);
    float3 light = p[7] / 100 + toLinear(float3(p[8], p[9], p[10])) * w * p[6] / 100;
    dst.write(float4(toGamma(toLinear(s.rgb) * light), s.a), gid);
}

// aux = blurred alpha, p: angle, width px, intensity, color rgba, wrap
FX(fxRimLight) {
    float2 uv = TEXEL, d = float2(cos(deg(p[0])), sin(deg(p[0]))) * p[1] * u.scale / u.size;
    float4 c = src.sample(sClamp, uv);
    // Alpha missing towards the light means this pixel is on the lit edge.
    float rim = saturate(c.a - aux.sample(sZero, uv + d).a), all = saturate(c.a - aux.sample(sZero, uv).a) * 2;
    float w = smooth01(mix(rim, max(rim, all), p[7] / 100)) * p[2] / 100 * 2;
    dst.write(float4(toGamma(toLinear(c.rgb) + toLinear(float3(p[3], p[4], p[5])) * w * c.a), c.a), gid);
}

// aux = blurred alpha, p: color rgba, opacity, spread, inside
FX(fxAlphaGlow) {
    float4 c = src.sample(sClamp, TEXEL);
    float b = aux.sample(sZero, TEXEL).a, k = 1 - p[5] / 100 * 0.95;
    float3 tint = float3(p[0], p[1], p[2]);
    if (p[6] > 0.5) {
        float w = saturate((1 - b) / k) * p[4] / 100;
        dst.write(float4(toGamma(mix(toLinear(unpremul(c).rgb), toLinear(tint), w)) * c.a, c.a), gid);
    } else {
        float w = saturate(b / k) * p[4] / 100;
        dst.write(c + float4(tint, 1) * w * (1 - c.a), gid);
    }
}

// position (completion %), angle, width px, intensity, softness, color rgba, edges, repeat
FX(fxLightSweep) {
    float2 at = layerPoint(gid, u), dir = float2(cos(deg(p[1])), sin(deg(p[1])));
    float span = dot(abs(dir), u.layerSize) + p[2] * 2, along = dot(at - u.layerSize / 2, dir) + span / 2;
    float where = p[0] / 100 * span;
    float d = abs(along - where) / max(p[2] / 2, 0.5);
    float band = mix(step(d, 1.0), exp(-d * d * 2.2), p[4] / 100);
    float4 c = src.sample(sClamp, TEXEL);
    float2 t = 1.5 * max(u.scale, 1.0) / u.size;
    // Edges facing the light catch extra brightness, which gives flat text some relief.
    float relief = src.sample(sZero, TEXEL + dir * t).a - src.sample(sZero, TEXEL - dir * t).a + luma(src.sample(sClamp, TEXEL + dir * t).rgb) - luma(src.sample(sClamp, TEXEL - dir * t).rgb);
    float3 l = toLinear(float3(p[5], p[6], p[7])) * band * p[3] / 100 * (1 + abs(relief) * p[9] / 100 * 6);
    dst.write(float4(toGamma(toLinear(c.rgb) + l * c.a), c.a), gid);
}

// intensity, scale px, speed, sharpness, color rgba, refraction px
FX(fxCaustics) {
    float2 x = layerPoint(gid, u) / max(p[1], 1.0);
    float t = u.time * p[2] / 100;
    float2 q = x * 6.2831853, i = q; float c = 1;
    for (int n = 0; n < 5; n++) {
        float s = t * (1 - 3.5 / float(n + 1)) * 2;
        i = q + float2(cos(s - i.x) + sin(s + i.y), sin(s - i.y) + cos(s + i.x));
        // Folds of the surface focus light where both waves are steep.
        float a = sin(i.x + s), b = cos(i.y + s);
        c += abs(a * b) / (1.25 * sqrt(a * a + b * b) + 1e-5);
    }
    c = pow(saturate(1.17 - pow(c / 5, 1.4)), mix(3.0, 14.0, p[3] / 100));
    float2 bend = float2(noise3(float3(x * 3, t)), noise3(float3(x * 3 + 40, t))) * p[8] * u.scale / u.size;
    float4 s = src.sample(sClamp, TEXEL + bend);
    float3 l = saturate(c) * toLinear(float3(p[4], p[5], p[6])) * p[0] / 100 * 2;
    dst.write(float4(toGamma(toLinear(s.rgb) * (1 + l * 1.5) + l * 0.12 * s.a), s.a), gid);
}

// aux = blurred alpha (distance-like), p: color rgba, core px, glow, distortion px, detail, speed, intensity, keep source
FX(fxAura) {
    float2 at = layerPoint(gid, u);
    float t = u.time * p[8] / 100;
    float2 w = float2(fbm(float3(at / p[7], t), 3), fbm(float3(at / p[7] + 37, t + 5), 3)) * p[6];
    float a = aux.sample(sZero, rasterUV(at + w, u)).a;
    // The outline sits where the blurred matte crosses one half.
    float2 e = 2 / u.size;
    float2 grad = float2(aux.sample(sZero, rasterUV(at + w, u) + float2(e.x, 0)).a - aux.sample(sZero, rasterUV(at + w, u) - float2(e.x, 0)).a,
                         aux.sample(sZero, rasterUV(at + w, u) + float2(0, e.y)).a - aux.sample(sZero, rasterUV(at + w, u) - float2(0, e.y)).a) / 4;
    float dist = abs(a - 0.5) / max(length(grad), 2e-4) / u.scale;
    float valid = smoothstep(0.02, 0.12, a) * smoothstep(0.98, 0.88, a);
    float core = exp(-dist * dist / max(p[4] * p[4], 0.2)), halo = p[4] / (dist + p[4]) * p[5] / 100;
    float3 tint = toLinear(float3(p[0], p[1], p[2]));
    float3 l = (core * mix(tint, float3(1), 0.75) * 1.6 + halo * halo * tint * 1.5) * valid * p[9] / 100;
    float4 c = src.sample(sClamp, TEXEL) * (p[10] > 0.5 ? 1 : 0);
    dst.write(float4(toGamma(toLinear(c.rgb) + l), max(c.a, sqrt(saturate(max3(l.r, l.g, l.b))))), gid);
}
