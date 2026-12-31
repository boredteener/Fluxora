#include "Common.h"

/// Reads outside the picture: 0 transparent, 1 mirror, 2 repeat edge, 3 wrap around.
static float4 sampleEdge(texture2d<float, access::sample> t, float2 uv, int mode) {
    if (mode == 1) return t.sample(sMirror, uv);
    if (mode == 2) return t.sample(sClamp, uv);
    if (mode == 3) return t.sample(sWrap, uv);
    float2 size = float2(t.get_width(), t.get_height()), d = min(uv, 1 - uv) * size;
    return t.sample(sClamp, uv) * saturate(d.x + 0.5) * saturate(d.y + 0.5);
}
#define AT layerPoint(gid, u)
#define PUT(pt, mode) dst.write(sampleEdge(src, rasterUV(pt, u), int(mode)), gid)

// amount, radius %, center, edges
FX(fxBulge) {
    float2 c = pointParam(p, 2, u), v = AT - c;
    float r = p[1] / 100 * length(u.layerSize) / 2, d = length(v) / max(r, 1.0), k = p[0] / 100;
    if (d < 1) { float f = 1 - d * d; v *= k >= 0 ? 1 - k * f * f * 0.9 : 1 - k * f * 1.2; }
    PUT(c + v, p[4]);
}

// angle, radius %, center, edges
FX(fxTwirl) {
    float2 c = pointParam(p, 2, u), v = AT - c;
    float d = length(v) / max(p[1] / 100 * length(u.layerSize) / 2, 1.0);
    if (d < 1) v = rotate2(v, -deg(p[0]) * (1 - d) * (1 - d) * (1 + 2 * d));
    PUT(c + v, p[4]);
}

// amount, fit, center, edges: tangent model of a wide lens, positive bows outwards
FX(fxFisheye) {
    float2 c = pointParam(p, 2, u), v = AT - c;
    float R = length(u.layerSize) / 2, d = length(v) / R, k = p[0] / 100, s = 1;
    if (k > 0.001) { float a = k * 1.35; s = tan(d * a) / (max(d, 1e-5) * tan(a)); if (p[1] < 0.5) s *= tan(a) / a; }
    else if (k < -0.001) { float a = -k * 1.35; s = atan(d * tan(a)) / (max(d, 1e-5) * a); if (p[1] < 0.5) s *= a / tan(a); }
    PUT(c + v * s, p[4]);
}

// amount, spread, center: each wavelength bends by its own amount, sampled across the spectrum
FX(fxChromaticLens) {
    float2 c = pointParam(p, 2, u), v = AT - c;
    float d2 = dot(v, v) / dot(u.layerSize / 2, u.layerSize / 2);
    float3 sum = 0, total = 0; float a = 0;
    const int n = 16;
    for (int i = 0; i < n; i++) {
        float t = (float(i) + interleaved(gid)) / float(n);
        float3 w = saturate(1.6 - abs(float3(0.12, 0.5, 0.88) - t) * 4);
        float4 s = src.sample(sMirror, rasterUV(c + v * (1 + (p[0] / 100 * 0.35 + (t - 0.5) * p[1] / 100 * 0.3) * d2), u));
        sum += s.rgb * w; total += w; a += s.a;
    }
    dst.write(float4(sum / total, a / float(n)), gid);
}

// amplitude px, wavelength px, speed, center, radius %, edges
FX(fxRipple) {
    float2 c = pointParam(p, 3, u), v = AT - c;
    float d = length(v), R = p[5] / 100 * length(u.layerSize) / 2;
    float w = sin((d / max(p[1], 1.0) - u.time * p[2]) * 6.2831853) * p[0] * smooth01(1 - d / max(R, 1.0));
    PUT(c + v * (1 + w / max(d, 1.0)), p[6]);
}

