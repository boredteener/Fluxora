#include "Common.h"

#define AT layerPoint(gid, u)
#define PICK(pt) src.sample(sClamp, rasterUV(pt, u))
#define AUX(pt) aux.sample(sClamp, rasterUV(pt, u))

static float4 bounded(texture2d<float, access::sample> t, float2 uv) {
    float2 size = float2(t.get_width(), t.get_height()), d = min(uv, 1 - uv) * size; return t.sample(sClamp, uv) * saturate(d.x + 0.5) * saturate(d.y + 0.5);
}
static float4 cellAverage(texture2d<float, access::sample> t, float2 mid, float2 half_, constant FXUniforms &u) {
    float4 s = 0; for (int y = 0; y < 4; y++) for (int x = 0; x < 4; x++) s += t.sample(sClamp, rasterUV(mid + (float2(x, y) / 1.5 - 1) * half_ * 0.8, u)); return s / 16;
}
static float2 sobel(texture2d<float, access::sample> t, float2 uv, float2 d) {
    #define L(x, y) luma(t.sample(sClamp, uv + float2(x, y) * d).rgb)
    float a = L(-1, -1), b = L(0, -1), c = L(1, -1), e = L(-1, 0), f = L(1, 0), g = L(-1, 1), h = L(0, 1), i = L(1, 1);
    #undef L
    return float2(c + 2 * f + i - a - 2 * e - g, g + 2 * h + i - a - 2 * b - c);
}

// MARK: Distance field

/// Offset from each pixel to the nearest point of the alpha edge, found by jump flooding.
FX(fxEdgeSeed) {
    int2 at = int2(gid), size = int2(u.size) - 1; float a = src.read(gid).a, v[9]; float lo = a, hi = a;
    for (int i = 0; i < 9; i++) { v[i] = src.read(uint2(clamp(at + int2(i % 3 - 1, i / 3 - 1), int2(0), size))).a; lo = min(lo, v[i]); hi = max(hi, v[i]); }
    if (hi < 0.5 || lo >= 0.5) { dst.write(float4(1e4, 1e4, 0, 0), gid); return; }
    float2 g = float2(v[2] + 1.414 * v[5] + v[8] - v[0] - 1.414 * v[3] - v[6], v[6] + 1.414 * v[7] + v[8] - v[0] - 1.414 * v[1] - v[2]); g = length(g) > 1e-4 ? normalize(g) : float2(0); dst.write(float4(g * (0.5 - a), 0, 0), gid);
}
FX(fxEdgeFlood) {
    int s = int(p[0]); int2 at = int2(gid), size = int2(u.size); float2 best = float2(1e4); float bd = 1e9;
    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) { int2 q = at + int2(x, y) * s; if (any(q < 0) || any(q >= size)) continue; float2 o = src.read(uint2(q)).xy; if (o.x > 9e3) continue; o += float2(x, y) * s; float d = dot(o, o); if (d < bd) { bd = d; best = o; } }
    dst.write(float4(best, 0, 0), gid);
}
/// Raster pixels to the edge, negative inside.
FX(fxEdgeDistance) { float2 o = src.read(gid).xy; float a = aux.read(gid).a, d = o.x > 9e3 ? 1e4 : length(o); dst.write(float4(a >= 0.5 ? -d : d), gid); }

// MARK: Repeat and reflect

// segments, angle, center, zoom, source angle, offset
FX(fxKaleidoscope) {
    float2 c = pointParam(p, 2, u), v = AT - c; float r = length(v), w = M_PI_F / max(p[0], 1.0), a = atan2(v.y, v.x) - deg(p[1]); a = fmod(a + 100 * w * 2, 2 * w); a = abs(a - w) + deg(p[5]); float2 q = float2(cos(a), sin(a)) * r / max(p[4] / 100, 0.01) + c + float2(p[6], 0);
    dst.write(src.sample(sMirror, rasterUV(q, u)), gid);
}
// copies, distance px, angle, opacity, dispersion, facet (hard edges), center
FX(fxPrism) {
    float2 at = AT, c = pointParam(p, 6, u); int n = int(p[0]); float4 base = PICK(at); float3 o = toLinear(base.rgb); float a = base.a, k = p[3] / 100, mid = smoothstep(0.0, 1.0, length(at - c) / (length(u.layerSize) * 0.5)); if (p[5] < 0.5) mid = 1;
    for (int i = 0; i < n; i++) { float t = deg(p[2]) + 6.2831853 * i / n; float2 d = float2(cos(t), sin(t)) * p[1]; float3 hue = mix(float3(1), hsv2rgb(float3(float(i) / n, 1, 1)) * 1.6, p[4] / 100); float side = p[5] > 0.5 ? smoothstep(-0.02, 0.02, dot(normalize(at - c + 1e-3), float2(cos(t), sin(t))) - cos(M_PI_F / n)) : 1; float4 s = src.sample(sMirror, rasterUV(at - d, u)); o += toLinear(s.rgb) * hue * k * mid * side / (p[5] > 0.5 ? 1 : n * 0.5); a = max(a, s.a * k * mid); }
    o /= 1 + k * mid * 0.55; dst.write(float4(toGamma(o), saturate(a)), gid);
}
// angle, center, side, blend width
FX(fxMirror) {
    float2 n = float2(cos(deg(p[0])), sin(deg(p[0]))), c = pointParam(p, 1, u), at = AT; float d = dot(at - c, n) * (p[3] > 0.5 ? -1 : 1); float2 m = at - 2 * dot(at - c, n) * n; float w = max(p[4], 0.5 / u.scale); dst.write(mix(PICK(at), bounded(src, rasterUV(m, u)), smoothstep(-w, w, d)), gid);
}
// tile width %, tile height %, center, mirror, row shift %, phase scroll, angle, gap px
FX(fxMotionTile) {
    float2 at = AT, c = pointParam(p, 2, u); at = rotate2(at - u.layerSize / 2, -deg(p[7])) + u.layerSize / 2; float2 size = max(u.layerSize * float2(p[0], p[1]) / 100, 1.0), q = (at - u.layerSize / 2) / size + 0.5 + float2(p[6] / 100, 0); float row = floor(q.y); q.x += row * p[5] / 100; float2 id = floor(q), f = q - id;
    if (p[4] > 0.5) f = mix(f, 1 - f, step(1.0, fmod(abs(id), 2.0))); float2 gap = p[8] / size / 2; if (any(f < gap) || any(f > 1 - gap)) { dst.write(float4(0), gid); return; }
    dst.write(PICK((f + c / u.layerSize - 0.5) * u.layerSize), gid);
}
// columns, rows, bezel px, curvature, variation, delay glow, seed
FX(fxVideoWall) {
    float2 n = float2(p[0], p[1]), q = AT / u.layerSize * n, id = floor(q), f = q - id, size = u.layerSize / n, b = p[2] / size, e = min(f, 1 - f); float r = hash2(id + p[5] * 17); float2 v = (f - 0.5) * 2; float edge = min((e.x - b.x) * size.x, (e.y - b.y) * size.y);
    if (edge < 0) { float bevel = 0.06 + 0.07 * saturate(1 + edge / max(p[2], 1.0)) * (v.y < 0 ? 1.2 : 0.6); dst.write(float4(float3(bevel), 1), gid); return; }
    float4 c = PICK(AT + v * dot(v, v) * p[3] / 100 * size * 0.12); float3 l = c.rgb * (1 + (r - 0.5) * p[4] / 100) * mix(float3(1), 0.92 + 0.16 * float3(hash2(id + 3), hash2(id + 5), hash2(id + 9)), p[4] / 100); l *= 1 - dot(v, v) * 0.16 * p[3] / 100; l += pow(saturate(1 - length(v - float2(-0.5, -0.65)) * 0.9), 3.0) * 0.12 * p[3] / 100; dst.write(float4(l, 1), gid);
}

