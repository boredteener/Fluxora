#include "Common.h"

#define AT layerPoint(gid, u)
#define PICK(pt) src.sample(sClamp, rasterUV(pt, u))

static inline float rnd(float a, float b, float c) { return hash3(float3(a, b, c)); }
static inline float3 toYIQ(float3 c) { return float3(dot(c, float3(0.299, 0.587, 0.114)), dot(c, float3(0.596, -0.274, -0.322)), dot(c, float3(0.211, -0.523, 0.312))); }
static inline float3 fromYIQ(float3 c) { return float3(c.x + 0.956 * c.y + 0.619 * c.z, c.x - 0.272 * c.y - 0.647 * c.z, c.x - 1.106 * c.y + 1.703 * c.z); }

// amount px, angle, mode, softness
FX(fxRGBSplit) {
    float2 at = AT, uv = TEXEL, d; int m = int(p[2]);
    if (m == 1) d = (at - u.layerSize / 2) / (length(u.layerSize) / 2) * p[0]; else d = float2(cos(deg(p[1])), sin(deg(p[1]))) * p[0];
    d *= u.scale / u.size;
    float2 a = d, b = m == 2 ? rotate2(d * u.size, 2.0944) / u.size : float2(0), c = m == 2 ? rotate2(d * u.size, -2.0944) / u.size : -d;
    int n = p[3] > 0 ? 8 : 1; float4 o = 0;
    for (int i = 0; i < n; i++) {
        float k = n == 1 ? 1 : 1 + (float(i) / float(n - 1) - 0.5) * p[3] / 50;
        float4 r = src.sample(sClamp, uv + a * k), g = src.sample(sClamp, uv + b * k), l = src.sample(sClamp, uv + c * k);
        o += float4(r.r, g.g, l.b, max3(r.a, g.a, l.a));
    }
    dst.write(o / float(n), gid);
}

// strength, block px, bursts per second, color corruption, seed, speed fps
FX(fxDigitalGlitch) {
    float2 at = AT; float k = p[0] / 100, tick = floor(u.time * max(p[5], 1.0)), sd = p[4] * 37, slot = floor(u.time * p[2]), on = rnd(slot, sd, 1) < 0.6 && fract(u.time * p[2]) < 0.35 + 0.5 * rnd(slot, sd, 2) ? 1 : 0;
    if (p[2] <= 0) on = 1;
    float2 cell = float2(p[1] * (1 + 4 * floor(rnd(floor(at.y / p[1]), tick, sd) * 3)), p[1]), b = floor(at / cell); float r = rnd(b.x + b.y * 57, tick, sd + 3), strip = floor(at.y / (p[1] * 0.37)), s = rnd(strip, tick, sd + 4);
    float2 o = 0; if (r < 0.16 * k) o = (hash22(b + tick) - 0.5) * float2(9, 2) * p[1]; if (s < 0.22 * k) o.x += (rnd(strip, tick, sd + 5) - 0.5) * u.layerSize.x * 0.22; o *= on;
    float split = on * k * p[3] / 100 * u.layerSize.x * 0.012 * (s < 0.4 ? 2.5 : 0.5); float4 c = PICK(at + o); c.r = PICK(at + o + float2(split, 0)).r; c.b = PICK(at + o - float2(split, 0)).b;
    float q = rnd(b.x * 3 + b.y, tick, sd + 8); if (on > 0 && q < 0.05 * k * p[3] / 50) { int w = int(q * 1e4) % 4; c.rgb = w == 0 ? c.a - c.rgb : w == 1 ? c.gbr : w == 2 ? floor(c.rgb * 3) / 3 : c.a * hsv2rgb(float3(rnd(b.x, b.y, tick), 0.9, 1)); }
    dst.write(c, gid);
}

