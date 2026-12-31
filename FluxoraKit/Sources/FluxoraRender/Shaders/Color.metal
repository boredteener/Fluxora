#include "Common.h"

// Color work happens on straight (not premultiplied) values so soft edges keep their color.
#define COLOR_IN float4 s0 = src.sample(sPoint, TEXEL); float4 c = unpremul(s0)
#define COLOR_OUT(rgbv) dst.write(float4((rgbv) * s0.a, s0.a), gid)

static float3 vibrance(float3 c, float sat, float vib, float skin) {
    float hi = max3(c.r, c.g, c.b), lo = min3(c.r, c.g, c.b), current = (hi - lo) / max(hi, 1e-4), l = luma(c);
    float h = rgb2hsv(max(c, 0.0)).x, isSkin = smoothstep(0.12, 0.05, abs(h - 0.06)) * skin;
    float k = sat * (1 + vib * (1 - saturate(current)) * (1 - isSkin * 0.75));
    return l + (c - l) * max(k, 0.0);
}

// MARK: Correction

// stops, offset, gamma
FX(fxExposure) { COLOR_IN; float3 l = toLinear(c.rgb) * exp2(p[0]) + p[1] / 100; COLOR_OUT(toGamma(pow(max(l, 0.0), 1 / max(p[2], 0.01)))); }

// brightness, contrast, pivot
FX(fxBrightnessContrast) {
    COLOR_IN;
    float k = p[1] >= 0 ? 1 + p[1] / 100 * 3 : 1 + p[1] / 100;
    COLOR_OUT((c.rgb + p[0] / 100 - p[2] / 100) * k + p[2] / 100);
}

// channel, in black, in white, gamma, out black, out white
FX(fxLevels) {
    COLOR_IN;
    float3 v = saturate((c.rgb - p[1] / 255) / max((p[2] - p[1]) / 255, 1e-4));
    v = mix(float3(p[4] / 255), float3(p[5] / 255), pow(v, 1 / max(p[3], 0.01)));
    int ch = int(p[0]);
    if (ch == 1) v = float3(v.r, c.gb); else if (ch == 2) v = float3(c.r, v.g, c.b); else if (ch == 3) v = float3(c.rg, v.b);
    COLOR_OUT(v);
}

// aux = 1024 x 1 table with the master curve already applied to each channel, p: amount
FX(fxCurves) {
    COLOR_IN;
    // Values above white continue along the slope at the end of the curve.
    float3 x = saturate(c.rgb), k = (x * 1023 + 0.5) / 1024;
    float3 v = float3(aux.sample(sClamp, float2(k.r, 0.5)).r, aux.sample(sClamp, float2(k.g, 0.5)).g, aux.sample(sClamp, float2(k.b, 0.5)).b);
    COLOR_OUT(mix(c.rgb, v + max(c.rgb - 1, 0.0), p[0] / 100));
}

// saturation, vibrance, protect skin
FX(fxSaturation) { COLOR_IN; COLOR_OUT(vibrance(c.rgb, p[0] / 100, p[1] / 100, p[2] / 100)); }

// hue, saturation, lightness
FX(fxHueSaturation) {
    COLOR_IN;
    float3 h = rgb2hsl(saturate(c.rgb));
    h.x = fract(h.x + p[0] / 360); h.y = saturate(h.y * (1 + p[1] / 100));
    h.z = p[2] >= 0 ? mix(h.z, 1.0, p[2] / 100) : h.z * (1 + p[2] / 100);
    COLOR_OUT(hsl2rgb(h));
}

// hue, saturation and lightness for red, orange, yellow, green, aqua, blue, purple, magenta
FX(fxHSLBands) {
    COLOR_IN;
    const float centers[9] = { 0, 30, 60, 120, 180, 230, 275, 315, 360 };
    float3 h = rgb2hsl(saturate(c.rgb)); float deg_ = h.x * 360; float3 sum = 0;
    for (int i = 0; i < 8; i++) {
        if (deg_ >= centers[i] && deg_ <= centers[i + 1]) {
            float t = smooth01((deg_ - centers[i]) / (centers[i + 1] - centers[i])); int j = (i + 1) % 8;
            sum = mix(float3(p[i * 3], p[i * 3 + 1], p[i * 3 + 2]), float3(p[j * 3], p[j * 3 + 1], p[j * 3 + 2]), t);
        }
    }
    float w = smoothstep(0.02, 0.2, h.y);
    h.x = fract(h.x + sum.x * w * 0.3 / 360 + 1); h.y = saturate(h.y * (1 + sum.y / 100 * w)); h.z = saturate(h.z + sum.z / 100 * w * 0.35 * h.y);
    COLOR_OUT(hsl2rgb(h));
}

static float hueMask(float3 rgb, float3 key, float range, float soft) {
    float3 a = rgb2hsv(saturate(rgb)), b = rgb2hsv(saturate(key));
    float d = abs(fract(a.x - b.x + 0.5) - 0.5) * 2, r = range / 100;
    return (1 - smoothstep(r, r + max(soft / 100, 0.01), d)) * smoothstep(0.04, 0.16, a.y) * smoothstep(0.02, 0.12, a.z);
}

