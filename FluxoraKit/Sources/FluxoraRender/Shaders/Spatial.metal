#include "Common.h"

// Particles and 3D text are drawn straight into the composition frame with real depth.

// MARK: Particles

struct ParticleInstance {
    float4 center;    // composition pixels times w, then w
    float4 color;     // straight alpha
    float2 axis;      // direction of travel on screen
    float size;       // composition pixels
    float rotation;
    float stretch;
    float seed;
    float2 pad;
};
struct ParticleUniforms { float2 comp; int sprite; int additive; };
struct ParticleVertex { float4 position [[position]]; float2 uv; float4 color; float seed [[flat]]; float turn [[flat]]; float pixel [[flat]]; };

vertex ParticleVertex particleVertex(uint vid [[vertex_id]], uint iid [[instance_id]], constant ParticleInstance *all [[buffer(0)]], constant ParticleUniforms &u [[buffer(1)]]) {
    constant ParticleInstance &p = all[iid]; float2 c = float2(vid & 1, vid >> 1) * 2 - 1, o; float r = p.size / 2;
    if (p.stretch > 1) { float2 a = p.axis; o = a * c.x * r * p.stretch + float2(-a.y, a.x) * c.y * r * 0.35; } else o = rotate2(c, p.rotation) * r;
    float2 at = p.center.xy + o * p.center.w; ParticleVertex v; v.position = float4(at.x * 2 / u.comp.x - p.center.w, p.center.w - at.y * 2 / u.comp.y, 0.5 * p.center.w, p.center.w); v.uv = c; v.color = p.color; v.seed = p.seed; v.turn = p.rotation; v.pixel = 1 / max(r, 0.5); return v;
}
fragment float4 particleFragment(ParticleVertex in [[stage_in]], constant ParticleUniforms &u [[buffer(0)]]) {
    float2 p = in.uv; float r = length(p), a = 0, e = in.pixel; float3 c = in.color.rgb;
    switch (u.sprite) {
        case 0: a = 1 - smoothstep(1 - e * 1.5, 1.0, r); break;
        case 1: a = exp(-r * r * 5) * (1 - smoothstep(0.7, 1.0, r)); a += exp(-r * r * 60) * 0.5; break;
        case 2: { float s = exp(-abs(p.x) * 26) * (1 - smoothstep(0.0, 1.0, abs(p.y))) + exp(-abs(p.y) * 26) * (1 - smoothstep(0.0, 1.0, abs(p.x))); a = s * 0.8 + exp(-r * r * 22); break; }
        case 3: a = (1 - smoothstep(0.2, 1.0, abs(p.y))) * pow(saturate(1 - abs(p.x)), 0.8); break;
        case 4: { float n = fbm(float3(p * 1.6 + in.seed * 37, in.seed * 9), 5); a = saturate((1 - r) * 1.3 + n * 0.7 - 0.25) * (1 - smoothstep(0.75, 1.0, r)); c *= 0.82 + n * 0.3; break; }
        case 5: { float an = atan2(p.y, p.x), k = abs(fmod(an + 6.2831853, 1.0471976) - 0.5235988); float2 q = r * float2(cos(k - 0.5235988 + 0.5235988), sin(k)); q = r * float2(cos(0.5235988 - k), sin(0.5235988 - k)); float w = 0.05 + e; a = (1 - smoothstep(w, w + e, abs(q.y))) * step(q.x, 0.95); for (int i = 0; i < 2; i++) { float b = 0.42 + i * 0.26; float2 d = q - float2(b, 0); float t = dot(d, float2(0.7071)); a = max(a, (1 - smoothstep(w, w + e, abs(d.x - d.y) * 0.7071)) * step(0.0, t) * step(t, 0.24 - i * 0.06)); } a = max(a, 1 - smoothstep(0.1, 0.1 + e, r)); break; }
        case 6: { float d = max(abs(p.x), abs(p.y)); a = 1 - smoothstep(1 - e * 1.5, 1.0, d); break; }
        case 7: a = 1 - smoothstep(0.08, 0.08 + e * 1.5, abs(r - 0.85)); break;
        case 8: { float f = cos(in.turn * 2.3 + in.seed * 20), h = max(abs(f), 0.08) * 0.55; a = (1 - smoothstep(1 - e, 1.0, abs(p.x))) * (1 - smoothstep(h - e, h, abs(p.y))); c = hsv2rgb(float3(fract(in.seed * 7.13), 0.75, 1)) * c * (0.6 + 0.45 * abs(f)); break; }
    }
    a = saturate(a) * in.color.a; return float4(c * a, u.additive ? a * 0.0 + a : a);
}

// MARK: 3D text

struct MeshVertex { packed_float3 position; packed_float3 normal; float material; };
struct MeshUniforms {
    float4x4 toClip; float4x4 toWorld; float3x3 normalMatrix;
    float4 eye;          // w = light count
    float4 frontColor; float4 sideColor;
    float4 surface;      // front style, side style, roughness, reflection
    float4 extra;        // environment turn, opacity, has environment image, 1 / height of the text
};
struct MeshLight { float4 position; float4 direction; float4 color; float4 cone; };
struct MeshFragment { float4 position [[position]]; float3 world; float3 normal; float3 local; float material [[flat]]; };