// bleed px, jitter px, noise, tracking, ringing, saturation, seed
FX(fxVHS) {
    float2 at = AT; float y = at.y / u.layerSize.y, line = floor(y * 480), f = u.frame, sd = p[6] * 31, tk = p[3] / 100;
    float off = (noise3(float3(y * 22, u.time * 7, sd)) * 0.7 + (rnd(line, f, sd) - 0.5) * 0.5) * p[1];
    float head = smoothstep(0.962, 0.985, y + (rnd(f, 1, sd) - 0.5) * 0.008) * tk; off += head * (45 + 60 * noise3(float3(line * 0.35, f, sd)));
    float band = abs(fract(y - u.time * 0.09 + rnd(floor(u.time / 6), 2, sd)) - 0.5), tr = smoothstep(0.05, 0.0, band) * tk * step(0.45, rnd(floor(u.time / 3), 3, sd) + tk * 0.4); off += tr * (rnd(line, f, sd + 2) - 0.5) * 110;
    float2 uv = rasterUV(at + float2(off, 0), u); float px = u.scale / u.size.x * u.layerSize.x / 720; float4 base = src.sample(sClamp, uv);
    float Y = 0, wy = 0; float2 C = 0; float wc = 0;
    for (int i = -8; i <= 8; i++) { float t = float(i); float2 q = toYIQ(src.sample(sClamp, uv + float2((t / 8 - 0.7) * p[0] * u.scale / u.size.x, 0)).rgb).yz; float w = exp(-t * t / 28); C += q * w; wc += w; if (abs(i) <= 3) { float g = exp(-t * t / 2.5); Y += toYIQ(src.sample(sClamp, uv + float2(t * px, 0)).rgb).x * g; wy += g; } }
    Y /= wy; C /= wc; float echo = toYIQ(src.sample(sClamp, uv - float2(5 * px, 0)).rgb).x; Y += (Y - echo) * p[4] / 100 * 0.7; C *= p[5] / 100;
    float n = rnd(floor(at.x / (u.layerSize.x / 720) / 2), line, f + sd) - 0.5; Y += n * p[2] / 100 * 0.35 * (1.2 - Y) + (head + tr) * (n * 1.1 + 0.12); C += (float2(rnd(floor(at.x / 14), floor(line / 2), f), rnd(floor(at.x / 14), floor(line / 2), f + 9)) - 0.5) * p[2] / 100 * 0.16; C *= 1 - saturate(head + tr) * 0.8;
    float dash = step(0.9992 - p[2] / 100 * 0.0016, rnd(line, f, sd + 5)) * step(rnd(line, f, 6), at.x / u.layerSize.x) * smoothstep(0.3, 0.0, at.x / u.layerSize.x - rnd(line, f, 6)); Y += dash * 0.6 * base.a;
    dst.write(float4(fromYIQ(float3(Y * 0.95 + 0.03 * base.a, C)), base.a), gid);
}

// aux = glow, curvature, mask type, mask px, mask strength, scan px, scan strength, glow, corner darkness, brightness
FX(fxCRT) {
    float2 at = AT, v = (at / u.layerSize - 0.5) * 2; float k = p[0] / 100 * 0.25; float2 w = v * (1 + k * float2(v.y * v.y, v.x * v.x)); float2 inside = smoothstep(1.0, 1.0 - 3 / u.layerSize, abs(w)); float2 q = (w / 2 + 0.5) * u.layerSize;
    float4 c = PICK(q); float3 l = toLinear(c.rgb); float lum = luma(l), beam = mix(0.9, 1.5, saturate(lum)); float sy = fract(q.y / max(p[4], 0.5)) - 0.5; float scan = exp(-sy * sy * 9 / beam); l *= mix(1.0, scan * 1.35, p[5] / 100);
    float3 m = 1; float cell = max(p[2], 0.6), x = q.x / cell; int t = int(p[1]);
    if (t == 0) { float a = fract(x) * 3; m = float3(a < 1, a >= 1 && a < 2, a >= 2); }
    else if (t == 1) { float row = floor(q.y / (cell * 0.67)); float2 d = float2(fract(x + 0.5 * fmod(row, 2.0)) * 3, fract(q.y / (cell * 0.67))); float dot_ = 1 - smoothstep(0.32, 0.52, length((float2(fract(d.x), d.y) - 0.5) * float2(1, 0.9))); m = float3(d.x < 1, d.x >= 1 && d.x < 2, d.x >= 2) * dot_ * 1.4; }
    else { float col = floor(x); float a = fract(x) * 3; m = float3(a < 1, a >= 1 && a < 2, a >= 2) * step(0.14, fract(q.y / (cell * 1.7) + 0.5 * fmod(col, 2.0))); }
    l *= mix(float3(1), m * 2.4, p[3] / 100); l += toLinear(aux.sample(sClamp, rasterUV(q, u)).rgb) * p[6] / 100; l *= 1 - pow(length(v) / 1.42, 3.0) * p[7] / 100; l *= exp2(p[8] / 50);
    float a = inside.x * inside.y; dst.write(float4(toGamma(l) * a, max(c.a, 0.0) * a), gid);
}