// key rgba, range, softness, hue, saturation, lightness, show mask
FX(fxSecondary) {
    COLOR_IN;
    float m = hueMask(c.rgb, float3(p[0], p[1], p[2]), p[4], p[5]);
    if (p[9] > 0.5) { COLOR_OUT(float3(m)); return; }
    float3 h = rgb2hsl(saturate(c.rgb));
    h.x = fract(h.x + p[6] / 360 + 1); h.y = saturate(h.y * (1 + p[7] / 100)); h.z = saturate(h.z * (1 + p[8] / 100));
    COLOR_OUT(mix(c.rgb, hsl2rgb(h), m));
}

// shadows rgb, midtones rgb, highlights rgb, preserve luminosity
FX(fxColorBalance) {
    COLOR_IN;
    float l = luma(c.rgb);
    float3 w = float3(1 - smoothstep(0.0, 0.55, l), smoothstep(0.0, 0.4, l) * (1 - smoothstep(0.6, 1.0, l)), smoothstep(0.45, 1.0, l));
    float3 v = c.rgb + (float3(p[0], p[1], p[2]) * w.x + float3(p[3], p[4], p[5]) * w.y + float3(p[6], p[7], p[8]) * w.z) / 100 * 0.45;
    if (p[9] > 0.5) v += l - luma(v);
    COLOR_OUT(v);
}

// lift, gamma, gain, offset: each rgb then master; then contrast, pivot, saturation
FX(fxColorWheels) {
    COLOR_IN;
    float3 lift = float3(p[0], p[1], p[2]) + p[3], gam = float3(p[4], p[5], p[6]) + p[7], gain = float3(p[8], p[9], p[10]) + p[11], off = float3(p[12], p[13], p[14]) + p[15];
    float3 v = c.rgb * (1 + gain) + off * 0.5;
    v += lift * 0.5 * (1 - v);
    v = sign(v) * pow(abs(v), 1 / max(1 + gam, 0.05));
    v = (v - p[17] / 100) * (1 + p[16] / 100) + p[17] / 100;
    float l = luma(v);
    COLOR_OUT(l + (v - l) * p[18] / 100);
}

// temperature, tint, keep brightness
FX(fxWhiteBalance) {
    COLOR_IN;
    float t = p[0] / 100, g = p[1] / 100; float3 l = toLinear(c.rgb);
    // Gains in a cone-like space behave like changing the light rather than painting over it.
    const float3x3 toLMS = float3x3(float3(0.3904, 0.0708, 0.0231), float3(0.5499, 0.9632, 0.1280), float3(0.0089, 0.0014, 0.9362));
    const float3x3 toRGB = float3x3(float3(2.8589, -0.2104, -0.0418), float3(-1.6290, 1.1582, -0.1182), float3(-0.0248, 0.0003, 1.0687));
    float3 v = toRGB * ((toLMS * l) * float3(1 + t * 0.22 + g * 0.08, 1 - g * 0.10 + t * 0.03, 1 - t * 0.55 + g * 0.04));
    if (p[2] > 0.5) v *= luma(l) / max(luma(v), 1e-5);
    COLOR_OUT(toGamma(v));
}

// red out (r, g, b, constant), green out, blue out, monochrome
FX(fxChannelMixer) {
    COLOR_IN;
    float4 x = float4(c.rgb, 1);
    float3 v = float3(dot(x, float4(p[0], p[1], p[2], p[3])), dot(x, float4(p[4], p[5], p[6], p[7])), dot(x, float4(p[8], p[9], p[10], p[11]))) / 100;
    COLOR_OUT(p[12] > 0.5 ? float3(v.r) : v);
}

// reds, yellows, greens, cyans, blues, magentas, tint on, tint rgba
FX(fxBlackWhite) {
    COLOR_IN;
    float3 v = saturate(c.rgb); float lo = min3(v.r, v.g, v.b), hi = max3(v.r, v.g, v.b), mid = v.r + v.g + v.b - lo - hi;
    float h = rgb2hsv(v).x * 6; int i = int(floor(h)) % 6;
    // Each color is a pure hue plus the secondary next to it, so the six controls blend without steps.
    const int primary[6] = { 0, 2, 2, 4, 4, 0 }, secondary[6] = { 1, 1, 3, 3, 5, 5 };
    float g = lo + (hi - mid) * p[primary[i]] / 100 + (mid - lo) * p[secondary[i]] / 100;
    float3 o = float3(g);
    if (p[6] > 0.5) { float3 t = float3(p[7], p[8], p[9]); o = g < 0.5 ? 2 * g * t : 1 - 2 * (1 - g) * (1 - t); }
    COLOR_OUT(o);
}

