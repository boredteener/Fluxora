#include "Common.h"

// FlowMotion: dense motion between two pictures, and new pictures built from it.
//
// Motion is stored in texture coordinates, so the same field works at every resolution: what sits at `x` in the
// first picture is found at `x + flow` in the second.

struct FlowUniforms { float2 size; float2 pad; float4 p; };

// MARK: Preparation

kernel void flowLuma(texture2d<float, access::sample> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]], uint2 gid [[thread_position_in_grid]]) {
    float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
    // Weights differ from true brightness so that edges between equally bright colors still show up.
    dst.write(float4(dot(src.sample(sClamp, uv).rgb, float3(0.32, 0.44, 0.24))), gid);
}

/// Stores value and slope together, so the solver reads one texture.
kernel void flowGradient(texture2d<float, access::sample> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]], uint2 gid [[thread_position_in_grid]]) {
    float2 t = 1 / float2(src.get_width(), src.get_height()), uv = (float2(gid) + 0.5) * t;
    float a = src.sample(sClamp, uv + float2(-1, -1) * t).r, b = src.sample(sClamp, uv + float2(0, -1) * t).r, c = src.sample(sClamp, uv + float2(1, -1) * t).r;
    float d = src.sample(sClamp, uv + float2(-1, 0) * t).r, m = src.sample(sClamp, uv).r, e = src.sample(sClamp, uv + float2(1, 0) * t).r;
    float f = src.sample(sClamp, uv + float2(-1, 1) * t).r, g = src.sample(sClamp, uv + float2(0, 1) * t).r, h = src.sample(sClamp, uv + float2(1, 1) * t).r;
    float gx = (3 * (c - a) + 10 * (e - d) + 3 * (h - f)) / 32, gy = (3 * (f - a) + 10 * (g - b) + 3 * (h - c)) / 32;
    dst.write(float4(m, gx, gy, 0), gid);
}

// MARK: Search

static float patchCost(texture2d<float, access::sample> A, texture2d<float, access::sample> B, float2 uv, float2 f, float2 t) {
    float sum = 0;
    for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++) {
        float2 q = uv + float2(x, y) * t;
        float3 d = abs(A.sample(sClamp, q).rgb - B.sample(sClamp, q + f).rgb);
        sum += min(d.x + (d.y + d.z) * 1.5, 0.5);
    }
    float2 to = uv + f, outside = max(max(-to, to - 1), 0.0) / t;
    return sum / 25 + min(length(outside), 4.0) * 0.01;
}