// spacing px, thickness, darkness, angle, scroll px/s, softness, color
FX(fxScanlines) {
    float2 at = AT, d = float2(-sin(deg(p[3])), cos(deg(p[3]))); float x = abs(fract((dot(at, d) - u.time * p[4]) / max(p[0], 0.5)) - 0.5) * 2, t = p[1] / 100, f = max(p[5] / 100, 2 / max(p[0] * u.scale, 1.0)); float line = 1 - smoothstep(t - f, t + f, x);
    float4 c = src.sample(sClamp, TEXEL); dst.write(float4(mix(c.rgb, float3(p[6], p[7], p[8]) * c.a, line * p[2] / 100), c.a), gid);
}

// thick bend, fine bend, speed, roll speed, static, seed
FX(fxBadTV) {
    float2 at = AT; float y = at.y / u.layerSize.y, t = u.time * p[2], sd = p[5] * 13; float n1 = noise3(float3(y * 3 - t, sd, t * 0.4)), n2 = noise3(float3(y * 60, t * 9, sd)); float bend = sign(n1) * pow(abs(n1), 2.2) * p[0] / 100 * 2.6 + n2 * p[1] / 100 * 0.1; float2 uv = float2(at.x / u.layerSize.x + bend * 0.3, y - u.time * p[3]);
    uv.y = fract(uv.y); float k = abs(bend) * 0.06; float4 c = src.sample(sMirror, rasterUV(uv * u.layerSize, u)); c.r = src.sample(sMirror, rasterUV((uv + float2(k, 0)) * u.layerSize, u)).r; c.b = src.sample(sMirror, rasterUV((uv - float2(k, 0)) * u.layerSize, u)).b;
    float s = rnd(floor(at.x / 2), floor(at.y / 2), u.frame) - 0.5; c.rgb += s * p[4] / 100 * c.a * (0.4 + saturate(abs(bend) * 5)); dst.write(c, gid);
}