// black rgba, white rgba, amount
FX(fxTint) { COLOR_IN; COLOR_OUT(mix(c.rgb, mix(float3(p[0], p[1], p[2]), float3(p[4], p[5], p[6]), luma(c.rgb)), p[8] / 100)); }

// shadows rgba, midtones rgba, highlights rgba, amount
FX(fxTritone) {
    COLOR_IN;
    float l = saturate(luma(c.rgb)); float3 a = float3(p[0], p[1], p[2]), b = float3(p[4], p[5], p[6]), d = float3(p[8], p[9], p[10]);
    COLOR_OUT(mix(c.rgb, l < 0.5 ? mix(a, b, l * 2) : mix(b, d, l * 2 - 1), p[12] / 100));
}

// four colors, contrast, smooth, amount
FX(fxGradientMap) {
    COLOR_IN;
    float x = saturate((luma(c.rgb) - 0.5) * (1 + p[16] / 100) + 0.5) * 3; int i = min(int(x), 2); float f = fract(min(x, 2.9999));
    if (p[17] > 0.5) f = smooth01(f);
    float3 a = float3(p[i * 4], p[i * 4 + 1], p[i * 4 + 2]), b = float3(p[i * 4 + 4], p[i * 4 + 5], p[i * 4 + 6]);
    COLOR_OUT(mix(c.rgb, toGamma(mix(toLinear(a), toLinear(b), f)), p[18] / 100));
}

// color rgba, density, preserve luminosity
FX(fxPhotoFilter) {
    COLOR_IN;
    float3 v = c.rgb * mix(float3(1), float3(p[0], p[1], p[2]), p[4] / 100);
    if (p[5] > 0.5) v += luma(c.rgb) - luma(v);
    COLOR_OUT(v);
}

// channel, blend
FX(fxInvert) {
    COLOR_IN;
    float3 v = c.rgb; int ch = int(p[0]);
    if (ch == 0) v = 1 - v; else if (ch <= 3) v[ch - 1] = 1 - v[ch - 1];
    else if (ch == 4) { float3 h = rgb2hsl(saturate(v)); h.z = 1 - h.z; v = hsl2rgb(h); }
    else { float3 h = rgb2hsl(saturate(v)); h.x = fract(h.x + 0.5); v = hsl2rgb(h); }
    COLOR_OUT(mix(c.rgb, v, p[1] / 100));
}

// aux = blurred picture, p: shadows, highlights, midtone contrast, color correction
FX(fxShadowHighlight) {
    COLOR_IN;
    float b = luma(unpremul(aux.sample(sClamp, TEXEL)).rgb), s = p[0] / 100, h = p[1] / 100, l = max(luma(c.rgb), 1e-4);
    // The local average decides the change, so detail inside shadows and highlights keeps its contrast.
    float up = pow(1 - saturate(b), 3.0) * s, down = pow(saturate(b), 3.0) * h;
    float v = pow(l, 1 / (1 + max(up, -0.7) * 1.3)) * 1.0;
    v = 1 - pow(max(1 - min(v, 1.0), 0.0), 1 / (1 + max(down, -0.7) * 1.3)) + max(v - 1, 0.0);
    v += (v - 0.5) * p[2] / 100 * (1 - abs(2 * saturate(v) - 1));
    float3 o = c.rgb * v / l; float g = luma(o);
    COLOR_OUT(g + (o - g) * (1 + (abs(up) + abs(down)) * p[3] / 100 * 0.5));
}

// range, cyan, magenta, yellow, black, relative
FX(fxSelectiveColor) {
    COLOR_IN;
    float3 v = saturate(c.rgb); float hi = max3(v.r, v.g, v.b), lo = min3(v.r, v.g, v.b), mid = v.r + v.g + v.b - hi - lo, w = 0; int r = int(p[0]);
    if (r == 0) w = v.r == hi ? hi - mid : 0; else if (r == 1) w = v.b == lo ? mid - lo : 0;
    else if (r == 2) w = v.g == hi ? hi - mid : 0; else if (r == 3) w = v.r == lo ? mid - lo : 0;
    else if (r == 4) w = v.b == hi ? hi - mid : 0; else if (r == 5) w = v.g == lo ? mid - lo : 0;
    else if (r == 6) w = saturate(lo * 2 - 1); else if (r == 7) w = 1 - abs(hi - 0.5) - abs(lo - 0.5); else w = saturate(1 - hi * 2);
    float3 ink = -float3(p[1], p[2], p[3]) / 100 - p[4] / 100;
    COLOR_OUT(saturate(v + w * ink * (p[5] > 0.5 ? 1 - v : float3(1))));
}

// key rgba, range, softness, desaturation, brightness of the rest
FX(fxLeaveColor) {
    COLOR_IN;
    float m = hueMask(c.rgb, float3(p[0], p[1], p[2]), p[4], p[5]), l = luma(c.rgb);
    COLOR_OUT(mix(mix(c.rgb, float3(l), p[6] / 100) * p[7] / 100, c.rgb, m));
}