// type, height px, width px, direction, speed, phase, pin, edges
FX(fxWave) {
    float2 dir = float2(cos(deg(p[3])), sin(deg(p[3]))), at = AT;
    float x = dot(at, dir) / max(p[2], 1.0) + u.time * p[4] + p[5] / 360, f = fract(x), w;
    int type = int(p[0]);
    if (type == 0) w = sin(x * 6.2831853);
    else if (type == 1) w = f < 0.5 ? 1 : -1;
    else if (type == 2) w = 1 - 4 * abs(f - 0.5);
    else if (type == 3) w = f * 2 - 1;
    else if (type == 4) { float q = fract(f * 2) * 2 - 1; w = sqrt(max(1 - q * q, 0.0)) * (f < 0.5 ? 1 : -1); }
    else if (type == 5) w = noise3(float3(x * 2, 3, 0)) * 1.5;
    else w = hash1(floor(x * 2)) * 2 - 1;
    float pin = 1;
    if (p[6] > 0.5) { float2 e = min(at, u.layerSize - at) / (min(u.layerSize.x, u.layerSize.y) * 0.25); pin = smooth01(min(e.x, e.y)); }
    PUT(at + float2(-dir.y, dir.x) * w * p[1] * pin, p[7]);
}

// type, amount px, size px, complexity, evolution, speed, offset, seed, pin, edges
FX(fxTurbulent) {
    float2 at = AT, q = (at - pointParam(p, 6, u)) / max(p[2], 1.0);
    float t = p[4] / 360 + u.time * p[5] / 100; int oct = int(p[3]);
    float a = fbm(float3(q, t + p[8] * 17), oct), b = fbm(float3(q + 51.3, t + p[8] * 17 + 9), oct);
    int type = int(p[0]);
    float2 d;
    if (type == 0) d = float2(a, b);
    else if (type == 1) { float e = 0.05; d = float2(fbm(float3(q + float2(e, 0), t + p[8] * 17), oct) - a, fbm(float3(q + float2(0, e), t + p[8] * 17), oct) - a) / e * 0.35; }
    else if (type == 2) { float e = 0.05; d = float2(fbm(float3(q + float2(0, e), t + p[8] * 17), oct) - a, a - fbm(float3(q + float2(e, 0), t + p[8] * 17), oct)) / e * 0.35; }
    else if (type == 3) d = float2(0, a);
    else d = float2(a, 0);
    float pin = 1;
    if (p[9] > 0.5) { float2 e = min(at, u.layerSize - at) / (min(u.layerSize.x, u.layerSize.y) * 0.2); pin = smooth01(min(e.x, e.y)); }
    PUT(at + d * p[1] * pin, p[10]);
}

// aux = map, p: horizontal px, vertical px, source (0 luma, 1 red/green, 2 alpha), edges
FX(fxDisplace) {
    float4 m = aux.sample(sClamp, TEXEL);
    float2 d = int(p[2]) == 1 ? m.rg - 0.5 : float2(int(p[2]) == 2 ? m.a - 0.5 : luma(m.rgb) - 0.5);
    PUT(AT + d * 2 * float2(p[0], p[1]), p[3]);
}

// nine points as fractions, row by row, then edges
FX(fxMesh) {
    float2 uv = layerUV(gid, u), g = clamp(uv * 2, 0.0, 2.0), off = 0;
    for (int j = 0; j < 3; j++) for (int i = 0; i < 3; i++) {
        // Quadratic weights pass through every control point with no crease between cells.
        float2 w;
        for (int k = 0; k < 2; k++) { float x = g[k]; int n = k == 0 ? i : j; w[k] = n == 0 ? (x - 1) * (x - 2) / 2 : n == 1 ? x * (2 - x) : x * (x - 1) / 2; }
        int o = (j * 3 + i) * 2;
        off += (float2(p[o], p[o + 1]) - float2(i, j) / 2) * w.x * w.y;
    }
    PUT((uv - off) * u.layerSize, p[18]);
}

