#include "Common.h"

static float4 edgeSample(texture2d<float, access::sample> t, float2 uv, int mode) {
    if (mode == 1) return t.sample(sMirror, uv);
    if (mode == 2) return t.sample(sClamp, uv);
    if (mode == 3) return t.sample(sWrap, uv);
    float2 size = float2(t.get_width(), t.get_height()), d = min(uv, 1 - uv) * size;
    return t.sample(sClamp, uv) * saturate(d.x + 0.5) * saturate(d.y + 0.5);
}

/// p: count, edges, then for each sample a 3x3 map from output to input and an opacity
FX(fxMotionSamples) {
    int n = int(p[0]); float2 at = layerPoint(gid, u); float4 sum = 0;
    for (int i = 0; i < n; i++) {
        constant float *m = p + 2 + i * 10;
        float3 q = float3(m[0], m[1], m[2]) * at.x + float3(m[3], m[4], m[5]) * at.y + float3(m[6], m[7], m[8]);
        if (q.z > 1e-5) sum += edgeSample(src, rasterUV(q.xy / q.z, u), int(p[1])) * m[9];
    }
    dst.write(sum / float(n), gid);
}

// light stops, split
FX(fxTwitchFinish) {
    float2 uv = TEXEL, d = float2(p[1], 0); float4 c = src.sample(sClamp, uv);
    c.r = src.sample(sClamp, uv + d).r; c.b = src.sample(sClamp, uv - d).b;
    dst.write(float4(toGamma(toLinear(c.rgb) * exp2(p[0])), c.a), gid);
}

#define DONE saturate(abs(p[0]) / 100)
#define AT layerPoint(gid, u)
#define CUT(keep) dst.write(src.sample(sClamp, TEXEL) * saturate(keep), gid)

// completion, angle, feather
FX(fxLinearWipe) {
    float2 d = float2(cos(deg(p[1])), sin(deg(p[1]))); float span = dot(abs(d), u.layerSize), x = dot(AT - u.layerSize / 2, d) / span + 0.5, f = max(p[2] / 100, 1 / (span * u.scale));
    CUT((x - DONE * (1 + f) + f) / f);
}

// completion, start, feather, center, clockwise, blades
FX(fxRadialWipe) {
    float2 v = AT - pointParam(p, 3, u); float n = max(p[6], 1.0), a = fract((atan2(v.x, -v.y) - deg(p[1])) / 6.2831853 * n + n * 2); if (p[5] < 0.5) a = 1 - a;
    float f = max(p[2] / 100, 1 / (length(v) * u.scale * 6.28 / n + 1)); CUT((a - DONE * (1 + f) + f) / f);
}

// completion, shape, feather, center, rotation, invert
FX(fxIrisWipe) {
    float2 v = rotate2(AT - pointParam(p, 3, u), -deg(p[5])) / (length(u.layerSize) / 2); int s = int(p[1]); float d;
    if (s == 0) d = length(v); else if (s == 1) d = max(abs(v.x), abs(v.y)) * 1.2; else if (s == 2) d = (abs(v.x) + abs(v.y)) * 0.95;
    else if (s == 3) { float a = atan2(v.x, -v.y), k = 0.62 + 0.38 * pow(abs(cos(a * 2.5)), 1.4); d = length(v) / k * 0.62; }
    else { float2 q = float2(abs(v.x), -v.y + 0.12) * 1.25; float a = atan2(q.x, q.y) / M_PI_F, r = (13 * a - 22 * a * a + 10 * a * a * a) / (6 - 5 * a); d = length(q) / max(r, 0.05) * 0.42; }
    float e = p[6] > 0.5 ? DONE : 1 - DONE, f = max(p[2] / 100, 1.5 / (length(u.layerSize) / 2 * u.scale)), r = e * (1.25 + f);
    float inside = saturate((r - d) / f); CUT(p[6] > 0.5 ? 1 - inside : inside);
}