// from rgba, to rgba, range, softness, keep shading
FX(fxChangeColor) {
    COLOR_IN;
    float3 a = float3(p[0], p[1], p[2]), b = float3(p[4], p[5], p[6]); float m = hueMask(c.rgb, a, p[8], p[9]);
    float3 h = rgb2hsv(saturate(c.rgb)), x = rgb2hsv(a), y = rgb2hsv(b);
    float3 v = hsv2rgb(float3(fract(h.x + y.x - x.x + 1), saturate(h.y * y.y / max(x.y, 0.05)), p[10] > 0.5 ? saturate(h.z * mix(1.0, y.z / max(x.z, 0.05), 0.5)) : y.z));
    COLOR_OUT(mix(c.rgb, v, m));
}

// hue, saturation, lightness, amount
FX(fxColorize) { COLOR_IN; float3 v = hsl2rgb(float3(fract(p[0] / 360 + 1), p[1] / 100, saturate(luma(c.rgb) + p[2] / 100))); COLOR_OUT(mix(c.rgb, v, p[3] / 100)); }

// blacks, shadows, midtones, highlights, whites
FX(fxToneEqualizer) {
    COLOR_IN;
    float e = clamp(log2(max(luma(toLinear(c.rgb)), 1e-4)), -10.0, 1.0), k = 0, n = 0;
    const float zones[5] = { -8, -5.5, -3, -1.2, 0 };
    for (int i = 0; i < 5; i++) { float w = exp(-pow((e - zones[i]) / 1.35, 2.0)); k += w * p[i]; n += w; }
    COLOR_OUT(toGamma(toLinear(c.rgb) * exp2(k / max(n, 1e-4) / 100 * 2.5)));
}

// curve, exposure, saturation. Published transfer functions for common camera logs.
FX(fxLogConvert) {
    COLOR_IN;
    float3 x = c.rgb, l; int k = int(p[0]);
    if (k == 0) l = select((x * 1023 - 95) * 0.01125 / (171.2102946929 - 95), pow(10.0, (x * 1023 - 420) / 261.5) * 0.19 - 0.01, x >= 171.2102946929 / 1023);      // S-Log3
    else if (k == 1) l = select((x - 0.125) / 5.6, pow(10.0, (x - 0.598206) / 0.241514) - 0.00873, x >= 0.181);                                                      // V-Log
    else if (k == 2) l = select((x - 0.092809) / 5.367655, (pow(10.0, (x - 0.385537) / 0.247190) - 0.052272) / 5.555556, x > 0.1496582);                              // LogC3
    else if (k == 3) l = select(-pow(10.0, (0.12512248 - x) / 0.36726845) / 14.98325 + 1 / 14.98325, (pow(10.0, (x - 0.12240537) / 0.36726845) - 1) / 14.98325, x >= 0.12512248); // C-Log3
    else l = select(sqrt(max(x, 0.0) / 47.28711236) - 0.05641088, exp2((x - 0.69336945) / 0.08550479) - 0.00964052, x >= 0.20689655);                                 // Apple Log
    l = max(l * exp2(p[1]), 0.0);
    // A filmic shoulder brings the wide range into a normal display.
    l = l * (1 + l / 16) / (1 + l * 0.42);
    float g = luma(l);
    COLOR_OUT(toGamma(max(g + (l - g) * p[2] / 100, 0.0)));
}

// aux = fxMoments output: source mean, source deviation, reference mean, reference deviation. p: amount, keep brightness
FX(fxColorMatch) {
    COLOR_IN;
    float3 m = aux.read(uint2(0, 0)).rgb, s = aux.read(uint2(1, 0)).rgb, rm = aux.read(uint2(2, 0)).rgb, rs = aux.read(uint2(3, 0)).rgb;
    float3 v = (c.rgb - m) * clamp(rs / max(s, 0.01), 0.3, 3.0) + rm;
    if (p[1] > 0.5) v += luma(c.rgb) - luma(v);
    COLOR_OUT(mix(c.rgb, v, p[0] / 100));
}

// low, high, saturation limit
FX(fxLegalRange) {
    COLOR_IN;
    float l = luma(c.rgb), lo = p[0] / 100, hi = p[1] / 100, k = (hi - lo) * 0.1;
    // Soft knees at both ends instead of hard clipping.
    float y = l > hi - k ? hi - k * exp(-(l - hi + k) / k) : l < lo + k ? lo + k * exp((l - lo - k) / k) : l;
    float3 d = c.rgb - l; float m = max3(abs(d.r), abs(d.g), abs(d.b)), lim = p[2] / 100;
    COLOR_OUT(y + d * (m > lim ? lim / m : 1));
}

