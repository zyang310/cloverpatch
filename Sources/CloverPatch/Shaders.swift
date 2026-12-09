import simd

/// Per-frame values shared by all shaders. Must match `U` in the shader source.
struct Uniforms {
    var view = SIMD4<Float>.zero     // width pt, height pt, pixels per point, time
    var sun = SIMD4<Float>.zero
    var shade = SIMD4<Float>.zero
    var haze = SIMD4<Float>.zero     // rgb, alpha (already scaled by the haze setting)
    var tint = SIMD4<Float>.zero
    var fx = SIMD4<Float>.zero       // faded-film lift, grain, how far into Night (0–1), -
    var cursor = SIMD4<Float>.zero   // x, y, radius, alpha of the cursor's shadow
    var d0 = SIMD4<Float>.zero       // sunlight dapples: x, y, radius, alpha
    var d1 = SIMD4<Float>.zero
    var d2 = SIMD4<Float>.zero
    var cloud = SIMD4<Float>.zero    // a passing cloud's shade: x, y, radius, alpha
    var ground = SIMD4<Float>.zero   // uv = pt * xy + zw (cover the screen)
    var atlas = SIMD4<Float>.zero    // cols, rows, cell px, -
    // Night (the "Moonlit" design)
    var moon = SIMD4<Float>.zero     // the moon's colour
    var deep = SIMD4<Float>.zero     // the colour shadows fall to
    var nightA = SIMD4<Float>.zero   // exposure, desaturation, how much pale things keep, vignette
    var nightB = SIMD4<Float>.zero   // gamma, cursor shadow, cloud strength, -
    var pool = SIMD4<Float>.zero     // a pool of moonlight: x, y, radius, alpha
}

/// Colours are blended in sRGB values, the way the browser does, so the patch matches the design.
let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Instance { float2 pos; float2 ax; float2 ay; float alpha; uint cell; uint tint; };
struct U { float4 view, sun, shade, haze, tint, fx, cursor, d0, d1, d2, cloud, ground, atlas, moon, deep, nightA, nightB, pool; };

struct SOut { float4 pos [[position]]; float2 uv; float3 tint; float alpha; };

vertex SOut spriteV(uint vid [[vertex_id]], uint iid [[instance_id]],
                    const device Instance* ins [[buffer(0)]], constant U& u [[buffer(1)]]) {
    Instance I = ins[iid];
    float2 c = float2(vid & 1, vid >> 1);
    float2 p = I.pos + I.ax * (c.x - 0.5) + I.ay * (c.y - 0.5);
    SOut o;
    o.pos = float4(p.x / u.view.x * 2.0 - 1.0, 1.0 - p.y / u.view.y * 2.0, 0.0, 1.0);
    float cols = u.atlas.x;
    float cell = float(I.cell);
    float2 origin = float2(fmod(cell, cols), floor(cell / cols));
    float inset = 1.0 / u.atlas.z;
    o.uv = (origin + mix(float2(inset), float2(1.0 - inset), c)) / u.atlas.xy;
    o.tint = unpack_unorm4x8_to_float(I.tint).rgb;
    o.alpha = I.alpha;
    return o;
}

fragment float4 spriteF(SOut in [[stage_in]], texture2d<float> atlas [[texture(0)]], sampler s [[sampler(0)]]) {
    float4 c = atlas.sample(s, in.uv, bias(-0.35));   // premultiplied
    return float4(c.rgb * in.tint, c.a) * in.alpha;
}

struct FOut { float4 pos [[position]]; float2 pt; };

vertex FOut fullV(uint vid [[vertex_id]], constant U& u [[buffer(1)]]) {
    float2 c = float2((vid << 1) & 2, vid & 2);
    FOut o;
    o.pos = float4(c.x * 2.0 - 1.0, 1.0 - c.y * 2.0, 0.0, 1.0);
    o.pt = c * u.view.xy;
    return o;
}

fragment float4 groundF(FOut in [[stage_in]], constant U& u [[buffer(1)]],
                        texture2d<float> g [[texture(0)]], sampler s [[sampler(0)]]) {
    return float4(g.sample(s, in.pt * u.ground.xy + u.ground.zw).rgb, 1.0);
}