// Three inputs: the held frame, motion from now to the held frame, and the current frame.
// block px, drag, refresh, seed, moving parts only
kernel void fxDatamosh(texture2d<float, access::sample> held [[texture(0)]], texture2d<float, access::sample> flow [[texture(1)]], texture2d<float, access::sample> now [[texture(2)]],
                       texture2d<float, access::write> dst [[texture(3)]], constant FXUniforms &u [[buffer(0)]], constant float *p [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {
    float2 at = AT, b = floor(at / p[0]), mid = rasterUV((b + 0.5) * p[0], u), uv = TEXEL; float2 v = 0;
    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) v += flow.sample(sClamp, mid + float2(x, y) * p[0] * 0.3 * u.scale / u.size).rg / 9;
    float r = hash2(b + p[3] * 53 + floor(u.time * 3) * 7); float moving = length(v * u.size / u.scale); bool fresh = r < p[2] / 100 || (p[4] > 0.5 && moving < 2);
    float4 c = held.sample(sMirror, uv + v * p[1] / 100), n = now.sample(sClamp, uv); dst.write(fresh ? n : c, gid);
}

// scratches, dust, hairs, flicker, weave px, seed, fade
FX(fxFilmDamage) {
    float f = floor(u.time * 18), sd = p[5] * 17; float2 at = AT + (float2(rnd(f, 1, sd), rnd(f, 2, sd)) - 0.5) * p[4]; float4 c = PICK(at); float3 l = c.rgb; float2 uv = at / u.layerSize; float aspect = u.layerSize.x / u.layerSize.y;
    for (int i = 0; i < 6; i++) { float life = floor(u.time * 1.5 + i * 0.37), x = rnd(float(i), life, sd) + noise3(float3(uv.y * 1.5, u.time * 2, i)) * 0.004 + (rnd(f, i, sd) - 0.5) * 0.002; if (rnd(float(i), life, sd + 4) < p[0] / 100) { float w = (0.4 + rnd(i, life, 7)) / u.layerSize.x * 1.4, k = smoothstep(w, 0.0, abs(uv.x - x)) * (0.45 + 0.55 * noise3(float3(uv.y * 9, f, i))); l = mix(l, rnd(i, life, 9) < 0.6 ? float3(c.a) : float3(0), saturate(k) * 0.8); } }
    for (int s = 0; s < 2; s++) { float g = s == 0 ? 11 : 34; float2 q = uv * float2(aspect, 1) * g, id = floor(q), o = hash22(id + f * 13 + s * 91), d = q - id - 0.2 - o * 0.6; if (hash2(id + f * 7 + s * 31 + sd) < p[1] / 100 * (s == 0 ? 0.05 : 0.09)) { float a = atan2(d.y, d.x), rr = (s == 0 ? 0.05 : 0.1) * (0.5 + o.x) * (1 + 0.45 * noise3(float3(cos(a) * 2, sin(a) * 2, o.y * 40))); l = mix(l, o.y < 0.55 ? float3(c.a) : float3(0), smoothstep(rr, rr * 0.6, length(d)) * 0.9); } }
    for (int i = 0; i < 3; i++) if (rnd(f, i, sd + 20) < p[2] / 100 * 0.6) { float2 o = float2(rnd(f, i, 21), rnd(f, i, 22)), d = (uv - o) * float2(aspect, 1); d = rotate2(d, rnd(f, i, 23) * 6.28); float len = 0.03 + 0.07 * rnd(f, i, 24), bend = d.x * d.x * (rnd(f, i, 25) - 0.5) * 14 + sin(d.x * 60) * 0.0015; l *= 1 - smoothstep(0.0016, 0.0006, abs(d.y - bend)) * step(abs(d.x), len) * 0.85; }
    float fl = 1 + (rnd(f, 30, sd) - 0.5) * p[3] / 100 * 0.6; float g = luma(l); l = mix(l, float3(g * 1.02 + 0.04 * c.a, g * 0.96 + 0.03 * c.a, g * 0.82 + 0.02 * c.a), p[6] / 100) * fl; dst.write(float4(l, c.a), gid);
}

// amount, size px, color, bars, seed
FX(fxStatic) {
    float2 at = AT, b = floor(at / float2(max(p[1], 0.5) * 1.7, max(p[1], 0.5))); float f = u.frame + p[4] * 101; float3 n = float3(rnd(b.x, b.y, f), rnd(b.x, b.y, f + 1e4), rnd(b.x, b.y, f + 2e4)); n = mix(float3(n.x), n, p[2] / 100); n = pow(n, 1.6);
    float y = at.y / u.layerSize.y, bars = 0.5 + 0.5 * noise3(float3(y * 5 - u.time * 3, u.time, p[4])) * 1.6; float4 c = src.sample(sClamp, TEXEL); float k = p[0] / 100 * mix(1.0, saturate(bars), p[3] / 100); dst.write(float4(mix(c.rgb, n * c.a, k), c.a), gid);
}

// bits, pixel px, bit shift, mask
FX(fxBitCrush) {
    float s = max(p[1], 1 / u.scale); float2 at = (floor(AT / s) + 0.5) * s; float4 c = unpremul(PICK(at)); float n = exp2(p[0]) - 1; uint3 v = uint3(saturate(c.rgb) * 255 + 0.5); uint sh = uint(p[2]); v = ((v << sh) | (v >> (8 - min(sh, 8u)))) & 255u; uint x = uint(p[3]); if (x > 0) v ^= x;
    float3 o = floor(float3(v) / 255 * n + 0.5) / max(n, 1.0); dst.write(float4(o * c.a, c.a), gid);
}

// aux = other field, line px, offset px, soften, darken second field
FX(fxInterlace) {
    float2 at = AT, uv = TEXEL; float line = floor(at.y / max(p[0], 1 / u.scale)); bool odd = fmod(abs(line), 2.0) > 0.5; float dx = p[1] * u.scale / u.size.x; float4 a = src.sample(sClamp, uv), b = aux.sample(sClamp, uv + float2(dx, 0)); b.rgb *= 1 - p[3] / 100; float4 c = odd ? b : a; dst.write(mix(c, (a + b) / 2, p[2] / 100), gid);
}

/// One thread sorts one whole line. Pixels inside a run go into 128 brightness bins as linked lists, which are then
/// read back in order, so any run length sorts in linear time.
kernel void pixelSort(texture2d<float, access::read> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]], constant float *p [[buffer(0)]], device ushort *links [[buffer(1)]], uint line [[thread_position_in_grid]]) {
    // low, high, longest run in pixels, vertical, reverse, sort by, seed, randomness
    bool vertical = p[3] > 0.5, reverse = p[4] > 0.5; uint n = vertical ? src.get_height() : src.get_width(); device ushort *next = links + line * n; int by = int(p[5]); ushort head[128], tail[128]; uint i = 0; float limit = max(p[2], 1.0);
    #define CELL(k) (vertical ? uint2(line, k) : uint2(k, line))
    while (i < n) {
        float4 c = src.read(CELL(i)); float l = luma(c.rgb); if (l < p[0] || l > p[1] || c.a < 0.01) { dst.write(c, CELL(i)); i++; continue; }
        uint most = uint(max(2.0, limit * (1 - p[7] * hash3(float3(line, i, p[6]))))), start = i; for (int b = 0; b < 128; b++) head[b] = 0xffff;
        while (i < n && i - start < most) {
            c = src.read(CELL(i)); l = luma(c.rgb); if (l < p[0] || l > p[1] || c.a < 0.01) break; float3 h = by == 0 ? float3(0) : rgb2hsl(saturate(c.rgb)); float key = by == 0 ? l : by == 1 ? h.x : h.y; int b = clamp(int(key * 127), 0, 127); if (reverse) b = 127 - b;
            next[i] = 0xffff; if (head[b] == 0xffff) head[b] = ushort(i); else next[tail[b]] = ushort(i); tail[b] = ushort(i); i++;
        }
        uint at = start; for (int b = 0; b < 128; b++) for (ushort k = head[b]; k != 0xffff; k = next[k]) { dst.write(src.read(CELL(uint(k))), CELL(at)); at++; }
    }
    #undef CELL
}

