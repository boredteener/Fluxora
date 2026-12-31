#include "Common.h"

// MARK: Layer quads

struct LightUniform {
    float4 position;   // xyz, w = kind (0 ambient, 1 point, 2 spot, 3 parallel)
    float4 direction;  // xyz, w = falloff radius
    float4 color;      // rgb
    float4 cone;       // cos outer, cos inner
};

struct QuadUniforms {
    float4x4 toClip;
    float4x4 toWorld;
    float4 rect;       // raster rectangle in layer pixels: x, y, width, height
    float4 eye;        // camera position, w = 1 when lit
    float4 material;   // ambient, diffuse, specular, shininess
    float4 weight;     // x = sample weight, y = metal, z = light count, w = edge expansion in layer pixels
};

struct QuadVertex {
    float4 position [[position]];
    float2 local;      // 0...1 over the raster
    float3 world;
};

vertex QuadVertex quadVertex(uint vid [[vertex_id]], constant QuadUniforms &q [[buffer(0)]]) {
    float2 c = float2(vid & 1, vid >> 1);
    float2 e = q.weight.w * (c * 2 - 1);
    float2 pt = q.rect.xy + c * q.rect.zw + e;
    QuadVertex o;
    o.position = q.toClip * float4(pt, 0, 1);
    o.local = (pt - q.rect.xy) / q.rect.zw;
    o.world = (q.toWorld * float4(pt, 0, 1)).xyz;
    return o;
}

static float3 lightSurface(float3 base, float3 world, float3 normal, constant QuadUniforms &q, constant LightUniform *lights) {
    float3 view = normalize(q.eye.xyz - world);
    if (dot(normal, view) < 0) normal = -normal;
    float3 diffuse = 0, specular = 0, ambient = 0;
    for (int i = 0; i < int(q.weight.z); i++) {
        constant LightUniform &l = lights[i];
        int kind = int(l.position.w);
        if (kind == 0) { ambient += l.color.rgb; continue; }
        float3 toLight = kind == 3 ? -l.direction.xyz : l.position.xyz - world;
        float distance = length(toLight);
        float3 d = toLight / max(distance, 1e-4);
        float power = 1;
        if (kind == 2) power = smoothstep(l.cone.x, max(l.cone.y, l.cone.x + 1e-4), dot(-d, l.direction.xyz));
        if (kind != 3 && l.direction.w > 0) { float r = max(distance / l.direction.w, 1.0); power /= r * r; }
        diffuse += l.color.rgb * power * saturate(dot(normal, d));
        specular += l.color.rgb * power * pow(saturate(dot(normal, normalize(d + view))), q.material.w);
    }
    float3 tint = mix(float3(1), base, q.weight.y);
    return base * (ambient * q.material.x + diffuse * q.material.y * 2) + specular * tint * q.material.z;
}

fragment float4 quadFragment(QuadVertex in [[stage_in]], constant QuadUniforms &q [[buffer(0)]], constant LightUniform *lights [[buffer(1)]],
                             texture2d<float> image [[texture(0)]]) {
    // Coverage from the distance to each edge, in screen pixels, gives smooth edges at any angle.
    float2 d = min(in.local, 1 - in.local) / max(fwidth(in.local), 1e-8);
    float coverage = saturate(d.x + 0.5) * saturate(d.y + 0.5);
    float4 c = image.sample(sClamp, in.local);
    if (q.eye.w > 0.5 && c.a > 0) {
        float3 n = normalize(cross(dfdx(in.world), dfdy(in.world)));
        c.rgb = lightSurface(c.rgb / c.a, in.world, n, q, lights) * c.a;
    }
    return c * coverage * q.weight.x;
}

// MARK: Copy and scale

struct CopyVertex { float4 position [[position]]; float2 uv; };

/// One triangle that covers the whole target.
vertex CopyVertex copyVertex(uint vid [[vertex_id]]) {
    float2 c = float2((vid << 1) & 2, vid & 2);
    return { float4(c * float2(2, -2) + float2(-1, 1), 0, 1), c };
}
fragment float4 copyFragment(CopyVertex in [[stage_in]], constant float &weight [[buffer(0)]], texture2d<float> image [[texture(0)]]) { return image.sample(sClamp, in.uv) * weight; }

kernel void copyInto(texture2d<float, access::sample> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                     constant float4 &map [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    // map: source uv = pixel * map.zw + map.xy. Outside the source is transparent.
    float2 uv = (float2(gid) + 0.5) * map.zw + map.xy;
    float2 size = float2(src.get_width(), src.get_height());
    float2 d = min(uv, 1 - uv) * size;
    float inside = saturate(d.x + 0.5) * saturate(d.y + 0.5);
    dst.write(src.sample(sClamp, uv) * inside, gid);
}

kernel void halveImage(texture2d<float, access::sample> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                       uint2 gid [[thread_position_in_grid]]) {
    // Thirteen taps: a box filter with softened corners, which avoids shimmer when footage is reduced a lot.
    float2 t = 1 / float2(src.get_width(), src.get_height()), uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
    float4 c = src.sample(sClamp, uv) * 0.125;
    for (int y = -1; y <= 1; y += 2) for (int x = -1; x <= 1; x += 2) c += src.sample(sClamp, uv + float2(x, y) * t) * 0.125;
    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) if (x != 0 || y != 0)
        c += src.sample(sClamp, uv + float2(x, y) * 2 * t) * (x == 0 || y == 0 ? 0.0625 : 0.03125);
    dst.write(c, gid);
}