static float3 screenBlend(float3 c, float3 s, float a) { return mix(c, 1.0 - (1.0 - c) * (1.0 - s), a); }
static float hash(float2 p) { p = fract(p * float2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }
static float vnoise(float2 p) {
    float2 i = floor(p), f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    return mix(mix(hash(i), hash(i + float2(1, 0)), f.x), mix(hash(i + float2(0, 1)), hash(i + float2(1, 1)), f.x), f.y);
}
static float spot(float2 p, float4 d) { return d.w * saturate(1.0 - length(p - d.xy) / d.z); }

// Film grain, worked out once per screen scale into a 1024-pixel tile (it never changes).
fragment float grainF(FOut in [[stage_in]], constant U& u [[buffer(1)]]) {
    float2 gp = in.pos.xy / u.view.z * 0.9;
    float n1 = vnoise(gp) * 0.65 + vnoise(gp * 2.03 + 17.0) * 0.35;
    float n2 = vnoise(gp + 41.0) * 0.65 + vnoise(gp * 1.97 + 73.0) * 0.35;
    return n2 * (1.0 - n1);
}

// The cached bottom layer, copied pixel for pixel.
fragment float4 copyF(FOut in [[stage_in]], texture2d<float> t [[texture(0)]]) {
    return float4(t.read(uint2(in.pos.xy)).rgb, 1.0);
}

// Night (the "Moonlit" design): darker and cooler with deeper shadows, pale clover heads catching
// the moon, a slow pool of moonlight, a cloud now and then, and the cursor's soft shadow.
static float3 gradeNight(float3 c, float2 p, uint2 px, texture2d<float> grain, constant U& u) {
    float W = u.view.x, H = u.view.y;
    float L = dot(c, float3(0.299, 0.587, 0.114));
    float3 n = pow(mix(c, float3(L), u.nightA.y) * u.moon.rgb * u.nightA.x, float3(u.nightB.x));
    float h = smoothstep(0.55, 0.95, L);
    n += h * h * mix(u.moon.rgb, float3(1.0), 0.5) * u.nightA.z;
    n = screenBlend(n, u.moon.rgb, spot(p, u.pool));
    n *= 1.0 - u.nightB.z * saturate(1.0 - length(p - u.cloud.xy) / u.cloud.z);
    n = mix(n, u.deep.rgb * 0.4, saturate(spot(p, u.cursor) * u.nightB.y));
    float2 cen = float2(0.5 * W, 0.45 * H);
    float2 R = float2(max(cen.x, W - cen.x), max(cen.y, H - cen.y)) * 1.41421356;
    n = mix(n, u.deep.rgb, u.nightA.w * saturate((length((p - cen) / R) - 0.45) / 0.55));
    n *= 1.0 - u.fx.y * grain.read(px & 1023u).r;
    return n;
}

static float3 gradeDay(float3 c, float2 p, uint2 px, texture2d<float> grain, constant U& u);

// The light: day, night, or (around dusk and dawn, following the time of day) a blend of the two.
static float3 grade(float3 c, float2 p, uint2 px, texture2d<float> grain, constant U& u) {
    float k = u.fx.z;
    if (k <= 0.0) { return gradeDay(c, p, px, grain, u); }
    if (k >= 1.0) { return gradeNight(c, p, px, grain, u); }
    return mix(gradeDay(c, p, px, grain, u), gradeNight(c, p, px, grain, u), k);
}

static float3 gradeDay(float3 c, float2 p, uint2 px, texture2d<float> grain, constant U& u) {
    float W = u.view.x, H = u.view.y;
    c = screenBlend(c, float3(1.0, 236.0 / 255.0, 206.0 / 255.0), u.fx.x);       // faded-film lift
    c = mix(c, float3(14, 26, 8) / 255.0, spot(p, u.cursor));                      // the cursor's shadow
    c = screenBlend(c, u.sun.rgb, spot(p, u.d0));                                  // sunlight through leaves
    c = screenBlend(c, u.sun.rgb, spot(p, u.d1));
    c = screenBlend(c, u.sun.rgb, spot(p, u.d2));
    c = mix(c, c * u.shade.rgb, spot(p, u.cloud));                                 // a cloud passing over
    c = screenBlend(c, u.haze.rgb, u.haze.a);
    c = mix(c, u.tint.rgb, u.tint.a);
    float2 cen = float2(0.5 * W, 0.45 * H);
    float2 R = float2(max(cen.x, W - cen.x), max(cen.y, H - cen.y)) * 1.41421356;
    c = mix(c, float3(70, 52, 34) / 255.0, 0.3 * saturate((length((p - cen) / R) - 0.55) / 0.45));
    c = mix(c, float3(255, 200, 166) / 255.0, 0.3 * saturate(1.0 - length(p - float2(W, 0.0)) / length(float2(W, H)) / 0.36));
    c *= 1.0 - u.fx.y * grain.read(px & 1023u).r;                                  // film grain
    return c;
}

// Apple GPUs: grade the pixel already in the framebuffer, in the same pass.
fragment float4 postFetch(FOut in [[stage_in]], constant U& u [[buffer(1)]], float4 dst [[color(0)]],
                          texture2d<float> grain [[texture(1)]]) {
    return float4(grade(dst.rgb, in.pt, uint2(in.pos.xy), grain, u), 1.0);
}

// Other GPUs: grade from an offscreen copy of the scene.
fragment float4 postF(FOut in [[stage_in]], constant U& u [[buffer(1)]], texture2d<float> scene [[texture(0)]],
                      texture2d<float> grain [[texture(1)]]) {
    return float4(grade(scene.read(uint2(in.pos.xy)).rgb, in.pt, uint2(in.pos.xy), grain, u), 1.0);
}
"""