static float dctBasis(int n, int k) { return cos((2 * n + 1) * k * M_PI_F / 16) * (k == 0 ? 0.35355339 : 0.5); }

// stage 0 row transform, 1 column transform and quantise, 2 column inverse, 3 row inverse. strength, chroma loss, errors, seed
FX(fxDCT) {
    int stage = int(p[0]); bool row = stage == 0 || stage == 3, inverse = stage >= 2; int2 at = int2(gid), size = int2(u.size); int k = row ? at.x & 7 : at.y & 7, start = (row ? at.x : at.y) - k; float3 sum = 0;
    for (int n = 0; n < 8; n++) { int2 q = row ? int2(start + n, at.y) : int2(at.x, start + n); float3 v = src.read(uint2(clamp(q, int2(0), size - 1))).rgb; if (stage == 0) v = toYIQ(v); sum += v * (inverse ? dctBasis(k, n) : dctBasis(n, k)); }
    if (stage == 1) {
        float2 id = float2(at / 8); float s = pow(p[1] / 100, 1.6); int f = (at.x & 7) + (at.y & 7); float3 q = (0.004 + s * 0.55 * (1 + f * 0.55)) * float3(1, 1 + p[2] / 25, 1 + p[2] / 25); sum = round(sum / q) * q;
        float e = p[3] / 100, r = hash3(float3(id, floor(u.time * 8) + p[4] * 61)); if (r < e * 0.25) { if (f == 0) sum += (float3(hash2(id + 3), hash2(id + 5), hash2(id + 7)) - 0.5) * float3(3, 1.5, 1.5); else if (f < 3) sum *= 1 + r * 16; }
    }
    if (stage == 3) sum = fromYIQ(sum); float a = src.read(gid).a; dst.write(float4(stage == 3 ? clamp(sum, 0.0, max(a, 0.0)) : sum, a), gid);
}

