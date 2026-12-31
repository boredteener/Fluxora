#include "Common.h"

// MARK: Building blocks

// p: sigma, dx, dy, clamp
FX(fxGaussian) {
    float sigma = max(p[0], 0.01);
    float2 step = float2(p[1], p[2]) / u.size, uv = TEXEL;
    int r = min(int(ceil(sigma * 3)), 32);
    float4 sum = src.sample(sClamp, uv);
    float total = 1;
    // Pairs of texels are read with one filtered sample placed at their weighted centre.
    for (int i = 1; i <= r; i += 2) {
        float w0 = exp(-0.5 * i * i / (sigma * sigma)), w1 = exp(-0.5 * (i + 1) * (i + 1) / (sigma * sigma));
        float w = w0 + w1, o = i + w1 / max(w, 1e-9);
        if (p[3] > 0.5) sum += (src.sample(sClamp, uv + step * o) + src.sample(sClamp, uv - step * o)) * w;
        else sum += (src.sample(sZero, uv + step * o) + src.sample(sZero, uv - step * o)) * w;
        total += 2 * w;
    }
    dst.write(sum / total, gid);
}

/// Smooth bicubic enlargement, so blurs computed on reduced copies show no blocks.
FX(fxUpscale) {
    float2 size = float2(src.get_width(), src.get_height()), x = TEXEL * size - 0.5, i = floor(x), f = x - i;
    float2 w0 = (1 - f) * (1 - f) * (1 - f) / 6, w1 = (4 - 6 * f * f + 3 * f * f * f) / 6, w3 = f * f * f / 6, w2 = 1 - w0 - w1 - w3;
    float2 g0 = w0 + w1, g1 = w2 + w3, h0 = (i - 0.5 + w1 / g0) / size, h1 = (i + 1.5 + w3 / g1) / size;
    dst.write(g0.y * (g0.x * src.sample(sClamp, h0) + g1.x * src.sample(sClamp, float2(h1.x, h0.y)))
            + g1.y * (g0.x * src.sample(sClamp, float2(h0.x, h1.y)) + g1.x * src.sample(sClamp, h1)), gid);
}

FX(fxMix) { dst.write(mix(src.sample(sClamp, TEXEL), aux.sample(sClamp, TEXEL), p[0]), gid); }

// p: amount, mode, linear
FX(fxCombineLight) {
    float4 a = src.sample(sClamp, TEXEL), b = aux.sample(sClamp, TEXEL) * p[0];
    int mode = int(p[1]);
    if (mode == 2) { dst.write(b, gid); return; }
    float3 x = p[2] > 0.5 ? toLinear(a.rgb) : a.rgb, l = max(b.rgb, 0.0);
    float3 r = mode == 1 ? 1 - (1 - min(x, 1.0)) * exp(-l) : x + l;
    if (p[2] > 0.5) r = toGamma(r);
    dst.write(float4(r, max(a.a, sqrt(saturate(max3(l.r, l.g, l.b))))), gid);
}

// MARK: Blurs

// p: radius px, dx, dy, clamp  (one box pass; repeated passes approach a smooth falloff)
FX(fxBoxPass) {
    float r = p[0];
    float2 step = float2(p[1], p[2]) / u.size, uv = TEXEL;
    int n = min(int(r), 160);
    float4 sum = src.sample(sClamp, uv);
    float stride = max(1.0, r / 40.0), total = 1;
    for (float i = 1; i <= float(n); i += stride) {
        float4 s = p[3] > 0.5 ? src.sample(sClamp, uv + step * i) + src.sample(sClamp, uv - step * i)
                              : src.sample(sZero, uv + step * i) + src.sample(sZero, uv - step * i);
        sum += s; total += 2;
    }
    float f = fract(r);
    sum += (src.sample(sClamp, uv + step * (n + 1)) + src.sample(sClamp, uv - step * (n + 1))) * f / stride;
    dst.write(sum / (total + 2 * f / stride), gid);
}