// p: 3x3 matrix from output to input in layer pixels (columns), edges, light
FX(fxHomography) {
    float3x3 m = float3x3(p[0], p[1], p[2], p[3], p[4], p[5], p[6], p[7], p[8]);
    float3 q = m * float3(AT, 1);
    if (q.z <= 1e-5) { dst.write(float4(0), gid); return; }
    float4 c = sampleEdge(src, rasterUV(q.xy / q.z, u), int(p[9]));
    c.rgb *= 1 + p[10];
    dst.write(c, gid);
}

// amount, type (0 to polar, 1 to rectangle), rotation, zoom
FX(fxPolar) {
    float2 uv = layerUV(gid, u), at = AT, c = u.layerSize / 2, q;
    if (int(p[1]) == 0) {
        float2 v = (at - c) / (min(c.x, c.y) * p[3] / 100);
        q = float2(fract((atan2(v.x, -v.y) + deg(p[2])) / 6.2831853 + 0.5), length(v)) * u.layerSize;
    } else {
        float a = uv.x * 6.2831853 + deg(p[2]);
        q = c + float2(sin(a), -cos(a)) * uv.y * min(c.x, c.y) * p[3] / 100 * float2(u.layerSize.x / min(u.layerSize.x, u.layerSize.y), u.layerSize.y / min(u.layerSize.x, u.layerSize.y));
    }
    PUT(mix(at, q, p[0] / 100), 1);
}

// radius %, rotation x y z, light angle, light amount, wrap turns, show back
FX(fxSphere) {
    float R = p[0] / 100 * min(u.layerSize.x, u.layerSize.y) / 2;
    float4 sum = 0;
    for (int k = 0; k < 4; k++) {
        float2 at = (float2(gid) + float2(k & 1, k >> 1) * 0.5 + 0.25) / u.scale + u.origin, v = (at - u.layerSize / 2) / R;
        float d2 = dot(v, v);
        if (d2 >= 1) continue;
        float3 front = float3(v, -sqrt(1 - d2)), hits[2] = { front, float3(v, -front.z) };
        float4 c = 0;
        for (int side = 0; side < (p[7] > 0.5 ? 2 : 1); side++) {
            float3 n = hits[side];
            n.xy = rotate2(n.xy, -deg(p[3])); n.yz = rotate2(n.yz, -deg(p[1])); n.xz = rotate2(n.xz, deg(p[2]));
            float2 uv = float2(fract(atan2(n.x, -n.z) / 6.2831853 * p[6] + 0.5), acos(clamp(-n.y, -1.0, 1.0)) / M_PI_F);
            float4 s = src.sample(sWrap, rasterUV(uv * u.layerSize, u));
            float3 l = normalize(float3(cos(deg(p[4])), sin(deg(p[4])), -0.8));
            float shade = mix(1.0, saturate(dot(hits[side], l)) * 1.2 + 0.12, p[5] / 100);
            s.rgb = s.rgb * shade + pow(saturate(dot(hits[side], normalize(l + float3(0, 0, -1)))), 40.0) * p[5] / 250 * s.a;
            c = over(c, s);
        }
        sum += c;
    }
    dst.write(sum / 4, gid);
}

// radius %, rotation, tilt, light
FX(fxCylinder) {
    float R = p[0] / 100 * u.layerSize.x / 2, x = (AT.x - u.layerSize.x / 2) / R, tilt = sin(deg(p[2]));
    if (abs(x) >= 1) { dst.write(float4(0), gid); return; }
    float z = sqrt(1 - x * x);
    float4 out = 0;
    // The far wall is drawn first so transparent layers show their inside.
    for (int side = 1; side >= 0; side--) {
        float depth = side ? -z : z, a = side ? M_PI_F - asin(x) : asin(x);
        float2 uv = float2(fract(a / 6.2831853 + 0.5 + p[1] / 360), (AT.y - tilt * depth * R * 0.6) / u.layerSize.y);
        if (uv.y < 0 || uv.y > 1) continue;
        float4 c = src.sample(sWrap, rasterUV(uv * u.layerSize, u));
        c.rgb *= mix(1.0, side ? 0.35 : 0.35 + 0.75 * z, p[3] / 100);
        out = over(c, out);
    }
    dst.write(out, gid);
}