// strength, bands, rate, black out, seed
FX(fxSignalLoss) {
    float2 at = AT; float t = floor(u.time * p[2]), sd = p[4] * 23, y = at.y / u.layerSize.y, k = p[0] / 100; float hit = 0, shift = 0;
    for (int i = 0; i < int(p[1]); i++) { float a = rnd(i, t, sd), h = 0.02 + rnd(i, t, sd + 1) * 0.16; if (rnd(i, t, sd + 2) < k && y > a && y < a + h) { hit = 1; shift = (rnd(i, t, sd + 3) - 0.5) * u.layerSize.x * 0.6; } }
    float drop = rnd(t, 77, sd) < k * p[3] / 100 * 0.35 ? 1 : 0; float4 c = PICK(at + float2(hit * shift, 0)); float row = floor(at.y / 3), snow = rnd(floor(at.x / 5), row, u.frame); if (hit > 0) { c.rgb = mix(c.rgb, float3(luma(c.rgb)), 0.7) * 0.8 + step(0.86, snow) * 0.55 * c.a; if (fmod(row, 2.0) < 1) c.rgb *= 0.55; }
    if (drop > 0) c.rgb = c.a * (step(0.97, snow) * 0.5 + float3(0.01, 0.015, 0.05)); dst.write(c, gid);
}

// aux = blurred, tint rgba, line px, flicker, jitter px, edge light, transparency, seed
FX(fxHologram) {
    float2 at = AT; float f = u.frame, sd = p[9] * 7, row = floor(at.y / max(p[4], 1.0)); float jump = step(0.94, rnd(floor(at.y / 34), floor(f / 2), sd)) * (rnd(floor(at.y / 34), f, sd + 1) - 0.5) * p[6] * 4 + (rnd(row, f, sd) - 0.5) * p[6] * 0.3; float4 c = PICK(at + float2(jump, 0)); float4 bl = aux.sample(sClamp, rasterUV(at + float2(jump, 0), u));
    float l = luma(c.rgb), e = saturate(abs(l - luma(bl.rgb)) * 4 + abs(c.a - bl.a) * 2) * p[7] / 100, line = 0.55 + 0.45 * cos(at.y / max(p[4], 1.0) * 6.2831853 - u.time * 9), sweep = exp(-pow(fract(at.y / u.layerSize.y - u.time * 0.35) * 9 - 4.5, 2.0)) * 0.35; float fl = 1 - p[5] / 100 * 0.6 * rnd(floor(u.time * 24), 5, sd);
    float3 tint = float3(p[0], p[1], p[2]); float body = (l * 0.85 + 0.12 * c.a) * line + sweep * c.a; float3 o = tint * (body + e * 1.4) * fl + e * 0.25 * fl; float a = max(c.a * mix(1.0, saturate(body + 0.1), p[8] / 100), e * 0.8); dst.write(float4(o * max(c.a, e), a), gid);
}

constant float bayer8[64] = { 0,32,8,40,2,34,10,42, 48,16,56,24,50,18,58,26, 12,44,4,36,14,46,6,38, 60,28,52,20,62,30,54,22, 3,35,11,43,1,33,9,41, 51,19,59,27,49,17,57,25, 15,47,7,39,13,45,5,37, 63,31,55,23,61,29,53,21 };