// length px, angle, symmetric, falloff
FX(fxDirectionalBlur) {
    float len = p[0] * u.scale;
    float2 dir = float2(cos(deg(p[1])), sin(deg(p[1]))) * len / u.size, uv = TEXEL;
    int n = clamp(int(len), 2, 64);
    float jitter = interleaved(gid) - 0.5;
    float4 sum = 0; float total = 0;
    for (int i = 0; i < n; i++) {
        float t = (float(i) + 0.5 + jitter) / float(n);
        float w = 1 - p[3] / 100 * (p[2] > 0.5 ? abs(t * 2 - 1) : t);
        sum += src.sample(sClamp, uv + dir * (p[2] > 0.5 ? t - 0.5 : -t)) * w; total += w;
    }
    dst.write(sum / max(total, 1e-4), gid);
}

// angle, center, falloff
FX(fxSpinBlur) {
    float2 c = pointParam(p, 1, u), v = layerPoint(gid, u) - c;
    float arc = deg(p[0]);
    if (p[3] > 0) arc *= smooth01(length(v) / (length(u.layerSize) * 0.5) / (p[3] / 100));
    int n = clamp(int(abs(arc) * length(v) * u.scale), 2, 64);
    float jitter = interleaved(gid) - 0.5;
    float4 sum = 0;
    for (int i = 0; i < n; i++) sum += src.sample(sClamp, rasterUV(c + rotate2(v, arc * ((float(i) + 0.5 + jitter) / float(n) - 0.5)), u));
    dst.write(sum / float(n), gid);
}

// amount, center, direction (0 both, 1 out, 2 in), protect radius
FX(fxZoomBlur) {
    float2 c = pointParam(p, 1, u), v = layerPoint(gid, u) - c;
    float a = p[0] / 100 * smooth01((length(v) - p[4]) / max(p[4], 1.0) + (p[4] <= 0 ? 1.0 : 0.0));
    int n = clamp(int(a * length(v) * u.scale), 2, 72);
    float jitter = interleaved(gid) - 0.5;
    float4 sum = 0;
    for (int i = 0; i < n; i++) {
        float t = (float(i) + 0.5 + jitter) / float(n);
        float k = int(p[3]) == 0 ? t - 0.5 : (int(p[3]) == 1 ? -t : t);
        // Even steps in log scale match a camera moving at constant zoom speed.
        sum += src.sample(sClamp, rasterUV(c + v * exp(k * a), u));
    }
    dst.write(sum / float(n), gid);
}

// amount, twist, center
FX(fxSpiralBlur) {
    float2 c = pointParam(p, 2, u), v = layerPoint(gid, u) - c;
    float a = p[0] / 100, tw = deg(p[1]);
    float jitter = interleaved(gid) - 0.5;
    float4 sum = 0;
    const int n = 48;
    for (int i = 0; i < n; i++) {
        float t = (float(i) + 0.5 + jitter) / float(n);
        sum += src.sample(sClamp, rasterUV(c + rotate2(v * exp(-a * t), tw * t), u));
    }
    dst.write(sum / float(n), gid);
}

// length px, angle, decay, threshold: light smears one way and fades, like a slow shutter dragging highlights
FX(fxDragBlur) {
    float len = p[0] * u.scale;
    float2 dir = float2(cos(deg(p[1])), sin(deg(p[1]))) * len / u.size, uv = TEXEL;
    float4 base = src.sample(sClamp, uv);
    float3 best = toLinear(base.rgb);
    float alpha = base.a, jitter = interleaved(gid);
    const int n = 48;
    for (int i = 1; i <= n; i++) {
        float t = (float(i) - jitter) / float(n);
        float4 s = src.sample(sClamp, uv - dir * t);
        float w = exp(-t * p[2] / 100 * 6) * smoothstep(p[3] / 100, p[3] / 100 + 0.15, luma(s.rgb));
        best = max(best, toLinear(s.rgb) * w);
        alpha = max(alpha, s.a * w);
    }
    dst.write(float4(toGamma(best), alpha), gid);
}