/// Picks the best of several starting motions: what the coarser level found here and around here, no motion at all,
/// and on the coarsest level every offset within a wide window. p: has coarse, search radius, offset penalty.
kernel void flowMatch(texture2d<float, access::sample> A [[texture(0)]], texture2d<float, access::sample> B [[texture(1)]],
                      texture2d<float, access::sample> coarse [[texture(2)]], texture2d<float, access::write> dst [[texture(3)]],
                      constant FlowUniforms &u [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    float2 t = 1 / u.size, uv = (float2(gid) + 0.5) * t;
    bool has = u.p.x > 0.5;
    float2 base = has ? coarse.sample(sClamp, uv).rg : float2(0), best = base;
    float cost = patchCost(A, B, uv, base, t);
    if (has) {
        float2 ct = 1 / float2(coarse.get_width(), coarse.get_height());
        for (int i = 0; i < 9; i++) {
            float2 f = i == 8 ? float2(0) : coarse.sample(sPoint, uv + ct * float2(cos(i * 0.7853982), sin(i * 0.7853982)) * 1.6).rg;
            float c = patchCost(A, B, uv, f, t) + (i == 8 ? 0.0015 : 0.003);
            if (c < cost) { cost = c; best = f; }
        }
    }
    int r = int(u.p.y);
    for (int y = -r; y <= r; y++) for (int x = -r; x <= r; x++) {
        if (x == 0 && y == 0) continue;
        float2 d = float2(x, y), f = base + d * t;
        float c = patchCost(A, B, uv, f, t) + length(d) * u.p.z;
        if (c < cost) { cost = c; best = f; }
    }
    dst.write(float4(best, 0, 0), gid);
}

/// Least squares step towards the exact motion. The average difference inside the window is removed first, so
/// changes in light do not turn into motion, and samples that disagree strongly count less.
/// p: window radius, damping.
kernel void flowRefine(texture2d<float, access::sample> A [[texture(0)]], texture2d<float, access::sample> B [[texture(1)]],
                       texture2d<float, access::read> flow [[texture(2)]], texture2d<float, access::write> dst [[texture(3)]],
                       constant FlowUniforms &u [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    float2 t = 1 / u.size, uv = (float2(gid) + 0.5) * t, f = flow.read(gid).rg;
    int r = int(u.p.x);
    float here = A.sample(sClamp, uv).r, W = 0, sxx = 0, sxy = 0, syy = 0, sxt = 0, syt = 0, sx = 0, sy = 0, st = 0;
    for (int y = -r; y <= r; y++) for (int x = -r; x <= r; x++) {
        float2 q = uv + float2(x, y) * t;
        float3 a = A.sample(sClamp, q).rgb;
        float it = a.x - B.sample(sClamp, q + f).r, dl = a.x - here;
        float w = exp(-float(x * x + y * y) / float(r * r) * 1.4) / (1 + dl * dl * 60) / (1 + it * it * 120);
        W += w; sx += w * a.y; sy += w * a.z; st += w * it;
        sxx += w * a.y * a.y; sxy += w * a.y * a.z; syy += w * a.z * a.z; sxt += w * a.y * it; syt += w * a.z * it;
    }
    float iw = 1 / max(W, 1e-5);
    sxx -= sx * sx * iw; sxy -= sx * sy * iw; syy -= sy * sy * iw; sxt -= sx * st * iw; syt -= sy * st * iw;
    float damp = u.p.y * W;
    sxx += damp; syy += damp;
    float det = sxx * syy - sxy * sxy;
    float2 d = det > 1e-14 ? float2(syy * sxt - sxy * syt, sxx * syt - sxy * sxt) / det : float2(0);
    float l = length(d);
    if (l > 1.2) d *= 1.2 / l;
    dst.write(float4(f + d * t, 0, 0), gid);
}

/// How much detail a spot has. Motion measured on detail is certain, motion measured on a plain surface is a guess.
static float detail(float2 slope) { return saturate(length(slope) * 24); }

/// Edge aware smoothing. Motion spreads across similar colors and stops at outlines. Places where the two pictures
/// do not match are replaced by their neighbours, and plain surfaces such as sky follow the detail around them.
/// p: step, colour range, strength.
kernel void flowSmooth(texture2d<float, access::sample> A [[texture(0)]], texture2d<float, access::sample> B [[texture(1)]],
                       texture2d<float, access::sample> flow [[texture(2)]], texture2d<float, access::write> dst [[texture(3)]],
                       constant FlowUniforms &u [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    float2 t = 1 / u.size, uv = (float2(gid) + 0.5) * t, own = flow.sample(sPoint, uv).rg, sum = 0;
    float here = A.sample(sClamp, uv).r, total = 0, range = 1 / max(u.p.y * u.p.y, 1e-6);
    for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++) {
        float2 q = uv + float2(x, y) * t * u.p.x;
        if (any(q < 0) || any(q > 1)) continue;
        float2 f = flow.sample(sPoint, q).rg;
        float3 a = A.sample(sClamp, q).rgb;
        float dl = a.x - here, e = a.x - B.sample(sClamp, q + f).r;
        float w = exp(-float(x * x + y * y) * 0.3 - dl * dl * range) / (1 + e * e * 400) * (0.02 + detail(a.yz));
        sum += f * w; total += w;
    }
    dst.write(float4(mix(own, sum / max(total, 1e-6), u.p.z), 0, 0), gid);
}

/// Certainty of the motion at one place. x: along the strongest slope, y: across it, zw: direction of the strongest slope.
/// Corners and texture are certain in both directions, an edge in one, a plain surface in none.
static float4 certainty(texture2d<float, access::sample> A, float2 uv, float2 t) {
    float xx = 0, yy = 0, xy = 0;
    for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++) {
        float2 s = A.sample(sClamp, uv + float2(x, y) * t).gb;
        xx += s.x * s.x; yy += s.y * s.y; xy += s.x * s.y;
    }
    xx /= 25; yy /= 25; xy /= 25;
    float m = (xx + yy) / 2, d = sqrt(max((xx - yy) * (xx - yy) / 4 + xy * xy, 0.0)), a = m + d, b = max(m - d, 0.0);
    float2 n = abs(xy) > 1e-12 ? normalize(float2(a - yy, xy)) : xx >= yy ? float2(1, 0) : float2(0, 1);
    return float4(a * a / (a * a + 4e-9), b * b / (b * b + 4e-9), n);
}

/// First step of spreading: every vector with a weight that says how certain it is.
kernel void flowWeigh(texture2d<float, access::sample> A [[texture(0)]], texture2d<float, access::sample> B [[texture(1)]],
                      texture2d<float, access::sample> flow [[texture(2)]], texture2d<float, access::write> dst [[texture(3)]],
                      constant FlowUniforms &u [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    float2 t = 1 / u.size, uv = (float2(gid) + 0.5) * t, f = flow.sample(sPoint, uv).rg, to = uv + f;
    float e = A.sample(sClamp, uv).r - B.sample(sClamp, to).r, c = certainty(A, uv, t).y / (1 + e * e * 400);
    if (any(to < 0) || any(to > 1)) c *= 0.1;
    dst.write(float4(f, max(c, 1e-3), 1), gid);
}

/// Half size version in which certain vectors count more.
kernel void flowPull(texture2d<float, access::read> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]], uint2 gid [[thread_position_in_grid]]) {
    int2 limit = int2(src.get_width(), src.get_height()) - 1; float2 sum = 0; float total = 0;
    const float k[4] = { 1, 3, 3, 1 };
    for (int y = 0; y < 4; y++) for (int x = 0; x < 4; x++) {
        float4 s = src.read(uint2(clamp(int2(gid) * 2 + int2(x, y) - 1, int2(0), limit)));
        float w = k[x] * k[y] * s.z;
        sum += s.xy * w; total += w;
    }
    dst.write(float4(sum / max(total, 1e-6), clamp(total / 64 * 2, 1e-3, 1.0), 1), gid);
}