// from, to, radius %, strength, edges
FX(fxPush) {
    float2 a = pointParam(p, 0, u), b = pointParam(p, 2, u), at = AT;
    float r = max(p[4] / 100 * length(u.layerSize) / 2, 1.0);
    // Several small steps keep a long push from tearing.
    for (int i = 7; i >= 0; i--) {
        float2 c = mix(a, b, (float(i) + 1) / 8), v = at - c;
        float d2 = dot(v, v) / (r * r);
        if (d2 < 1) at -= (b - a) / 8 * p[5] / 100 * (1 - d2) * (1 - d2);
    }
    PUT(at, p[6]);
}

// style, bend, horizontal, vertical, axis, edges
FX(fxWarp) {
    float2 q = layerUV(gid, u) * 2 - 1;
    bool vertical = p[4] > 0.5;
    if (vertical) q = q.yx;
    float b = p[1] / 100, x = q.x, y = q.y;
    switch (int(p[0])) {
        case 0: { if (abs(b) > 0.01) { float R = -2 / (b * M_PI_F); float2 v = float2(x, y + R); x = atan2(v.x, abs(v.y)) * abs(R); y = (length(v) - abs(R)) * sign(R); } break; }
        case 1: y += b * (1 - x * x) * 0.6; break;
        case 2: { float k = 1 + b * (1 - x * x) * 0.8; y /= max(k, 0.05); break; }
        case 3: y -= b * sin(x * M_PI_F) * 0.4; break;
        case 4: { y -= b * sin(x * M_PI_F * 2) * 0.25; x -= b * sin(y * M_PI_F) * 0.08; break; }
        case 5: { float k = 1 + b * sin((x + 0.3) * M_PI_F * 0.9) * 0.6; y /= max(k, 0.05); break; }
        case 6: y += b * sin(x * M_PI_F / 2) * 0.6; break;
        case 7: { float k = 1 - b * dot(float2(x, y), float2(x, y)) * 0.25; x *= k; y *= k; break; }
        case 8: { x /= max(1 + b * (1 - y * y) * 0.6, 0.05); y /= max(1 - b * (1 - x * x) * 0.4, 0.05); break; }
        default: { float2 r = rotate2(float2(x, y), -b * 1.5 * (1 - saturate(length(float2(x, y))))); x = r.x; y = r.y; break; }
    }
    x /= max(1 + p[2] / 100 * y * 0.8, 0.05); y /= max(1 + p[3] / 100 * x * 0.8, 0.05);
    q = vertical ? float2(y, x) : float2(x, y);
    PUT((q * 0.5 + 0.5) * u.layerSize, p[5]);
}

// amount px, scale px, speed, rise, blur
FX(fxHeatHaze) {
    float2 at = AT, uv = layerUV(gid, u);
    float t = u.time * p[2] / 100, gain = mix(1.0, saturate(uv.y * 1.4 - 0.1), p[3] / 100);
    float2 q = at / max(p[1], 1.0) * float2(1, 0.45) + float2(0, t * 2.2);
    float2 d = float2(fbm(float3(q, t), 3), fbm(float3(q + 23, t), 3) * 0.6) * p[0] * gain;
    float4 sum = 0;
    for (int i = 0; i < 6; i++) { float a = i * 2.399 + interleaved(gid) * 6.28; sum += src.sample(sMirror, rasterUV(at + d + float2(cos(a), sin(a)) * sqrt((i + 0.5) / 6) * p[4] * gain * (0.5 + abs(d.x) / max(p[0], 1.0)), u)); }
    dst.write(sum / 6, gid);
}