// completion, width px, angle, feather
FX(fxBlinds) {
    float2 d = float2(cos(deg(p[2])), sin(deg(p[2]))); float w = max(p[1], 2.0), x = fract(dot(AT, d) / w), f = max(p[3] / 100, 1 / (w * u.scale)); CUT((x - DONE * (1 + f) + f) / f);
}

// completion, size px, softness, seed, order (0 random, 1 left to right, 2 from centre, 3 checker)
FX(fxBlockDissolve) {
    float2 c = floor(AT / max(p[1], 1.0)), g = (c + 0.5) * p[1] / u.layerSize; int m = int(p[4]); float r = hash2(c + p[3] * 71), x;
    x = m == 0 ? r : m == 1 ? mix(g.x, r, 0.3) : m == 2 ? mix(saturate(length(g - 0.5) * 1.42), r, 0.25) : fmod(abs(c.x + c.y), 2.0) * 0.5 + r * 0.08; float f = max(p[2] / 100, 0.002);
    CUT((x - DONE * (1 + f) + f) / f);
}

// aux = map, completion, softness, invert
FX(fxGradientWipe) { float x = luma(aux.sample(sClamp, TEXEL).rgb); if (p[2] > 0.5) x = 1 - x; float f = max(p[1] / 100, 0.004); CUT((x - DONE * (1 + f) + f) / f); }

// completion, brightness, color rgba, bloom
FX(fxFlash) {
    float4 c = src.sample(sClamp, TEXEL); float d = DONE, k = smooth01(d * 1.15); float3 l = toLinear(c.rgb), b = toLinear(aux.sample(sClamp, TEXEL).rgb);
    l = mix(l, b, k * p[6] / 100) * exp2(k * p[1] / 100 * 5); l = mix(l, toLinear(float3(p[2], p[3], p[4])) * c.a * (1 + k), smoothstep(0.25, 1.0, d)); dst.write(float4(toGamma(l), c.a), gid);
}

// completion, scale px, seed, warmth, cut through
FX(fxFilmBurn) {
    float2 at = AT, uv = layerUV(gid, u); float d = DONE, t = u.time * 0.8, n = fbm(float3(at / p[1], t + p[2] * 9), 4) * 0.5 + 0.5, edge = (0.5 - abs(uv.x - 0.5)) * 0.7; float x = n * 0.8 + edge;
    float heat = saturate((d * 1.9 - x) * 1.6), gone = saturate((d * 1.9 - x - 0.62) * 5); float4 c = src.sample(sClamp, TEXEL + (n - 0.5) * heat * 0.05);
    float3 fire = float3(1.6, 0.62, 0.14) * heat * (1 + p[3] / 100) + float3(1.2, 1.0, 0.7) * pow(heat, 4.0) * 2; float3 l = toLinear(c.rgb) * (1 - heat * 0.6) + fire * c.a;
    dst.write(float4(toGamma(l), c.a) * (p[4] > 0.5 ? 1 - gone : 1), gid);
}

// completion, amount px, scale px, seed, luma influence
FX(fxDisplaceDissolve) {
    float d = DONE; float2 at = AT; float l = luma(src.sample(sClamp, TEXEL).rgb); float2 n = float2(fbm(float3(at / p[2], p[3] * 5), 3), fbm(float3(at / p[2] + 40, p[3] * 5), 3)); n = mix(n, float2(cos(l * 6.28), sin(l * 6.28)), p[4] / 100);
    float4 c = src.sample(sMirror, rasterUV(at + n * p[1] * d * d, u)); dst.write(c * (1 - smoothstep(0.35, 1.0, d + (l - 0.5) * 0.3 * d)), gid);
}