/// Way back up: uncertain vectors take over what the wider neighbourhood says.
kernel void flowPush(texture2d<float, access::read> own [[texture(0)]], texture2d<float, access::sample> wide [[texture(1)]], texture2d<float, access::write> dst [[texture(2)]], uint2 gid [[thread_position_in_grid]]) {
    float4 s = own.read(gid);
    float2 uv = (float2(gid) + 0.5) / float2(own.get_width(), own.get_height());
    dst.write(float4(mix(wide.sample(sClamp, uv).xy, s.xy, smoothstep(0.0, 0.6, s.z)), s.z, 1), gid);
}

/// Puts the spread motion in place, but keeps what each pixel knows for itself. An edge knows its movement in one direction only.
kernel void flowSettle(texture2d<float, access::sample> A [[texture(0)]], texture2d<float, access::sample> B [[texture(1)]],
                       texture2d<float, access::sample> flow [[texture(2)]], texture2d<float, access::sample> wide [[texture(3)]], texture2d<float, access::write> dst [[texture(4)]],
                       constant FlowUniforms &u [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    float2 t = 1 / u.size, uv = (float2(gid) + 0.5) * t, f = flow.sample(sPoint, uv).rg * u.size, w = wide.sample(sPoint, uv).rg * u.size, d = f - w;
    float e = A.sample(sClamp, uv).r - B.sample(sClamp, uv + f * t).r, match = 1 / (1 + e * e * 400);
    float4 c = certainty(A, uv, t);
    float2 n = c.zw, s = float2(-n.y, n.x);
    dst.write(float4((w + (n * dot(d, n) * c.x + s * dot(d, s) * c.y) * match) * t, 0, 0), gid);
}

/// Weighted median over a wide window: every vector votes, weighted by how much its pixel belongs to the same surface.
/// Unlike an average it never invents a motion between two objects, so outlines come out clean. p: step, colour range.
kernel void flowMedian(texture2d<float, access::sample> A [[texture(0)]], texture2d<float, access::sample> B [[texture(1)]],
                       texture2d<float, access::sample> flow [[texture(2)]], texture2d<float, access::write> dst [[texture(3)]],
                       constant FlowUniforms &u [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    float2 t = 1 / u.size, uv = (float2(gid) + 0.5) * t, v[25]; float w[25];
    float here = A.sample(sClamp, uv).r, range = 1 / max(u.p.y * u.p.y, 1e-6);
    int n = 0;
    for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++) {
        float2 q = clamp(uv + float2(x, y) * t * u.p.x, t * 0.5, 1 - t * 0.5), f = flow.sample(sPoint, q).rg;
        float3 a = A.sample(sClamp, q).rgb;
        float dl = a.x - here, e = a.x - B.sample(sClamp, q + f).r;
        v[n] = f * u.size;
        w[n++] = exp(-float(x * x + y * y) * 0.08 - dl * dl * range) / (1 + e * e * 600) * (0.06 + detail(a.yz));
    }
    int best = 12; float low = 1e20;
    for (int i = 0; i < 25; i++) {
        float s = 0;
        for (int j = 0; j < 25; j++) s += w[j] * length(v[i] - v[j]);
        if (i == 12) s *= 0.97;
        if (s < low) { low = s; best = i; }
    }
    dst.write(float4(v[best] * t, 0, 0), gid);
}

/// Reads a motion field in pixels, as Vision delivers it. p: sign and scale to texture coordinates.
kernel void flowImport(texture2d<float, access::read> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                       constant FlowUniforms &u [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    dst.write(float4(src.read(gid).rg * u.p.xy, 0, 0), gid);
}

// MARK: New pictures

/// Sends every motion vector to where its pixel will be at time t. Several may land on one spot, and the most
/// believable wins: a surface seen in both pictures beats one that is about to be covered. p: t, uses mask, width, height.
kernel void flowSplat(texture2d<float, access::read> flow [[texture(0)]], texture2d<float, access::sample> back [[texture(1)]],
                      texture2d<float, access::sample> mask [[texture(2)]], constant FlowUniforms &u [[buffer(0)]],
                      device atomic_uint *out [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {
    int w = int(u.p.z), h = int(u.p.w);
    if (int(gid.x) >= w || int(gid.y) >= h) return;
    float2 f = flow.read(gid).rg, uv = (float2(gid) + 0.5) / u.size, to = uv + f;
    float2 e = (f + back.sample(sClamp, to).rg) * u.size;
    float confidence = 1 / (1 + dot(e, e) * 0.5);
    if (any(to < 0) || any(to > 1)) confidence *= 0.5;
    float priority = confidence;
    if (u.p.y > 0.5) priority = confidence * 0.5 + mask.sample(sClamp, uv).r * 0.5;
    uint index = gid.y * uint(w) + gid.x, rank = max(uint(priority * 63), 1u);
    float2 at = (uv + f * u.p.x) * u.size - 0.5, base = floor(at), k = at - base;
    for (int i = 0; i < 4; i++) {
        int2 c = int2(i & 1, i >> 1), q = int2(base) + c;
        float share = (c.x ? k.x : 1 - k.x) * (c.y ? k.y : 1 - k.y);
        if (share < 0.02 || q.x < 0 || q.y < 0 || q.x >= w || q.y >= h) continue;
        atomic_fetch_max_explicit(&out[q.y * w + q.x], (rank << 26) | (min(uint(share * 4), 3u) << 24) | index, memory_order_relaxed);
    }
}

/// Merges both directions. Result: motion from first to second picture at time t, confidence, filled.
kernel void flowResolve(texture2d<float, access::read> ab [[texture(0)]], texture2d<float, access::read> ba [[texture(1)]], texture2d<float, access::write> dst [[texture(2)]],
                        constant FlowUniforms &u [[buffer(0)]], const device uint *first [[buffer(1)]], const device uint *second [[buffer(2)]], uint2 gid [[thread_position_in_grid]]) {
    uint w = uint(u.size.x), h = uint(u.size.y);
    if (gid.x >= w || gid.y >= h) return;
    uint k = gid.y * w + gid.x, a = first[k], b = second[k], mask = 0xFFFFFFu;
    if (a == 0 && b == 0) { dst.write(float4(0), gid); return; }
    float2 fa = a ? ab.read(uint2((a & mask) % w, (a & mask) / w)).rg : float2(0), fb = b ? -ba.read(uint2((b & mask) % w, (b & mask) / w)).rg : float2(0);
    float pa = float(a >> 26) / 63, pb = float(b >> 26) / 63;
    float2 m = a == 0 ? fb : b == 0 ? fa : float2(0);
    if (a && b) m = length((fa - fb) * u.size) < 1.5 ? mix(fa, fb, pb / max(pa + pb, 1e-4)) : (pa >= pb ? fa : fb);
    dst.write(float4(m, max(pa, pb), 1), gid);
}

/// Fills gaps from the closest known motion. Slower neighbours count more, because gaps open behind moving things. p: step.
kernel void flowFill(texture2d<float, access::read> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                     constant FlowUniforms &u [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    float4 c = src.read(gid);
    if (c.w > 0.5) { dst.write(c, gid); return; }
    int2 size = int2(u.size), s = int2(int(u.p.x));
    float3 sum = 0; float total = 0;
    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) {
        int2 q = int2(gid) + int2(x, y) * s;
        if ((x == 0 && y == 0) || any(q < 0) || any(q >= size)) continue;
        float4 n = src.read(uint2(q));
        float w = n.w / (1 + dot(n.xy * u.size, n.xy * u.size) * 0.05) * (x == 0 || y == 0 ? 1.0 : 0.7);
        sum += n.xyz * w; total += w;
    }
    dst.write(total > 0 ? float4(sum.xy / total, sum.z / total * 0.6, 1) : float4(0), gid);
}

/// Vector median: keeps the neighbour that agrees best with the others, which removes stray vectors but keeps outlines. p: step.
kernel void flowTidy(texture2d<float, access::read> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                     constant FlowUniforms &u [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    int2 limit = int2(u.size) - 1; float4 n[9]; int k = 0;
    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) n[k++] = src.read(uint2(clamp(int2(gid) + int2(x, y) * int(u.p.x), int2(0), limit)));
    int best = 4; float low = 1e9;
    for (int i = 0; i < 9; i++) { float s = 0; for (int j = 0; j < 9; j++) s += length((n[i].xy - n[j].xy) * u.size); if (i == 4) s *= 0.9; if (s < low) { low = s; best = i; } }
    dst.write(float4(n[best].xy, n[4].z, 1), gid);
}

/// Sharp resampling with the Catmull-Rom curve in nine linear taps, limited to the range of the nearest pixels.
static float4 sampleSharp(texture2d<float, access::sample> s, float2 uv) {
    float2 size = float2(s.get_width(), s.get_height()), x = uv * size - 0.5, i = floor(x), f = x - i;
    float2 w0 = f * (-0.5 + f * (1 - 0.5 * f)), w1 = 1 + f * f * (-2.5 + 1.5 * f), w2 = f * (0.5 + f * (2 - 1.5 * f)), w3 = f * f * (-0.5 + 0.5 * f);
    float2 w12 = w1 + w2, p0 = (i - 0.5) / size, p12 = (i + 0.5 + w2 / w12) / size, p3 = (i + 2.5) / size;
    float4 c = s.sample(sClamp, float2(p12.x, p0.y)) * w12.x * w0.y + s.sample(sClamp, float2(p0.x, p12.y)) * w0.x * w12.y + s.sample(sClamp, p12) * w12.x * w12.y
        + s.sample(sClamp, float2(p3.x, p12.y)) * w3.x * w12.y + s.sample(sClamp, float2(p12.x, p3.y)) * w12.x * w3.y;
    float total = w12.x * w0.y + w0.x * w12.y + w12.x * w12.y + w3.x * w12.y + w12.x * w3.y;
    return max(c / total, 0.0);
}

/// How far each picture can be trusted at time t: x and y for the pixel itself, z for the best spot close by.
/// A thin line of doubt along an outline is normal and must not trigger the fallback; a whole area of it should. p: t.
kernel void flowTrust(texture2d<float, access::sample> motion [[texture(0)]], texture2d<float, access::sample> ab [[texture(1)]], texture2d<float, access::sample> ba [[texture(2)]],
                      texture2d<float, access::write> dst [[texture(3)]], constant FlowUniforms &u [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    float2 k = 1 / u.size, uv = (float2(gid) + 0.5) * k, sum = 0; float t = u.p.x, best = 0;
    for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++) {
        float2 q = uv + float2(x, y) * k * 2, m = motion.sample(sPoint, q).xy;
        float2 da = (ab.sample(sClamp, q - m * t).rg - m) * u.size, db = (ba.sample(sClamp, q + m * (1 - t)).rg + m) * u.size;
        float2 v = float2(exp(-dot(da, da) * 0.12), exp(-dot(db, db) * 0.12));
        best = max(best, max(v.x, v.y));
        if (abs(x) < 2 && abs(y) < 2) sum += v * (x == 0 && y == 0 ? 4.0 : x == 0 || y == 0 ? 2.0 : 1.0);
    }
    dst.write(float4(sum / 16, best, 1), gid);
}

/// Builds the picture at time t. p: t, artifact reduction.
kernel void flowSynthesize(texture2d<float, access::sample> a [[texture(0)]], texture2d<float, access::sample> b [[texture(1)]], texture2d<float, access::sample> motion [[texture(2)]],
                           texture2d<float, access::sample> trust [[texture(3)]], texture2d<float, access::write> dst [[texture(4)]],
                           constant FlowUniforms &u [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    float2 uv = (float2(gid) + 0.5) / u.size; float t = u.p.x;
    float4 m = motion.sample(sClamp, uv);
    float2 ua = uv - m.xy * t, ub = uv + m.xy * (1 - t);
    // A picture is trusted here if its own motion agrees that this pixel came from there.
    float3 v = trust.sample(sClamp, uv).rgb; float va = v.x, vb = v.y;
    float2 px = 2 / u.size, ia = smoothstep(-px, px, min(ua, 1 - ua)), ib = smoothstep(-px, px, min(ub, 1 - ub));
    va *= ia.x * ia.y; vb *= ib.x * ib.y;
    float wa = (1 - t) * (va + 0.002), wb = t * (vb + 0.002);
    float4 ca = sampleSharp(a, ua), cb = sampleSharp(b, ub), c = (ca * wa + cb * wb) / (wa + wb);
    // Where neither picture is trusted, or both are but they still differ, a plain dissolve hides the mistake.
    float differ = smoothstep(0.12, 0.45, length(ca.rgb - cb.rgb)) * min(va, vb), doubt = saturate(1 - v.z * 1.6);
    float r = smooth01(saturate(doubt + differ * 0.6)) * u.p.y;
    if (r > 0.003) c = mix(c, mix(a.sample(sClamp, uv), b.sample(sClamp, uv), t), r);
    dst.write(c, gid);
}