static float3 rainLayer(float2 at, float size, float t, float amount, float seed) {
    // Returns the drop's surface slope in xy and its coverage in z.
    float2 cell = float2(size * 2.2, size * 5), id = floor(float2(at.x, 0) / cell);
    float shift = hash1(id.x + seed * 31), y = at.y - t * size * (1.5 + 3 * hash1(id.x * 3.7 + seed));
    float2 q = float2(at.x, y + shift * cell.y), k = floor(q / cell), h = hash22(k + seed * 57);
    if (hash2(k + seed + 9) > amount) return 0;
    float slide = sin(t * 0.7 + h.x * 6.28);
    float2 c = (k + float2(0.3 + 0.4 * h.x, 0.5 + 0.28 * (slide + sin(slide)) * 0.5)) * cell, v = q - c;
    float r = size * (0.45 + 0.5 * h.y);
    v.y *= v.y < 0 ? 0.72 : 1.05;
    float d = length(v) / r;
    float3 o = d < 1 ? float3(v / r * (0.4 + d * d * 1.2), smoothstep(1.0, 0.86, d)) : float3(0);
    // Small beads left in the trail above the drop.
    if (v.y < 0) {
        float2 b = float2(v.x, fmod(abs(q.y), size * 0.9) - size * 0.45);
        float e = length(b) / (r * 0.32 * saturate(1 + v.y / cell.y * 1.6));
        if (e < 1) o = max(o, float3(b / r * 1.5, smoothstep(1.0, 0.8, e)));
    }
    return o;
}

// aux = blurred picture, p: amount, size px, speed, refraction, fog, seed
FX(fxRainGlass) {
    float2 at = AT; float t = u.time * p[2] / 100;
    float3 a = rainLayer(at, p[1], t, p[0] / 100, p[5]), b = rainLayer(at * 1.0 + 311, p[1] * 0.55, t * 0.8, p[0] / 100, p[5] + 5);
    float2 sc = floor(at / (p[1] * 0.42)), sh = hash22(sc + p[5] * 13), sv = at - (sc + 0.25 + sh * 0.5) * p[1] * 0.42;
    float sd = length(sv) / (p[1] * 0.12 * (0.3 + sh.x));
    float3 s = sd < 1 && sh.y < p[0] / 100 * (0.5 + 0.5 * sin(t * 0.4 + sh.x * 40)) ? float3(sv / p[1] * 4, smoothstep(1.0, 0.7, sd)) : float3(0);
    float3 d = a.z > 0 ? a : (b.z > 0 ? b : s);
    float4 clear = src.sample(sMirror, rasterUV(at - d.xy * p[3] / 100 * p[1] * 5, u)), fog = mix(src.sample(sClamp, TEXEL), aux.sample(sClamp, TEXEL), p[4] / 100);
    float shine = pow(saturate(dot(normalize(float3(d.xy, 0.5)), normalize(float3(-0.5, -0.7, 0.6)))), 18.0) * d.z;
    dst.write(mix(fog, clear, d.z) + float4(float3(shine * 0.35), 0) * clear.a, gid);
}