// MARK: Pixels and cells

// width px, height px, angle, softness
FX(fxMosaic) {
    float2 cell = max(float2(p[0], p[1]), 1 / u.scale), mid = u.layerSize / 2, q = rotate2(AT - mid, -deg(p[2])); float2 id = floor(q / cell) + 0.5, f = abs(fract(q / cell) - 0.5) * 2; float4 c = cellAverage(src, rotate2(id * cell, deg(p[2])) + mid, cell / 2, u); float k = p[3] / 100; dst.write(k > 0 ? c * mix(1.0, (1 - smoothstep(1 - k, 1.0, f.x)) * (1 - smoothstep(1 - k, 1.0, f.y)), k) : c, gid);
}
// size px, irregularity, edge px, edge rgba, seed, motion
FX(fxCrystallize) {
    float2 q = AT / p[0], id = floor(q); float d1 = 1e9, d2 = 1e9; float2 best = 0, bp = 0; for (int pass = 0; pass < 2; pass++) for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++) { float2 c = id + float2(x, y), h = hash22(c + p[7] * 23); h = 0.5 + (h - 0.5) * p[1] / 100; h += 0.3 * sin(u.time * p[8] + 6.28 * h) * step(0.001, p[8]); float2 s = c + h; float d = distance(q, s); if (pass == 0) { if (d < d1) { d1 = d; best = c; bp = s; } } else if (any(c != best)) d2 = min(d2, dot(q - (bp + s) / 2, normalize(bp - s))); }
    float4 c = cellAverage(src, bp * p[0], p[0] * 0.3, u); float line = 1 - smoothstep(p[2] / p[0] / 2, p[2] / p[0] / 2 + 1.2 / (p[0] * u.scale), d2); if (p[2] <= 0) line = 0; dst.write(float4(mix(c.rgb, float3(p[3], p[4], p[5]) * c.a, line), c.a), gid);
}
static float2 hexCenter(float2 q) { float2 s = float2(1, 1.7320508), a = (floor(q / s) + 0.5) * s, b = (floor((q - s / 2) / s) + 1) * s; return distance_squared(q, a) < distance_squared(q, b) ? a : b; }
// size px, gap, shine, angle
FX(fxHexagon) {
    float2 mid = u.layerSize / 2, q = rotate2(AT - mid, -deg(p[3])) / p[0], c = hexCenter(q), d = abs(q - c); float e = max(d.x, dot(d, float2(0.5, 0.8660254))) * 2, w = 2 / (p[0] * u.scale), k = 1 - p[1] / 100; float4 o = cellAverage(src, rotate2(c * p[0], deg(p[3])) + mid, p[0] * 0.35, u); float2 n = (q - c) * 2; o.rgb *= 1 + p[2] / 100 * 0.5 * dot(n, float2(-0.6, -0.8)) * smoothstep(0.4, 1.0, e / k); dst.write(o * (1 - smoothstep(k - w, k + w, e)), gid);
}
// size px, irregularity, edge contrast, seed
FX(fxLowPoly) {
    float2 q = AT / p[0], id = floor(q); float k = p[1] / 100 * 0.8, sd = p[3] * 29; float2 bestA = 0, bestB = 0, bestC = 0; bool found = false;
    for (int y = -1; y <= 1 && !found; y++) for (int x = -1; x <= 1 && !found; x++) { float2 c = id + float2(x, y), v[4]; for (int i = 0; i < 4; i++) { float2 o = c + float2(i & 1, i >> 1); v[i] = o + (hash22(o + sd) - 0.5) * k; } bool flip = hash2(c + sd + 5) < 0.5;
        for (int t = 0; t < 2 && !found; t++) { float2 A = flip ? v[t * 3] : v[1 + t], B = flip ? v[1] : v[0], C = flip ? v[2] : v[3]; if (!flip) A = t == 0 ? v[1] : v[2]; float s1 = (B.x - A.x) * (q.y - A.y) - (B.y - A.y) * (q.x - A.x), s2 = (C.x - B.x) * (q.y - B.y) - (C.y - B.y) * (q.x - B.x), s3 = (A.x - C.x) * (q.y - C.y) - (A.y - C.y) * (q.x - C.x); if ((s1 >= 0 && s2 >= 0 && s3 >= 0) || (s1 <= 0 && s2 <= 0 && s3 <= 0)) { bestA = A; bestB = B; bestC = C; found = true; } } }
    float2 m = (bestA + bestB + bestC) / 3; float4 c = (PICK(m * p[0]) * 2 + PICK(mix(m, bestA, 0.6) * p[0]) + PICK(mix(m, bestB, 0.6) * p[0]) + PICK(mix(m, bestC, 0.6) * p[0])) / 5; c.rgb *= 1 + (hash2(floor(m * 97) + sd) - 0.5) * p[2] / 100 * 0.5; dst.write(c, gid);
}
// pixel px, dot size, brightness, off glow, square
FX(fxLEDPanel) {
    float2 at = AT, id = floor(at / p[0]), f = fract(at / p[0]) - 0.5; float4 c = cellAverage(src, (id + 0.5) * p[0], p[0] / 2, u); float d = p[4] > 0.5 ? max(abs(f.x), abs(f.y)) : length(f), r = p[1] / 200, w = 0.7 / (p[0] * u.scale); float on = 1 - smoothstep(r - w, r + w, d), hot = exp(-d * d * 14); float3 l = toLinear(c.rgb) * exp2(p[2] / 50); l = l * on * (0.75 + 0.6 * hot) + l * hot * 0.12 + float3(0.012) * on * p[3] / 100 * c.a; dst.write(float4(toGamma(l), c.a), gid);
}
// stud size px, height, light angle, plate color steps
FX(fxBricks) {
    float2 at = AT, id = floor(at / p[0]), f = fract(at / p[0]) - 0.5; float4 c = unpremul(cellAverage(src, (id + 0.5) * p[0], p[0] / 2, u)); if (p[3] > 1.5) c.rgb = floor(c.rgb * (p[3] - 1) + 0.5) / (p[3] - 1); float2 L = float2(cos(deg(p[2])), sin(deg(p[2]))); float r = length(f), w = 1 / (p[0] * u.scale), h = p[1] / 100, stud = 1 - smoothstep(0.3 - w, 0.3 + w, r), rim = exp(-pow((r - 0.29) / 0.035, 2.0)); float e = max(abs(f.x), abs(f.y));
    float sh = (1 - stud) * (1 - smoothstep(0.27, 0.42, length(f + L * 0.1 * h))) * 0.55 * h; float3 o = c.rgb * (1 - sh); o += rim * dot(normalize(f + 1e-4), -L) * 0.4 * h * (0.4 + c.rgb); o *= 1 - smoothstep(0.46, 0.5, e) * 0.35 * h; o += stud * 0.05 * h; dst.write(float4(saturate(o) * c.a, c.a), gid);
}
// size px, thread thickness, cloth rgba, weave
FX(fxCrossStitch) {
    float2 at = AT, id = floor(at / p[0]), f = fract(at / p[0]) - 0.5; float4 c = cellAverage(src, (id + 0.5) * p[0], p[0] / 2, u); float t = p[1] / 100 * 0.22, a = abs(f.x + f.y) * 0.7071, b = abs(f.x - f.y) * 0.7071, len = max(abs(f.x), abs(f.y)), w = 1 / (p[0] * u.scale); float A = (1 - smoothstep(t - w, t + w, a)) * step(len, 0.47), B = (1 - smoothstep(t - w, t + w, b)) * step(len, 0.47); float4 cloth = float4(p[2], p[3], p[4], 1); cloth.rgb *= 1 - p[6] / 100 * 0.3 * (0.5 + 0.5 * sin(at.x / p[0] * 25.13) * sin(at.y / p[0] * 25.13));
    float3 thA = c.rgb * (1.12 - a / t * 0.55) * (0.92 + 0.12 * sin((f.x - f.y) * 60)), thB = c.rgb * (0.95 - b / t * 0.55) * (0.92 + 0.12 * sin((f.x + f.y) * 60)); float3 o = cloth.rgb * c.a; o *= 1 - 0.25 * max(1 - smoothstep(t, t * 1.8, a), 1 - smoothstep(t, t * 1.8, b)) * step(len, 0.49); o = mix(o, thB, B); o = mix(o, thA, A); dst.write(float4(o, c.a), gid);
}