/// u and v turn an upright position into the stored one: x factor, y factor, offset.
struct YUVUniforms { float4x4 toRGB; float4 u; float4 v; };

static float2 storedUV(float2 uv, constant YUVUniforms &y) { return float2(dot(uv, y.u.xy) + y.u.z, dot(uv, y.v.xy) + y.v.z); }

kernel void yuvToRGB(texture2d<float, access::sample> luma [[texture(0)]], texture2d<float, access::sample> chroma [[texture(1)]],
                     texture2d<float, access::write> dst [[texture(2)]], constant YUVUniforms &y [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    float2 uv = storedUV((float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height()), y);
    // Chroma sits on the left edge of each pair of luma samples in ordinary 4:2:0 video.
    float2 cuv = uv + float2(0.25 / float(chroma.get_width()), 0);
    float3 yuv = float3(luma.sample(sClamp, uv).r, chroma.sample(sClamp, cuv).rg);
    dst.write(float4((y.toRGB * float4(yuv, 1)).rgb, 1), gid);
}

/// Same for footage that is stored as color, where transparency is already multiplied in.
kernel void copyTurned(texture2d<float, access::sample> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                       constant YUVUniforms &y [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    dst.write(src.sample(sClamp, storedUV((float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height()), y)), gid);
}
// MARK: Blending

static float3 clipColor(float3 c) {
    float l = luma(c), n = min3(c.r, c.g, c.b), x = max3(c.r, c.g, c.b);
    if (n < 0) c = l + (c - l) * l / max(l - n, 1e-6);
    if (x > 1) c = l + (c - l) * (1 - l) / max(x - l, 1e-6);
    return c;
}
static float3 setLum(float3 c, float l) { return clipColor(c + l - luma(c)); }
static float satOf(float3 c) { return max3(c.r, c.g, c.b) - min3(c.r, c.g, c.b); }
static float3 setSat(float3 c, float s) { float lo = min3(c.r, c.g, c.b), d = satOf(c); return d > 1e-6 ? (c - lo) * s / d : float3(0); }

/// b is the backdrop, s the layer. Mode numbers match BlendMode in Swift.
static float3 blendColors(int mode, float3 b, float3 s) {
    switch (mode) {
        case 2: return min(b, s);
        case 3: return b * s;
        case 4: return select(1 - min(float3(1), (1 - b) / max(s, 1e-5)), float3(1), b >= 1);
        case 5: return max(b + s - 1, 0.0);
        case 6: return luma(s) < luma(b) ? s : b;
        case 7: return max(b, s);
        case 8: return b + s - b * s;
        case 9: return select(min(float3(1), b / max(1 - s, 1e-5)), float3(0), b <= 0);
        case 10: return b + s;
        case 11: return luma(s) > luma(b) ? s : b;
        case 12: return select(1 - 2 * (1 - b) * (1 - s), 2 * b * s, b < 0.5);
        case 13: {
            float3 d = select(sqrt(max(b, 0.0)), ((16 * b - 12) * b + 4) * b, b <= 0.25);
            return select(b + (2 * s - 1) * (d - b), b - (1 - 2 * s) * b * (1 - b), s <= 0.5);
        }
        case 14: return select(1 - 2 * (1 - b) * (1 - s), 2 * b * s, s < 0.5);
        case 15: return select(min(float3(1), b / max(2 * (1 - s), 1e-5)), 1 - min(float3(1), (1 - b) / max(2 * s, 1e-5)), s < 0.5);
        case 16: return saturate(b + 2 * s - 1);
        case 17: return select(max(b, 2 * s - 1), min(b, 2 * s), s < 0.5);
        case 18: return select(float3(0), float3(1), b + s >= 1);
        case 19: return abs(b - s);
        case 20: return b + s - 2 * b * s;
        case 21: return max(b - s, 0.0);
        case 22: return min(b / max(s, 1e-5), 1.0);
        case 23: return setLum(setSat(s, satOf(b)), luma(b));
        case 24: return setLum(setSat(b, satOf(s)), luma(b));
        case 25: return setLum(s, luma(b));
        case 26: return setLum(b, luma(s));
        default: return s;
    }
}

struct CompositeUniforms {
    int mode;
    int matte;       // -1 none, then MatteMode
    int linear;
    int keepAlpha;   // draw only where the backdrop already has pixels
    float opacity;
    float seed;
};

static float matteValue(float4 m, int kind) {
    if (kind < 0) return 1;
    float v = kind < 2 ? m.a : luma(m.rgb);
    return saturate((kind & 1) ? 1 - v : v);
}

kernel void compositeLayer(texture2d<float, access::read> backdrop [[texture(0)]], texture2d<float, access::read> layer [[texture(1)]],
                           texture2d<float, access::read> matte [[texture(2)]], texture2d<float, access::write> dst [[texture(3)]],
                           constant CompositeUniforms &c [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    float4 b = backdrop.read(gid), s = layer.read(gid) * c.opacity;
    if (c.matte >= 0) s *= matteValue(matte.read(gid), c.matte);
    if (c.mode >= 27) {
        // Stencils and silhouettes cut everything below instead of drawing.
        float4 out = b;
        if (c.mode == 27) out = b * s.a;
        if (c.mode == 28) out = b * saturate(luma(s.rgb));
        if (c.mode == 29) out = b * (1 - s.a);
        if (c.mode == 30) out = b * (1 - saturate(luma(s.rgb)));
        if (c.mode == 31) out = float4(b.rgb + s.rgb, min(b.a + s.a, 1.0));
        dst.write(out, gid);
        return;
    }
    if (c.mode == 1) {
        float n = float(hash3U(int3(int2(gid), int(c.seed)))) / 4294967295.0;
        s = n < s.a ? float4(unpremul(s).rgb, 1) : float4(0);
    }
    if (s.a <= 0 && c.mode != 10) { dst.write(b, gid); return; }
    float3 cb = b.a > 1e-5 ? b.rgb / b.a : float3(0), cs = s.a > 1e-5 ? s.rgb / s.a : float3(0);
    if (c.linear) { cb = toLinear(cb); cs = toLinear(cs); }
    float3 mixed = c.mode <= 1 ? cs : blendColors(c.mode, cb, cs);
    float a = c.keepAlpha ? b.a : s.a + b.a - s.a * b.a;
    // Standard compositing: the blend applies only where both overlap.
    float3 rgb = c.keepAlpha ? s.a * b.a * mixed + (1 - s.a) * b.a * cb
                             : s.a * (1 - b.a) * cs + s.a * b.a * mixed + (1 - s.a) * b.a * cb;
    if (c.linear) rgb = a > 1e-5 ? toGamma(rgb / a) * a : float3(0);
    dst.write(float4(rgb, a), gid);
}

/// Mixes an adjusted copy of the frame back through a coverage image.
kernel void mixByCoverage(texture2d<float, access::read> before [[texture(0)]], texture2d<float, access::read> after [[texture(1)]],
                          texture2d<float, access::read> coverage [[texture(2)]], texture2d<float, access::write> dst [[texture(3)]],
                          constant float &opacity [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    dst.write(mix(before.read(gid), after.read(gid), saturate(coverage.read(gid).a * opacity)), gid);
}

kernel void multiplyAlpha(texture2d<float, access::read> image [[texture(0)]], texture2d<float, access::sample> mask [[texture(1)]],
                          texture2d<float, access::write> dst [[texture(2)]], uint2 gid [[thread_position_in_grid]]) {
    float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
    dst.write(image.read(gid) * mask.sample(sClamp, uv).r, gid);
}

struct MaskUniforms { int mode; int inverted; float opacity; int first; };

kernel void combineMask(texture2d<float, access::read> current [[texture(0)]], texture2d<float, access::read> mask [[texture(1)]],
                        texture2d<float, access::write> dst [[texture(2)]], constant MaskUniforms &m [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    float a = current.read(gid).r, b = mask.read(gid).r;
    if (m.inverted) b = 1 - b;
    b *= m.opacity;
    // The first mask starts from nothing, except modes that remove from a full layer.
    if (m.first) a = (m.mode == 0 || m.mode == 4) ? 0 : 1;
    float r = a;
    switch (m.mode) {
        case 0: r = a + b - a * b; break;
        case 1: r = a * (1 - b); break;
        case 2: r = a * b; break;
        case 3: r = a + b - 2 * a * b; break;
        case 4: r = max(a, b); break;
        case 5: r = min(a, b); break;
        default: break;
    }
    dst.write(float4(r), gid);
}

// MARK: Output

struct OutputUniforms { float4 background; int dither; int straighten; float2 origin; };

kernel void writeOutput(texture2d<float, access::sample> src [[texture(0)]], texture2d<float, access::write> dst [[texture(1)]],
                        constant OutputUniforms &o [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    float2 uv = (float2(gid) + 0.5) / float2(dst.get_width(), dst.get_height());
    float4 c = src.sample(sClamp, uv);
    c = over(c, premul(o.background));
    if (o.straighten) c = unpremul(c);
    if (o.dither) {
        // Triangular noise, one code value wide, hides banding in gradients and glows.
        float a = hash2(float2(gid)), b = hash2(float2(gid) + 4099);
        c.rgb += (a - b) / 255.0 * 0.5;
    }
    dst.write(saturate(c), gid);
}