// pixel px, palette, contrast, dither, grid
FX(fxHandheld) {
    float s = max(p[0], 1.0); float2 at = AT, id = floor(at / s), f = fract(at / s); float4 c = PICK((id + 0.5) * s); float l = saturate((luma(c.rgb) - 0.5) * p[2] / 100 + 0.5), b = (bayer8[(int(id.y) & 7) * 8 + (int(id.x) & 7)] + 0.5) / 64 - 0.5; int k = clamp(int(l * 4 + b * p[3] / 100), 0, 3); int m = int(p[1]);
    const float3 pal[5][4] = { { float3(0.06, 0.22, 0.06), float3(0.19, 0.38, 0.19), float3(0.55, 0.67, 0.06), float3(0.61, 0.74, 0.06) }, { float3(0.03, 0.03, 0.05), float3(0.33, 0.34, 0.36), float3(0.66, 0.67, 0.67), float3(0.95, 0.96, 0.92) }, { float3(0.1, 0.0, 0.02), float3(0.42, 0.02, 0.05), float3(0.78, 0.05, 0.08), float3(1, 0.2, 0.16) }, { float3(0.0, 0.0, 0.0), float3(0.33, 1, 1), float3(1, 0.33, 1), float3(1, 1, 1) }, { float3(0.17, 0.13, 0.22), float3(0.42, 0.3, 0.47), float3(0.93, 0.6, 0.55), float3(1, 0.93, 0.8) } };
    float3 o = pal[clamp(m, 0, 4)][k]; float edge = 1.2 / (s * u.scale), g = smoothstep(0.0, edge, f.x) * smoothstep(0.0, edge, f.y); o *= mix(1.0, 0.72 + 0.28 * g, p[4] / 100); dst.write(float4(o * c.a, c.a), gid);
}

// weave px, flicker, border, hot spot, softness (aux blurred), warmth, seed
FX(fxProjector) {
    float f = floor(u.time * 18), sd = p[6] * 29; float2 weave = float2(noise3(float3(f * 0.6, 1, sd)), noise3(float3(f * 0.7, 2, sd)) * 1.6 + (rnd(f, 3, sd) > 0.94 ? 3 : 0)) * p[0]; float2 at = AT + weave, v = (at / u.layerSize - 0.5) * 2; float r = length(v);
    float4 c = mix(PICK(at), aux.sample(sClamp, rasterUV(at, u)), saturate(p[4] / 100 * (0.35 + 0.65 * r * r))); float3 l = toLinear(c.rgb); l *= mix(1.0, 1.35 * exp(-r * r * 0.9), p[3] / 100); l = mix(l, l * float3(1.18, 0.98, 0.68) + float3(0.012, 0.006, 0.001) * c.a, p[5] / 100); l *= 1 - p[1] / 100 * 0.45 * rnd(f, 4, sd);
    float b = p[2] / 100 * 0.18, m = min(u.layerSize.x, u.layerSize.y) / 2; float2 g = (AT - u.layerSize / 2 + weave * 0.35), h = u.layerSize / 2 - b * m, q = abs(g) - h + 0.18 * m; float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - 0.18 * m + noise3(float3(at / 26, sd)) * 2.4; float gate = p[2] > 0 ? 1 - smoothstep(-2.0, 2.0, d) : 1; dst.write(float4(toGamma(l) * gate, c.a), gid);
}

// slices, amount px, speed, seed, coverage
FX(fxChromaticSlices) {
    float2 at = AT; float t = floor(u.time * p[2]), sd = p[3] * 41, y = at.y / u.layerSize.y, id = floor(y * p[0] + 0.7 * noise3(float3(floor(y * p[0] * 3), t, sd))); bool on = rnd(id, t, sd) < p[4] / 100; float3 o = on ? (float3(rnd(id, t, sd + 1), rnd(id, t, sd + 2), rnd(id, t, sd + 3)) - 0.5) * 2 * p[1] : float3(0);
    float4 r = PICK(at + float2(o.x, 0)), g = PICK(at + float2(o.y, 0)), b = PICK(at + float2(o.z, 0)); dst.write(float4(r.r, g.g, b.b, max3(r.a, g.a, b.a)), gid);
}