// completion, block px, strength, seed, color split
FX(fxGlitchCut) {
    float d = DONE, k = p[2] / 100; float2 at = AT; float tick = floor(u.frame / 2) + p[3] * 53; float2 b = floor(at / float2(p[1] * 3.2, p[1])); float r = hash3(float3(b, tick)), row = hash3(float3(floor(at.y / (p[1] * 0.6)), 3, tick));
    float2 o = float2((row < d * 0.8 ? hash3(float3(floor(at.y / (p[1] * 0.6)), 9, tick)) - 0.5 : 0) * u.layerSize.x * 0.35 + (r < d * 0.5 ? (hash3(float3(b, tick + 5)) - 0.5) * p[1] * 6 : 0), 0) * k * smooth01(d * 1.6); float s = p[4] / 100 * d * u.layerSize.x * 0.035;
    float4 c = src.sample(sMirror, rasterUV(at + o, u)); c.r = src.sample(sMirror, rasterUV(at + o + float2(s, 0), u)).r; c.b = src.sample(sMirror, rasterUV(at + o - float2(s, 0), u)).b;
    dst.write(hash3(float3(b, tick + 21)) < smoothstep(0.45, 1.0, d) ? float4(0) : c, gid);
}

// completion, angle, radius px, back opacity, shadow
FX(fxPageCurl) {
    float2 dir = float2(cos(deg(p[1])), sin(deg(p[1]))), at = AT; float R = max(p[2], 4.0), span = dot(abs(dir), u.layerSize) + R * 3.2, x = dot(at - u.layerSize / 2, dir), fold = span / 2 - DONE * span + 0.0; float d = x - fold;
    float4 o = 0;
    // The sheet rolls around a cylinder that travels against the peel direction.
    if (d <= 0) { o = edgeSample(src, rasterUV(at, u), 0); float sh = exp(d / (R * 0.8)) * p[4] / 100; o.rgb *= 1 - sh * 0.55 * step(1e-3, DONE); }
    if (d < R) {
        float a = d > -R ? asin(clamp(d / R, -1.0, 1.0)) : 0, back = (M_PI_F - a) * R; if (d < 0) back = M_PI_F * R - d;
        if (d > 0) { float4 f = edgeSample(src, rasterUV(at + dir * (a * R - d), u), 0); f.rgb *= mix(1.0, cos(a), 0.7); o = f; }
        float4 b = edgeSample(src, rasterUV(at + dir * (back - d), u), 0); float shade = d > 0 ? 0.55 + 0.45 * cos(a) : 1.0; b.rgb = mix(b.rgb, float3(0.93) * b.a, p[3] / 100) * shade; o = over(b, o);
    }
    dst.write(o, gid);
}

// completion, pieces, spread, spin, gravity, seed, origin
FX(fxShatter) {
    float d = DONE; float2 at = AT, o = pointParam(p, 6, u); float size = max(u.layerSize.x, u.layerSize.y) / max(p[1], 2.0); float4 out = 0;
    if (d <= 0) { dst.write(src.sample(sClamp, TEXEL), gid); return; }
    // Two rounds of searching find the shard covering this pixel after every shard has moved and turned.
    float t = d * d, reach = p[2] / 100 * u.layerSize.x * 0.6; float2 guess = at; float best = -1;
    for (int pass = 0; pass < 3; pass++) {
        float2 cell = floor(guess / size); bool hit = false;
        for (int y = -2; y <= 2 && !hit; y++) for (int x = -2; x <= 2 && !hit; x++) {
            float2 id = cell + float2(x, y), h = hash22(id + p[5] * 37), seed = (id + 0.15 + h * 0.7) * size, away = seed - o; float r = hash2(id + 7), len = length(away) / length(u.layerSize), late = saturate((d * 1.5 - len * 0.5) / 1.0); late *= late;
            float2 shift = normalize(away + 1e-3) * reach * late * (0.4 + r) + float2(0, late * p[4] / 100 * u.layerSize.y * 1.2 * (0.5 + r)); float ang = (h.x - 0.5) * deg(p[3]) * late * 2; float2 local = rotate2(at - seed - shift, -ang) + seed;
            // A pixel belongs to the shard whose centre is nearest in the unbroken picture.
            float near = 1e9; float2 who = 0; float2 lc = floor(local / size);
            for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) { float2 q = lc + float2(i, j), s2 = (q + 0.15 + hash22(q + p[5] * 37) * 0.7) * size; float dd = distance_squared(local, s2); if (dd < near) { near = dd; who = q; } }
            if (all(who == id) && r > best) { float4 c = edgeSample(src, rasterUV(local, u), 0); c.rgb *= 1 + sin(ang * 3) * 0.3; if (c.a > 0) { out = c; best = r; hit = pass == 2; guess = local; } }
        }
        guess = mix(at, o + (at - o) / (1 + p[2] / 100 * t), float(pass + 1) / 2);
    }
    dst.write(out * (1 - smoothstep(0.85, 1.0, d)), gid);
}