vertex MeshFragment meshVertex(uint vid [[vertex_id]], const device MeshVertex *v [[buffer(0)]], constant MeshUniforms &u [[buffer(1)]]) {
    MeshFragment o; float4 p = float4(float3(v[vid].position), 1); o.position = u.toClip * p; o.world = (u.toWorld * p).xyz; o.normal = u.normalMatrix * float3(v[vid].normal); o.local = p.xyz; o.material = v[vid].material; return o;
}

/// A photo studio: dark floor, glowing horizon, a ceiling that falls off, two softboxes and a strip light. Roughness widens every edge.
static float3 studio(float3 d, float rough, float turn) {
    d.xz = rotate2(d.xz, turn); float s = 0.02 + rough * 0.8; float up = -d.y;
    float3 floorColor = mix(float3(0.42, 0.40, 0.38), float3(0.02, 0.022, 0.03), smoothstep(-0.75 - s, 0.02 + s * 0.4, up)), sky = mix(float3(1.25, 1.3, 1.38), float3(0.16, 0.19, 0.25), smoothstep(-0.05, 0.85 + s, up));
    float3 c = mix(floorColor, sky, smoothstep(-0.03 - s, 0.03 + s, up)); float az = atan2(d.x, -d.z); c *= 0.86 + 0.24 * sin(az * 3 + 0.7);
    float box1 = smoothstep(s, -s, abs(az - 0.9) - 0.42) * smoothstep(s, -s, abs(up - 0.48) - 0.24), box2 = smoothstep(s, -s, abs(az + 1.15) - 0.24) * smoothstep(s, -s, abs(up - 0.3) - 0.42), strip = smoothstep(s, -s, abs(az - 2.5) - 0.08) * smoothstep(s, -s, abs(up) - 0.7);
    return c + (box1 * 3.2 + box2 * 2.2 * float3(0.85, 0.92, 1.0) + strip * 2.6) / (1 + rough * 2.2);
}
fragment float4 meshFragment(MeshFragment in [[stage_in]], constant MeshUniforms &u [[buffer(0)]], constant MeshLight *lights [[buffer(1)]], texture2d<float> env [[texture(0)]]) {
    bool front = in.material < 0.5; int style = int(front ? u.surface.x : u.surface.y); float3 base = toLinear((front ? u.frontColor : u.sideColor).rgb), n = normalize(in.normal), v = normalize(u.eye.xyz - in.world); if (dot(n, v) < 0) n = -n; if (front) n = normalize(n + float3(sin(in.world.x * u.extra.w * 1.9) * 0.10, (in.local.y * u.extra.w) * 0.85, 0)); float rough = saturate(u.surface.z / 100), refl = u.surface.w / 100; float metal = 0, coat = 0.04, alpha = 1; float3 emit = 0;
    if (style == 0) { rough = max(rough, 0.75); refl *= 0.25; } else if (style == 1) coat = 0.055; else if (style == 2) metal = 1; else if (style == 3) { metal = 1; base *= float3(1.0, 0.72, 0.3); } else if (style == 4) { metal = 1; rough = max(rough, 0.28); base *= 0.72; float brush = noise3(float3(in.local.x * 0.02, in.local.y * 2.2, in.local.z * 2.2)); n = normalize(n + float3(0, brush * 0.09, 0)); } else if (style == 5) { coat = 0.09; alpha = 0.32; base *= 0.8; } else if (style == 6) emit = base * 2.4;
    float nv = saturate(dot(n, v)); float3 r = reflect(-v, n), f0 = mix(float3(coat), base, metal), f = f0 + (1 - f0) * pow(1 - nv, 5.0) * (1 - rough * 0.7); float3 e;
    if (u.extra.z > 0.5) { float2 uv = float2(atan2(r.x, -r.z) / 6.2831853 + 0.5 + u.extra.x / 6.2831853, acos(clamp(-r.y, -1.0, 1.0)) / M_PI_F); constexpr sampler s(filter::linear, mip_filter::linear, s_address::repeat, t_address::clamp_to_edge); e = toLinear(env.sample(s, uv, level(rough * 7)).rgb) * 1.6; } else e = studio(r, rough, u.extra.x);
    float3 diffuse = studio(n, 1.0, u.extra.x) * 0.8 + 0.18, o = base * (1 - metal) * diffuse + e * f * refl + emit;
    for (int i = 0; i < int(u.eye.w); i++) { constant MeshLight &l = lights[i]; int kind = int(l.position.w); if (kind == 0) { o += base * l.color.rgb * 0.35; continue; } float3 to = kind == 3 ? -l.direction.xyz : l.position.xyz - in.world; float dist = length(to); float3 d = to / max(dist, 1e-3); float power = 1; if (kind == 2) power = smoothstep(l.cone.x, max(l.cone.y, l.cone.x + 1e-4), dot(-d, l.direction.xyz)); if (kind != 3 && l.direction.w > 0) { float q = max(dist / l.direction.w, 1.0); power /= q * q; } float3 h = normalize(d + v); float gloss = exp2(10 * (1 - rough) + 1); o += l.color.rgb * power * (base * (1 - metal) * saturate(dot(n, d)) * 0.9 + f * pow(saturate(dot(n, h)), gloss) * (gloss + 2) * 0.06 * saturate(dot(n, d))); }
    if (style == 5) { alpha = saturate(alpha + luma(f) * 1.6 + luma(e * f) * 0.6); }
    float a = alpha * u.extra.y; return float4(toGamma(o) * a, a);
}