#define GL(a, b, c, d, e) ((uint(a) << 20) | (uint(b) << 15) | (uint(c) << 10) | (uint(d) << 5) | uint(e))
constant uint rampGlyphs[10] = { 0, GL(0, 0, 0, 0, 4), GL(0, 4, 0, 4, 0), GL(0, 0, 14, 0, 0), GL(0, 4, 14, 4, 0), GL(0, 14, 0, 14, 0), GL(14, 17, 17, 17, 14), GL(25, 26, 4, 11, 19), GL(10, 31, 10, 31, 10), GL(31, 23, 21, 23, 30) };
constant uint textGlyphs[16] = { GL(14, 17, 31, 17, 17), GL(31, 16, 30, 16, 31), GL(17, 18, 28, 18, 17), GL(17, 10, 4, 10, 17), GL(31, 2, 4, 8, 31), GL(14, 17, 17, 17, 14), GL(4, 12, 4, 4, 14), GL(31, 2, 4, 8, 8), GL(17, 27, 21, 17, 17), GL(30, 17, 30, 18, 17), GL(31, 4, 4, 4, 4), GL(17, 17, 10, 10, 4), GL(14, 16, 14, 1, 30), GL(30, 1, 14, 16, 31), GL(18, 18, 31, 2, 2), GL(14, 17, 14, 17, 14) };
// size px, set, color mode, color rgba, background, contrast, rain
FX(fxASCII) {
    float2 cell = float2(p[0] * 0.72, p[0]), at = AT, id = floor(at / cell), f = fract(at / cell); float4 c = cellAverage(src, (id + 0.5) * cell, cell / 2, u); float l = saturate((luma(c.rgb) - 0.5) * p[8] / 100 + 0.5); int set = int(p[1]); uint g; float dim = 1;
    if (set == 0) g = rampGlyphs[clamp(int(l * 9.99), 0, 9)]; else if (set == 1) { g = textGlyphs[hash3(float3(id, floor(u.time * 4 * hash2(id + 3)))) < 0.5 ? 5 : 6]; dim = l; } else { g = textGlyphs[int(hash3(float3(id, floor(u.time * 6 * hash2(id + 3)))) * 15.99)]; dim = l; }
    if (p[9] > 0) { float col = hash1(id.x + 7), head = fract(u.time * (0.15 + 0.35 * col) + col * 7) * 1.4, tail = head - id.y * cell.y / u.layerSize.y; dim *= mix(1.0, tail > 0 && tail < 0.5 ? exp(-tail * 5) * 2 : 0.08, p[9] / 100); }
    float2 q = (f - float2(0.1, 0.12)) / float2(0.8, 0.76) * 5; int2 b = int2(floor(q)); float on = 0; if (all(b >= 0) && all(b < 5)) on = (g >> (24 - uint(b.y * 5 + b.x))) & 1u; float3 ink = p[2] < 0.5 ? c.rgb * (set == 0 ? 1.25 : 1.5) : float3(p[3], p[4], p[5]) * c.a; dst.write(float4(mix(c.rgb * p[7] / 100, ink, on * saturate(dim)), c.a), gid);
}