// completion, turns, zoom, center
FX(fxSwirlOut) { float d = DONE; float2 c = pointParam(p, 3, u), v = AT - c; float r = length(v) / (length(u.layerSize) / 2); v = rotate2(v, p[1] * 6.2831853 * d * d * (1 - saturate(r)) ) / max(1 - d * p[2] / 100 * 0.95, 0.02); dst.write(edgeSample(src, rasterUV(c + v, u), 0) * (1 - smoothstep(0.7, 1.0, d)), gid); }

// completion, scale px, softness, seed, edge darkness, origin
FX(fxInkBleed) {
    float2 at = AT; float n = fbm(float3(at / p[1], p[3] * 3), 5) * 0.5 + 0.5, r = length(at - pointParam(p, 5, u)) / length(max(float2(p[5], p[6]), 1 - float2(p[5], p[6])) * u.layerSize), x = saturate(r * 0.6 + n * 0.4), f = max(p[2] / 100 * 0.4, 0.01), e = DONE * (1 + f) - f; float k = saturate((x - e) / f); float4 c = src.sample(sClamp, TEXEL);
    c.rgb *= 1 - exp(-pow((x - e) / (f + 0.03), 2.0)) * p[4] / 100 * 0.8 * step(0.001, DONE); dst.write(c * k, gid);
}

// completion, largest px, fade
FX(fxPixelateOut) { float d = DONE, s = max(p[1] * d * d, 1 / u.scale); float2 at = (floor((AT - u.layerSize / 2) / s) + 0.5) * s + u.layerSize / 2; float4 c = d > 0 ? src.sample(sClamp, rasterUV(clamp(at, 0.0, u.layerSize - 1), u)) : src.sample(sClamp, TEXEL); dst.write(c * (p[2] > 0.5 ? 1 - smoothstep(0.6, 1.0, d) : 1), gid); }

// completion, color rgba
FX(fxDip) { float4 c = src.sample(sClamp, TEXEL); dst.write(float4(toGamma(mix(toLinear(c.rgb), toLinear(float3(p[1], p[2], p[3])) * c.a, smooth01(DONE))), c.a), gid); }

// completion, amplitude px, waves, speed, center
FX(fxRippleDissolve) { float d = DONE; float2 c = pointParam(p, 4, u), v = AT - c; float r = length(v) / length(u.layerSize); float w = sin(r * p[2] * 6.2831853 - d * p[3] * 6.2831853) * p[1] * sin(d * M_PI_F / 2) * (1 - r * 0.5); float4 s = src.sample(sMirror, rasterUV(AT + normalize(v + 1e-3) * w, u)); dst.write(s * (1 - smooth01(d * 1.3 - 0.3 * (1 - r))), gid); }

// aux = blurred, completion, brightness
FX(fxBlurDissolve) { float d = DONE; float4 c = mix(src.sample(sClamp, TEXEL), aux.sample(sClamp, TEXEL), smoothstep(0.0, 0.15, d)); c.rgb = toGamma(toLinear(c.rgb) * exp2(d * p[2] / 100 * 2)); dst.write(c * (1 - smoothstep(0.45, 1.0, d)), gid); }

// completion, slices, angle, stagger, seed
FX(fxSliceSlide) { float2 d = float2(cos(deg(p[2])), sin(deg(p[2]))), n = float2(-d.y, d.x), at = AT; float h = dot(abs(n), u.layerSize) / max(p[1], 1.0), k = floor(dot(at, n) / h), r = hash1(k + p[4] * 77), e = saturate(DONE * (1 + p[3] / 100) - r * p[3] / 100); e = e * e * (3 - 2 * e); dst.write(edgeSample(src, rasterUV(at - d * e * dot(abs(d), u.layerSize) * (fmod(abs(k), 2.0) < 0.5 ? 1 : -1) * 1.05, u), 0), gid); }