// shape (0 square, 1 hexagon, 2 ribbed), size px, refraction, bevel, blur, angle
FX(fxGlassTiles) {
    float2 at = rotate2(AT, -deg(p[5])), c, n = 0; float s = max(p[1], 2.0), edge;
    int shape = int(p[0]);
    if (shape == 0) { c = (floor(at / s) + 0.5) * s; float2 v = (at - c) / (s / 2); edge = max(abs(v.x), abs(v.y)); n = abs(v.x) > abs(v.y) ? float2(sign(v.x), 0) : float2(0, sign(v.y)); }
    else if (shape == 1) {
        float2 g = float2(1, 1.7320508) * s, a = fmod(at + g * 4096, g) - g / 2, b = fmod(at + g * 4096 + g / 2, g) - g / 2, v = dot(a, a) < dot(b, b) ? a : b;
        c = at - v; float2 q = abs(v); edge = max(q.x, dot(q, float2(0.5, 0.8660254))) / (s / 2); n = normalize(v + 1e-4);
    } else { c = float2((floor(at.x / s) + 0.5) * s, at.y); float v = (at.x - c.x) / (s / 2); edge = abs(v); n = float2(v, 0); }
    float bev = shape == 2 ? 1 : smoothstep(1 - p[3] / 100 * 0.9 - 0.02, 1.0, edge);
    float2 off = (shape == 2 ? n : (at - c) / s * (1 - bev) * 0.6 + n * bev) * p[2] / 100 * s * -1.0;
    float4 sum = 0;
    for (int i = 0; i < 6; i++) { float a = i * 2.399 + interleaved(gid) * 6.28; sum += src.sample(sMirror, rasterUV(rotate2(at + off, deg(p[5])) + float2(cos(a), sin(a)) * sqrt((i + 0.5) / 6) * p[4], u)); }
    sum /= 6;
    float light = dot(n, normalize(float2(-1, -1))) * bev * (shape == 2 ? 0.25 : 0.5);
    dst.write(float4(sum.rgb * (1 + light), sum.a), gid);
}

// spread px, grain px, seed, animate, tint clarity
FX(fxFrosted) {
    float2 at = AT, g = floor(at / max(p[1], 0.5));
    float s = p[2] + (p[3] > 0.5 ? u.frame : 0);
    float4 sum = 0;
    for (int i = 0; i < 4; i++) { float2 h = hash22(g + float2(i * 53, s * 131)); float r = sqrt(h.x) * p[0], a = h.y * 6.2831853; sum += src.sample(sMirror, rasterUV(at + float2(cos(a), sin(a)) * r, u)); }
    dst.write(mix(sum / 4, src.sample(sClamp, TEXEL), p[4] / 100), gid);
}

// center, size %, zoom, shape, feather, border px, color rgba
FX(fxMagnify) {
    float2 c = pointParam(p, 0, u), at = AT, v = at - c;
    float r = p[2] / 100 * min(u.layerSize.x, u.layerSize.y) / 2, d = int(p[4]) == 0 ? length(v) : max(abs(v.x), abs(v.y));
    float m = 1 - smoothstep(r - max(p[5] / 100 * r, 0.7 / u.scale), r + 0.7 / u.scale, d);
    float4 o = mix(src.sample(sClamp, TEXEL), src.sample(sMirror, rasterUV(c + v / max(p[3] / 100, 0.01), u)), m);
    float b = p[6] > 0 ? saturate((p[6] / 2 - abs(d - r)) * u.scale + 0.5) : 0;
    dst.write(mix(o, float4(p[7], p[8], p[9], 1), b), gid);
}

// line point, angle, direction (0 one side, 1 both), softness, gap
FX(fxPixelStretch) {
    float2 c = pointParam(p, 0, u), n = float2(cos(deg(p[2])), sin(deg(p[2]))), at = AT;
    float d = dot(at - c, n), soft = p[4] / 100 * length(u.layerSize) * 0.4, k = d;
    // Past the line the same column of pixels is held, eased in over the soft region.
    float x = int(p[3]) == 1 ? abs(d) : d;
    if (x > 0) { float y = soft > 1 ? soft * (1 - exp(-x / soft)) : 0; k = int(p[3]) == 1 ? sign(d) * y : y; }
    PUT(at + n * (k - d), 1);
}

