#ifndef FLUXORA_COMMON_H
#define FLUXORA_COMMON_H

#include <metal_stdlib>
using namespace metal;

// Colors are premultiplied and gamma encoded (Rec. 709 primaries, sRGB curve) unless a name says linear.

struct FXUniforms {
    float2 size;       // raster size in pixels
    float2 origin;     // layer coordinates of the raster's top left corner
    float2 layerSize;  // layer frame in layer pixels
    float scale;       // raster pixels per layer pixel
    float time;        // layer time in seconds
    float frame;       // whole frame number at the composition rate
    float fps;
    float aux0;
    float aux1;
};

constexpr sampler sClamp(filter::linear, address::clamp_to_edge);
constexpr sampler sZero(filter::linear, address::clamp_to_zero);
constexpr sampler sMirror(filter::linear, address::mirrored_repeat);
constexpr sampler sWrap(filter::linear, address::repeat);
constexpr sampler sPoint(filter::nearest, address::clamp_to_edge);

// Every single pass effect has the same signature. Parameters arrive in the order the catalog declares them.
#define FX(name) kernel void name( \
    texture2d<float, access::sample> src [[texture(0)]], \
    texture2d<float, access::sample> aux [[texture(1)]], \
    texture2d<float, access::write> dst [[texture(2)]], \
    constant FXUniforms &u [[buffer(0)]], \
    constant float *p [[buffer(1)]], \
    uint2 gid [[thread_position_in_grid]])

#define TEXEL ((float2(gid) + 0.5) / u.size)

static inline float2 layerPoint(uint2 gid, constant FXUniforms &u) { return (float2(gid) + 0.5) / u.scale + u.origin; }
static inline float2 layerUV(uint2 gid, constant FXUniforms &u) { return layerPoint(gid, u) / u.layerSize; }
static inline float2 rasterUV(float2 layerPt, constant FXUniforms &u) { return (layerPt - u.origin) * u.scale / u.size; }
/// Layer coordinates of a point parameter given as a fraction of the frame.
static inline float2 pointParam(constant float *p, int i, constant FXUniforms &u) { return float2(p[i], p[i + 1]) * u.layerSize; }

static inline float4 unpremul(float4 c) { return c.a > 1e-5 ? float4(c.rgb / c.a, c.a) : float4(0); }
static inline float4 premul(float4 c) { return float4(c.rgb * c.a, c.a); }

static inline float3 toLinear(float3 c) {
    float3 a = abs(c);
    return sign(c) * select(pow((a + 0.055) / 1.055, 2.4), a / 12.92, a <= 0.04045);
}
static inline float3 toGamma(float3 c) {
    float3 a = abs(c);
    return sign(c) * select(1.055 * pow(a, 1.0 / 2.4) - 0.055, a * 12.92, a <= 0.0031308);
}

static inline float luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

static inline float3 rgb2hsv(float3 c) {
    float4 K = float4(0, -1.0 / 3, 2.0 / 3, -1);
    float4 a = mix(float4(c.bg, K.wz), float4(c.gb, K.xy), step(c.b, c.g));
    float4 q = mix(float4(a.xyw, c.r), float4(c.r, a.yzx), step(a.x, c.r));
    float d = q.x - min(q.w, q.y);
    return float3(abs(q.z + (q.w - q.y) / (6 * d + 1e-7)), d / (q.x + 1e-7), q.x);
}
static inline float3 hsv2rgb(float3 c) {
    float3 q = abs(fract(c.xxx + float3(1, 2.0 / 3, 1.0 / 3)) * 6 - 3);
    return c.z * mix(float3(1), saturate(q - 1), c.y);
}
static inline float3 rgb2hsl(float3 c) {
    float hi = max3(c.r, c.g, c.b), lo = min3(c.r, c.g, c.b), l = (hi + lo) / 2, d = hi - lo;
    if (d < 1e-6) return float3(0, 0, l);
    float s = d / max(1 - abs(2 * l - 1), 1e-6);
    float h = hi == c.r ? fmod((c.g - c.b) / d + 6, 6) : hi == c.g ? (c.b - c.r) / d + 2 : (c.r - c.g) / d + 4;
    return float3(h / 6, s, l);
}
static inline float3 hsl2rgb(float3 c) {
    float3 q = saturate(abs(fract(c.x + float3(0, 2.0 / 3, 1.0 / 3)) * 6 - 3) - 1);
    return c.z + c.y * (q - 0.5) * (1 - abs(2 * c.z - 1));
}

// Hashes and noise. Integer hashing keeps patterns identical on every GPU.
static inline uint hashU(uint x) {
    x ^= x >> 16; x *= 0x7feb352dU; x ^= x >> 15; x *= 0x846ca68bU; x ^= x >> 16;
    return x;
}
static inline uint hash3U(int3 v) { return hashU(uint(v.x) + hashU(uint(v.y) + hashU(uint(v.z)))); }
static inline float hash1(float x) { return float(hashU(uint(int(floor(x))) + 0x9e3779b9U)) / 4294967295.0; }
static inline float hash2(float2 v) { return float(hash3U(int3(int2(floor(v)), 7))) / 4294967295.0; }
static inline float hash3(float3 v) { return float(hash3U(int3(floor(v)))) / 4294967295.0; }
static inline float2 hash22(float2 v) {
    uint h = hash3U(int3(int2(floor(v)), 19));
    return float2(h & 0xffffU, h >> 16) / 65535.0;
}

static inline float gradDot(int3 c, float3 f) {
    uint h = hash3U(c);
    float3 g = float3(h & 1023U, (h >> 10) & 1023U, (h >> 20) & 1023U) / 511.5 - 1;
    return dot(g, f);
}
/// Gradient noise, roughly -1...1.
static inline float noise3(float3 x) {
    float3 i = floor(x), f = x - i, w = f * f * f * (f * (f * 6 - 15) + 10);
    int3 c = int3(i);
    float a = mix(mix(mix(gradDot(c, f), gradDot(c + int3(1, 0, 0), f - float3(1, 0, 0)), w.x),
                      mix(gradDot(c + int3(0, 1, 0), f - float3(0, 1, 0)), gradDot(c + int3(1, 1, 0), f - float3(1, 1, 0)), w.x), w.y),
                  mix(mix(gradDot(c + int3(0, 0, 1), f - float3(0, 0, 1)), gradDot(c + int3(1, 0, 1), f - float3(1, 0, 1)), w.x),
                      mix(gradDot(c + int3(0, 1, 1), f - float3(0, 1, 1)), gradDot(c + int3(1, 1, 1), f - float3(1, 1, 1)), w.x), w.y), w.z);
    return a * 1.1;
}
static inline float fbm(float3 x, int octaves) {
    float sum = 0, a = 0.5, n = 0;
    for (int i = 0; i < octaves; i++) { sum += noise3(x) * a; n += a; a *= 0.5; x = x * 2.02 + 19.7; }
    return sum / max(n, 1e-5) * 1.5;
}

static inline float2 rotate2(float2 v, float radians) {
    float c = cos(radians), s = sin(radians);
    return float2(c * v.x - s * v.y, s * v.x + c * v.y);
}
static inline float deg(float d) { return d * M_PI_F / 180; }

/// Even, low clumping offset for sample loops, 0...1.
static inline float interleaved(uint2 gid) { return fract(52.9829189 * fract(dot(float2(gid), float2(0.06711056, 0.00583715)))); }

static inline float4 over(float4 top, float4 bottom) { return top + bottom * (1 - top.a); }
static inline float smooth01(float x) { x = saturate(x); return x * x * (3 - 2 * x); }

#endif