/// 3D lookup with tetrahedral interpolation, which keeps greys neutral. p: amount
kernel void fxLUT(texture2d<float, access::sample> src [[texture(0)]], texture3d<float, access::sample> lut [[texture(1)]], texture2d<float, access::write> dst [[texture(2)]],
                  constant float &amount [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    float4 s0 = src.read(gid), c = unpremul(s0);
    float n = lut.get_width() - 1; float3 x = saturate(c.rgb) * n, i = min(floor(x), n - 1), f = x - i; uint3 b = uint3(i);
    float3 lo = lut.read(b).rgb, hi = lut.read(b + 1).rgb, r;
    if (f.r > f.g) {
        if (f.g > f.b) r = (1 - f.r) * lo + (f.r - f.g) * lut.read(b + uint3(1, 0, 0)).rgb + (f.g - f.b) * lut.read(b + uint3(1, 1, 0)).rgb + f.b * hi;
        else if (f.r > f.b) r = (1 - f.r) * lo + (f.r - f.b) * lut.read(b + uint3(1, 0, 0)).rgb + (f.b - f.g) * lut.read(b + uint3(1, 0, 1)).rgb + f.g * hi;
        else r = (1 - f.b) * lo + (f.b - f.r) * lut.read(b + uint3(0, 0, 1)).rgb + (f.r - f.g) * lut.read(b + uint3(1, 0, 1)).rgb + f.g * hi;
    } else {
        if (f.b > f.g) r = (1 - f.b) * lo + (f.b - f.g) * lut.read(b + uint3(0, 0, 1)).rgb + (f.g - f.r) * lut.read(b + uint3(0, 1, 1)).rgb + f.r * hi;
        else if (f.b > f.r) r = (1 - f.g) * lo + (f.g - f.b) * lut.read(b + uint3(0, 1, 0)).rgb + (f.b - f.r) * lut.read(b + uint3(0, 1, 1)).rgb + f.r * hi;
        else r = (1 - f.g) * lo + (f.g - f.r) * lut.read(b + uint3(0, 1, 0)).rgb + (f.r - f.b) * lut.read(b + uint3(1, 1, 0)).rgb + f.b * hi;
    }
    dst.write(float4(mix(c.rgb, r, amount) * s0.a, s0.a), gid);
}

// MARK: Looks

static float3 filmCurve(float3 x, float toe, float shoulder, float contrast) {
    x = (x - 0.45) * contrast + 0.45;
    x = select(x, toe * exp(min(x - toe, 0.0) / max(toe, 1e-3)), x < toe);
    float3 k = 1 - shoulder;
    return select(x, k + shoulder * (1 - exp(-(x - k) / shoulder)), x > k);
}

// stock, amount, fade, warmth, contrast
FX(fxFilmStock) {
    COLOR_IN;
    float3 x = c.rgb, l = toLinear(x); int k = int(p[0]);
    // Layers of dye absorb some of each other's color: that crosstalk plus a curve per layer is what makes a stock.
    float3x3 m; float3 toe, sh, con, lift;
    if (k == 0) { m = float3x3(float3(1.10, -0.04, 0.00), float3(-0.08, 1.06, -0.06), float3(-0.02, -0.02, 1.06)); toe = float3(.10, .09, .08); sh = float3(.32, .30, .36); con = float3(1.12, 1.10, 1.02); lift = float3(.012, .010, .022); }
    else if (k == 1) { m = float3x3(float3(1.04, 0.03, -0.01), float3(-0.02, 0.98, 0.04), float3(-0.02, -0.01, 0.97)); toe = float3(.12, .12, .13); sh = float3(.42, .40, .38); con = float3(0.95, 0.96, 0.94); lift = float3(.030, .026, .024); }
    else if (k == 2) { m = float3x3(float3(1.28, -0.10, -0.06), float3(-0.18, 1.24, -0.14), float3(-0.10, -0.14, 1.20)); toe = float3(.05, .05, .05); sh = float3(.20, .22, .22); con = float3(1.32, 1.28, 1.26); lift = float3(0); }
    else if (k == 3) { m = float3x3(float3(0.96, 0.06, 0.02), float3(0.02, 1.04, 0.06), float3(0.02, -0.10, 0.92)); toe = float3(.08, .10, .14); sh = float3(.34, .34, .44); con = float3(1.06, 1.10, 0.92); lift = float3(.010, .022, .038); }
    else if (k == 4) { m = float3x3(float3(1.02, -0.02, 0.04), float3(-0.04, 0.98, 0.02), float3(0.02, 0.04, 0.94)); toe = float3(.07, .08, .07); sh = float3(.26, .32, .30); con = float3(1.16, 1.06, 1.12); lift = float3(.004, .014, .030); }
    else { float g = dot(l, float3(0.28, 0.60, 0.12)); m = float3x3(1.0); l = float3(g); toe = float3(.06); sh = float3(.30); con = float3(1.26); lift = float3(.012); }
    float3 v = filmCurve(toGamma(max(m * l, 0.0)), 0, 0.0001, 1);
    for (int i = 0; i < 3; i++) v[i] = filmCurve(float3(v[i]), toe[i], sh[i], con[i] * (1 + p[4] / 100))[0];
    v = v * (1 - lift) + lift;
    v = mix(v, v * 0.86 + 0.09, p[2] / 100);
    v *= 1 + float3(0.10, 0.01, -0.12) * p[3] / 100;
    COLOR_OUT(mix(x, v, p[1] / 100));
}

// amount, contrast: keeping silver in the print adds a grey copy over the color
FX(fxBleachBypass) {
    COLOR_IN;
    float l = luma(c.rgb); float3 v = l < 0.45 ? 2 * c.rgb * l : 1 - 2 * (1 - c.rgb) * (1 - l);
    v = mix(float3(l), v, 0.55); v = (v - 0.5) * (1 + p[1] / 100) + 0.5;
    COLOR_OUT(mix(c.rgb, v, p[0] / 100));
}

// amount, balance, protect skin
FX(fxTealOrange) {
    COLOR_IN;
    float l = luma(c.rgb), h = rgb2hsv(saturate(c.rgb)).x, skin = smoothstep(0.13, 0.03, abs(h - 0.065)), t = smoothstep(0.1, 0.9, l + p[1] / 200);
    float3 warm = float3(1.0, 0.55, 0.20), cool = float3(0.0, 0.52, 0.60);
    float3 tint = mix(cool, warm, mix(t, 1.0, skin * p[2] / 100)); tint -= luma(tint);
    float3 v = c.rgb + tint * (0.22 + 0.2 * (1 - abs(2 * l - 1)));
    // Hues are pulled towards the nearer of the two poles.
    float3 q = rgb2hsv(saturate(v)); float pole = cos((q.x - 0.07) * 6.2831853) > 0 ? 0.07 : 0.52; q.x = fract(q.x + (fract(pole - q.x + 0.5) - 0.5) * 0.45 + 1);
    COLOR_OUT(mix(c.rgb, hsv2rgb(q), p[0] / 100));
}

// amount, type
FX(fxCrossProcess) {
    COLOR_IN;
    float3 x = saturate(c.rgb), v;
    if (int(p[1]) == 0) v = float3(smooth01(x.r) * 1.04, mix(x.g, smooth01(x.g), 0.8), x.b * 0.62 + 0.18);
    else v = float3(pow(x.r, 1.25) * 0.95, mix(x.g, smooth01(x.g), 0.9) * 1.05, pow(x.b, 0.7) * 0.92);
    COLOR_OUT(mix(c.rgb, v, p[0] / 100));
}

// amount, moonlight, highlights kept
FX(fxDayForNight) {
    COLOR_IN;
    float3 l = toLinear(c.rgb); float y = luma(l);
    // Eyes lose color and shift to blue in the dark, while practical lights stay warm.
    float rod = dot(l, float3(0.08, 0.52, 0.40)); float3 n = mix(l * 0.35, float3(0.35, 0.55, 1.0) * rod * 0.9, p[1] / 100) * 0.16;
    n += l * smoothstep(0.55, 1.0, y) * p[2] / 100;
    COLOR_OUT(mix(c.rgb, toGamma(n), p[0] / 100));
}

// amount, fade, warmth, tint rgba
FX(fxVintageFade) {
    COLOR_IN;
    float l = luma(c.rgb); float3 v = mix(float3(l), c.rgb, 0.72); v = v * (1 - p[1] / 100 * 0.38) + p[1] / 100 * float3(0.17, 0.14, 0.16);
    v = mix(v, v * float3(1.08, 1.0, 0.84), p[2] / 100); v = mix(v, 1 - (1 - v) * (1 - float3(p[3], p[4], p[5]) * 0.16), 1 - l);
    COLOR_OUT(mix(c.rgb, v, p[0] / 100));
}

// process, amount
FX(fxTechnicolor) {
    COLOR_IN;
    float3 x = c.rgb, v;
    if (int(p[0]) == 0) { float r = x.r, g = (x.g + x.b) / 2; v = float3(r * 0.92 + 0.06 * g, g * 0.82 + 0.10 * r, g * 0.88 + 0.02 * r); }
    else { float3 n = 1 - float3(x.r - (x.g + x.b) * 0.22, x.g - (x.r + x.b) * 0.22, x.b - (x.r + x.g) * 0.22) / 0.56; v = 1 - n; v = mix(v, smooth01(v.x) * float3(1, 0, 0) + smooth01(v.y) * float3(0, 1, 0) + smooth01(v.z) * float3(0, 0, 1), 0.5); }
    COLOR_OUT(mix(x, v, p[1] / 100));
}

// amount, foliage hue rgba, sky darkening
FX(fxInfrared) {
    COLOR_IN;
    float3 h = rgb2hsv(saturate(c.rgb)); float green = smoothstep(0.17, 0.0, abs(h.x - 0.27)) * smoothstep(0.08, 0.35, h.y), sky = smoothstep(0.12, 0.03, abs(h.x - 0.58)) * smoothstep(0.1, 0.4, h.y);
    float3 v = mix(c.rgb, float3(p[1], p[2], p[3]) * (0.35 + 0.9 * h.z), green); v = mix(v, v * float3(0.35, 0.45, 0.55), sky * p[5] / 100);
    COLOR_OUT(mix(c.rgb, v, p[0] / 100));
}

// amount, size, roundness, feather, center, color rgba, highlights
FX(fxVignette) {
    COLOR_IN;
    float2 v = (layerUV(gid, u) - float2(p[4], p[5])) * 2, a = v * mix(float2(1), u.layerSize / max(u.layerSize.x, u.layerSize.y), p[2] / 100);
    float d = length(a) / max(p[1] / 100 * 1.4142, 0.05), m = smoothstep(1 - p[3] / 100, 1 + p[3] / 100 * 0.6, d) * p[0] / 100;
    m *= 1 - smoothstep(0.7, 1.0, luma(c.rgb)) * p[10] / 100;
    COLOR_OUT(m >= 0 ? toGamma(mix(toLinear(c.rgb), toLinear(float3(p[6], p[7], p[8])), m)) : toGamma(toLinear(c.rgb) * (1 - m * 1.5)));
}

// amount, size, color, shadows, highlights, seed
FX(fxFilmGrain) {
    COLOR_IN;
    // Grain is laid out in frame pixels, so preview and export show the same grain.
    float2 x = layerPoint(gid, u) / max(p[1], 0.3); float t = u.frame + p[5] * 101;
    float3 n; for (int i = 0; i < 3; i++) n[i] = noise3(float3(x, t * 7.13 + i * 31)) + 0.5 * noise3(float3(x * 2.1, t * 3.7 + i * 17));
    n = mix(float3(n.g), n, p[2] / 100); float l = saturate(luma(c.rgb));
    float w = mix(1.0, 4 * l * (1 - l), 0.75) * mix(p[3] / 100, p[4] / 100, l);
    COLOR_OUT(c.rgb + n * w * p[0] / 100 * 0.28);
}

// shadow rgba, highlight rgba, balance, amount
FX(fxSplitTone) {
    COLOR_IN;
    float l = luma(c.rgb), t = smoothstep(0.0, 1.0, l - p[8] / 200); float3 a = float3(p[0], p[1], p[2]), b = float3(p[4], p[5], p[6]);
    float3 k = mix(a - luma(a), b - luma(b), t); COLOR_OUT(c.rgb + k * p[9] / 100 * (0.25 + 0.75 * (1 - abs(2 * l - 1))));
}

// contrast, pivot, toe, shoulder, saturation
FX(fxFilmicContrast) {
    COLOR_IN;
    float3 v = c.rgb; float pv = p[1] / 100, k = 1 + p[0] / 100 * 2;
    v = select(1 - (1 - pv) * pow(max((1 - v) / (1 - pv), 0.0), k), pv * pow(max(v / pv, 0.0), k), v < pv);
    v = mix(v, v * (1 - p[2] / 100 * 0.2) + p[2] / 100 * 0.12, 1 - smoothstep(0.0, 0.5, v)); v -= p[3] / 100 * 0.25 * pow(saturate(v), 4.0);
    float l = luma(v); COLOR_OUT(l + (v - l) * p[4] / 100);
}

// amount, age, seed
FX(fxSepia) {
    COLOR_IN;
    float l = luma(c.rgb); float2 at = layerPoint(gid, u); float stain = fbm(float3(at / 260, p[2]), 4) * p[1] / 100;
    float3 v = mix(float3(0.13, 0.075, 0.03), float3(1.0, 0.93, 0.78), smooth01(l * 0.9 + 0.05)); v = v * (1 - 0.12 * p[1] / 100) + 0.07 * p[1] / 100; v *= 1 + stain * float3(0.22, 0.28, 0.4);
    COLOR_OUT(mix(c.rgb, v, p[0] / 100));
}

// gain, noise, scanlines, vignette
FX(fxNightVision) {
    COLOR_IN;
    float l = luma(toLinear(c.rgb)); l = 1 - exp(-l * (1 + p[0] / 100 * 9)); float2 at = layerPoint(gid, u), uv = layerUV(gid, u);
    l += (hash2(floor(at / 2) + u.frame * 91) - 0.5) * p[1] / 100 * 0.6; l *= 1 - p[2] / 100 * 0.35 * (0.5 + 0.5 * sin(at.y * 1.6));
    float2 v = (uv - 0.5) * u.layerSize / min(u.layerSize.x, u.layerSize.y); l *= mix(1.0, 1 - smoothstep(0.38, 0.52, length(v)), p[3] / 100);
    COLOR_OUT(float3(0.10, 1.0, 0.25) * l + float3(0.6, 0.6, 0.6) * pow(saturate(l), 5.0));
}

// palette, contrast, offset
FX(fxThermal) {
    COLOR_IN;
    float t = saturate((luma(c.rgb) - 0.5) * (1 + p[1] / 100) + 0.5 + p[2] / 200);
    float3 v = int(p[0]) == 0 ? saturate(float3(1.5 * t - 0.15 + 0.4 * sin(t * 3.1), 3.2 * t - 2.0 + 0.5 * step(0.8, t), sin(t * 5.4) * 0.75 + step(0.9, t) * (t - 0.9) * 9))
             : int(p[0]) == 1 ? saturate(float3(1.5) - abs(4 * t - float3(3, 2, 1))) : float3(1 - t);
    COLOR_OUT(v);
}

// amount, brightness
FX(fxPastel) { COLOR_IN; float3 h = rgb2hsl(saturate(c.rgb)); h.y = saturate(h.y * 0.62 + 0.1 * smoothstep(0.02, 0.1, h.y)); h.z = mix(h.z, 0.62 + 0.36 * h.z, 0.55 + p[1] / 250); COLOR_OUT(mix(c.rgb, hsl2rgb(h), p[0] / 100)); }

// red filter, contrast, crush
FX(fxNoir) {
    COLOR_IN;
    float l = dot(c.rgb, mix(float3(0.3, 0.59, 0.11), float3(0.95, 0.15, -0.10), p[0] / 100)), k = 1 + p[1] / 100 * 3; l = saturate(l);
    l = l < 0.45 ? 0.45 * pow(l / 0.45, k) : 1 - 0.55 * pow((1 - l) / 0.55, k); l = max(l - p[2] / 100 * 0.25, 0.0) / (1 - p[2] / 100 * 0.25); COLOR_OUT(float3(l) * float3(0.985, 0.99, 1.0));
}

// aux = blurred picture, p: strength, detail, saturation
FX(fxLocalTone) {
    COLOR_IN;
    float3 l = max(toLinear(c.rgb), 0.0); float y = max(luma(l), 1e-4), b = max(luma(toLinear(unpremul(aux.sample(sClamp, TEXEL)).rgb)), 1e-3);
    float base = pow(b, 1 - p[0] / 100 * 0.55) * exp2(-p[0] / 100 * 0.7), v = base * pow(y / b, 1 + p[1] / 100 * 0.8);
    float3 o = toGamma(l / y * v); float g = luma(o); COLOR_OUT(g + (o - g) * p[2] / 100);
}

// amount, vignette
FX(fxLomo) {
    COLOR_IN;
    float2 v = layerUV(gid, u) - 0.5; float3 x = saturate(c.rgb), o = float3(pow(smooth01(x.r), 0.95), smooth01(x.g), x.b * 0.74 + 0.11); float g = luma(o); o = g + (o - g) * 1.45;
    o *= 1 - smoothstep(0.12, 0.52, dot(v, v) * 1.6) * p[1] / 100; COLOR_OUT(mix(c.rgb, o, p[0] / 100));
}

// amount, sun position, glow
FX(fxGoldenHour) {
    COLOR_IN;
    float2 d = layerUV(gid, u) - float2(p[1], p[2]); float sun = exp(-dot(d, d) * 2.2) * p[3] / 100; float3 l = toLinear(c.rgb); float y = luma(l);
    l = mix(l * float3(1.28, 0.92, 0.58), l * float3(0.85, 0.80, 1.05), 1 - smoothstep(0.0, 0.35, y)); l += float3(1.0, 0.46, 0.13) * sun * (0.35 + y * 0.8); COLOR_OUT(mix(c.rgb, toGamma(l / (1 + l * 0.25) * 1.1), p[0] / 100));
}

// amount, balance
FX(fxCyberpunk) {
    COLOR_IN;
    float3 h = rgb2hsv(saturate(c.rgb)); float warm = smoothstep(-0.2, 0.4, cos((h.x - 0.95) * 6.2831853) + p[1] / 100); float3 a = mix(float3(0.04, 0.85, 0.98), float3(1.0, 0.10, 0.65), warm);
    float l = luma(c.rgb); float3 v = l < 0.5 ? 2 * l * a : 1 - 2 * (1 - l) * (1 - a); v = mix(c.rgb, v, 0.35 + 0.5 * h.y) + float3(0.03, 0.0, 0.08) * (1 - l); COLOR_OUT(mix(c.rgb, (v - 0.5) * 1.18 + 0.48, p[0] / 100));
}

// amount, frost
FX(fxWinter) { COLOR_IN; float l = luma(c.rgb); float3 v = mix(float3(l), c.rgb, 0.45) * float3(0.86, 0.98, 1.16); v = mix(v, float3(0.93, 0.97, 1.0), smoothstep(0.45, 1.0, l) * p[1] / 100 * 0.7); COLOR_OUT(mix(c.rgb, v, p[0] / 100)); }

// hues, saturation, softness: snaps every hue to a small palette
FX(fxHueQuantize) {
    COLOR_IN;
    float3 h = rgb2hsv(saturate(c.rgb)); float x = h.x * p[0] + p[3] / 360 * p[0], k = floor(x), f = x - k, s = p[2] / 100 * 0.5; f = smoothstep(0.5 - s - 1e-3, 0.5 + s, f);
    h.x = fract((k + f) / p[0] - p[3] / 360 + 1); h.y = saturate(h.y * p[1] / 100); COLOR_OUT(hsv2rgb(h));
}