// p: radius px, blades, rotation, highlight, threshold, roundness
FX(fxLensBlur) {
    float r = p[0];
    float2 uv = TEXEL;
    if (r < 0.5) { dst.write(src.sample(sClamp, uv), gid); return; }
    float n = max(3.0, round(p[1])), rot = deg(p[2]), boost = p[3] / 100 * 12, th = p[4] / 100, turn = interleaved(gid) * 2 * M_PI_F;
    float4 sum = 0; float total = 0;
    const int count = 96;
    for (int i = 0; i < count; i++) {
        // Golden angle spiral, pushed out to the polygon formed by the aperture blades.
        float a = float(i) * 2.39996323 + turn * 0.15, d = sqrt((float(i) + 0.5) / float(count));
        float seg = 2 * M_PI_F / n, k = fmod(a - rot + 100 * M_PI_F, seg) - seg / 2;
        float poly = cos(seg / 2) / cos(k);
        float2 o = float2(cos(a), sin(a)) * d * mix(poly, 1.0, p[5] / 100) * r;
        float4 s = src.sample(sClamp, uv + o / u.size);
        float3 l = toLinear(s.rgb);
        float w = 1 + boost * smoothstep(th, th + 0.2, luma(s.rgb));
        sum += float4(l * w, s.a * w); total += w;
    }
    sum /= total;
    dst.write(float4(toGamma(sum.rgb), sum.a), gid);
}

// aux = strong blur, p: center, angle, width, feather, mode (0 band, 1 circle)
FX(fxFocusMask) {
    float2 v = layerPoint(gid, u) - pointParam(p, 0, u);
    float d = int(p[5]) == 0 ? abs(rotate2(v, -deg(p[2])).y) : length(v);
    float half_ = p[3] / 200 * min(u.layerSize.x, u.layerSize.y), f = max(p[4] / 100 * min(u.layerSize.x, u.layerSize.y), 1.0);
    float m = smooth01((d - half_) / f);
    dst.write(mix(src.sample(sClamp, TEXEL), aux.sample(sClamp, TEXEL), m), gid);
}

// p: channel index; takes one channel from aux
FX(fxTakeChannel) {
    float4 a = src.sample(sClamp, TEXEL), b = aux.sample(sClamp, TEXEL);
    int c = int(p[0]);
    if (c == 0) a.r = b.r; else if (c == 1) a.g = b.g; else if (c == 2) a.b = b.b; else a.a = b.a;
    dst.write(a, gid);
}

// radius px, threshold, iterations are separate dispatches
FX(fxSurfaceBlur) {
    float r = max(p[0] * u.scale, 0.5), th = max(p[1] / 100, 0.004);
    float2 uv = TEXEL, px = 1 / u.size;
    float4 c = src.sample(sClamp, uv), sum = c; float total = 1, turn = interleaved(gid) * 6.2831853;
    const int n = 56;
    for (int i = 0; i < n; i++) {
        float a = float(i) * 2.39996323 + turn, d = sqrt((float(i) + 0.5) / float(n)) * r;
        float4 s = src.sample(sClamp, uv + float2(cos(a), sin(a)) * d * px);
        float3 e = (s.rgb - c.rgb) / th;
        float w = exp(-dot(e, e) * 0.5) * exp(-d * d / (r * r) * 1.5);
        sum += s * w; total += w;
    }
    dst.write(sum / total, gid);
}

// radius (1...4): true per channel median by counting, exact for any neighbourhood size
FX(fxMedian) {
    int r = clamp(int(round(p[0] * max(u.scale, 0.34))), 1, 4);
    float2 uv = TEXEL, px = 1 / u.size;
    float4 lo = 1e5, hi = -1e5;
    for (int y = -r; y <= r; y++) for (int x = -r; x <= r; x++) { float4 s = src.sample(sPoint, uv + float2(x, y) * px); lo = min(lo, s); hi = max(hi, s); }
    float half_ = float((2 * r + 1) * (2 * r + 1)) * 0.5;
    for (int k = 0; k < 8; k++) {
        float4 mid = (lo + hi) * 0.5, count = 0;
        for (int y = -r; y <= r; y++) for (int x = -r; x <= r; x++) count += select(float4(0), float4(1), src.sample(sPoint, uv + float2(x, y) * px) <= mid);
        hi = select(hi, mid, count >= half_); lo = select(mid, lo, count >= half_);
    }
    float4 m = (lo + hi) * 0.5;
    dst.write(mix(src.sample(sPoint, uv), m, p[1] / 100), gid);
}