// roll per second, blanking bar, skew, tear, seed
FX(fxSyncRoll) {
    float2 at = AT; float H = u.layerSize.y * (1 + p[1] / 100 * 0.3), slip = u.time * p[0] + (rnd(floor(u.time * 3), 1, p[4]) - 0.5) * 0.02, y = fract(at.y / H + slip) * H; float tear = pow(saturate(1 - y / u.layerSize.y), 6.0) * p[3] * 3 + noise3(float3(y * 0.04, u.time * 12, p[4])) * p[3] * 0.2; float x = at.x + (y / u.layerSize.y - 0.5) * p[2] / 100 * u.layerSize.x + tear;
    x = fract(x / (u.layerSize.x * 1.06)) * u.layerSize.x * 1.06; float4 c = PICK(float2(x, y)); if (y > u.layerSize.y || x > u.layerSize.x) c = float4(float3(y > u.layerSize.y && fmod(y - u.layerSize.y, 9.0) > 5 ? 0.09 : 0.02), 1); dst.write(c, gid);
}

// samples across, artifacts, sharpness, saturation, noise, hue
FX(fxNTSC) {
    float2 at = AT; float sx = u.layerSize.x / p[0], h = u.layerSize.y / 480, n0 = at.x / sx, line = floor(at.y / h), ph0 = (line + u.frame) * M_PI_F; float3 yiq = 0, clean = 0; float wy = 0, wc = 0, s = mix(2.6, 0.7, p[2] / 100); float alpha = src.sample(sClamp, TEXEL).a;
    for (int i = -9; i <= 9; i++) {
        float n = floor(n0) + i, d = n + 0.5 - n0; float3 c = toYIQ(PICK(float2((n + 0.5) * sx, (line + 0.5) * h)).rgb); float ph = n * M_PI_F / 2 + ph0; float2 w = float2(cos(ph), sin(ph)); float signal = c.x + dot(c.yz, w) + (rnd(n, line, u.frame) - 0.5) * p[4] / 100 * 0.5;
        float ky = exp(-d * d / (2 * s * s)), kc = exp(-d * d / 26); yiq.x += signal * ky; yiq.yz += signal * w * 2 * kc; clean.x += c.x * ky; clean.yz += c.yz * kc; wy += ky; wc += kc;
    }
    yiq = mix(clean, yiq, p[1] / 100) / float3(wy, wc, wc); yiq.yz = rotate2(yiq.yz, deg(p[5])) * p[3] / 100; dst.write(float4(fromYIQ(yiq), alpha), gid);
}

// amount, block px, rate, seed, wrap rows
FX(fxMemory) {
    float2 at = AT; float t = floor(u.time * p[2]), sd = p[3] * 67, bs = p[1]; float2 id = floor(at / bs), q = at; float g = rnd(floor(id.x / 4), floor(id.y / 2), t + sd), k = p[0] / 100; float4 c;
    if (g < k * 0.5) { float2 from = floor(hash22(floor(id / float2(4, 2)) + t + sd) * u.layerSize / bs); q = (from + fmod(id, float2(4, 2)) + fract(at / bs)) * bs; }
    if (p[4] > 0.5 && rnd(id.y, t, sd + 2) < k * 0.6) q.x = fract((q.x + rnd(id.y, t, sd + 3) * u.layerSize.x) / u.layerSize.x) * u.layerSize.x; c = PICK(q); float r = rnd(id.x, id.y, t + sd + 9);
    if (r < k * 0.12) { uint3 v = uint3(saturate(c.rgb) * 255); v ^= uint(r * 1e5) & 0xE0u; c.rgb = float3(v) / 255; } else if (r < k * 0.18) { float2 f = floor(fract(at / bs) * 8); c.rgb = c.a * step(0.5, hash3(float3(f, id.x + id.y * 71 + t))) * hsv2rgb(float3(rnd(id.x, id.y, 4), 0.8, 1)); } else if (r < k * 0.24) c.rgb = PICK((floor(at / bs) + float2(0.5, fract(at.y / bs))) * bs).rgb;
    dst.write(c, gid);
}