// completion, columns, stagger, axis, seed
FX(fxTileFlip) {
    float s = u.layerSize.x / max(p[1], 1.0); float2 at = AT, id = floor(at / s), c = (id + 0.5) * s, v = (at - c) / (s / 2); float order = p[3] > 1.5 ? hash2(id + p[4] * 19) : (p[3] > 0.5 ? id.y * s / u.layerSize.y : id.x * s / u.layerSize.x); float e = saturate(DONE * (1 + p[2] / 100) - order * p[2] / 100), a = e * M_PI_F / 2; float k = cos(a);
    if (k < 0.01) { dst.write(float4(0), gid); return; }
    float persp = 1 + v.x * sin(a) * 0.35; v.x /= k * persp; v.y /= mix(1.0, persp, 0.5); if (abs(v.x) > 1 || abs(v.y) > 1) { dst.write(float4(0), gid); return; } float4 o = src.sample(sClamp, rasterUV(c + v * s / 2, u)); o.rgb *= mix(1.0, k, 0.7); dst.write(o, gid);
}

// completion, scale px, burn width, seed, color rgba
FX(fxPaperBurn) {
    float2 at = AT; float n = fbm(float3(at / p[1], p[3] * 7), 5) * 0.5 + 0.5, x = mix(n, layerUV(gid, u).y, 0.35), w = p[2] / 100 * 0.12 + 0.01, e = DONE * (1.15 + w * 2) - w; float d = x - e; float4 c = src.sample(sClamp, TEXEL); if (d < 0) { dst.write(float4(0), gid); return; }
    float char_ = smoothstep(w * 2.2, w * 0.4, d) * step(0.001, DONE), ember = exp(-d / w * 5) * (0.7 + 0.6 * noise3(float3(at / 9, u.time * 5))) * step(0.001, DONE); float3 l = toLinear(c.rgb) * (1 - char_ * 0.95) + toLinear(float3(p[4], p[5], p[6])) * ember * 4 * c.a; dst.write(float4(toGamma(l), c.a), gid);
}

// completion (signed), warp, zoom, center, split
FX(fxLensPunch) {
    float d = p[0] / 100, k = abs(d); float2 c = pointParam(p, 3, u), v = (AT - c) / (length(u.layerSize) / 2); float r2 = dot(v, v); float3 o = 0; float a = 0;
    for (int i = 0; i < 3; i++) { float s = p[1] / 100 * k * (1 + (float(i) - 1) * p[5] / 100 * 0.25); float2 q = v * (1 + s * r2 * 2.2) * exp(-d * p[2] / 100 * 1.6); float4 x = src.sample(sMirror, rasterUV(c + q * length(u.layerSize) / 2, u)); o[i] = x[i]; a = max(a, x.a); } dst.write(float4(o, a), gid);
}

// completion, scale px, softness, seed, detail
FX(fxNoiseDissolve) { float n = fbm(float3(AT / p[1], p[3] * 11), int(p[4])) * 0.62 + 0.5, f = max(p[2] / 100, 0.01); CUT((saturate(n) - DONE * (1 + f) + f) / f); }

// completion, stripes, angle, stretch
FX(fxStretchOut) { float d = p[0] / 100, k = abs(d); float2 n = float2(cos(deg(p[1])), sin(deg(p[1]))), at = AT - u.layerSize / 2; float half_ = dot(abs(n), u.layerSize) / 2, x = dot(at, n) / half_ * sign(d); float y = 1 - pow(saturate((1 - x) / 2), 1 + k * p[2] / 100 * 6) * 2; float q = mix(x, y, smooth01(k)) * sign(d); dst.write(src.sample(sMirror, rasterUV(at + n * (q - dot(at, n) / half_) * half_ + u.layerSize / 2, u)) , gid); }