// amount px, scale px, steps, evolution, speed, seed
FX(fxFlowWarp) {
    float2 at = AT; int n = clamp(int(p[2]), 1, 24); float t = p[3] / 360 + u.time * p[4] / 100, e = 0.04;
    // Following a divergence free field many times folds the picture like marbled ink.
    for (int i = 0; i < n; i++) {
        float2 q = at / max(p[1], 1.0);
        float a = noise3(float3(q, t + p[5] * 7)), b = noise3(float3(q + float2(e, 0), t + p[5] * 7)), c = noise3(float3(q + float2(0, e), t + p[5] * 7));
        at += float2(c - a, a - b) / e * p[0] / float(n);
    }
    PUT(at, 1);
}

// amplitude, waves, speed, shading, pin
FX(fxFlag) {
    float2 uv = layerUV(gid, u);
    float w = 6.2831853 * p[1], t = u.time * p[2] * 6.2831853 / 2, k = mix(1.0, uv.x, p[4] / 100), a = p[0] / 100 * 0.12 * k;
    float ph = uv.x * w - t + uv.y * 1.2, h = sin(ph) + 0.35 * sin(ph * 1.7 + 1), slope = cos(ph) + 0.6 * cos(ph * 1.7 + 1);
    float4 c = sampleEdge(src, rasterUV((uv - float2(slope * a * 0.12, h * a * 0.55)) * u.layerSize, u), 0);
    c.rgb *= 1 + slope * p[3] / 100 * 0.4 * k;
    dst.write(c, gid);
}

// speed, twist, zoom, center, shape, fade
FX(fxTunnel) {
    float2 v = (AT - pointParam(p, 3, u)) / min(u.layerSize.x, u.layerSize.y) * 2;
    float d = p[5] > 0.5 ? max(abs(v.x), abs(v.y)) : length(v), z = p[2] / 100 / max(d, 0.01);
    float2 q = float2(atan2(v.y, v.x) / 6.2831853 * 2 + deg(p[1]) * z * 0.05, z * 0.5 + u.time * p[0] / 100);
    // Mip-like averaging far down the tunnel stops the centre from shimmering.
    float4 sum = 0; float w = z * z / min(u.size.x, u.size.y) * 6;
    for (int i = 0; i < 8; i++) sum += src.sample(sMirror, rasterUV((q + float2(0, (float(i) - 3.5) / 8 * w)) * u.layerSize, u));
    dst.write(float4(sum.rgb / 8 * mix(1.0, saturate(d * 1.6), p[6] / 100), sum.a / 8), gid);
}

// inner radius, twist arms, zoom, rotation, center
FX(fxDroste) {
    float2 v = (AT - pointParam(p, 4, u)) / (min(u.layerSize.x, u.layerSize.y) / 2);
    float r1 = clamp(p[0] / 100, 0.02, 0.95), period = -log(r1);
    float2 z = float2(log(max(length(v), 1e-5)), atan2(v.y, v.x) + deg(p[3]));
    // Rotating log space makes each turn of the spiral land on the next smaller copy.
    float a = atan(p[1] * period / 6.2831853); float2 q = rotate2(z, a) / cos(a);
    q.x = fmod(q.x + p[2] / 100 * period + 1000 * period, period) - period;
    float2 w = exp(q.x) * float2(cos(q.y), sin(q.y));
    dst.write(src.sample(sMirror, rasterUV(u.layerSize / 2 + w * u.layerSize / 2, u)), gid);
}

// a, b, amount: opens a lens shaped slit between two points
FX(fxSplit) {
    float2 a = pointParam(p, 0, u), b = pointParam(p, 2, u), at = AT, ab = b - a;
    float len = max(length(ab), 1.0); float2 dir = ab / len, nrm = float2(-dir.y, dir.x), v = at - a;
    float t = dot(v, dir) / len, d = dot(v, nrm);
    if (t <= 0 || t >= 1) { dst.write(src.sample(sClamp, TEXEL), gid); return; }
    float open = 4 * t * (1 - t) * p[4], reach = max(len * 0.6, open * 2);
    float edge = saturate((abs(d) - open) * u.scale + 0.5);
    if (edge <= 0) { dst.write(float4(0), gid); return; }
    float k = saturate((reach - abs(d)) / max(reach - open, 1.0));
    dst.write(sampleEdge(src, rasterUV(at - nrm * sign(d) * open * k * k, u), 0) * edge, gid);
}