// p: radius px, dx, dy, isMax, channels (0 color+alpha, 1 color, 2 alpha)
FX(fxMinimaxPass) {
    int r = clamp(int(ceil(p[0])), 0, 200);
    float2 uv = TEXEL, d = float2(p[1], p[2]) / u.size;
    float4 c = src.sample(sPoint, uv), e = c;
    bool isMax = p[3] > 0.5;
    for (int i = 1; i <= r; i++) {
        float4 a = src.sample(sPoint, uv + d * i), b = src.sample(sPoint, uv - d * i);
        // The outermost step fades in, so an animated radius grows smoothly.
        float w = saturate(p[0] - float(i - 1));
        if (isMax) e = max(e, mix(e, max(a, b), w)); else e = min(e, mix(e, min(a, b), w));
    }
    int ch = int(p[4]);
    if (ch == 1) e.a = c.a;
    if (ch == 2) e = float4(unpremul(c).rgb * e.a, e.a);
    dst.write(e, gid);
}

// aux = flow in pixels per frame (uv units stored), p: amount, samples, threshold
FX(fxFlowBlur) {
    float2 uv = TEXEL;
    // The largest nearby motion is used, so blur extends past the edge of a moving object like real exposure.
    float2 own = aux.sample(sClamp, uv).rg, v = own;
    float2 reach = 6 / float2(aux.get_width(), aux.get_height());
    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
        float2 n = aux.sample(sClamp, uv + float2(x, y) * reach).rg;
        if (dot(n, n) > dot(v, v)) v = n;
    }
    v *= p[0] / 100;
    float len = length(v * u.size);
    float4 c = src.sample(sClamp, uv);
    if (len < 0.75) { dst.write(c, gid); return; }
    int n = clamp(int(len), 4, int(p[1]));
    float jitter = interleaved(gid) - 0.5, total = 1;
    float4 sum = c;
    for (int i = 0; i < n; i++) {
        float t = (float(i) + 0.5 + jitter) / float(n) - 0.5;
        float2 q = uv + v * t;
        // Samples count only if they move enough to have crossed this pixel.
        float moving = length(aux.sample(sClamp, q).rg * p[0] / 100 * u.size);
        float w = saturate(moving - abs(t) * len + 1) + saturate(length(own * p[0] / 100 * u.size) - abs(t) * len + 1);
        sum += src.sample(sClamp, q) * w; total += w;
    }
    dst.write(sum / total, gid);
}

// aux = map layer, p: length px, angle offset
FX(fxVectorBlur) {
    float2 uv = TEXEL, px = 1 / float2(aux.get_width(), aux.get_height()) * 2;
    float gx = luma(aux.sample(sClamp, uv + float2(px.x, 0)).rgb) - luma(aux.sample(sClamp, uv - float2(px.x, 0)).rgb);
    float gy = luma(aux.sample(sClamp, uv + float2(0, px.y)).rgb) - luma(aux.sample(sClamp, uv - float2(0, px.y)).rgb);
    float g = length(float2(gx, gy));
    float2 dir = g > 1e-4 ? rotate2(float2(gx, gy) / g, deg(p[1])) : float2(0);
    float2 d = dir * p[0] * u.scale / u.size * saturate(g * 8);
    float4 sum = 0;
    for (int i = 0; i < 24; i++) sum += src.sample(sClamp, uv + d * ((float(i) + interleaved(gid)) / 24 - 0.5));
    dst.write(sum / 24, gid);
}

// aux = map layer, p: max radius px, invert
FX(fxCompoundBlur) {
    float2 uv = TEXEL;
    float m = luma(aux.sample(sClamp, uv).rgb);
    float r = (p[1] > 0.5 ? 1 - m : m) * p[0] * u.scale, turn = interleaved(gid) * 6.2831853;
    float4 sum = src.sample(sClamp, uv);
    for (int i = 0; i < 64; i++) {
        float a = float(i) * 2.39996323 + turn, d = sqrt((float(i) + 0.5) / 64) * r;
        sum += src.sample(sClamp, uv + float2(cos(a), sin(a)) * d / u.size);
    }
    dst.write(sum / 65, gid);
}