// MARK: Tone and print

// levels, smoothness, mode, gamma
FX(fxPosterize) {
    float4 c = unpremul(src.sample(sClamp, TEXEL)); float n = max(p[0] - 1, 1.0), g = p[3], s = p[1] / 100 * 0.5; float3 v = p[2] < 0.5 ? c.rgb : float3(luma(c.rgb)); v = pow(saturate(v), 1 / g) * n; float3 f = fract(v), q = (floor(v) + smoothstep(0.5 - s - 0.001, 0.5 + s + 0.001, f)) / n; q = pow(q, g); float3 o = p[2] < 0.5 ? q : c.rgb * (q.x + 0.002) / (luma(c.rgb) + 0.002); dst.write(float4(saturate(o) * c.a, c.a), gid);
}
// aux = local mean, level, softness, light rgba, dark rgba, adaptive
FX(fxThreshold) { float4 c = src.sample(sClamp, TEXEL), b = aux.sample(sClamp, TEXEL); float t = mix(p[0] / 100, luma(b.rgb) + (p[0] / 100 - 0.5) * 0.3, p[10] / 100), s = p[1] / 100 * 0.5 + 0.004, k = smoothstep(t - s, t + s, luma(c.rgb)); dst.write(float4(mix(float3(p[6], p[7], p[8]), float3(p[2], p[3], p[4]), k) * c.a, c.a), gid); }
static float screenDot(float2 at, float size, float angle, float ink, float soft) { float2 q = rotate2(at, angle) / size, f = fract(q) - 0.5; float a = cos(f.x * 6.2831853) * 0.25 + cos(f.y * 6.2831853) * 0.25 + 0.5; return smoothstep(-soft, soft, ink - (1 - a)); }
// size px, softness, ink, black generation, paper, angle
FX(fxCMYK) {
    float2 at = AT; float4 c = PICK(at); float3 rgb = saturate(unpremul(c).rgb); float3 cmy = 1 - rgb; float k = min3(cmy.x, cmy.y, cmy.z) * p[3] / 100; cmy = saturate((cmy - k) / max(1 - k, 1e-3)); float s = p[0], w = p[1] / 100 * 0.4 + 0.7 / (s * u.scale), a = deg(p[5]), i = p[2] / 100; float C = screenDot(at, s, a + 0.2618, cmy.x * i, w), M = screenDot(at + 3.1, s, a + 1.309, cmy.y * i, w), Y = screenDot(at + 7.7, s, a, cmy.z * i, w), K = screenDot(at + 5.3, s, a + 0.7854, k * i, w);
    float3 o = mix(float3(1), float3(0.98, 0.965, 0.92), p[4] / 100); o *= mix(float3(1), float3(0.0, 0.62, 0.9), C); o *= mix(float3(1), float3(0.9, 0.05, 0.5), M); o *= mix(float3(1), float3(1, 0.93, 0.05), Y); o *= mix(float3(1), float3(0.08), K); dst.write(float4(o * c.a, c.a), gid);
}
// size px, shape, angle, contrast, ink rgba, paper rgba, keep color
FX(fxHalftone) {
    float2 at = AT, q = rotate2(at, deg(p[2])) / p[0], id = floor(q), f = q - id - 0.5; int m = int(p[1]); float2 mid = rotate2((id + 0.5) * p[0], -deg(p[2])); if (m == 1) mid = rotate2((float2(q.x, id.y + 0.5)) * p[0], -deg(p[2])); float4 c = PICK(m == 1 ? mid : mix(at, mid, 0.8)); float ink = saturate((1 - luma(c.rgb) / max(c.a, 1e-3) - 0.5) * p[3] / 100 + 0.5), d, w = 0.8 / (p[0] * u.scale);
    if (m == 0) d = length(f) - sqrt(ink) * 0.72; else if (m == 1) d = abs(f.y) - ink * 0.52; else if (m == 2) d = abs(f.x) + abs(f.y) - ink * 1.02; else d = min(abs(f.x), abs(f.y)) - ink * 0.36; float k = 1 - smoothstep(-w, w, d); float3 col = p[12] > 0.5 ? unpremul(c).rgb * 0.92 : float3(p[4], p[5], p[6]); dst.write(float4(mix(float3(p[8], p[9], p[10]), col, k) * c.a, c.a), gid);
}
constant float bayer4[16] = { 0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5 };
// pattern, levels, pixel px, strength, two color, dark rgba, light rgba
FX(fxDither) {
    float s = max(p[2], 1 / u.scale); float2 id = floor(AT / s); float4 c = unpremul(PICK((id + 0.5) * s)); float t; int m = int(p[0]);
    if (m == 0) t = (bayer4[(int(id.y) & 3) * 4 + (int(id.x) & 3)] + 0.5) / 16; else if (m == 1) t = fract(52.9829189 * fract(dot(id, float2(0.06711056, 0.00583715)))); else if (m == 2) t = hash2(id); else { float2 f = float2(int2(id) & 7) / 8 - 0.4375; t = saturate(length(f) * 1.5); }
    float n = max(p[1] - 1, 1.0), k = p[3] / 100; if (p[4] > 0.5) { float v = saturate(floor(luma(c.rgb) * n + 0.5 + (t - 0.5) * k) / n); c.rgb = mix(float3(p[5], p[6], p[7]), float3(p[9], p[10], p[11]), v); } else c.rgb = saturate(floor(c.rgb * n + 0.5 + (t - 0.5) * k) / n); dst.write(float4(c.rgb * c.a, c.a), gid);
}
// spacing px, contrast, angle, wave, ink rgba, paper rgba, cross hatch
FX(fxEngrave) {
    float2 at = AT; float4 c = PICK(at); float l = saturate((luma(c.rgb) / max(c.a, 1e-3) - 0.5) * p[1] / 100 + 0.5), o = 0; float2 g = float2(luma(PICK(at + float2(6, 0)).rgb) - luma(PICK(at - float2(6, 0)).rgb), luma(PICK(at + float2(0, 6)).rgb) - luma(PICK(at - float2(0, 6)).rgb));
    for (int i = 0; i < (p[12] > 0.5 ? 2 : 1); i++) { float2 q = rotate2(at, deg(p[2]) + i * 1.05); float x = q.y / p[0] + (l * 1.6 + dot(g, float2(0.5)) + 0.35 * sin(q.x / p[0] * 0.25)) * p[3] / 100; float d = abs(fract(x) - 0.5) * 2, ink = i == 0 ? 1 - l : saturate(0.75 - l * 1.6), w = 1.6 / (p[0] * u.scale); o = max(o, 1 - smoothstep(ink - w, ink + w, d)); } dst.write(float4(mix(float3(p[8], p[9], p[10]), float3(p[4], p[5], p[6]), o) * c.a, c.a), gid);
}

