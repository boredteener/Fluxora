#include "Common.h"

#define AT layerPoint(gid, u)
#define PICK(pt) src.sample(sClamp, rasterUV(pt, u))

static float4 inBounds(texture2d<float, access::sample> t, float2 uv) {
    float2 size = float2(t.get_width(), t.get_height()), d = min(uv, 1 - uv) * size; return t.sample(sClamp, uv) * saturate(d.x + 0.5) * saturate(d.y + 0.5);
}

// MARK: Time

/// Motion through a frame: half the way back plus half the way forward.
FX(fxAverageFlow) { float2 uv = TEXEL; dst.write(float4((src.sample(sClamp, uv).rg - aux.sample(sClamp, uv).rg) / 2, 0, 0), gid); }
// src = frames so far, aux = this frame, p: weight, mode
FX(fxEchoStep) {
    float4 a = src.read(gid), b = aux.sample(sClamp, TEXEL) * p[0]; int m = int(p[1]); float4 o; if (m == 0) o = over(a, b); else if (m == 1) o = over(b, a); else if (m == 2) o = float4(a.rgb + b.rgb, max(a.a, b.a)); else if (m == 3) o = max(a, b); else if (m == 4) o = a + b - a * b; else o = a + b; dst.write(o, gid);
}
/// Transparency as a gray picture.
FX(fxAlphaToGray) { dst.write(float4(src.sample(sClamp, TEXEL).a), gid); }
FX(fxScaleColor) { dst.write(src.sample(sClamp, TEXEL) * p[0], gid); }
/// Adds one moment of a time displaced picture. Inputs: sum so far, frame, map. p: index, count, source of time, angle, invert, contrast
kernel void fxTimeSlice(texture2d<float, access::sample> sum [[texture(0)]], texture2d<float, access::sample> frame [[texture(1)]], texture2d<float, access::sample> map [[texture(2)]], texture2d<float, access::write> dst [[texture(3)]],
                        constant FXUniforms &u [[buffer(0)]], constant float *p [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {
    float2 uv = TEXEL, v = AT / u.layerSize - 0.5; int m = int(p[2]); float t; if (m == 0) t = luma(map.sample(sClamp, uv).rgb); else if (m == 1) { float2 d = float2(cos(deg(p[3])), sin(deg(p[3]))); t = dot(v, d) / (abs(d.x) + abs(d.y)) + 0.5; } else if (m == 2) t = length(v) * 1.414; else t = fract(atan2(v.y, v.x) / 6.2831853 + p[3] / 360 + 1); t = saturate((t - 0.5) * p[5] / 100 + 0.5); if (p[4] > 0.5) t = 1 - t;
    float w = saturate(1 - abs(t * (p[1] - 1) - p[0])); float4 base = p[0] < 0.5 ? float4(0) : sum.read(gid); dst.write(base + frame.sample(sClamp, uv) * w, gid);
}
// gain, mode, threshold
FX(fxFrameDifference) { float4 a = src.sample(sClamp, TEXEL), b = aux.sample(sClamp, TEXEL); float3 d = a.rgb - b.rgb; float g = p[0] / 100; if (p[1] < 0.5) dst.write(float4(abs(d) * g, a.a), gid); else if (p[1] < 1.5) dst.write(float4(saturate(0.5 * a.a + d * g * 0.5), a.a), gid); else { float k = smoothstep(p[2] / 100, p[2] / 100 + 0.08, max3(abs(d.r), abs(d.g), abs(d.b)) * g); dst.write(a * k, gid); } }
// src = trail so far (linear), aux = frame, p: weight, threshold, first
FX(fxTrailStep) { float4 c = aux.sample(sClamp, TEXEL); float3 l = toLinear(max(c.rgb, 0.0)) * smoothstep(p[1] / 100, p[1] / 100 + 0.2, max3(c.r, c.g, c.b)) * p[0]; float4 a = p[2] > 0.5 ? float4(0) : src.read(gid); dst.write(max(a, float4(l, max3(l.r, l.g, l.b))), gid); }
// aux = trail, p: intensity, tint rgba, tint amount
FX(fxTrailMix) { float4 c = src.sample(sClamp, TEXEL); float3 t = max(aux.sample(sClamp, TEXEL).rgb, 0.0); t = mix(t, luma(t) * toLinear(float3(p[1], p[2], p[3])) * 2, p[5] / 100) * p[0] / 100; float3 b = toLinear(max(c.rgb, 0.0)), o = max(b, t); dst.write(float4(toGamma(o), max(c.a, saturate(max3(t.r, t.g, t.b)))), gid); }
kernel void fxChromaDelay(texture2d<float, access::sample> r [[texture(0)]], texture2d<float, access::sample> g [[texture(1)]], texture2d<float, access::sample> b [[texture(2)]], texture2d<float, access::write> dst [[texture(3)]], constant FXUniforms &u [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    float2 uv = TEXEL; float4 x = r.sample(sClamp, uv), y = g.sample(sClamp, uv), z = b.sample(sClamp, uv); dst.write(float4(x.r, y.g, z.b, max3(x.a, y.a, z.a)), gid);
}
// aux = motion to the previous frame in uv, p: length, fade, threshold px, streaks
FX(fxMotionSmear) {
    float2 uv = TEXEL, v = 0, reach = 5 / float2(aux.get_width(), aux.get_height()); for (int i = 0; i < 13; i++) { float a = i * 2.4; float2 f = aux.sample(sClamp, uv + float2(cos(a), sin(a)) * reach * sqrt(float(i))).rg; if (dot(f, f) > dot(v, v)) v = f; }
    float4 c = src.sample(sClamp, uv); float speed = length(v * u.size) / u.scale; if (speed < p[2]) { dst.write(c, gid); return; } float2 d = v * p[0] / 100; float4 o = c; float line = mix(1.0, 0.4 + 1.2 * hash1(floor(dot(AT, normalize(float2(-v.y, v.x) + 1e-6)) / 4)), p[3] / 100);
    const int n = 36; for (int i = n; i >= 1; i--) { float t = (i - interleaved(gid)) / n; float2 q = uv - d * t * line; float moving = length(aux.sample(sClamp, q).rg * u.size) / u.scale, k = smoothstep(p[2], p[2] * 2 + 1, moving) * pow(1 - t, 0.3 + p[1] / 40) * 0.45; o = mix(o, src.sample(sClamp, q), k); } dst.write(o, gid);
}

// MARK: Keying

static float2 chromaOf(float3 c) { return float2(-0.1146 * c.r - 0.3854 * c.g + 0.5 * c.b, 0.5 * c.r - 0.4542 * c.g - 0.0458 * c.b); }
static float3 suppress(float3 c, float3 key, float amount) {
    // Limits the key channel to what the other two would allow.
    if (key.g >= key.r && key.g >= key.b) { float m = mix((c.r + c.b) / 2, max(c.r, c.b), 0.35); float d = max(c.g - m, 0.0) * amount; return float3(c.r + d * 0.3, c.g - d, c.b + d * 0.3); }
    if (key.b >= key.r) { float m = mix((c.r + c.g) / 2, max(c.r, c.g), 0.35); float d = max(c.b - m, 0.0) * amount; return float3(c.r + d * 0.3, c.g + d * 0.3, c.b - d); }
    float m = mix((c.g + c.b) / 2, max(c.g, c.b), 0.35); float d = max(c.r - m, 0.0) * amount; return float3(c.r - d, c.g + d * 0.3, c.b + d * 0.3);
}
// key rgba, tolerance, softness, luma influence, spill
FX(fxChromaKey) {
    float2 uv = TEXEL, t = 1 / u.size; float4 s = src.sample(sClamp, uv); float3 c = unpremul(s).rgb, key = float3(p[0], p[1], p[2]); float2 k = chromaOf(key), q = 0; float w = 0; for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) { float g = (x == 0 ? 2 : 1) * (y == 0 ? 2 : 1); q += chromaOf(unpremul(src.sample(sClamp, uv + float2(x, y) * t)).rgb) * g; w += g; } q /= w; q = mix(q, chromaOf(c), 0.4);
    float kl = max(length(k), 1e-3); float2 dir = k / kl; float along = dot(q, dir) / kl, across = abs(dot(q, float2(-dir.y, dir.x))) / kl; float d = length(float2(max(1 - along, 0.0), across * 1.35)) + abs(luma(c) - luma(key)) * p[6] / 100 * 0.8; float lo = p[4] / 100, a = smoothstep(lo, lo + max(p[5] / 100, 0.004), d); c = suppress(c, key, p[7] / 100); dst.write(float4(c * s.a * a, s.a * a), gid);
}
// low, high, low soft, high soft, invert
FX(fxLumaKey) { float4 c = src.sample(sClamp, TEXEL); float l = luma(unpremul(c).rgb), a = smoothstep(p[0] / 100 - p[2] / 100 - 1e-4, p[0] / 100, l) * (1 - smoothstep(p[1] / 100, p[1] / 100 + p[3] / 100 + 1e-4, l)); if (p[4] > 0.5) a = 1 - a; dst.write(c * a, gid); }
// aux = clean plate, tolerance, softness, blur handled outside
FX(fxDifferenceMatte) { float4 c = src.sample(sClamp, TEXEL), b = aux.sample(sClamp, TEXEL); float3 d = abs(toLinear(c.rgb) - toLinear(b.rgb)), e = abs(c.rgb - b.rgb); float v = max(length(e) * 0.75, length(d)), a = smoothstep(p[0] / 100, p[0] / 100 + max(p[1] / 100, 0.004), v); dst.write(c * a, gid); }
// hue, hue range, sat low, sat high, value low, value high, softness, invert
FX(fxColorRange) { float4 c = src.sample(sClamp, TEXEL); float3 h = rgb2hsv(saturate(unpremul(c).rgb)); float s = p[6] / 100 * 0.3 + 0.003, dh = abs(fract(h.x - p[0] / 360 + 0.5) - 0.5), a = (1 - smoothstep(p[1] / 720, p[1] / 720 + s, dh)) * smoothstep(p[2] / 100 - s, p[2] / 100, h.y + 1e-4) * (1 - smoothstep(p[3] / 100, p[3] / 100 + s, h.y)) * smoothstep(p[4] / 100 - s, p[4] / 100, h.z + 1e-4) * (1 - smoothstep(p[5] / 100, p[5] / 100 + s, h.z)); if (p[7] < 0.5) a = 1 - a; dst.write(c * a, gid); }
// key rgba, amount, keep brightness
FX(fxSpill) { float4 c = src.sample(sClamp, TEXEL); float3 v = suppress(c.rgb, float3(p[0], p[1], p[2]), p[4] / 100); if (p[5] > 0.5) v *= clamp(luma(c.rgb) / max(luma(v), 1e-4), 0.5, 2.0); dst.write(float4(v, c.a), gid); }
// aux = distance field, grow px, softness px
FX(fxChoke) { float4 c = src.read(gid); float d = aux.read(gid).r, s = max(p[1] * u.scale, 0.5), a = 1 - smoothstep(-s, s, d - p[0] * u.scale); if (abs(p[0]) < 1e-3 && p[1] < 1e-3) { dst.write(c, gid); return; } float3 k = unpremul(c).rgb; if (c.a < 0.02) { float w = 0; k = 0; int r = max(1, int(ceil(p[0] * u.scale))); for (int i = 0; i < 48; i++) { float t = i * 2.4, q = sqrt((i + 0.5) / 48) * (r + 1); float4 v = src.sample(sClamp, TEXEL + float2(cos(t), sin(t)) * q / u.size); k += v.rgb; w += v.a; } k = w > 0.01 ? k / w : float3(0); } dst.write(float4(k * a, a), gid); }
// aux = blurred, shift: feather keeps colors solid and only softens alpha
FX(fxFeatherAlpha) { float4 c = src.sample(sClamp, TEXEL), b = aux.sample(sClamp, TEXEL); float a = saturate((b.a - 0.5) * (1 + p[1] / 50) + 0.5 + p[1] / 200 * 0); a = p[2] > 0.5 ? min(saturate(b.a * 2 - 1), c.a) : a; float3 k = c.a > 0.01 ? c.rgb / c.a : (b.a > 1e-4 ? b.rgb / b.a : float3(0)); dst.write(float4(k * a, a), gid); }
// aux = other layer, channel, invert, stretch
FX(fxSetMatte) { float4 c = src.sample(sClamp, TEXEL), m = aux.sample(sClamp, TEXEL); int k = int(p[0]); float a = k == 0 ? m.a : k == 1 ? luma(m.rgb) : k == 2 ? m.r : k == 3 ? m.g : m.b; if (p[1] > 0.5) a = 1 - a; dst.write(p[2] > 0.5 ? c * saturate(a) : float4(unpremul(c).rgb * saturate(a), saturate(a)), gid); }
// channel, invert, make white
FX(fxChannelAlpha) { float4 c = src.sample(sClamp, TEXEL); int k = int(p[0]); float3 h = rgb2hsv(saturate(c.rgb)); float a = k == 0 ? luma(c.rgb) : k == 1 ? c.r : k == 2 ? c.g : k == 3 ? c.b : k == 4 ? h.y : max3(c.r, c.g, c.b); if (p[1] > 0.5) a = c.a - a; a = saturate(a); float3 col = p[2] > 0.5 ? float3(1) : (k == 5 && a > 1e-4 ? saturate(c.rgb / a) : unpremul(c).rgb); dst.write(float4(col * a, a), gid); }
// fill rgba
FX(fxInvertAlpha) { float4 c = src.sample(sClamp, TEXEL); float a = 1 - c.a; dst.write(float4(float3(p[0], p[1], p[2]) * a, a), gid); }
// aux = mask, mode (0 keep, 1 remove), feather handled outside, grow
FX(fxApplyMask) { float4 c = src.sample(sClamp, TEXEL); float m = aux.sample(sClamp, TEXEL).r; m = saturate((m - 0.5) * p[1] + 0.5 + p[2]); if (p[0] > 0.5) m = 1 - m; dst.write(c * m, gid); }
// width px, amount
FX(fxDefringe) { float2 uv = TEXEL; float4 c = src.sample(sClamp, uv); if (c.a < 0.002) { dst.write(c, gid); return; } float r = p[0] * u.scale; float3 s = 0; float w = 0; for (int i = 0; i < 40; i++) { float a = i * 2.4, d = sqrt((i + 0.5) / 40) * r; float4 q = src.sample(sClamp, uv + float2(cos(a), sin(a)) * d / u.size); float k = pow(saturate(q.a), 8.0); s += q.rgb * k; w += q.a * k; } float edge = 1 - smoothstep(0.9, 1.0, c.a); for (int i = 0; i < 8; i++) { float a = i * 0.7854; edge = max(edge, 1 - smoothstep(0.5, 1.0, src.sample(sClamp, uv + float2(cos(a), sin(a)) * r * 0.7 / u.size).a)); } float3 k = w > 1e-3 ? s / w : unpremul(c).rgb; dst.write(float4(mix(c.rgb, k * c.a, edge * p[1] / 100), c.a), gid); }
// shape, start, end, invert, gamma
FX(fxGradientMask) { float2 at = AT, a = pointParam(p, 1, u), b = pointParam(p, 3, u), d = b - a; float t = p[0] < 0.5 ? dot(at - a, d) / max(dot(d, d), 1.0) : length(at - a) / max(length(d), 1.0); t = smooth01(t); if (p[5] > 0.5) t = 1 - t; dst.write(src.sample(sClamp, TEXEL) * pow(t, p[6]), gid); }
// color, opacity, source opacity
FX(fxSolidComposite) { dst.write(over(src.sample(sClamp, TEXEL) * p[5] / 100, float4(p[0], p[1], p[2], 1) * p[4] / 100), gid); }

// MARK: Sharpen and noise

// amount, edge limit
FX(fxSharpen) { float2 uv = TEXEL, t = max(1.0, u.scale) / u.size; float4 c = src.sample(sClamp, uv), a = src.sample(sClamp, uv + float2(t.x, 0)), b = src.sample(sClamp, uv - float2(t.x, 0)), d = src.sample(sClamp, uv + float2(0, t.y)), e = src.sample(sClamp, uv - float2(0, t.y)); float3 lo = min(c.rgb, min(min(a.rgb, b.rgb), min(d.rgb, e.rgb))), hi = max(c.rgb, max(max(a.rgb, b.rgb), max(d.rgb, e.rgb))), v = c.rgb + (c.rgb * 4 - a.rgb - b.rgb - d.rgb - e.rgb) * p[0] / 100 * 0.6; float k = p[1] / 100; dst.write(float4(mix(v, clamp(v, lo, hi), k), c.a), gid); }
// aux = blurred, amount, radius outside, threshold, luminance only
FX(fxUnsharp) { float4 c = src.sample(sClamp, TEXEL), b = aux.sample(sClamp, TEXEL); float3 d = c.rgb - b.rgb; float m = max3(abs(d.r), abs(d.g), abs(d.b)); d *= smoothstep(p[2] / 100 * 0.5, p[2] / 100 + 0.002, m); if (p[3] > 0.5) d = float3(luma(d)); dst.write(float4(c.rgb + d * p[0] / 100, c.a), gid); }
// aux = blurred wide, amount, midtone focus, saturation
FX(fxClarity) { float4 c = src.sample(sClamp, TEXEL), b = aux.sample(sClamp, TEXEL); float l = luma(c.rgb), bl = luma(b.rgb), mid = mix(1.0, 1 - pow(abs(2 * l - 1), 2.0), p[1] / 100), d = l - bl; d = d / (1 + abs(d) * 1.6); float nl = l + d * p[0] / 100 * mid; float3 v = c.rgb * max(nl, 0.0) / max(l, 1e-3); v = mix(float3(luma(v)), v, 1 + p[2] / 100); dst.write(float4(v, c.a), gid); }
/// Non local means: averages pixels whose surroundings look alike. luma strength, color strength, search px, keep detail
FX(fxDenoise) {
    float2 uv = TEXEL, t = 1 / u.size; float st = max(p[2] * u.scale / 3, 1.0); float3 c0 = src.sample(sClamp, uv).rgb; float a = src.sample(sClamp, uv).a, sl = pow(p[0] / 100, 1.5) * 0.22 + 0.002, sc = pow(p[1] / 100, 1.5) * 0.4 + 0.002; float yl = 0, wl = 0; float2 yc = 0; float wc = 0; const float2 o[5] = { float2(0, 0), float2(1, 0), float2(-1, 0), float2(0, 1), float2(0, -1) }; float3 ref[5]; for (int i = 0; i < 5; i++) ref[i] = src.sample(sClamp, uv + o[i] * t).rgb;
    for (int y = -3; y <= 3; y++) for (int x = -3; x <= 3; x++) { if (abs(x) + abs(y) > 5) continue; float2 q = uv + float2(x, y) * st * t; float dl = 0, dc = 0; float3 mid = 0; for (int i = 0; i < 5; i++) { float3 s = src.sample(sClamp, q + o[i] * t).rgb, d = s - ref[i]; if (i == 0) mid = s; float l = luma(d); dl += l * l; float2 k = chromaOf(d); dc += dot(k, k); } float g = exp(-(x * x + y * y) / 14.0), w1 = exp(-dl / 5 / (sl * sl)) * g, w2 = exp(-dc / 5 / (sc * sc) - dl / 5 / (sl * sl * 9)) * g; yl += luma(mid) * w1; wl += w1; yc += chromaOf(mid) * w2; wc += w2; }
    float l = yl / wl; float2 k = yc / wc; float l0 = luma(c0); l = mix(l, l0, p[3] / 100); float3 v = float3(l + 1.5748 * k.y, l - 0.1873 * k.x - 0.4681 * k.y, l + 1.8556 * k.x); dst.write(float4(v, a), gid);
}
/// Averages matching pixels of the neighbouring frames along the motion. Inputs: now, before, after, flow to before, flow to after.
kernel void fxTemporalDenoise(texture2d<float, access::sample> now [[texture(0)]], texture2d<float, access::sample> before [[texture(1)]], texture2d<float, access::sample> after [[texture(2)]], texture2d<float, access::sample> fb [[texture(3)]], texture2d<float, access::sample> fa [[texture(4)]],
                              texture2d<float, access::write> dst [[texture(5)]], constant FXUniforms &u [[buffer(0)]], constant float *p [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {
    float2 uv = TEXEL, t = 1 / u.size; float4 c = now.sample(sClamp, uv); float s = pow(p[0] / 100, 1.4) * 0.3 + 0.003; float4 sum = c; float w = 1; for (int i = 0; i < 2; i++) { float2 q = uv + (i == 0 ? fb.sample(sClamp, uv).rg : fa.sample(sClamp, uv).rg); if (any(q < 0) || any(q > 1)) continue; float d = 0; float4 v = i == 0 ? before.sample(sClamp, q) : after.sample(sClamp, q); for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) { float2 o = float2(x, y) * t * 1.5; float3 e = (i == 0 ? before.sample(sClamp, q + o) : after.sample(sClamp, q + o)).rgb - now.sample(sClamp, uv + o).rgb; d += dot(e, e); } float k = exp(-d / 27 / (s * s)); sum += v * k; w += k; } dst.write(sum / w, gid);
}
// amount, size px, color, distribution, shadows/highlights bias, animate, seed
FX(fxAddNoise) { float2 b = floor(AT / max(p[1], 1 / u.scale)); float f = (p[5] > 0.5 ? u.frame : 0) + p[6] * 1013; float4 c = src.sample(sClamp, TEXEL); float3 n; for (int i = 0; i < 3; i++) { float a = hash3(float3(b, f + i * 7919)), q = hash3(float3(b, f + i * 7919 + 3571)); n[i] = p[3] < 0.5 ? sqrt(-2 * log(max(a, 1e-5))) * cos(6.2831853 * q) * 0.4 : a * 2 - 1; } n = mix(float3(n.x), n, p[2] / 100); float l = luma(c.rgb), w = p[4] < 0 ? mix(1.0, 1 - l, -p[4] / 100) : mix(1.0, l, p[4] / 100); dst.write(float4(c.rgb + n * p[0] / 100 * 0.5 * w * c.a, c.a), gid); }
// range px, threshold, grain
FX(fxDeband) { float2 uv = TEXEL; float4 c = src.sample(sClamp, uv); float th = p[1] / 100 * 0.12; float3 sum = c.rgb; float w = 1; for (int i = 0; i < 4; i++) { float r = (hash3(float3(float2(gid), i)) * 0.8 + 0.2) * p[0] * u.scale, a = hash3(float3(float2(gid), i + 9)) * 6.2831853; float2 d = float2(cos(a), sin(a)) * r / u.size; float3 x = src.sample(sClamp, uv + d).rgb, y = src.sample(sClamp, uv - d).rgb, m = (x + y) / 2; float k = max3(abs(x.r - c.r), abs(x.g - c.g), abs(x.b - c.b)), k2 = max3(abs(y.r - c.r), abs(y.g - c.g), abs(y.b - c.b)); if (max(k, k2) < th) { sum += m * 2; w += 2; } } float3 v = sum / w + (hash2(float2(gid) + 71) - hash2(float2(gid) + 173)) * p[2] / 100 * 0.02; dst.write(float4(v, c.a), gid); }
// aux = median, threshold, amount
FX(fxDustMix) { float4 c = src.sample(sClamp, TEXEL), m = aux.sample(sClamp, TEXEL); float3 d = abs(c.rgb - m.rgb); float k = smoothstep(p[1] / 100, p[1] / 100 + 0.04, max3(d.r, d.g, d.b)); dst.write(mix(c, m, k), gid); }
// aux = blurred by the larger radius (rgb) , amount: boosts one band of detail and leaves edges and noise alone
FX(fxTextureBand) { float2 uv = TEXEL, t = max(p[1] * u.scale * 0.35, 0.7) / u.size; float4 c = src.sample(sClamp, uv), b = aux.sample(sClamp, uv); float3 fine = 0; for (int i = 0; i < 8; i++) { float a = i * 0.7854; fine += src.sample(sClamp, uv + float2(cos(a), sin(a)) * t).rgb; } fine = (fine + c.rgb * 2) / 10; float d = luma(fine) - luma(b.rgb); d *= exp(-d * d * 60); dst.write(float4(c.rgb + d * p[0] / 50, c.a), gid); }
// aux = blurred, contrast, mode (0 gray, 1 overlay sharpen), color
FX(fxHighPass) { float4 c = src.sample(sClamp, TEXEL), b = aux.sample(sClamp, TEXEL); float3 d = (c.rgb - b.rgb) * p[1] / 100; d = mix(float3(luma(d)), d, p[3] / 100); float3 v = 0.5 * c.a + d; if (p[2] > 0.5) { float3 h = 0.5 + d; v = select(1 - 2 * (1 - c.rgb) * (1 - h), 2 * c.rgb * h, c.rgb < 0.5); } dst.write(float4(v, c.a), gid); }
FX(fxDarkChannel) { float2 uv = TEXEL, t = 2 / u.size; float m = 1; for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++) { float3 c = src.sample(sClamp, uv + float2(x, y) * t).rgb; m = min(m, min3(c.r, c.g, c.b)); } dst.write(float4(m), gid); }
// aux = smoothed dark channel, amount, haze rgba, saturation
FX(fxDehaze) { float4 c = src.sample(sClamp, TEXEL); float d = aux.sample(sClamp, TEXEL).r, k = p[0] / 100; float3 A = toLinear(float3(p[1], p[2], p[3])), l = toLinear(max(c.rgb, 0.0)), v; if (k >= 0) { float t = max(1 - k * 0.95 * toLinear(float3(d)).r / max(luma(A), 0.05), 0.12); v = (l - A * c.a) / t + A * c.a; } else v = mix(l, A * c.a, -k * 0.85 * (0.35 + 0.65 * d)); v = max(v, 0.0); v = mix(float3(luma(v)), v, 1 + p[5] / 100 * abs(k)); dst.write(float4(toGamma(max(v, 0.0)), c.a), gid); }

// MARK: Utility

// left, top, right, bottom %, feather px, zoom to fill
FX(fxCrop) { float2 at = AT, lo = float2(p[0], p[1]) / 100 * u.layerSize, hi = (1 - float2(p[2], p[3]) / 100) * u.layerSize; float2 q = at; if (p[5] > 0.5 && all(hi > lo)) { float2 size = hi - lo; float k = min(size.x / u.layerSize.x, size.y / u.layerSize.y); q = (lo + hi) / 2 + (at - u.layerSize / 2) * k; dst.write(inBounds(src, rasterUV(q, u)), gid); return; } float f = max(p[4], 0.5 / u.scale); float2 a = min(at - lo, hi - at); float k = saturate(a.x / f / 2 + 0.5) * saturate(a.y / f / 2 + 0.5); if (any(hi <= lo)) k = 0; dst.write(src.sample(sClamp, TEXEL) * k, gid); }
FX(fxFlip) { float2 at = AT; if (p[0] > 0.5) at.x = u.layerSize.x - at.x; if (p[1] > 0.5) at.y = u.layerSize.y - at.y; dst.write(inBounds(src, rasterUV(at, u)), gid); }
// shift %, blend with original, seams soft
FX(fxOffset) { float2 at = AT, s = float2(p[0], p[1]) / 100 * u.layerSize, q = at - s; q -= floor(q / u.layerSize) * u.layerSize; float4 c = PICK(q); float w = p[3]; if (w > 0) { float2 e = min(q, u.layerSize - q); float2 k = saturate(1 - e / w) * 0.5; float2 m = q; if (k.x > 0) { m.x = u.layerSize.x - q.x; c = mix(c, PICK(m), k.x); } if (k.y > 0) { m = float2(q.x, u.layerSize.y - q.y); c = mix(c, PICK(m), k.y); } } dst.write(mix(c, src.sample(sClamp, TEXEL), p[2] / 100), gid); }
// red, green, blue, alpha sources
FX(fxSetChannels) { float4 c = src.sample(sClamp, TEXEL), s = unpremul(c); float3 h = rgb2hsl(saturate(s.rgb)); float v[9] = { s.r, s.g, s.b, c.a, luma(s.rgb), h.x, h.y, 1, 0 }; float4 o; for (int i = 0; i < 4; i++) o[i] = v[clamp(int(p[i]), 0, 8)]; dst.write(premul(o), gid); }
// radius px, smoothing, border px, border rgba, corners bit mask, inset px
FX(fxRoundCorners) { float2 at = AT - u.layerSize / 2, h = u.layerSize / 2 - p[8]; float r = min(p[0], min(h.x, h.y)); int side = int(p[7]); if (side == 1 && at.y > 0) r = 0; if (side == 2 && at.y < 0) r = 0; if (side == 3 && at.x > 0) r = 0; if (side == 4 && at.x < 0) r = 0; float n = 2 + p[1] / 100 * 3; float2 q = max(abs(at) - h + r, 0.0); float d = (r > 0 ? r * (pow(pow(q.x / r, n) + pow(q.y / r, n), 1 / n) - 1) : 0) + min(max(abs(at).x - h.x + r, abs(at).y - h.y + r), 0.0); if (r <= 0) d = max(abs(at).x - h.x, abs(at).y - h.y); float a = saturate(0.5 - d * u.scale); float4 c = src.sample(sClamp, TEXEL); if (p[2] > 0) c = over(float4(p[3], p[4], p[5], 1) * saturate(0.5 + (d + p[2]) * u.scale), c); dst.write(c * a, gid); }
// ratio, amount, color rgba, opacity, offset, feather
FX(fxLetterbox) { float2 at = AT; float asp = u.layerSize.x / u.layerSize.y, r = p[0], k = p[1] / 100; float4 c = src.sample(sClamp, TEXEL); float d; if (r >= asp) { float h = u.layerSize.x / r / 2, half_ = mix(u.layerSize.y / 2, h, k); d = abs(at.y - u.layerSize.y / 2 - p[7] / 100 * (u.layerSize.y / 2 - half_)) - half_; } else { float w = u.layerSize.y * r / 2, half_ = mix(u.layerSize.x / 2, w, k); d = abs(at.x - u.layerSize.x / 2 - p[7] / 100 * (u.layerSize.x / 2 - half_)) - half_; } float f = max(p[8], 0.5 / u.scale), a = saturate(d / f / 2 + 0.5) * p[6] / 100; if (k <= 0) a = 0; dst.write(over(float4(p[2], p[3], p[4], 1) * a, c), gid); }
// kind, color, opacity, line px
FX(fxGuides) { float2 at = AT, s = u.layerSize; float w = p[6] / 2, g = 0; int k = int(p[0]); float a = 0.5 / u.scale; float2 uv = at / s; if (k == 0) { float2 d = min(abs(uv - 1.0 / 3), abs(uv - 2.0 / 3)) * s; g = 1 - smoothstep(w - a, w + a, min(d.x, d.y)); } else if (k == 1) { float2 d = min(abs(uv - 0.381966), abs(uv - 0.618034)) * s; g = 1 - smoothstep(w - a, w + a, min(d.x, d.y)); } else if (k == 2) { float2 d = abs(at - s / 2); float len = 0.05 * min(s.x, s.y); g = max((1 - smoothstep(w - a, w + a, d.x)) * step(d.y, len), (1 - smoothstep(w - a, w + a, d.y)) * step(d.x, len)); } else if (k == 3) for (int i = 0; i < 2; i++) { float2 h = s * (i == 0 ? 0.45 : 0.4), d = abs(at - s / 2) - h; float e = abs(length(max(d, 0.0)) + min(max(d.x, d.y), 0.0)); g = max(g, 1 - smoothstep(w - a, w + a, e)); } else { float2 q = at - s / 2; float L = length(s), d1 = abs(q.x * s.y - q.y * s.x) / L, d2 = abs(q.x * s.y + q.y * s.x) / L; g = 1 - smoothstep(w - a, w + a, min(d1, d2)); } dst.write(over(float4(p[1], p[2], p[3], 1) * g * p[5] / 100, src.sample(sClamp, TEXEL)), gid); }
// black, white, gamma, invert
FX(fxAlphaLevels) { float4 c = src.sample(sClamp, TEXEL); float a = saturate((c.a - p[0] / 100) / max(p[1] / 100 - p[0] / 100, 1e-3)); a = pow(a, 1 / p[2]) * p[3] / 100; dst.write(float4(unpremul(c).rgb * a, a), gid); }

/// Mean and deviation of two pictures, one pixel each: source mean, source deviation, reference mean, reference deviation.
FX(fxMoments) { bool second = gid.x > 1; float3 m = 0, q = 0; float w = 0; for (int y = 0; y < 32; y++) for (int x = 0; x < 32; x++) { float2 uv = (float2(x, y) + 0.5) / 32; float4 c = second ? aux.sample(sClamp, uv) : src.sample(sClamp, uv); m += c.rgb; q += c.a > 1e-4 ? c.rgb * c.rgb / c.a : float3(0); w += c.a; } m /= max(w, 1e-3); q /= max(w, 1e-3); dst.write(float4((gid.x & 1) ? sqrt(max(q - m * m, 0.0)) : m, 1), gid); }