// center, mass %, disc, rotation
FX(fxGravity) {
    float2 c = pointParam(p, 0, u), v = AT - c; float R = p[2] / 100 * min(u.layerSize.x, u.layerSize.y) / 2, d = length(v) / max(R, 1.0);
    float hole = 0.55;
    float2 dir = v / max(length(v), 1e-3);
    float bent = d - 1 / max(d, 0.05);
    float4 s = src.sample(sMirror, rasterUV(c + rotate2(dir, deg(p[4]) / max(d * d, 0.2)) * bent * R, u));
    s.rgb *= smoothstep(hole, hole + 0.12, d);
    float ring = exp(-pow((d - 1.0) * 6, 2.0)) * p[3] / 100, swirl = 0.7 + 0.5 * noise3(float3(dir * 3, d * 5 - u.time * 2));
    s.rgb += float3(1, 0.72, 0.42) * ring * swirl * s.a;
    dst.write(s, gid);
}

// width px, amount px, angle, mode (0 alternate, 1 random, 2 wave), seed, edges
FX(fxSlices) {
    float2 dir = float2(cos(deg(p[2])), sin(deg(p[2]))), at = AT;
    float k = floor(dot(at, float2(-dir.y, dir.x)) / max(p[0], 1.0)); int m = int(p[3]);
    float o = m == 0 ? (fmod(abs(k), 2.0) < 0.5 ? 1 : -1) : m == 1 ? hash1(k + p[4] * 999) * 2 - 1 : sin(k * 0.7 + p[4]);
    PUT(at - dir * o * p[1], p[5]);
}

// rings, angle, mode, center
FX(fxRings) {
    float2 c = pointParam(p, 3, u), v = AT - c; float R = min(u.layerSize.x, u.layerSize.y) / 2, x = length(v) / R * p[0], k = floor(x);
    if (k >= p[0]) { dst.write(src.sample(sClamp, TEXEL), gid); return; }
    int m = int(p[2]);
    float a = m == 0 ? (fmod(k, 2.0) < 0.5 ? 1 : -1) : m == 1 ? (p[0] - k) / p[0] : hash1(k * 7 + 3) * 2 - 1;
    float edge = saturate(min(fract(x), 1 - fract(x)) * R / p[0] * u.scale + 0.25);
    float4 s = src.sample(sMirror, rasterUV(c + rotate2(v, -deg(p[1]) * a), u));
    dst.write(float4(s.rgb * mix(0.75, 1.0, edge), s.a), gid);
}

// horizon %, opacity, ripple px, ripple size, speed, fade, blur
FX(fxReflection) {
    float2 uv = layerUV(gid, u), at = AT; float h = p[0] / 100;
    if (uv.y <= h) { dst.write(src.sample(sClamp, TEXEL), gid); return; }
    float depth = (uv.y - h) / max(1 - h, 0.01);
    float2 q = float2(at.x / p[3], (uv.y - h) * u.layerSize.y / p[3] * 4 / (0.3 + depth));
    float2 d = float2(noise3(float3(q, u.time * p[4] / 50)), noise3(float3(q + 31, u.time * p[4] / 50)) * 0.5) * p[2] * (0.3 + depth);
    float2 m = float2(at.x, 2 * h * u.layerSize.y - at.y) + d;
    float4 sum = 0;
    for (int i = 0; i < 8; i++) sum += src.sample(sMirror, rasterUV(m + float2(0, (float(i) - 3.5) / 4 * p[6] * depth), u));
    float4 below = src.sample(sClamp, TEXEL), r = sum / 8 * p[1] / 100 * (1 - depth * p[5] / 100);
    dst.write(over(r, below * (1 - p[1] / 100)), gid);
}