// MARK: Drawing and painting

// thickness px, strength, invert, original mix, color edges
FX(fxFindEdges) { float2 uv = TEXEL, d = max(p[0] * u.scale, 1.0) / u.size; float4 c = src.sample(sClamp, uv); float2 g = sobel(src, uv, d); float e = length(g) * p[1] / 100; float3 v = p[4] > 0.5 ? (length(src.sample(sClamp, uv + float2(d.x, 0)).rgb - src.sample(sClamp, uv - float2(d.x, 0)).rgb) > 1e-5 ? abs(src.sample(sClamp, uv + d).rgb - src.sample(sClamp, uv - d).rgb) + abs(src.sample(sClamp, uv + float2(d.x, -d.y)).rgb - src.sample(sClamp, uv + float2(-d.x, d.y)).rgb) : float3(0)) * p[1] / 60 : float3(e); v = saturate(v); if (p[2] > 0.5) v = 1 - v; dst.write(float4(mix(v * c.a, c.rgb, p[3] / 100), c.a), gid); }
// aux = blurred, darkness, hatching, line px, paper, color, seed
FX(fxSketch) {
    float2 at = AT; float4 c = PICK(at); float l = luma(c.rgb), b = luma(AUX(at).rgb), g = saturate(l / max(b, 0.02)); g = pow(g, 1 + p[0] / 18); float o = g; float k = p[1] / 100, sp = p[2]; for (int i = 0; i < 4; i++) { float a = 0.75 + i * 0.8; float2 q = rotate2(at, a); float th = 0.62 - i * 0.15, n = noise3(float3(q.x / sp / 9, floor(q.y / sp), i + p[5] * 3)) * 0.5; float line = smoothstep(0.24, 0.42, abs(fract(q.y / sp + n * 0.35) - 0.5)); o *= 1 - line * k * smoothstep(th, th - 0.22, b) * (0.45 + 0.3 * n); }
    float paper = 1 - p[3] / 100 * 0.18 * (0.5 + noise3(float3(at / 2.3, 3)) + 0.4 * noise3(float3(at / 9, 8))); float3 pen = mix(float3(0.12, 0.12, 0.14), unpremul(c).rgb * 0.75, p[4] / 100); dst.write(float4(mix(pen, float3(paper), saturate(o * paper)) * c.a, c.a), gid);
}
// aux = smoothed, levels, edge px, edge strength, edge threshold, saturation, softness
FX(fxCartoon) {
    float2 uv = TEXEL, d = max(p[1] * u.scale, 0.75) / u.size; float4 c = unpremul(aux.sample(sClamp, uv)); float3 h = rgb2hsv(saturate(c.rgb)); float n = p[0], v = h.z * n, f = fract(v), s = p[5] / 100 * 0.45 + 0.03; h.z = (floor(v) + smoothstep(0.5 - s, 0.5 + s, f)) / n; h.y = saturate(h.y * p[4] / 100); float2 g = sobel(aux, uv, d); float e = smoothstep(p[3] / 100, p[3] / 100 + 0.18, length(g) * 0.9) * p[2] / 100; dst.write(float4(hsv2rgb(h) * (1 - e) * c.a, c.a), gid);
}
// angle, height px, strength, gray
FX(fxEmboss) { float2 d = float2(cos(deg(p[0])), sin(deg(p[0]))) * p[1] * u.scale / u.size, uv = TEXEL; float4 c = src.sample(sClamp, uv); float3 v = (src.sample(sClamp, uv + d).rgb - src.sample(sClamp, uv - d).rgb) * p[2] / 100; dst.write(float4(mix(c.rgb + v, float3(0.5) * c.a + luma(v), p[3] / 100), c.a), gid); }
// Kuwahara: each pixel takes the calmest of eight overlapping sectors. radius px, sharpness, saturation, relief
FX(fxOilPaint) {
    float2 uv = TEXEL, t = 1 / u.size; float r = max(p[0] * u.scale, 1.0), st = max(r / 6, 1.0); int n = int(ceil(r / st)); float4 m[8]; float3 v[8]; float w[8]; for (int k = 0; k < 8; k++) { m[k] = 0; v[k] = 0; w[k] = 0; }
    for (int y = -n; y <= n; y++) for (int x = -n; x <= n; x++) { float2 o = float2(x, y); float rr = dot(o, o) / float(n * n); if (rr > 1.02) continue; float4 c = src.sample(sClamp, uv + o * st * t); float g = exp(-rr * 1.6), a = atan2(o.y, o.x) / 6.2831853 * 8 + 8; int s0 = int(floor(a)) & 7, s1 = (s0 + 1) & 7; float f = fract(a), w0 = x == 0 && y == 0 ? 0.5 : 1 - f, w1 = x == 0 && y == 0 ? 0.5 : f; m[s0] += c * g * w0; v[s0] += c.rgb * c.rgb * g * w0; w[s0] += g * w0; m[s1] += c * g * w1; v[s1] += c.rgb * c.rgb * g * w1; w[s1] += g * w1; }
    float4 o = 0; float ws = 0; for (int k = 0; k < 8; k++) { if (w[k] <= 0) continue; m[k] /= w[k]; float3 q = abs(v[k] / w[k] - m[k].rgb * m[k].rgb); float a = 1 / (1 + pow(255 * sqrt(q.r + q.g + q.b), 1 + p[1] / 100 * 7)); o += m[k] * a; ws += a; } o /= max(ws, 1e-20); float2 g = sobel(src, uv, max(1.0, 1.5 * u.scale) * t); float3 c = mix(float3(luma(o.rgb)), o.rgb, p[2] / 100); c += dot(g, float2(0.7071)) * p[3] / 100 * 0.18; dst.write(float4(clamp(c, 0.0, 4.0), o.a), gid);
}
// aux = smoothed, edge darkening, paper texture, pigment, wobble px, scale px, seed
FX(fxWatercolor) {
    float2 at = AT; float2 n = float2(fbm(float3(at / p[4], p[5]), 3), fbm(float3(at / p[4] + 31, p[5]), 3)); float2 q = at + n * p[3], uv = rasterUV(q, u); float4 c = aux.sample(sClamp, uv); float2 g = sobel(aux, uv, max(2 * u.scale, 1.0) / u.size); float e = smoothstep(0.05, 0.5, length(g)); float pig = fbm(float3(at / 60, p[5] + 4), 4), pap = noise3(float3(at / 2.6, 1)) * 0.6 + noise3(float3(at / 5.8, 2)) * 0.4; float d = 1 + e * p[0] / 100 * 1.5 + pig * p[2] / 100 * 0.8 + pap * p[1] / 100 * 0.6; float3 v = saturate(unpremul(c).rgb * 0.94 + 0.06); v = v - (v - v * v) * (d - 1); v = mix(v, float3(1), smoothstep(0.78, 1.0, luma(v)) * 0.6); dst.write(float4(saturate(v) * c.a, c.a), gid);
}
// length px, width px, jitter, direction mode, angle, seed, relief
FX(fxBrushStrokes) {
    float2 at = AT; float4 o = PICK(at); float best = -1, shade = 1; float2 cell = float2(p[1] * 1.1), id = floor(at / cell); int R = int(clamp(ceil(p[0] / 2 / cell.x), 1.0, 4.0));
    for (int y = -R; y <= R; y++) for (int x = -R; x <= R; x++) { float2 c = id + float2(x, y), h = hash22(c + p[5] * 43), m = (c + 0.5 + (h - 0.5) * p[2] / 100) * cell; float rank = hash2(c + 91); if (rank <= best) continue; float a = deg(p[4]); if (p[3] < 0.5) { float2 g = sobel(src, rasterUV(m, u), max(4 * u.scale, 1.0) / u.size); if (dot(g, g) > 4e-4) a = atan2(g.x, -g.y); } a += (h.x - 0.5) * p[2] / 100; float2 q = rotate2(at - m, -a) / float2(p[0] / 2, p[1] / 2); float bristle = noise3(float3(q.x * 1.5, q.y * 7, rank * 99)); if (abs(q.y) + bristle * 0.18 < 1 && abs(q.x) + bristle * 0.35 < 1 - q.y * q.y * 0.3) { best = rank; float4 s = PICK(m); o = s; shade = 1 + (bristle * 0.5 - q.y * 0.35) * p[6] / 100 * 0.5; } }
    dst.write(float4(o.rgb * shade, o.a), gid);
}
// aux = smoothed, layers, shadow px, shadow strength, angle, paper, tint dark rgba, tint light rgba, use colors
FX(fxPaperCut) {
    float2 at = AT, L = float2(cos(deg(p[3])), sin(deg(p[3]))) * p[1]; float n = p[0]; float4 a = AUX(at); float v = floor(saturate(luma(a.rgb)) * n * 0.999), sh = 0; for (int i = 1; i <= 8; i++) { float w = floor(saturate(luma(AUX(at - L * i / 8).rgb)) * n * 0.999); sh = max(sh, step(v + 0.5, w) * (1 - float(i - 1) / 8)); }
    float t = v / max(n - 1, 1.0); float3 c = p[13] > 0.5 ? unpremul(a).rgb * 0.35 + 0.65 * mix(float3(0.12), float3(1), t) * (unpremul(a).rgb + 0.15) : mix(float3(p[5], p[6], p[7]), float3(p[9], p[10], p[11]), t); c *= 1 - sh * p[2] / 100 * 0.75; c *= 1 + p[4] / 100 * 0.16 * (noise3(float3(at / 2.1, v)) + noise3(float3(at / 13, v + 7))); dst.write(float4(saturate(c) * a.a, a.a), gid);
}
// size px, lead px, glass texture, light, saturation, seed
FX(fxStainedGlass) {
    float2 q = AT / p[0], id = floor(q); float d1 = 1e9, e = 1e9; float2 best = 0, bp = 0; for (int pass = 0; pass < 2; pass++) for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++) { float2 c = id + float2(x, y), s = c + 0.12 + hash22(c + p[5] * 59) * 0.76; float d = dot(abs(q - s), float2(0.7, 1)) + distance(q, s) * 0.5; if (pass == 0) { if (d < d1) { d1 = d; best = c; bp = s; } } else if (any(c != best)) { float dd = dot(abs(q - s), float2(0.7, 1)) + distance(q, s) * 0.5; e = min(e, (dd - d1) * 0.5); } }
    float4 c = cellAverage(src, bp * p[0], p[0] * 0.4, u); float3 h = rgb2hsv(saturate(unpremul(c).rgb)); h.y = saturate(h.y * p[4] / 100 + 0.12); h.z = pow(h.z, 0.8); float tex = fbm(float3(q * 3, hash2(best) * 40), 4), glow = 1 - smoothstep(0.1, 1.0, distance(q, bp)); float3 g = toLinear(hsv2rgb(h)) * (1 + tex * p[2] / 100) * (0.65 + glow * p[3] / 60); float w = p[1] / p[0] / 2, aa = 1 / (p[0] * u.scale), lead = 1 - smoothstep(w - aa, w + aa, e); float ridge = saturate(1 - e / max(w, 1e-3)); float3 metal = float3(0.03 + 0.12 * ridge * ridge); dst.write(float4(mix(saturate(toGamma(g)), toGamma(metal), lead) * c.a, c.a), gid);
}
// paper rgba, line rgba, grid px, grid strength, thickness, strength
FX(fxBlueprint) {
    float2 at = AT, uv = TEXEL; float4 c = src.sample(sClamp, uv); float e = smoothstep(0.12, 0.7, length(sobel(src, uv, max(p[10] * u.scale, 1.0) / u.size)) * p[11] / 60); float2 g = abs(fract(at / p[8] - 0.5) - 0.5) * p[8], G = abs(fract(at / p[8] / 5 - 0.5) - 0.5) * p[8] * 5; float w = max(0.6, 0.7 / u.scale), grid = max((1 - smoothstep(w * 0.5, w * 1.5, min(g.x, g.y))) * 0.35, (1 - smoothstep(w, w * 2, min(G.x, G.y))) * 0.7) * p[9] / 100; float3 paper = float3(p[0], p[1], p[2]) * (1 + 0.12 * fbm(float3(at / 160, 2), 4)) * (1 + 0.25 * (luma(c.rgb) - 0.5)); dst.write(float4(mix(paper, float3(p[4], p[5], p[6]), saturate(max(e, grid))) * c.a, c.a), gid);
}
// columns, rows, contrast, style, dots
FX(fxPopArt) {
    float2 n = float2(p[0], p[1]), q = AT / u.layerSize * n, id = floor(q); float4 c = PICK((q - id) * u.layerSize); float l = saturate((luma(c.rgb) - 0.5) * p[2] / 100 + 0.5), k = id.x + id.y * n.x + p[3]; float3 a = hsv2rgb(float3(fract(k * 0.381966), 0.85, 0.95)), b = hsv2rgb(float3(fract(k * 0.381966 + 0.42), 0.8, 0.98)), d = hsv2rgb(float3(fract(k * 0.381966 + 0.68), 0.9, 0.3)); float aa = 0.02; float3 o = mix(d, a, smoothstep(0.33 - aa, 0.33 + aa, l)); o = mix(o, b, smoothstep(0.62 - aa, 0.62 + aa, l)); float2 f = fract(AT / 9) - 0.5; o = mix(o, float3(1), step(length(f), 0.3) * smoothstep(0.55, 0.62, l) * p[4] / 100 * 0.7); dst.write(float4(o * c.a, c.a), gid);
}
// aux = texture, relief, scale %, light angle, built-in kind (0 uses aux)
FX(fxTexturize) {
    float2 at = AT; int k = int(p[3]); float s = p[1] / 100; float2 L = float2(cos(deg(p[2])), sin(deg(p[2]))); float h[2]; for (int i = 0; i < 2; i++) { float2 q = (at + L * (i == 0 ? 0.8 : -0.8) * s) / s; if (k == 0) h[i] = luma(aux.sample(sWrap, fract(q / u.layerSize)).rgb) * 3; else if (k == 1) h[i] = max(sin(q.x * 1.1) * (sin(q.y * 0.55) > 0 ? 1 : 0.35), sin(q.y * 1.1) * (sin(q.x * 0.55) > 0 ? 0.35 : 1)); else if (k == 2) h[i] = fbm(float3(q / 5, 3), 5) * 2.2; else if (k == 3) h[i] = noise3(float3(q.x / 14, q.y / 1.2, 5)) + noise3(float3(q.x / 1.2, q.y / 14, 9)); else h[i] = -exp(-pow(abs(fbm(float3(q / 60, 7), 5)) * 9, 2.0)) * 2.5 + noise3(float3(q / 3, 2)) * 0.3; }
    float4 c = PICK(at); dst.write(float4(c.rgb * (1 + (h[0] - h[1]) * p[0] / 100 * 0.7), c.a), gid);
}

// MARK: Layer styles, all driven by the distance field in aux

// width px, position, softness px, rgba, opacity, fill opacity, second width, second rgba
FX(fxStroke) {
    float4 c = src.read(gid); float d = aux.read(gid).r, w = p[0] * u.scale, s = max(p[2] * u.scale, 0.0) + 0.5, lo, hi; int m = int(p[1]); if (m == 0) { lo = 0; hi = w; } else if (m == 1) { lo = -w; hi = 0; } else { lo = -w / 2; hi = w / 2; }
    float k = smoothstep(lo - 0.5, lo + 0.5, d) * (1 - smoothstep(hi - 0.5, hi - 0.5 + 2 * s, d)); if (m == 0) k = 1 - smoothstep(hi - 0.5, hi - 0.5 + 2 * s, d); float4 ink = float4(p[3], p[4], p[5], 1) * k * p[7] / 100; float w2 = p[9] * u.scale, k2 = w2 > 0 ? 1 - smoothstep(hi + w2 - 0.5, hi + w2 - 0.5 + 2 * s, d) : 0; float4 ink2 = float4(p[10], p[11], p[12], 1) * k2 * p[7] / 100, body = c * p[8] / 100; float4 o = m == 0 ? over(body, over(ink, ink2)) : over(over(ink, body), ink2); dst.write(o, gid);
}
// aux = soft shadow alpha, offset px xy, rgba, opacity, only shadow
FX(fxDropShadowMix) { float2 uv = TEXEL; float4 c = src.sample(sClamp, uv); float a = bounded(aux, uv - float2(p[0], p[1]) * u.scale / u.size).a * p[6] / 100; float4 s = float4(p[2], p[3], p[4], 1) * a; dst.write(p[7] > 0.5 ? s : over(c, s), gid); }
// offset uv in raster px, choke
FX(fxInnerShadowMix) { float2 uv = TEXEL; float4 c = src.sample(sClamp, uv); float a = 1 - bounded(aux, uv - float2(p[0], p[1]) / u.size).a; a = saturate(a / max(1 - p[6] / 100, 0.02)); dst.write(float4(mix(c.rgb, float3(p[2], p[3], p[4]) * c.a, a * p[5] / 100), c.a), gid); }
/// Spreads alpha along a direction. Doubling the step each pass covers long distances in a few passes.
FX(fxSpread) { float2 uv = TEXEL; float4 a = bounded(src, uv), b = bounded(src, uv - float2(p[0], p[1]) / u.size); float v = max(a.r, b.r - p[2]); dst.write(float4(v), gid); }
FX(fxAlphaOnly) { dst.write(float4(src.sample(sClamp, TEXEL).a), gid); }
// rgba, opacity, original on top
FX(fxLongShadowMix) { float4 c = src.sample(sClamp, TEXEL); float a = saturate(aux.sample(sClamp, TEXEL).r) * p[4] / 100; dst.write(over(c, float4(p[0], p[1], p[2], 1) * a), gid); }
static float bevelHeight(texture2d<float, access::sample> field, int2 q, int2 last, float w, int c) {
    float d = clamp(-field.read(uint2(clamp(q, int2(0), last))).r / w, 0.0, 1.0);
    return (c == 0 ? d : c == 1 ? sin(d * M_PI_F / 2) : c == 2 ? smooth01(d) : 0.5 - 0.5 * cos(d * 6.2831853)) * w;
}
// aux = distance, size px, depth, light angle, altitude, shine, soft, highlight rgba, shadow rgba, contour
FX(fxBevel) {
    int2 at = int2(gid), size = int2(u.size) - 1; float w = max(p[0] * u.scale, 1.0); 
    #define H(q) bevelHeight(aux, q, size, w, int(p[14]))
    float2 g = float2(H(at + int2(1, 0)) - H(at - int2(1, 0)), H(at + int2(0, 1)) - H(at - int2(0, 1))) / 2 * p[1] / 100; float3 n = normalize(float3(-g, 1)); float a = deg(p[2]), e = deg(p[3]); float3 L = float3(cos(a) * cos(e), sin(a) * cos(e), sin(e)); float d = dot(n, L) - L.z, s = pow(saturate(dot(n, normalize(L + float3(0, 0, 1)))), 60.0) - pow(normalize(L + float3(0, 0, 1)).z, 60.0); 
    #undef H
    float4 c = src.read(gid); float3 v = c.rgb; v = mix(v, float3(p[6], p[7], p[8]) * c.a, saturate(d) * 0.85); v = mix(v, float3(p[10], p[11], p[12]) * c.a, saturate(-d) * 0.75); v += saturate(s) * p[4] / 100 * c.a; dst.write(mix(c, float4(v, c.a), 1.0), gid);
}
// depth px, angle, shade, fade, color mix, side rgba, taper
FX(fxExtrude) {
    float2 at = AT, d = float2(cos(deg(p[1])), sin(deg(p[1]))); float4 c = bounded(src, TEXEL), o = 0; int n = clamp(int(p[0] * u.scale), 1, 160); float taper = p[9] / 100; float2 mid = u.layerSize / 2; for (int i = 1; i <= n; i++) { float t = float(i) / n; float2 q = at - d * p[0] * t; q = mid + (q - mid) / (1 - taper * t * 0.5); float4 s = bounded(src, rasterUV(q, u)); if (s.a > 0.02) { float3 side = mix(unpremul(s).rgb, float3(p[5], p[6], p[7]), p[4] / 100) * (1 - p[2] / 100 * (0.35 + 0.65 * t)); float4 v = float4(side, 1) * s.a * (1 - p[3] / 100 * t); o = over(o, v); if (o.a > 0.99) break; } } dst.write(over(c, o), gid);
}
