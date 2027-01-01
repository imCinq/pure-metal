// Offscreen regression for the Shaders phase 9 atmosphere pass (pm_shaders_atmos: haze, light shafts, bloom, the Nether, End and underwater looks) on the real
// entry points (the file includes puremetal.m), Metal 3 and Metal 4; run it with the debug layer. The parameter blocks come from the Java model
// (tools/TestAtmosModel.java writes noon, golden, rain, night, nether, end and underwater to PM_ATMOS_DIR/blocks). A small ray marched world stands in for the
// game (terrain with hills and far mountains, trees, lava pools and torches at night, the Nether's lava sea, End islands and pillars, an underwater seabed, the
// phase 6 sky with a sun sprite and clouds whose transmittance is also written as a phase 7 cloud history), drawn with vanilla's fog and packed light, run
// through the real light pass (light texture) and then the atmosphere pass. Checks:
//   1. every scene: finite output, the effects that ran (no shafts in the Nether, End or underwater, the End sky drawn), look images before / after;
//   2. haze: pixels that vanilla's fog already turned into the fog color are unchanged (the render distance edge meets the sky: no seam), the haze grows with
//      distance, the 8-bit result has no banding (local means of a hazed gradient step by at most 1 LSB);
//   3. bloom: a normalized blur (mean of a noise image kept within 0.5 %), a lone bright pixel gives the same halo energy at every sub-position of the chain
//      (no flicker), NaN and infinity never spread;
//   4. shafts: none below the horizon and none under full cloud (bit identical to shafts off), stable under sub-pixel camera moves;
//   5. switching underwater and back gives the same images as fresh runs (no state);
//   6. GPU cost at 2940 x 1846 (PM_ATMOS_BENCH=0 skips): bloom, shafts and the composite ("haze") per frame, interleaved, medians.
// clang -fobjc-arc -O2 -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface -framework CoreGraphics -framework ImageIO tools/test_shaders_atmos.m -o /tmp/pm-shaders-atmos
// MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog PM_ATMOS_DIR=/path/to/atmos /tmp/pm-shaders-atmos
#include "../src/main/native/puremetal.m"
#include <ImageIO/ImageIO.h>
#include <assert.h>
#include <math.h>
#include <simd/simd.h>
#include <stdio.h>
#include <string.h>
#include "test_submit.h"

#define CHECK(cond, ...) do { if (!(cond)) { fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); exit(1); } } while (0)

enum { NOON, GOLDEN, RAIN, NIGHT, NETHER, END, UNDERWATER, NSCENES };
static const char *SCENES[NSCENES] = { "noon", "golden", "rain", "night", "nether", "end", "underwater" };
typedef struct { PMAtmosParams at; PMSkyParams sky; float grade[12]; } SceneBlock;
static SceneBlock blocks[NSCENES];
enum { VW = 960, VH = 540 };

#include "shader_scene.h"
static uint16_t f2h(float f) { _Float16 h = (_Float16)f; uint16_t b; memcpy(&b, &h, 2); return b; }

static void load_blocks(const char *dir) {
    for (int i = 0; i < NSCENES; i++) {
        char path[1024];
        snprintf(path, sizeof(path), "%s/blocks/%s.bin", dir, SCENES[i]);
        FILE *f = fopen(path, "rb");
        CHECK(f, "missing %s (run TestAtmosModel with PM_ATMOS_DIR/blocks first)", path);
        CHECK(fread(&blocks[i], 1, sizeof(SceneBlock), f) == sizeof(SceneBlock), "short %s", path);
        fclose(f);
    }
}

// Reverse Z perspective (near 1, far 0) looking along fwd, flipped in y to the game's convention (pixel row 0 at ndc y -1). jx, jy: a sub-pixel offset in ndc.
static simd_float4x4 camera_vp(simd_float3 fwd, float fovY, float aspect, float jx, float jy) {
    fwd = simd_normalize(fwd);
    simd_float3 right = simd_normalize(simd_cross(fwd, (simd_float3){ 0, 1, 0 }));
    simd_float3 up = simd_cross(right, fwd);
    simd_float4x4 view = simd_matrix(
        (simd_float4){ right.x, up.x, -fwd.x, 0 }, (simd_float4){ right.y, up.y, -fwd.y, 0 },
        (simd_float4){ right.z, up.z, -fwd.z, 0 }, (simd_float4){ 0, 0, 0, 1 });
    float n = 0.05f, fa = 1000.0f, t = tanf(fovY * 0.5f);
    simd_float4x4 proj = simd_matrix(
        (simd_float4){ 1.0f / (t * aspect), 0, 0, 0 }, (simd_float4){ 0, -1.0f / t, 0, 0 },
        (simd_float4){ -jx, -jy, n / (fa - n), -1 }, (simd_float4){ 0, 0, n * fa / (fa - n), 0 });
    return simd_mul(proj, view);
}

// The stand-in world. Scn: vp and inverse, cam (x z world position, y height, w render distance), kind (x scene 0 overworld 1 nether 2 end 3 underwater,
// y emissives, z trees, w clouds), fog (env start, end, render start, end), fogCol (rgb, a), sun (direction, light), misc (x: cloud cover 0..1 extra).
static NSString *scene_source(void) {
    return @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     PM_SKY_FN
     "struct V { float4 pos [[position]]; };\n"
     "vertex V scene_vs(uint vid [[vertex_id]]) {\n"
     "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
     "  V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;\n"
     "}\n"
     "struct Scn { float4x4 vp; float4x4 inv; float4 cam; float4 kind; float4 fog; float4 fogCol; float4 sun; float4 misc; };\n"
     "struct SO { float4 color [[color(0)]]; float depth [[depth(any)]]; };\n"
     "float hs(float2 p) { return fract(sin(dot(p, float2(12.9898, 78.233))) * 43758.5453); }\n"
     "float vn(float2 x) { float2 i = floor(x), f = x - i; f = f * f * (3.0 - 2.0 * f);\n"
     "  return mix(mix(hs(i), hs(i + float2(1, 0)), f.x), mix(hs(i + float2(0, 1)), hs(i + float2(1, 1)), f.x), f.y); }\n"
     "float fbm(float2 x) { return vn(x) * 0.5 + vn(x * 2.03 + 5.1) * 0.3 + vn(x * 4.1 + 9.7) * 0.2; }\n"
     "float terrain(float2 xz, int kind) {\n"
     "  if (kind == 1) return 18.0 + 52.0 * pow(saturate(0.5 + 0.5 * sin(0.035 * xz.x) * cos(0.03 * xz.y)), 2.2);\n"
     "  if (kind == 2) { float r = length(xz - float2(0.0, -40.0)); return r < 150.0 ? 60.0 + 2.0 * sin(0.05 * xz.x) * cos(0.07 * xz.y) : -500.0; }\n"
     "  if (kind == 3) return 45.0 + 3.0 * sin(0.08 * xz.x) * cos(0.06 * xz.y);\n"
     "  float m = kind == 4 ? 0.0 : 55.0 * pow(saturate(0.5 + 0.5 * sin(0.007 * xz.x + 0.8) * cos(0.005 * xz.y + 0.3)), 3.0) * smoothstep(80.0, 160.0, length(xz));\n"
     "  return 63.0 + 2.5 * sin(0.07 * xz.x) * cos(0.05 * xz.y) + m;\n"
     "}\n"
     // Trees on a 14 block grid (overworld with trees on), torches on a 9 block grid near the origin (night), End pillars on a 40 block grid.
     "float objects(float3 p, constant Scn &s, thread int &mat) {\n"
     "  int kind = int(s.kind.x + 0.5);\n"
     "  float best = 1e9;\n"
     "  if (kind == 0 && s.kind.z > 0.5 && length(p.xz) < 140.0) {\n"
     "    float2 c = floor(p.xz / 14.0); float h = hs(c + 3.7);\n"
     "    if (h < 0.6) {\n"
     "      float2 ctr = (c + 0.5) * 14.0 + (float2(hs(c + 1.1), hs(c + 2.3)) - 0.5) * 4.0;\n"
     "      float g = terrain(ctr, 0);\n"
     "      float trunk = max(length(p.xz - ctr) - 0.45, max(g - p.y, p.y - (g + 6.0)));\n"
     "      float crown = length(p - float3(ctr.x, g + 7.5, ctr.y)) - 3.4;\n"
     "      if (trunk < best) { best = trunk; mat = 2; }\n"
     "      if (crown < best) { best = crown; mat = 3; }\n"
     "    }\n"
     "  }\n"
     "  if (kind == 0 && s.kind.y > 0.5 && length(p.xz) < 60.0) {\n"
     "    float2 c = floor(p.xz / 9.0);\n"
     "    float2 ctr = (c + 0.5) * 9.0;\n"
     "    if (hs(c + 7.7) < 0.5) {\n"
     "      float g = terrain(ctr, 0);\n"
     "      float post = max(max(abs(p.x - ctr.x), abs(p.z - ctr.y)) - 0.08, max(g - p.y, p.y - (g + 0.62)));\n"
     "      if (post < best) { best = post; mat = p.y > g + 0.45 ? 5 : 6; }\n"
     "    }\n"
     "  }\n"
     "  if (kind == 1) {\n"
     "    float2 c = floor(p.xz / 40.0);\n"
     "    float2 ctr = (c + 0.5) * 40.0 + (float2(hs(c + 1.7), hs(c + 2.9)) - 0.5) * 14.0;\n"
     "    if (hs(c + 6.1) < 0.32 && length(ctr) > 14.0) {\n"
     "      float pil = max(length(p.xz - ctr) - 3.2 - 1.2 * hs(c), max(18.0 - p.y, p.y - (60.0 + 55.0 * hs(c + 0.5))));\n"
     "      if (pil < best) { best = pil; mat = 9; }\n"
     "    }\n"
     "  }\n"
     "  if (kind == 2) {\n"
     "    float2 c = floor(p.xz / 40.0);\n"
     "    float2 ctr = (c + 0.5) * 40.0;\n"
     "    if (hs(c + 4.4) < 0.45 && length(ctr - float2(0.0, -40.0)) < 130.0) {\n"
     "      float pil = max(length(p.xz - ctr) - 3.5, max(40.0 - p.y, p.y - (90.0 + 40.0 * hs(c))));\n"
     "      if (pil < best) { best = pil; mat = 7; }\n"
     "    }\n"
     "  }\n"
     "  return best;\n"
     "}\n"
     "float cell_room(float3 p, float3 dir, float size) {\n"
     "  float2 c = floor(p.xz / size) * size;\n"
     "  float2 lo = (c - p.xz) / dir.xz, hi = (c + size - p.xz) / dir.xz;\n"
     "  float2 t = max(lo, hi);\n"
     "  return max(min(t.x, t.y), 0.0) + 0.02;\n"
     "}\n"
     "float sdf(float3 p, float3 dir, constant Scn &s, thread int &mat) {\n"
     "  int kind = int(s.kind.x + 0.5);\n"
     "  float h = terrain(p.xz, kind == 0 && s.misc.y > 0.5 ? 4 : kind);\n"
     "  float d = (p.y - h) * 0.45;\n"
     "  mat = 1;\n"
     "  int om = 0;\n"
     "  float o = objects(p, s, om);\n"
     "  if (o < d) { d = o; mat = om; }\n"
     "  if (kind == 1) { float lv = p.y - 31.0; if (lv < d) { d = lv; mat = 4; } }\n"
     "  if (kind == 0 && s.kind.y > 0.5) { float2 q = p.xz - float2(14.0, -26.0); if (length(q) < 7.0) { float lv = p.y - 65.8; if (lv < d) { d = lv; mat = 4; } } }\n"
     "  if (kind == 3 && s.misc.z > 0.5) { float w1 = max(max(10.0 - p.x, p.z - 2.0), p.y - 57.0), w2 = max(max(7.0 - p.x, abs(p.z - 1.0) - 2.0), p.y - 51.0);\n"
     "    float w = min(w1, w2); if (w < d) { d = w; mat = 1; } }\n"
     "  if (kind == 3) { float sf = 62.0 - p.y; if (sf < d) { d = sf; mat = 8; } }\n"
     "  return d;\n"
     "}\n"
     // The march step: the distance, but never past the next cell wall (objects are only evaluated in the current cell).
     "float step_len(float3 p, float3 dir, float d, constant Scn &s) {\n"
     "  int kind = int(s.kind.x + 0.5);\n"
     "  float room = cell_room(p, dir, kind == 2 || kind == 1 ? 40.0 : kind == 0 && s.kind.y > 0.5 && length(p.xz) < 60.0 ? 9.0 : 14.0);\n"
     "  return min(d, max(room, 0.03));\n"
     "}\n"
     "float3 sky_color(float3 dir, constant PMSky &k, constant Scn &s, thread float &T) {\n"
     "  int kind = int(s.kind.x + 0.5);\n"
     "  T = 1.0;\n"
     "  if (kind == 1) return s.fogCol.rgb;\n"
     "  if (kind == 2) { float n = fbm(float2(atan2(dir.z, dir.x) * 6.0, dir.y * 8.0)); return float3(0.09, 0.09, 0.09) * (0.5 + n); }\n"
     "  if (kind == 3) return s.fogCol.rgb;\n"
     "  float3 c = pm_sky_color(dir, k);\n"
     "  float sd = dot(dir, s.sun.xyz);\n"
     "  if (sd > 0.9994 && k.sun.w > 0.0) c += float3(2.6, 2.4, 2.0);\n"
     "  if (s.kind.w > 0.5 && dir.y > 0.01) {\n"
     "    float t = (192.0 - s.cam.y) / dir.y;\n"
     "    float2 uv = (s.cam.xz + dir.xz * t) / 160.0;\n"
     "    float den = smoothstep(0.50 - s.misc.x, 0.72 - s.misc.x, fbm(uv)) * smoothstep(0.01, 0.08, dir.y);\n"
     "    T = 1.0 - 0.92 * den;\n"
     "    float3 cl = mix(float3(0.62, 0.64, 0.70), float3(1.0, 0.95, 0.88), saturate(0.4 + s.sun.y * 2.0)) * (0.35 + 0.65 * s.sun.w);\n"
     "    c = c * T + cl * (1.0 - T);\n"
     "  }\n"
     "  return c;\n"
     "}\n"
     "fragment SO scene_fs(V in [[stage_in]], constant PMSky &k [[buffer(0)]], constant Scn &s [[buffer(1)]]) {\n"
     "  float2 ndc = in.pos.xy / k.size.xy * 2.0 - 1.0;\n"
     "  float4 a = s.inv * float4(ndc, 1.0, 1.0), b = s.inv * float4(ndc, 0.5, 1.0);\n"
     "  float3 dir = normalize(b.xyz / b.w - a.xyz / a.w);\n"
     "  float3 cam = float3(s.cam.x, s.cam.y, s.cam.z);\n"
     "  int kind = int(s.kind.x + 0.5);\n"
     "  float t = 0.1; int mat = 0; bool hit = false;\n"
     "  for (int i = 0; i < 1200 && t < s.cam.w * 1.05; i++) {\n"
     "    float d = sdf(cam + dir * t, dir, s, mat);\n"
     "    if (d < 0.002 * t + 0.005) { hit = true; break; }\n"
     "    t += step_len(cam + dir * t, dir, d, s);\n"
     "  }\n"
     "  SO o;\n"
     "  float3 rel = dir * t;\n"
     "  float cyl = max(length(rel.xz), abs(rel.y));\n"
     "  if (!hit || cyl > s.cam.w * 1.02) {\n"
     "    float T; o.color = float4(sky_color(dir, k, s, T), 0.0); o.depth = 0.0; return o;\n"
     "  }\n"
     "  float3 p = cam + rel;\n"
     "  int m2; float e = 0.05;\n"
     "  float3 n = normalize(float3(sdf(p + float3(e, 0, 0), dir, s, m2) - sdf(p - float3(e, 0, 0), dir, s, m2), sdf(p + float3(0, e, 0), dir, s, m2) - sdf(p - float3(0, e, 0), dir, s, m2),\n"
     "                             sdf(p + float3(0, 0, e), dir, s, m2) - sdf(p - float3(0, 0, e), dir, s, m2)));\n"
     "  float chk = s.misc.y > 0.5 ? 1.0 : hs(floor(p.xz)) * 0.15 + 0.85;\n"
     "  float3 alb = float3(0.36, 0.55, 0.22);\n"
     "  if (kind == 0 && p.y > 88.0) alb = float3(0.50, 0.50, 0.50);\n"
     "  if (kind == 1) alb = float3(0.55, 0.20, 0.16);\n"
     "  if (kind == 2) alb = float3(0.86, 0.85, 0.62);\n"
     "  if (kind == 3) alb = float3(0.70, 0.65, 0.45);\n"
     "  if (mat == 2) alb = float3(0.35, 0.25, 0.15);\n"
     "  if (mat == 3) alb = float3(0.20, 0.42, 0.13);\n"
     "  if (mat == 6) alb = float3(0.40, 0.30, 0.18);\n"
     "  if (mat == 7) alb = float3(0.09, 0.06, 0.13);\n"
     "  if (mat == 9) alb = float3(0.46, 0.17, 0.14);\n"
     "  alb *= chk;\n"
     "  float sun = s.sun.w * max(dot(n, s.sun.xyz), 0.0);\n"
     "  float amb = kind == 0 ? 0.25 + 0.4 * saturate(s.sun.w) : kind == 1 ? 0.85 : kind == 2 ? 0.45 : 0.5;\n"
     "  float3 col = alb * (amb + sun);\n"
     "  uint sky = kind == 0 ? 15u : kind == 3 ? 12u : 0u;\n"
     "  uint b3 = 0u;\n"
     "  if (kind == 0 && s.kind.y > 0.5) {\n"
     "    float dl = length(p.xz - float2(14.0, -26.0)) - 7.0;\n"
     "    float2 c = floor(p.xz / 9.0); float2 ctr = (c + 0.5) * 9.0;\n"
     "    float dt = hs(c + 7.7) < 0.5 && length(p.xz) < 60.0 ? length(p.xz - ctr) : 1e9;\n"
     "    float bl = max(15.0 - max(dl, 0.0), 14.0 - dt);\n"
     "    if (bl > 0.0) { col += alb * float3(1.0, 0.70, 0.40) * pow(saturate(bl / 15.0), 3.0) * 1.2; b3 = bl >= 14.0 ? 7u : uint(round(max(bl, 0.0) * 6.0 / 13.0)); }\n"
     "  }\n"
     "  if (kind == 3) col *= 0.6;\n"
     "  if (mat == 4) { col = float3(1.0, 0.45, 0.08) * (0.85 + 0.25 * hs(floor(p.xz * 2.0))); b3 = 7u; }\n"
     "  if (mat == 5) { col = float3(1.0, 0.86, 0.50); b3 = 7u; }\n"
     "  if (mat == 8) { col = float3(0.25, 0.42, 0.55); sky = 15u; }\n"
     "  float dist = length(rel);\n"
     "  float vf = max(saturate((dist - s.fog.x) / (s.fog.y - s.fog.x)), saturate((cyl - s.fog.z) / (s.fog.w - s.fog.z))) * s.fogCol.a;\n"
     "  col = mix(col, s.fogCol.rgb, vf);\n"
     "  float4 clip = s.vp * float4(rel, 1.0);\n"
     "  o.depth = clip.z / clip.w;\n"
     "  o.color = float4(col, float((sky << 3u) | b3) / 255.0);\n"
     "  return o;\n"
     "}\n"
     // The phase 7 cloud history stand-in: per texel of the unjittered trace grid, the cloud of the same pattern (rgb radiance, a transmittance).
     "fragment float4 cloudhist_fs(V in [[stage_in]], constant PMSky &k [[buffer(0)]], constant Scn &s [[buffer(1)]], constant float4 &sz [[buffer(2)]]) {\n"
     "  float2 ndc = in.pos.xy / sz.xy * 2.0 - 1.0;\n"
     "  float4 a = s.inv * float4(ndc, 1.0, 1.0), b = s.inv * float4(ndc, 0.5, 1.0);\n"
     "  float3 dir = normalize(b.xyz / b.w - a.xyz / a.w);\n"
     "  float T; float3 c = sky_color(dir, k, s, T);\n"
     "  return float4(c * (1.0 - T), sz.z > 0.5 ? 0.0 : T);\n"
     "}\n";
}

typedef struct { simd_float4x4 vp, inv; float cam[4], kind[4], fog[4], fogCol[4], sun[4], misc[4]; } Scn;

static void draw_full(PMDevice *d, id<MTLRenderPipelineState> pipe, void *depthState, void *color, void *depth, int w, int h, const float clear[4],
                      const void *b0, int n0, const void *b1, int n1, const void *b2, int n2) {
    void *colors[1] = { color };
    int load[1] = { 1 };
    assert(pm_pass_begin(d, 1, colors, load, clear, depth, depth ? 1 : 0, 0.0, w, h, 0, 0, w, h, "scene") == 1);
    pm_pass_set_pipeline(d, (__bridge void *)pipe, depthState, 0, 0, 0.0f, 0.0f);
    pm_pass_set_viewport(d, 0, 0, w, h);
    if (b0) pm_pass_set_bytes(d, b0, n0, 0);
    if (b1) pm_pass_set_bytes(d, b1, n1, 1);
    if (b2) pm_pass_set_bytes(d, b2, n2, 2);
    pm_pass_draw(d, 0, 3, 1, 0, 0);
    pm_pass_end(d);
}

// ---- the world for a scene ----------------------------------------------------------------------------------------------------------------------------
typedef struct {
    id<MTLRenderPipelineState> scene, hist;
    void *ds;
} Pipes;

static const simd_float3 *g_uwForward; // test_underwater_light: the view direction
static const float g_uwFog[3] = { 0.04f, 0.13f, 0.62f }; // vanilla's water fog color in it
static int g_uwWall; // test_underwater_light: blocks with lit and unlit side faces
static int g_lookUp; // test_underwater: the underwater camera looks up at the surface
static simd_float3 scene_forward(int scene, const PMAtmosParams *at) {
    simd_float3 sun = { at->sun[0], at->sun[1], at->sun[2] };
    simd_float3 az = simd_normalize((simd_float3){ sun.x, 0, sun.z });
    switch (scene) {
        case GOLDEN: return simd_normalize(az + (simd_float3){ 0, 0.10f, 0 });
        case NIGHT: return simd_normalize((simd_float3){ 0.45f, -0.42f, -1.0f });
        case NETHER: return simd_normalize((simd_float3){ -1.0f, -0.16f, 0.22f });
        case END: return simd_normalize((simd_float3){ 0.2f, 0.06f, -1.0f });
        case UNDERWATER: if (g_uwForward) return simd_normalize(*g_uwForward); return simd_normalize(g_lookUp ? (simd_float3){ 1.0f, 0.75f, -0.3f } : (simd_float3){ 1.0f, -0.06f, -0.3f });
        default: return simd_normalize((simd_float3){ 1.0f, -0.04f, -0.35f });
    }
}

// Fills the scene block and the atmosphere block for a w x h view (jx, jy: sub-pixel jitter in ndc), returns the effective view-projection.
static const float g_netherFog[3] = { 0.20f, 0.031f, 0.031f }; // the Nether scene's vanilla fog color (TestAtmosModel), what the stand-in world draws; the haze color is derived from it
#define NETHER_MIN_CHANGE 0.012
#define LONE_EMISSIVE_MAX 1.35 // halo energy of a lone emissive pixel over its plain twin (measured below)
#define SHAFT_MIN 0.06
#define SHAFT_SHARE 0.30
#define SHAFT_MAX 0.25
#define SHAFT_PEAK_SHARE 0.02
#define BLOOM_SUN_MIN 0.006
#define BLOOM_TERRAIN_MAX 0.01
static int g_plain; // test_haze: flat shading, no trees, no clouds
static simd_float4x4 setup(int scene, int w, int h, float jx, float jy, Scn *s, PMAtmosParams *at, PMSkyParams *k) {
    *at = blocks[scene].at;
    *k = blocks[scene].sky;
    simd_float4x4 vp = camera_vp(scene_forward(scene, at), 70.0f * (float)M_PI / 180.0f, (float)w / h, jx, jy);
    simd_float4x4 inv = simd_inverse(vp);
    memset(s, 0, sizeof(*s));
    s->vp = vp; s->inv = inv;
    s->cam[0] = 3.0f; s->cam[1] = at->cam[0]; s->cam[2] = 5.0f; s->cam[3] = 192.0f;
    s->kind[0] = at->mode[0];
    s->kind[1] = scene == NIGHT ? 1.0f : 0.0f;
    s->kind[2] = scene == NOON || scene == GOLDEN || scene == RAIN ? 1.0f : 0.0f;
    s->kind[3] = scene == NOON || scene == GOLDEN || scene == RAIN ? 1.0f : 0.0f;
    memcpy(s->fog, at->fog, 16);
    memcpy(s->fogCol, at->hazeCol, 16);
    if (g_uwForward) for (int i = 0; i < 3; i++) s->fogCol[i] = g_uwFog[i];
    s->misc[2] = g_uwWall ? 1.0f : 0.0f;
    if (scene == NETHER) for (int i = 0; i < 3; i++) s->fogCol[i] = g_netherFog[i]; // vanilla's fog, not the warm haze
    if (scene == RAIN) s->misc[0] = -0.12f;
    if (g_plain) { s->kind[2] = s->kind[3] = 0.0f; s->misc[1] = 1.0f; }
    float lightK = scene == NOON ? 1.0f : scene == GOLDEN ? 0.9f : scene == RAIN ? 0.35f : 0.0f;
    s->sun[0] = at->sun[0]; s->sun[1] = at->sun[1]; s->sun[2] = at->sun[2]; s->sun[3] = lightK;
    memcpy(at->invViewProj, &inv, 64);
    memcpy(at->viewProj, &vp, 64);
    at->size[0] = w; at->size[1] = h; at->size[2] = 1.0f / w; at->size[3] = 1.0f / h;
    at->cam[2] = 2.0f / (h * (1.0f / tanf(35.0f * (float)M_PI / 180.0f)));
    memcpy(k->invViewProj, &inv, 64);
    k->size[0] = w; k->size[1] = h;
    return vp;
}

// Draws the world, runs the light pass (light texture, alpha restored) and stages the cloud history stand-in. Leaves the color ready for the atmosphere pass.
static void render_world(PMDevice *d, uint64_t *seq, Pipes *P, int scene, int w, int h, float jx, float jy, void *color, void *depth, void *hist, PMAtmosParams *at,
                         float cover) {
    Scn s; PMSkyParams k;
    simd_float4x4 vp = setup(scene, w, h, jx, jy, &s, at, &k);
    s.misc[0] += cover;
    float clear[4] = { 0, 0, 0, 0 };
    draw_full(d, P->scene, P->ds, color, depth, w, h, clear, &k, (int)sizeof(k), &s, (int)sizeof(s), NULL, 0);
    assert(pm_shaders_light_pass(d, color, depth, 0) == 1);
    if (hist && s.kind[3] > 0.5f) {
        id<MTLTexture> ht = PM_OBJ(id<MTLTexture>, hist);
        float sz[4] = { (float)ht.width, (float)ht.height, cover > 0.9f ? 1.0f : 0.0f, 0 };
        draw_full(d, P->hist, NULL, hist, NULL, (int)ht.width, (int)ht.height, clear, &k, (int)sizeof(k), &s, (int)sizeof(s), sz, (int)sizeof(sz));
        if (d->shCloudHistC[0] != hist) { pm_release(d->shCloudHistC[0]); d->shCloudHistC[0] = pm_retain(ht); }
        d->shCloudCur = 0;
        d->shCloudHistValid = 1;
        memcpy(d->shCloud.viewProj, &vp, 64);
        d->shCloudFresh = 1;
    }
}

static void readback16(PMDevice *d, uint64_t *seq, void *tex, int w, int h, float *out) {
    void *rb = pm_buffer_create(d, (size_t)w * h * 8);
    pm_copy_texture_to_buffer(d, tex, 0, 0, 0, 0, w, h, rb, 0, w * 8);
    submit_and_wait(d, seq);
    const uint16_t *px = pm_buffer_contents(rb);
    for (int i = 0; i < w * h; i++) for (int j = 0; j < 3; j++) out[i * 3 + j] = half_to_float(px[i * 4 + j]);
    pm_release(rb);
}

static void resolve8(PMDevice *d, uint64_t *seq, void *src, void *out8, int w, int h, const float *grade, uint8_t *dst, float dither) {
    void *rb = pm_buffer_create(d, (size_t)w * h * 4);
    float frame[40] = { 0 };
    assert(pm_shaders_resolve_graded(d, src, out8, frame, 3, dither, 0, grade) == 1);
    pm_copy_texture_to_buffer(d, out8, 0, 0, 0, 0, w, h, rb, 0, w * 4);
    submit_and_wait(d, seq);
    memcpy(dst, pm_buffer_contents(rb), (size_t)w * h * 4);
    pm_release(rb);
}

typedef struct { void *color, *depth, *out8, *hist; } Targets;
static Targets make_targets(PMDevice *d, int w, int h) {
    Targets t;
    t.color = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, w, h));
    t.depth = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, w, h));
    t.out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, w, h));
    t.hist = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, 480, 270));
    return t;
}
static void free_targets(PMDevice *d, Targets *t) {
    if (d->shCloudHistC[0] == t->hist) { d->shCloudHistC[0] = NULL; d->shCloudHistValid = 0; pm_release(t->hist); }
    pm_release(t->color); pm_release(t->depth); pm_release(t->out8); pm_release(t->hist);
}

static float g_fadeStart, g_fadeInv; // Distant Horizons' blend range (dim2 y and w), 0: none
// Runs one frame: world, then the atmosphere with `flags` (-1: the block's) and debug view. Returns pm_shaders_atmos's result (0 when not called).
static int frame(PMDevice *d, uint64_t *seq, Pipes *P, Targets *T, int scene, int w, int h, float jx, float jy, int flags, int debug, float cover, bool atmos,
                 float *out) {
    PMAtmosParams at;
    render_world(d, seq, P, scene, w, h, jx, jy, T->color, T->depth, T->hist, &at, cover);
    int r = 0;
    if (atmos) {
        if (flags >= 0) at.mode[1] = (float)flags;
        at.mode[2] = (float)debug;
        if (g_fadeInv != 0.0f) { at.dim2[1] = g_fadeStart; at.dim2[3] = g_fadeInv; }
        r = pm_shaders_atmos(d, T->color, T->depth, &at, (int)sizeof(at));
    }
    if (out) readback16(d, seq, T->color, w, h, out);
    else submit_and_wait(d, seq);
    return r;
}

static int g_flags(int scene) { return (int)(blocks[scene].at.mode[1] + 0.5f); }

// ---- 1: every scene, look images ------------------------------------------------------------------------------------------------------------------------
static uint8_t *g_pairs[NSCENES];
static void test_looks(PMDevice *d, uint64_t *seq, Pipes *P, const char *dir) {
    Targets T = make_targets(d, VW, VH);
    size_t n = (size_t)VW * VH;
    float *before = malloc(n * 12), *after = malloc(n * 12);
    uint8_t *b8 = malloc(n * 4), *a8 = malloc(n * 4);
    for (int sc = 0; sc < NSCENES; sc++) {
        frame(d, seq, P, &T, sc, VW, VH, 0, 0, -1, 0, 0.0f, false, before);
        resolve8(d, seq, T.color, T.out8, VW, VH, blocks[sc].grade, b8, 1.0f / 255.0f);
        int r = frame(d, seq, P, &T, sc, VW, VH, 0, 0, -1, 0, 0.0f, true, after);
        resolve8(d, seq, T.color, T.out8, VW, VH, blocks[sc].grade, a8, 1.0f / 255.0f);
        CHECK(r != 0, "%s: the atmosphere pass did not run", SCENES[sc]);
        int mode = (int)(blocks[sc].at.mode[0] + 0.5f);
        CHECK(sc != GOLDEN || (r & 2), "golden hour: no shafts");
        CHECK(mode == 0 || !(r & 2), "%s: shafts outside the overworld", SCENES[sc]);
        CHECK(((r & 8) != 0) == (mode == 2), "%s: End sky %d", SCENES[sc], (r & 8) != 0);
        CHECK((r & 5) == 5, "%s: haze and bloom ran (%d)", SCENES[sc], r);
        double diff = 0.0;
        for (size_t i = 0; i < n * 3; i++) {
            CHECK(isfinite(after[i]) && after[i] >= -1e-4f, "%s: non-finite or negative output at %zu: %f", SCENES[sc], i / 3, after[i]);
            diff += fabs(after[i] - before[i]);
        }
        printf("  %s %s: effects %s%s%s%s, mean change %.4f\n", d->m4 ? "Metal 4" : "Metal 3", SCENES[sc], r & 1 ? "haze " : "", r & 2 ? "shafts " : "",
               r & 4 ? "bloom " : "", r & 8 ? "End sky" : "", diff / (double)(n * 3));
        if (dir) {
            uint8_t *pair = malloc(n * 8);
            for (int y = 0; y < VH; y++) {
                memcpy(pair + (size_t)y * VW * 8, b8 + (size_t)y * VW * 4, VW * 4);
                memcpy(pair + (size_t)y * VW * 8 + VW * 4, a8 + (size_t)y * VW * 4, VW * 4);
            }
            char path[1024];
            snprintf(path, sizeof(path), "%s/%s_before_after.png", dir, SCENES[sc]);
            write_png(path, pair, VW * 2, VH);
            g_pairs[sc] = pair;
        }
        CHECK(diff / (double)(n * 3) > (sc == NETHER ? NETHER_MIN_CHANGE : 0.004), "%s: the look barely changed (%.4f)", SCENES[sc], diff / (double)(n * 3));
    }
    if (dir) {
        // Overview: every pair at half size, one per row.
        int OW = VW, OH = VH / 2 * NSCENES;
        uint8_t *ov = calloc((size_t)OW * OH, 4);
        for (int sc = 0; sc < NSCENES; sc++) for (int y = 0; y < VH / 2; y++) for (int x = 0; x < OW; x++) {
            const uint8_t *src = g_pairs[sc];
            for (int c = 0; c < 4; c++) {
                int acc = 0;
                for (int yy = 0; yy < 2; yy++) for (int xx = 0; xx < 2; xx++) acc += src[((size_t)(y * 2 + yy) * VW * 2 + x * 2 + xx) * 4 + c];
                ov[((size_t)(sc * VH / 2 + y) * OW + x) * 4 + c] = (uint8_t)(acc / 4);
            }
        }
        char path[1024];
        snprintf(path, sizeof(path), "%s/overview.png", dir);
        write_png(path, ov, OW, OH);
        free(ov);
        for (int sc = 0; sc < NSCENES; sc++) { free(g_pairs[sc]); g_pairs[sc] = NULL; }
    }
    free(before); free(after); free(b8); free(a8);
    free_targets(d, &T);
}

// ---- 2: haze: the fogged edge is untouched, haze grows with distance, no banding ------------------------------------------------------------------------
static void test_haze(PMDevice *d, uint64_t *seq, Pipes *P) {
    Targets T = make_targets(d, VW, VH);
    size_t n = (size_t)VW * VH;
    float *before = malloc(n * 12), *after = malloc(n * 12), *z = malloc(n * 4);
    void *rbz = pm_buffer_create(d, n * 4);
    g_plain = 1;
    frame(d, seq, P, &T, NOON, VW, VH, 0, 0, 1, 0, 0.0f, false, before);
    frame(d, seq, P, &T, NOON, VW, VH, 0, 0, 1, 0, 0.0f, true, after);
    pm_copy_texture_to_buffer(d, T.depth, 0, 0, 0, 0, VW, VH, rbz, 0, VW * 4);
    submit_and_wait(d, seq);
    memcpy(z, pm_buffer_contents(rbz), n * 4);
    PMAtmosParams at; Scn s; PMSkyParams k;
    setup(NOON, VW, VH, 0, 0, &s, &at, &k);
    simd_float4x4 inv; memcpy(&inv, at.invViewProj, 64);
    int edge = 0, sky = 0; float edgeErr = 0.0f;
    double nearSum = 0, farSum = 0; int nearN = 0, farN = 0;
    for (int y = 0; y < VH; y++) for (int x = 0; x < VW; x++) {
        size_t i = (size_t)y * VW + x;
        if (!(z[i] > 0.0f)) {
            sky++;
            for (int j = 0; j < 3; j++) CHECK(before[i * 3 + j] == after[i * 3 + j], "haze changed a sky pixel");
            continue;
        }
        simd_float4 hp = simd_mul(inv, (simd_float4){ (x + 0.5f) / VW * 2 - 1, (y + 0.5f) / VH * 2 - 1, z[i], 1 });
        simd_float3 p = hp.xyz / hp.w;
        float cyl = fmaxf(sqrtf(p.x * p.x + p.z * p.z), fabsf(p.y)), dist = simd_length(p);
        float vf = fminf(fmaxf((cyl - at.fog[2]) / (at.fog[3] - at.fog[2]), 0.0f), 1.0f);
        float change = fabsf(after[i * 3] - before[i * 3]) + fabsf(after[i * 3 + 1] - before[i * 3 + 1]) + fabsf(after[i * 3 + 2] - before[i * 3 + 2]);
        if (vf >= 0.98f) { edge++; edgeErr = fmaxf(edgeErr, change); }
        if (dist < 30.0f) { nearSum += change; nearN++; }
        if (dist > 110.0f && dist < 160.0f) { farSum += change; farN++; }
    }
    printf("  %s haze: %d pixels at the fogged edge (vanilla fog 98 %%+) changed by at most %.5f; mean change near (< 30 blocks) %.4f, far (110..160) %.4f; %d sky pixels unchanged\n",
           d->m4 ? "Metal 4" : "Metal 3", edge, edgeErr, nearN ? nearSum / nearN : 0.0, farN ? farSum / farN : 0.0, sky);
    CHECK(edge > 50 && edgeErr < 0.02f, "the fogged edge changed (seam with the sky)");
    // Distant Horizons' blend from 60 to 100 blocks, once and twice: the haze before it is unchanged, shrinks by DH's share inside, and is gone beyond.
    for (int twice = 0; twice < 2; twice++) {
        float *faded = malloc(n * 12);
        g_fadeStart = 60.0f; g_fadeInv = (twice ? -1.0f : 1.0f) / 40.0f;
        frame(d, seq, P, &T, NOON, VW, VH, 0, 0, 1, 0, 0.0f, true, faded);
        g_fadeInv = 0.0f;
        int in = 0, out = 0, mid = 0; float err = 0.0f;
        for (int y = 0; y < VH; y++) for (int x = 0; x < VW; x++) {
            size_t i = (size_t)y * VW + x;
            if (!(z[i] > 0.0f)) continue;
            simd_float4 hp = simd_mul(inv, (simd_float4){ (x + 0.5f) / VW * 2 - 1, (y + 0.5f) / VH * 2 - 1, z[i], 1 });
            float dist = simd_length(hp.xyz / hp.w), t = fminf(fmaxf((dist - 60.0f) / 40.0f, 0.0f), 1.0f), left = 1.0f - t * t * (3.0f - 2.0f * t);
            if (twice) left *= left;
            if (t <= 0.0f) in++; else if (t >= 1.0f) out++; else mid++;
            for (int j = 0; j < 3; j++) err = fmaxf(err, fabsf(faded[i * 3 + j] - (before[i * 3 + j] + (after[i * 3 + j] - before[i * 3 + j]) * left)));
        }
        printf("  %s haze under a DH blend (%s): %d pixels before, %d inside, %d beyond, max error %.5f\n", d->m4 ? "Metal 4" : "Metal 3", twice ? "twice" : "once", in, mid, out, err);
        CHECK(in > 100 && mid > 100 && out > 100 && err < 0.004f, "the haze follows Distant Horizons' blend");
        free(faded);
    }
    frame(d, seq, P, &T, NOON, VW, VH, 0, 0, 1, 0, 0.0f, true, after);
    CHECK(farN > 100 && nearN > 100 && farSum / farN > 4.0 * nearSum / nearN && farSum / farN > 0.05, "haze grows with distance");
    // Banding: the hazed image after the graded 8-bit resolve with dither, against the same resolve into a 16F target without dither (the exact graded value):
    // the local means over 8 x 8 blocks of the ground follow the exact ones within half an LSB (no steps survive the dither), and on average within 0.15.
    uint8_t *o8 = malloc(n * 4);
    resolve8(d, seq, T.color, T.out8, VW, VH, blocks[NOON].grade, o8, 1.0f / 255.0f);
    void *g16 = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, VW, VH));
    float frameData[40] = { 0 };
    assert(pm_shaders_resolve_graded(d, T.color, g16, frameData, 3, 0.0f, 0, blocks[NOON].grade) == 1);
    float *exact = malloc(n * 12);
    readback16(d, seq, g16, VW, VH, exact);
    float worst = 0.0f; double sumErr = 0.0; int blocksN = 0;
    for (int by = VH / 2 + 24; by + 8 <= VH; by += 8) for (int bx = 0; bx + 8 <= VW; bx += 8) {
        bool ground = true;
        double m8[3] = { 0, 0, 0 }, mf[3] = { 0, 0, 0 };
        for (int y = by; y < by + 8; y++) for (int x = bx; x < bx + 8; x++) {
            size_t i = (size_t)y * VW + x;
            ground = ground && z[i] > 0.0f;
            for (int j = 0; j < 3; j++) { m8[j] += o8[i * 4 + j]; mf[j] += fminf(fmaxf(exact[i * 3 + j], 0.0f), 1.0f) * 255.0f; }
        }
        if (!ground) continue;
        for (int j = 0; j < 3; j++) {
            float e = (float)fabs(m8[j] - mf[j]) / 64.0f;
            worst = fmaxf(worst, e);
            sumErr += e;
        }
        blocksN++;
    }
    printf("  %s haze banding: 8-bit local means follow the exact graded haze within %.3f LSB (mean %.3f) over %d ground blocks\n", d->m4 ? "Metal 4" : "Metal 3",
           worst, sumErr / (3.0 * blocksN), blocksN);
    CHECK(blocksN > 500 && worst <= 0.5f && sumErr / (3.0 * blocksN) <= 0.15, "banding after the 8-bit resolve");
    pm_release(g16);
    free(exact);
    g_plain = 0;
    free(o8); free(before); free(after); free(z); pm_release(rbz);
    free_targets(d, &T);
}

// ---- 3: bloom ------------------------------------------------------------------------------------------------------------------------------------------
static float uploadAlpha = 1.0f; // 254/255: the light pass's mark on an emissive pixel
static void upload16(PMDevice *d, uint64_t *seq, void *tex, int w, int h, const float *rgb) {
    void *up = pm_buffer_create(d, (size_t)w * h * 8);
    uint16_t *p = pm_buffer_contents(up);
    for (int i = 0; i < w * h; i++) { for (int j = 0; j < 3; j++) p[i * 4 + j] = f2h(rgb[i * 3 + j]); p[i * 4 + 3] = f2h(uploadAlpha); }
    pm_copy_buffer_to_texture(d, up, 0, w * 8, h, tex, 0, 0, 0, 0, w, h);
    submit_and_wait(d, seq);
    pm_release(up);
}

static void test_bloom(PMDevice *d, uint64_t *seq, Pipes *P) {
    enum { BW = 512, BH = 384 };
    Targets T = make_targets(d, BW, BH);
    size_t n = (size_t)BW * BH;
    float *in = malloc(n * 12), *out = malloc(n * 12);
    PMAtmosParams at; Scn s; PMSkyParams k;
    setup(NOON, BW, BH, 0, 0, &s, &at, &k);
    at.mode[1] = 4; // bloom only
    // Depth: all sky (0), so only bloom acts.
    float zero[4] = { 0, 0, 0, 0 };
    void *colors[1] = { T.color }; int load[1] = { 0 };
    assert(pm_pass_begin(d, 1, colors, load, zero, T.depth, 0, 0.0, BW, BH, 0, 0, BW, BH, "clear") == 1);
    pm_pass_end(d);
    submit_and_wait(d, seq);
    // a. energy: a noise image in [0, 0.9] keeps its mean.
    uint32_t r = 12345;
    double meanIn = 0;
    for (size_t i = 0; i < n * 3; i++) { r = r * 1664525u + 1013904223u; in[i] = 0.9f * (float)(r >> 8) / 16777216.0f; meanIn += in[i]; }
    meanIn /= (double)(n * 3);
    upload16(d, seq, T.color, BW, BH, in);
    d->shLightFresh = 0;
    CHECK(pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at)) == (4 | 16), "bloom only");
    readback16(d, seq, T.color, BW, BH, out);
    double meanOut = 0;
    for (size_t i = 0; i < n * 3; i++) { CHECK(isfinite(out[i]), "bloom NaN"); meanOut += out[i]; }
    meanOut /= (double)(n * 3);
    printf("  %s bloom energy: mean %.5f -> %.5f (%.3f %%)\n", d->m4 ? "Metal 4" : "Metal 3", meanIn, meanOut, 100.0 * (meanOut / meanIn - 1.0));
    CHECK(fabs(meanOut / meanIn - 1.0) < 0.005, "bloom energy");
    // b. a lone bright pixel (HDR 24) on black (a grey floor would measure the RG11B10 rounding of the floor, not the halo) at 32 positions: the 16 sub-positions
    // of the 4x4 block of the first two levels and 16 steps of 4 pixels across one texel of the coarsest level (64 pixels). The halo energy (the output around
    // the pixel, summed) stays within 8 % and its centroid follows the pixel on both axes within half a pixel.
    double emin = 1e30, emax = 0, cxMin = 1e9, cxMax = -1e9, cyMin = 1e9, cyMax = -1e9;
    for (int pos = 0; pos < 32; pos++) {
        int px = pos < 16 ? 256 + (pos & 3) : 224 + (pos - 16) * 4, py = pos < 16 ? 192 + (pos >> 2) : 160 + (pos - 16) * 4;
        for (size_t i = 0; i < n * 3; i++) in[i] = 0.0f;
        for (int j = 0; j < 3; j++) in[((size_t)py * BW + px) * 3 + j] = 24.0f;
        upload16(d, seq, T.color, BW, BH, in);
        CHECK(pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at)) != 0, "bloom ran");
        readback16(d, seq, T.color, BW, BH, out);
        double e = 0, cx = 0, cy = 0;
        for (int y = 0; y < BH; y++) for (int x = 0; x < BW; x++) {
            size_t i = (size_t)y * BW + x;
            if (x == px && y == py) continue;
            double h = out[i * 3 + 1];
            e += h; cx += h * x; cy += h * y;
        }
        CHECK(isfinite(e) && e > 0.0, "lone pixel halo finite and present");
        emin = fmin(emin, e); emax = fmax(emax, e);
        cxMin = fmin(cxMin, cx / e - px); cxMax = fmax(cxMax, cx / e - px);
        cyMin = fmin(cyMin, cy / e - py); cyMax = fmax(cyMax, cy / e - py);
    }
    printf("  %s bloom lone HDR pixel: halo energy %.4f..%.4f over 32 positions (spread %.2f %%), centroid offset x %.2f..%.2f, y %.2f..%.2f px\n",
           d->m4 ? "Metal 4" : "Metal 3", emin, emax, 100.0 * (emax / emin - 1.0), cxMin, cxMax, cyMin, cyMax);
    CHECK(emax / emin < 1.08, "a lone bright pixel flickers: halo energy %.4f..%.4f", emin, emax);
    CHECK(fmax(fabs(cxMin), fabs(cxMax)) < 0.5 && fmax(fabs(cyMin), fabs(cyMax)) < 0.5, "the halo centroid drifts from the pixel: x %.2f..%.2f, y %.2f..%.2f",
          cxMin, cxMax, cyMin, cyMax);
    // d. the boosted sources (an intended gain, not conserved): a flat HDR 3 image (x2 boost of values above 2) and a flat emissive image (block light 15,
    // x7 boost) raise the mean by 1 + s (gain - 1) with the prefilter gain 3 and 8: 1.12 and 1.42 at s 0.06.
    {
        float s0 = at.bloom[0];
        double want[2] = { 1.0 + s0 * at.bloom[2], 1.0 + s0 * at.bloom[1] };
        float lvl[2] = { 3.0f, 0.8f };
        void *lt = pm_retain(make_tex(d, MTLPixelFormatRG8Uint, BW, BH)); // pm_retain: in the Metal 4 residency set like the game's light texture
        uint8_t *lw = malloc(n * 2);
        for (size_t i = 0; i < n; i++) { lw[i * 2] = 0; lw[i * 2 + 1] = 15; }
        void *lb = pm_buffer_create(d, n * 2);
        memcpy(pm_buffer_contents(lb), lw, n * 2);
        pm_copy_buffer_to_texture(d, lb, 0, BW * 2, BH, lt, 0, 0, 0, 0, BW, BH);
        submit_and_wait(d, seq);
        void *oldL = d->shLight; NSUInteger oldW = d->shLightW, oldH = d->shLightH;
        for (int k = 0; k < 2; k++) {
            for (size_t i = 0; i < n * 3; i++) in[i] = lvl[k];
            uploadAlpha = k == 1 ? 254.0f / 255.0f : 1.0f;
            upload16(d, seq, T.color, BW, BH, in);
            uploadAlpha = 1.0f;
            if (k == 1) { d->shLight = lt; d->shLightW = BW; d->shLightH = BH; d->shLightFresh = 1; }
            CHECK(pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at)) != 0, "bloom ran");
            readback16(d, seq, T.color, BW, BH, out);
            d->shLight = oldL; d->shLightW = oldW; d->shLightH = oldH; d->shLightFresh = 0;
            double m = 0, mn = 1e9, mx = -1e9;
            for (size_t i = 0; i < n * 3; i++) { m += out[i]; mn = fmin(mn, out[i]); mx = fmax(mx, out[i]); }
            if (getenv("PM_ATMOS_WHERE")) printf("    boost %d: out %.4f..%.4f, corner %.4f center %.4f\n", k, mn, mx, out[0], out[(n / 2 + BW / 2) * 3]);
            double g = m / (double)(n * 3) / lvl[k];
            printf("  %s bloom boost: %s gain %.4f (intended %.4f)\n", d->m4 ? "Metal 4" : "Metal 3", k ? "emissive" : "HDR", g, want[k]);
            CHECK(fabs(g - want[k]) < 0.01, "boosted bloom gain %.4f, intended %.4f", g, want[k]);
            CHECK(g < (k ? 1.90 : 1.40), "boosted bloom gain %.4f is over its absolute bound", g); // absolute, whatever the params say
        }
        // d2. the same flat image at block light 14, every pixel at one world position (a constant inverse matrix): the ground next to a fire (on a block's
        // boundary) gets no boost, a torch (inside its block) does.
        for (int k = 0; k < 2; k++) {
            for (size_t i = 0; i < n; i++) lw[i * 2 + 1] = 14;
            memcpy(pm_buffer_contents(lb), lw, n * 2);
            pm_copy_buffer_to_texture(d, lb, 0, BW * 2, BH, lt, 0, 0, 0, 0, BW, BH);
            void *cl[1] = { T.color }; int ld[1] = { 0 };
            assert(pm_pass_begin(d, 1, cl, ld, zero, T.depth, 1, 0.5, BW, BH, 0, 0, BW, BH, "clear") == 1);
            pm_pass_end(d);
            for (size_t i = 0; i < n * 3; i++) in[i] = 0.9f;
            uploadAlpha = 254.0f / 255.0f;
            upload16(d, seq, T.color, BW, BH, in);
            uploadAlpha = 1.0f;
            PMAtmosParams fire = at;
            memset(fire.invViewProj, 0, 64);
            fire.invViewProj[12] = 7.25f; fire.invViewProj[13] = k ? -1.0f : -1.5f; fire.invViewProj[14] = 3.25f; fire.invViewProj[15] = 1.0f;
            fire.origin[0] = 0.25f; fire.origin[1] = k ? 0.4f : 0.5f; fire.origin[2] = 0.25f;
            d->shLight = lt; d->shLightW = BW; d->shLightH = BH; d->shLightFresh = 1;
            CHECK(pm_shaders_atmos(d, T.color, T.depth, &fire, (int)sizeof(fire)) != 0, "bloom ran");
            readback16(d, seq, T.color, BW, BH, out);
            d->shLight = oldL; d->shLightW = oldW; d->shLightH = oldH; d->shLightFresh = 0;
            double g = out[(n / 2 + BW / 2) * 3] / 0.9;
            printf("  %s bloom at block light 14: %s gain %.4f\n", d->m4 ? "Metal 4" : "Metal 3", k ? "torch" : "lit ground", g);
            CHECK(k ? g > 1.3 : fabs(g - 1.0) < 0.01, "bloom gain of %s at block light 14: %.4f", k ? "a torch" : "lit ground", g);
        }
        for (size_t i = 0; i < n; i++) lw[i * 2 + 1] = 15;
        memcpy(pm_buffer_contents(lb), lw, n * 2);
        pm_copy_buffer_to_texture(d, lb, 0, BW * 2, BH, lt, 0, 0, 0, 0, BW, BH);
        assert(pm_pass_begin(d, 1, colors, load, zero, T.depth, 1, 0.0, BW, BH, 0, 0, BW, BH, "clear") == 1);
        pm_pass_end(d);
        // Drawn over after the light pass (alpha back to 1): the stale emissive light data must not boost.
        {
            for (size_t i = 0; i < n * 3; i++) in[i] = 0.8f;
            upload16(d, seq, T.color, BW, BH, in);
            d->shLight = lt; d->shLightW = BW; d->shLightH = BH; d->shLightFresh = 1;
            CHECK(pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at)) != 0, "bloom ran");
            readback16(d, seq, T.color, BW, BH, out);
            d->shLight = oldL; d->shLightW = oldW; d->shLightH = oldH; d->shLightFresh = 0;
            double m = 0;
            for (size_t i = 0; i < n * 3; i++) m += out[i];
            double g = m / (double)(n * 3) / 0.8;
            printf("  %s bloom drawn-over emitter: gain %.4f\n", d->m4 ? "Metal 4" : "Metal 3", g);
            CHECK(fabs(g - 1.0) < 0.01, "a surface drawn over an emitter is boosted (gain %.4f)", g);
        }
        // e. a lone emissive pixel (0.8 on black, light data 15 everywhere) must not get a larger halo than its plain twin: the halo energy gain over the same
        // pixel with no light data stays under LONE_EMISSIVE_MAX (the boost is weighted by the footprint's emissive share), and the flat gain stays under FLAT_MAX.
        {
            double eh[2];
            for (int k = 0; k < 2; k++) {
                for (size_t i = 0; i < n * 3; i++) in[i] = 0.0f;
                for (int j = 0; j < 3; j++) in[((size_t)192 * BW + 256) * 3 + j] = 0.8f;
                uploadAlpha = k == 1 ? 254.0f / 255.0f : 1.0f;
                upload16(d, seq, T.color, BW, BH, in);
                uploadAlpha = 1.0f;
                if (k == 1) { d->shLight = lt; d->shLightW = BW; d->shLightH = BH; d->shLightFresh = 1; }
                CHECK(pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at)) != 0, "bloom ran");
                readback16(d, seq, T.color, BW, BH, out);
                d->shLight = oldL; d->shLightW = oldW; d->shLightH = oldH; d->shLightFresh = 0;
                double e = 0;
                for (size_t i = 0; i < n; i++) e += out[i * 3 + 1];
                eh[k] = e;
            }
            printf("  %s bloom lone emissive pixel: halo gain %.4f (max %.2f)\n", d->m4 ? "Metal 4" : "Metal 3", eh[1] / eh[0], LONE_EMISSIVE_MAX);
            CHECK(eh[1] / eh[0] < LONE_EMISSIVE_MAX, "a lone emissive pixel's halo is %.3f times its plain twin", eh[1] / eh[0]);
        }
        pm_release(lb); pm_release(lt); free(lw);
    }
    // c. NaN and infinity in the input do not spread.
    for (size_t i = 0; i < n * 3; i++) in[i] = 0.3f;
    for (int j = 0; j < 3; j++) { in[(100 * BW + 100) * 3 + j] = NAN; in[(200 * BW + 300) * 3 + j] = INFINITY; }
    upload16(d, seq, T.color, BW, BH, in);
    CHECK(pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at)) != 0, "bloom ran");
    readback16(d, seq, T.color, BW, BH, out);
    int bad = 0;
    for (size_t i = 0; i < n; i++) {
        if (i == 100 * BW + 100 || i == 200 * BW + 300) continue;
        for (int j = 0; j < 3; j++) bad += !isfinite(out[i * 3 + j]);
    }
    CHECK(bad == 0, "NaN or infinity spread to %d values", bad);
    printf("  %s bloom: NaN and infinity stay in their own pixel\n", d->m4 ? "Metal 4" : "Metal 3");
    free(in); free(out);
    free_targets(d, &T);
}

// ---- 4: shafts ----------------------------------------------------------------------------------------------------------------------------------------
static void test_shafts(PMDevice *d, uint64_t *seq, Pipes *P) {
    Targets T = make_targets(d, VW, VH);
    size_t n = (size_t)VW * VH;
    float *a = malloc(n * 12), *b = malloc(n * 12);
    // Under full cloud (transmittance 0 everywhere): bit identical to shafts off.
    int r = frame(d, seq, P, &T, GOLDEN, VW, VH, 0, 0, 1 | 2, 0, 1.0f, true, a);
    CHECK(r & 2, "shafts ran under the full cloud");
    frame(d, seq, P, &T, GOLDEN, VW, VH, 0, 0, 1, 0, 1.0f, true, b);
    CHECK(memcmp(a, b, n * 12) == 0, "shafts under full cloud changed the image");
    // Below the horizon (the model's strength is 0 there; the native side then skips them): no shafts at all.
    PMAtmosParams at;
    render_world(d, seq, P, GOLDEN, VW, VH, 0, 0, T.color, T.depth, T.hist, &at, 0.0f);
    at.sun[3] = 0.0f;
    at.mode[1] = 3;
    r = pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at));
    submit_and_wait(d, seq);
    CHECK((r & 2) == 0, "shafts with zero strength");
    // Visible in the clear golden hour, and stable under sub-pixel camera moves: the shaft view (debug 2) at 3 half pixel jitters. Each moved frame is compared
    // with the still frame shifted by the same half pixel (bilinear), so only the residual the move adds is measured, per pixel and as the mean of each 8x8
    // block (local: a crawl next to depth edges cannot hide in a frame average). The worst block (about 0.05) sits at the sun, where the radial blur's taps
    // converge and the quarter resolution mask is not blurred.
    float *v0 = malloc(n * 12), *v1 = malloc(n * 12);
    frame(d, seq, P, &T, GOLDEN, VW, VH, 0, 0, 3, 2, 0.0f, true, v0);
    double mean = 0; for (size_t i = 0; i < n; i++) mean += v0[i * 3];
    mean /= (double)n;
    float worst = 0.0f; double blockWorst = 0.0, meanD = 0.0;
    const float J[3][2] = { { 0.5f, 0.0f }, { 0.0f, 0.5f }, { -0.5f, 0.5f } };
    enum { B = 8 };
    for (int j = 0; j < 3; j++) {
        frame(d, seq, P, &T, GOLDEN, VW, VH, J[j][0] * 2.0f / VW, J[j][1] * 2.0f / VH, 3, 2, 0.0f, true, v1);
        for (int by = 1; by < VH / B - 1; by++) for (int bx = 1; bx < VW / B - 1; bx++) {
            double bs = 0.0;
            for (int y = by * B; y < by * B + B; y++) for (int x = bx * B; x < bx * B + B; x++) {
                // The content moved by +J pixels: the still frame at (x - Jx, y - Jy).
                float sx = (float)x - J[j][0], sy = (float)y - J[j][1];
                int x0 = (int)floorf(sx), y0 = (int)floorf(sy);
                float fx = sx - (float)x0, fy = sy - (float)y0;
                float r0 = v0[((size_t)y0 * VW + x0) * 3] * (1 - fx) + v0[((size_t)y0 * VW + x0 + 1) * 3] * fx;
                float r1 = v0[((size_t)(y0 + 1) * VW + x0) * 3] * (1 - fx) + v0[((size_t)(y0 + 1) * VW + x0 + 1) * 3] * fx;
                float dd = fabsf(v1[((size_t)y * VW + x) * 3] - (r0 * (1 - fy) + r1 * fy));
                worst = fmaxf(worst, dd); bs += dd; meanD += dd;
            }
            if (bs / (B * B) > blockWorst && getenv("PM_ATMOS_WHERE")) printf("    block %d,%d jitter %d: %.4f (still %.3f)\n", bx * B, by * B, j, bs / (B * B), v0[((size_t)by * B * VW + bx * B) * 3]);
            blockWorst = fmax(blockWorst, bs / (B * B));
        }
    }
    meanD /= 3.0 * (double)(VW / B - 2) * (VH / B - 2) * B * B;
    printf("  %s shafts: zero under full cloud (bit identical) and at zero strength; visibility mean %.3f; half pixel camera moves, aligned: residual %.4f max, "
           "worst 8x8 block %.4f, mean %.5f\n", d->m4 ? "Metal 4" : "Metal 3", mean, worst, blockWorst, meanD);
    CHECK(mean > 0.05, "the shaft visibility is empty");
    CHECK(worst < 0.10 && blockWorst < 0.09 && meanD < 0.0015, "shafts crawl under sub-pixel moves (%.4f max, block %.4f, mean %.5f)", worst, blockWorst, meanD);
    // The opaque depth snapshot (phase 8 water prep): identical to the main depth, nothing changes; with geometry removed from it in a band (as a glass pane
    // or water in the main depth only), the mask sees the sky there and the shafts get stronger in the band.
    {
        void *db = pm_buffer_create(d, n * 4);
        render_world(d, seq, P, GOLDEN, VW, VH, 0, 0, T.color, T.depth, T.hist, &at, 0.0f);
        pm_copy_texture_to_buffer(d, T.depth, 0, 0, 0, 0, VW, VH, db, 0, VW * 4);
        submit_and_wait(d, seq);
        void *snap = pm_retain(make_tex(d, MTLPixelFormatR32Float, VW, VH));
        float *dz = pm_buffer_contents(db);
        float *band = malloc(n * 12);
        for (int pass = 0; pass < 2; pass++) {
            if (pass == 1) for (int y = VH / 4; y < VH / 2; y++) for (int x = 0; x < VW; x++) dz[(size_t)y * VW + x] = 0.0f;
            pm_copy_buffer_to_texture(d, db, 0, VW * 4, VH, snap, 0, 0, 0, 0, VW, VH);
            submit_and_wait(d, seq);
            render_world(d, seq, P, GOLDEN, VW, VH, 0, 0, T.color, T.depth, T.hist, &at, 0.0f);
            at.mode[1] = 3; at.mode[2] = 2;
            void *oldS = d->shWaterSnapD; NSUInteger oldW = d->shWaterW, oldH = d->shWaterH;
            d->shWaterSnapD = snap; d->shWaterW = VW; d->shWaterH = VH; d->shAtSnapFresh = 1;
            CHECK(pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at)) & 2, "shafts with the snapshot");
            readback16(d, seq, T.color, VW, VH, band);
            d->shWaterSnapD = oldS; d->shWaterW = oldW; d->shWaterH = oldH;
            if (pass == 0) CHECK(memcmp(band, v0, n * 12) == 0, "an opaque snapshot equal to the depth changed the shafts");
        }
        double inB = 0, inA = 0;
        for (int y = VH / 4; y < VH / 2; y++) for (int x = 0; x < VW; x++) { inB += v0[((size_t)y * VW + x) * 3]; inA += band[((size_t)y * VW + x) * 3]; }
        printf("  %s shafts with the opaque snapshot: identical when it equals the depth; band without opaque geometry %.3f -> %.3f\n", d->m4 ? "Metal 4" : "Metal 3",
               inB / (VW * VH / 4), inA / (VW * VH / 4));
        CHECK(inA > inB * 1.2, "the snapshot's sky did not reach the shaft mask");
        free(band); pm_release(db); pm_release(snap);
    }
    free(a); free(b); free(v0); free(v1);
    free_targets(d, &T);
}

// ---- 4a: the look strength of shafts and bloom (phase 10): both must be visible when toggled -------------------------------------------------------------
// Golden hour with the sun behind trees and clouds (the stand-in world's trees and a cloud field): the frame with the shafts against the frame without them
// (haze and bloom on in both), and bloom on and off (haze and shafts on). Luminance of the 8-bit graded result, relative; the owner could barely see the difference
// in game. Checks: shafts change the mean of the frame by SHAFT_MIN or more and a good share of its pixels by 3 % or more, but the frame stays unclipped
// (SHAFT_MAX), no pixel gets more than SHAFT_PEAK times brighter (no blown-out veil); bloom raises the sun's neighbourhood (the ring 1.5 to 6 degrees around the
// sun on the sky) by BLOOM_SUN_MIN or more while lit ordinary terrain (the ground, no emissive) changes by BLOOM_TERRAIN_MAX at most.
static float luma3(const float *c) { return 0.2126f * c[0] + 0.7152f * c[1] + 0.0722f * c[2]; }
static void test_strength(PMDevice *d, uint64_t *seq, Pipes *P, const char *dir) {
    Targets T = make_targets(d, VW, VH);
    size_t n = (size_t)VW * VH;
    float *fx[3]; for (int k = 0; k < 3; k++) fx[k] = malloc(n * 12);
    int flags[3] = { 1 | 4, 1 | 2 | 4, 1 | 2 };
    for (int k = 0; k < 3; k++) {
        int r = frame(d, seq, P, &T, GOLDEN, VW, VH, 0, 0, flags[k], 0, 0.0f, true, fx[k]);
        CHECK(r != 0, "strength frame");
    }
    // The sun position on screen: the direction of the sun through the view-projection.
    PMAtmosParams at; Scn s; PMSkyParams kk;
    simd_float4x4 vp = setup(GOLDEN, VW, VH, 0, 0, &s, &at, &kk);
    simd_float4 sc = simd_mul(vp, (simd_float4){ at.sun[0], at.sun[1], at.sun[2], 0.0f });
    float sx = (sc.x / sc.w * 0.5f + 0.5f) * VW, sy = (sc.y / sc.w * 0.5f + 0.5f) * VH;
    float pxPerDeg = VH / 2.0f / tanf(35.0f * (float)M_PI / 180.0f) * (float)M_PI / 180.0f;
    void *db = pm_buffer_create(d, n * 4);
    render_world(d, seq, P, GOLDEN, VW, VH, 0, 0, T.color, T.depth, T.hist, &at, 0.0f);
    pm_copy_texture_to_buffer(d, T.depth, 0, 0, 0, 0, VW, VH, db, 0, VW * 4);
    submit_and_wait(d, seq);
    const float *z = pm_buffer_contents(db);
    double sumS = 0, sumB = 0, sumBT = 0, sumBase = 0, ringBase = 0, ringBloom = 0, terrBase = 0;
    size_t shChanged = 0, terrN = 0, ringN = 0, blown = 0;
    for (size_t i = 0; i < n; i++) {
        double l0 = luma3(&fx[0][i * 3]), l1 = luma3(&fx[1][i * 3]), l2 = luma3(&fx[2][i * 3]);
        double r0 = l0 / (l0 + 0.05), r1 = l1 / (l1 + 0.05);
        (void)r0; (void)r1;
        sumBase += l0; sumS += l1 - l0;
        if ((l1 - l0) > 0.03 * (l0 + 0.05)) shChanged++;
        if (l1 > l0 * 1.6 + 0.05) blown++;
        double x = (double)(i % VW) - sx, y = (double)(i / VW) - sy;
        double deg = sqrt(x * x + y * y) / pxPerDeg;
        bool sky = !(z[i] > 0.0f);
        if (sky && deg > 1.5 && deg < 6.0) { ringN++; ringBase += l1; ringBloom += l1 - l2; }
        if (!sky && (i / VW) > VH * 3 / 4) { terrN++; terrBase += l1; sumBT += l1 - l2; }
        (void)sumB;
    }
    double meanS = sumS / sumBase, share = (double)shChanged / (double)n, blownShare = (double)blown / (double)n;
    double ringGain = ringBloom / fmax(ringBase, 1e-6), terrGain = sumBT / fmax(terrBase, 1e-6);
    printf("  %s strength (golden hour): shafts on vs off: mean +%.2f %%, %.1f %% of the pixels change by 3 %% or more, %.2f %% of them over 1.6x; bloom on vs off: sun ring (1.5..6 deg) %+.2f %%, ordinary terrain (lower quarter) %+.2f %% (%zu ring, %zu terrain px)\n",
           d->m4 ? "Metal 4" : "Metal 3", 100.0 * meanS, 100.0 * share, 100.0 * blownShare, 100.0 * ringGain, 100.0 * terrGain, ringN, terrN);
    if (dir && !d->m4) {
        // Three panels: no shafts and no bloom | shafts | shafts and bloom, graded, golden hour.
        float *none = malloc(n * 12);
        frame(d, seq, P, &T, GOLDEN, VW, VH, 0, 0, 1, 0, 0.0f, true, none);
        float *im[3] = { none, fx[1], fx[1] }; (void)im;
        const float *src[3] = { none, fx[2], fx[1] };
        uint8_t *pair = malloc(n * 12);
        for (int k = 0; k < 3; k++) {
            uint8_t *a8 = malloc(n * 4);
            void *up = T.color;
            upload16(d, seq, up, VW, VH, src[k]);
            resolve8(d, seq, up, T.out8, VW, VH, blocks[GOLDEN].grade, a8, 1.0f / 255.0f);
            for (int y = 0; y < VH; y++) memcpy(pair + ((size_t)y * VW * 3 + (size_t)k * VW) * 4, a8 + (size_t)y * VW * 4, (size_t)VW * 4);
            free(a8);
        }
        char path[1024];
        snprintf(path, sizeof(path), "%s/golden_strength.png", dir);
        write_png(path, pair, VW * 3, VH);
        free(pair); free(none);
    }
    CHECK((meanS > SHAFT_MIN && share > SHAFT_SHARE && meanS < SHAFT_MAX && blownShare < SHAFT_PEAK_SHARE), "shafts: mean +%.4f, changed share %.4f, over 1.6x %.4f", meanS, share, blownShare);
    CHECK((ringGain > BLOOM_SUN_MIN && fabs(terrGain) < BLOOM_TERRAIN_MAX), "bloom: sun ring %+.4f, terrain %+.4f", ringGain, terrGain);
    pm_release(db);
    for (int k = 0; k < 3; k++) free(fx[k]);
    free_targets(d, &T);
}

// ---- 4b: underwater brightness ---------------------------------------------------------------------------------------------------------------------
// The mean luminance of the seabed at mid distance (8..24 blocks) against vanilla's fogged image and against the first phase 9 look (extinction
// 0.012 x -ln(fog) + 0.004, in-scatter = the fog color): brighter than that look by 12 to 25 % (it was 25 to 35 % before
// daylight faded with depth). Also writes underwater_up_before_after.png
// (vanilla | first look | now, looking up at the surface).
static void test_underwater(PMDevice *d, uint64_t *seq, Pipes *P, const char *dir) {
    Targets T = make_targets(d, VW, VH);
    size_t n = (size_t)VW * VH;
    float *img[3]; for (int k = 0; k < 3; k++) img[k] = malloc(n * 12);
    uint8_t *png8[3]; for (int k = 0; k < 3; k++) png8[k] = malloc(n * 4);
    void *db = pm_buffer_create(d, n * 4);
    for (int up = 0; up < 2; up++) {
        g_lookUp = up;
        double lum[3] = { 0, 0, 0 }; long cnt = 0;
        PMAtmosParams at;
        for (int k = 0; k < 3; k++) {
            render_world(d, seq, P, UNDERWATER, VW, VH, 0, 0, T.color, T.depth, T.hist, &at, 0.0f);
            int r = 1;
            if (k == 1) { // the first phase 9 look
                for (int i = 0; i < 3; i++) at.dim[i] = 0.012f * -logf(fminf(fmaxf(at.hazeCol[i], 0.02f), 1.0f)) + 0.004f;
                at.dim[3] = 0.0f;
                at.dim2[3] = 0.0f; // The original reference predates underwater sunlight and caustics.
            }
            if (k > 0) r = pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at));
            CHECK(r != 0, "underwater atmosphere ran");
            readback16(d, seq, T.color, VW, VH, img[k]);
            resolve8(d, seq, T.color, T.out8, VW, VH, blocks[UNDERWATER].grade, png8[k], 1.0f / 255.0f);
            for (size_t i = 0; i < n * 3; i++) CHECK(isfinite(img[k][i]), "underwater NaN");
            if (k == 0 && !up) {
                pm_copy_texture_to_buffer(d, T.depth, 0, 0, 0, 0, VW, VH, db, 0, VW * 4);
                submit_and_wait(d, seq);
            }
        }
        if (!up) {
            const float *z = pm_buffer_contents(db);
            simd_float4x4 inv; memcpy(&inv, at.invViewProj, 64);
            for (int y = 0; y < VH; y++) for (int x = 0; x < VW; x++) {
                size_t i = (size_t)y * VW + x;
                if (!(z[i] > 0.0f)) continue;
                simd_float4 h = simd_mul(inv, (simd_float4){ (x + 0.5f) / VW * 2.0f - 1.0f, (y + 0.5f) / VH * 2.0f - 1.0f, z[i], 1.0f });
                float dist = simd_length(h.xyz / h.w);
                if (dist < 8.0f || dist > 24.0f) continue;
                for (int k = 0; k < 3; k++) lum[k] += 0.2126 * img[k][i * 3] + 0.7152 * img[k][i * 3 + 1] + 0.0722 * img[k][i * 3 + 2];
                cnt++;
            }
            CHECK(cnt > 1000, "no seabed at mid distance (%ld)", cnt);
            double g = lum[2] / lum[1];
            printf("  %s underwater mid distance (8..24 blocks, %ld px): luminance vanilla %.4f, first look %.4f, now %.4f (%+.1f %%)\n",
                   d->m4 ? "Metal 4" : "Metal 3", cnt, lum[0] / cnt, lum[1] / cnt, lum[2] / cnt, 100.0 * (g - 1.0));
            CHECK(g > 1.12 && g < 1.25, "underwater mid distance brightness %+.1f %% (wanted about +12..25 %%)", 100.0 * (g - 1.0));
        } else if (dir) {
            uint8_t *tri = malloc(n * 12);
            for (int y = 0; y < VH; y++) for (int k = 0; k < 3; k++) memcpy(tri + (size_t)y * VW * 12 + (size_t)k * VW * 4, png8[k] + (size_t)y * VW * 4, VW * 4);
            char path[1024];
            snprintf(path, sizeof(path), "%s/underwater_up_before_after.png", dir);
            write_png(path, tri, VW * 3, VH);
            free(tri);
        }
    }
    g_lookUp = 0;
    pm_release(db);
    for (int k = 0; k < 3; k++) { free(img[k]); free(png8[k]); }
    free_targets(d, &T);
}

// ---- 4c: underwater light --------------------------------------------------------------------------------------------------------------------------
// Sun shafts, caustics and the body color with the live inputs (camera position, surface height, vanilla fog color, height map). Checks: the shafts light the
// water; land over the water (height map) stops them; no sun, no light; they are fixed in the world (moving the camera by one pattern period changes nothing,
// by two blocks it does); a half pixel camera move does not shimmer. Writes underwater_light.png (5 views, day; the last one at night).
static void uw_params(PMAtmosParams *at, float camX, float camZ, float sun) {
    const float *raw = g_uwFog;
    float fb = raw[2], day = sun > 0.0f ? 1.0f : 0.30f;
    float hz[3] = { raw[0], 0.15f * raw[1] + 0.85f * fmaxf(raw[1], fb * 0.52f), 0.15f * fb + 0.85f * fb * 0.80f };
    for (int i = 0; i < 3; i++) {
        at->dim[i] = 0.0062f * -logf(hz[i]) + 0.0022f;
        at->hazeCol[i] = hz[i] * day;
        at->glow[i] = raw[i];
    }
    at->dim[3] = 0.35f;
    at->haze[0] = camX; at->haze[1] = camZ; at->haze[2] = at->haze[3] = 0.0f;
    at->dim2[0] = 62.0f - at->cam[0] + (getenv("PM_ATMOS_UW_DEEPER") ? (float)atof(getenv("PM_ATMOS_UW_DEEPER")) : 0.0f);
    at->dim2[3] = sun;
    at->origin[1] = 8.0f / 9.0f - at->dim2[0];
    at->origin[1] -= floorf(at->origin[1]); // the surface lies a ninth of a block under a whole height, like the game's
    at->cam[3] = 1.0f;
    at->mode[1] = 1.0f;
    // PM_ATMOS_UW_SUNY: the water at another time of day (the sine of the sun's elevation), as AtmosModel.waterTint.
    const char *env = getenv("PM_ATMOS_UW_SUNY");
    if (env) {
        const float night[3] = { 0.24f, 0.27f, 0.33f }, low[3] = { 2.40f, 0.94f, 0.72f }, noon[3] = { 1.0f, 1.12f, 1.03f };
        float y = (float)atof(env), k = sqrtf(fmaxf(1.0f - y * y, 0.0f));
        float l = simd_smoothstep(-0.12f, 0.06f, y) * (1.0f - simd_smoothstep(0.06f, 0.45f, y));
        for (int i = 0; i < 3; i++)
            at->hazeCol[i] = hz[i] * simd_mix(night[i], 1.0f, simd_smoothstep(-0.12f, 0.25f, y)) * simd_mix(1.0f, low[i], l)
                * simd_mix(1.0f, noon[i], simd_smoothstep(0.40f, 0.95f, y));
        at->haze[2] = l;
        at->sun[0] = k * 0.93f; at->sun[1] = y; at->sun[2] = k * 0.37f;
        at->dim2[3] = simd_smoothstep(0.0f, 0.30f, y) * (sun > 0.01f ? 1.0f : 0.0f);
    }
}
// The surface from below with "fish" in front of it: every pixel of the surface next to a fish keeps the color it has without the fish (its slope was taken across
// the edge, and vanilla's fog exchanged twice: a bright outline). The same plane at a whole height is the underside of ice: its raw fog color is exchanged.
static void test_underwater_edges(PMDevice *d, uint64_t *seq, Pipes *P) {
    const int W = 480, H = 270;
    const size_t n = (size_t)W * H;
    const simd_float3 fwd = { 0.8f, 0.6f, -0.3f };
    Targets T = make_targets(d, W, H);
    float *in = malloc(n * 12), *out[3];
    for (int k = 0; k < 3; k++) out[k] = malloc(n * 12);
    void *db = pm_buffer_create(d, n * 4);
    PMAtmosParams at; Scn s; PMSkyParams k0;
    g_uwForward = &fwd;
    simd_float4x4 vp = setup(UNDERWATER, W, H, 0, 0, &s, &at, &k0), inv = simd_inverse(vp);
    uw_params(&at, 3.0f, 5.0f, 0.0f);
    at.cam[0] = 58.0f;
    at.origin[1] = 0.0f;
    #define FISH(x, y) ((x) % 37 < 9 && (y) % 23 < 5)
    for (int k = 0; k < 3; k++) {
        float up = k == 2 ? 4.0f : 4.0f - 1.0f / 9.0f; // the height of the ceiling over the camera
        at.dim2[0] = 4.0f - 1.0f / 9.0f;
        float *z = pm_buffer_contents(db);
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            size_t i = (size_t)y * W + x;
            simd_float2 ndc = { (x + 0.5f) / W * 2.0f - 1.0f, (y + 0.5f) / H * 2.0f - 1.0f };
            simd_float4 pa = simd_mul(inv, (simd_float4){ ndc.x, ndc.y, 1, 1 }), pb = simd_mul(inv, (simd_float4){ ndc.x, ndc.y, 0.5f, 1 });
            simd_float3 dir = simd_normalize(pb.xyz / pb.w - pa.xyz / pa.w);
            bool hit = dir.y > 0.08f, fish = k == 1 && FISH(x, y);
            simd_float4 c = simd_mul(vp, simd_make_float4(dir * (fish ? 2.0f : hit ? up / dir.y : 1.0f), 1.0f));
            z[i] = fish || hit ? c.z / c.w : 0.0f;
            for (int j = 0; j < 3; j++) in[i * 3 + j] = k == 2 ? g_uwFog[j] : fish ? 0.4f : at.hazeCol[j];
        }
        pm_copy_buffer_to_texture(d, db, 0, W * 4, H, T.depth, 0, 0, 0, 0, W, H);
        upload16(d, seq, T.color, W, H, in);
        if (k == 2) { at.fog[0] = 0.0f; at.fog[1] = 0.01f; at.hazeCol[3] = 1.0f; at.dim[0] = at.dim[1] = at.dim[2] = 0.0f; }
        d->shLightFresh = 0;
        CHECK(pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at)) != 0, "underwater edges ran");
        readback16(d, seq, T.color, W, H, out[k]);
    }
    int bad = 0, edge = 0, purple = 0, ice = 0;
    const float *z = pm_buffer_contents(db);
    for (int y = 1; y < H - 1; y++) for (int x = 1; x < W - 1; x++) {
        size_t i = (size_t)y * W + x;
        if (!(z[i] > 0.0f)) continue;
        if (!FISH(x, y)) {
            edge += FISH(x + 1, y) || FISH(x - 1, y) || FISH(x, y + 1) || FISH(x, y - 1);
            float dd = 0.0f;
            for (int j = 0; j < 3; j++) dd = fmaxf(dd, fabsf(out[0][i * 3 + j] - out[1][i * 3 + j]));
            bad += dd > 4e-3f;
        }
        ice++;
        purple += out[2][i * 3 + 1] < 0.4f * out[2][i * 3 + 2]; // vanilla's green is a fifth of its blue, the water's over half
    }
    #undef FISH
    printf("  %s under water: %d surface px beside a fish, %d changed by it; underside of ice %d px, %d in vanilla's fog color\n", d->m4 ? "Metal 4" : "Metal 3", edge, bad, ice, purple);
    CHECK(edge > 500 && bad == 0, "outlines around things in front of the surface (%d of %d px)", bad, edge);
    CHECK(ice > 5000 && purple * 100 < ice, "the underside of ice keeps vanilla's fog color (%d of %d px)", purple, ice);
    g_uwForward = NULL;
    pm_release(db);
    free(in);
    for (int k = 0; k < 3; k++) free(out[k]);
    free_targets(d, &T);
}
// Walls and far ground that end at the surface, with vanilla's fog on everything solid and none on the surface (its shader exchanged it already): no pixel along the
// water line keeps the raw fog color, also with the surface found a block too low; none of the surface gets the exchange a second time.
static void test_underwater_line(PMDevice *d, uint64_t *seq) {
    const int W = 960, H = 540;
    const size_t n = (size_t)W * H;
    const simd_float3 fwd = { 1.0f, 0.02f, -0.3f };
    const float up = 4.0f - 1.0f / 9.0f;
    Targets T = make_targets(d, W, H);
    float *in = malloc(n * 12), *out = malloc(n * 12);
    uint8_t *kind = malloc(n);
    void *db = pm_buffer_create(d, n * 4), *sb = pm_buffer_create(d, n * 4);
    PMAtmosParams at; Scn s; PMSkyParams k0;
    g_uwForward = &fwd;
    simd_float4x4 vp = setup(UNDERWATER, W, H, 0, 0, &s, &at, &k0), inv = simd_inverse(vp);
    uw_params(&at, 3.0f, 5.0f, 0.0f);
    at.cam[0] = 58.0f; at.origin[1] = 0.0f;
    at.fog[0] = 0.0f; at.fog[1] = 0.01f; at.hazeCol[3] = 1.0f; at.dim[0] = at.dim[1] = at.dim[2] = 0.0f;
    CHECK(ensure_water_targets(d, W, H, false), "water targets");
    float *z = pm_buffer_contents(db), *zo = pm_buffer_contents(sb);
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        size_t i = (size_t)y * W + x;
        simd_float2 ndc = { (x + 0.5f) / W * 2.0f - 1.0f, (y + 0.5f) / H * 2.0f - 1.0f };
        simd_float4 pa = simd_mul(inv, (simd_float4){ ndc.x, ndc.y, 1, 1 }), pb = simd_mul(inv, (simd_float4){ ndc.x, ndc.y, 0.5f, 1 });
        simd_float3 dir = simd_normalize(pb.xyz / pb.w - pa.xyz / pa.w);
        // Steps of wall, 12 to 90 blocks away, up to the surface.
        float wall = (12.0f + 6.0f * floorf((float)x / W * 14.0f)) / dir.x;
        bool water = dir.y > 0.0f && up / dir.y < wall;
        simd_float4 cw = simd_mul(vp, simd_make_float4(dir * wall, 1.0f)), cs = simd_mul(vp, simd_make_float4(dir * (water ? up / dir.y : wall), 1.0f));
        zo[i] = cw.z / cw.w;
        z[i] = water ? cs.z / cs.w : zo[i];
        kind[i] = water;
        for (int j = 0; j < 3; j++) in[i * 3 + j] = water ? at.hazeCol[j] : g_uwFog[j];
    }
    int raw[2] = { 0 }, twice = 0, line = 0;
    for (int k = 0; k < 2; k++) {
        at.dim2[0] = up - (float)k;
        pm_copy_buffer_to_texture(d, db, 0, W * 4, H, T.depth, 0, 0, 0, 0, W, H);
        pm_copy_buffer_to_texture(d, sb, 0, W * 4, H, d->shWaterSnapD, 0, 0, 0, 0, W, H);
        upload16(d, seq, T.color, W, H, in);
        d->shLightFresh = 0; d->shAtSnapFresh = 1;
        CHECK(pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at)) != 0, "water line ran");
        readback16(d, seq, T.color, W, H, out);
        for (size_t i = 0; i < n; i++) {
            if (!kind[i]) raw[k] += out[i * 3 + 1] < 0.4f * out[i * 3 + 2];
            else if (k == 0) twice += fabsf(out[i * 3 + 1] - at.hazeCol[1]) > 0.02f;
            if (k == 0 && i >= (size_t)W && kind[i] != kind[i - W]) line++;
        }
    }
    printf("  %s water line: %d px of edge, %d of the walls in vanilla's fog color (%d with the surface a block low), %d of the surface exchanged twice\n",
           d->m4 ? "Metal 4" : "Metal 3", line, raw[0], raw[1], twice);
    if (!getenv("PM_ATMOS_LINE_REPORT")) CHECK(line > 500 && raw[0] == 0 && raw[1] == 0 && twice * 50 < line, "dashes along the water line");
    // Two vertical panels with identical depth and color. The left one
    // appeared in the water pass, the right one was already opaque.
    // With extinction disabled, shafts add at most as much to a bright
    // panel as to a dark one. Only the opaque panel can amplify contrast.
    __fp16 *openRoof = malloc(256 * 256 * 2 * sizeof(*openRoof));
    for (int i = 0; i < 256 * 256 * 2; i++) openRoof[i] = -2048;
    CHECK(pm_shaders_underwater(d, openRoof, 1, 3, 5, 0, 0, 62), "open lake");
    free(openRoof);
    uw_params(&at, 3, 5, 1);
    at.dim[0] = at.dim[1] = at.dim[2] = 0;
    at.fog[0] = at.fog[2] = 100;
    at.fog[1] = at.fog[3] = 200;
    for (size_t i = 0; i < n; i++) {
        z[i] = zo[i];
        if (i % W < W/2) zo[i] = 0;
    }
    PMWaterParams saved = d->shWater;
    d->shWater.amb[3] = -1;
    d->shWater.blk[3] = 1;
    // A sheet transmits the sky nearly straight. Translating along that
    // sun ray must preserve every wave, even across a block boundary.
    PMAtmosParams probe = at;
    probe.sun[0] = 0.8f; probe.sun[1] = 0.6f; probe.sun[2] = 0;
    probe.haze[3] = 1.0f / probe.sun[1];
    probe.cam[0] = 71.95f; probe.dim2[0] = -9.0f;
    float start[14][2], end[14][2];
    uw_phases(&probe, start);
    probe.cam[0] += 0.15f; probe.dim2[0] -= 0.15f; probe.haze[0] += 0.20f;
    uw_phases(&probe, end);
    float drift = 0;
    for (int j = 0; j < 14; j++)
        drift = fmaxf(drift, hypotf(start[j][0]-end[j][0], start[j][1]-end[j][1]));
    printf("  Wall sun phase drift %.7f\n", drift);
    CHECK(drift < 0.0001f, "wall beams diverge from transmitted sun");
    float *dark = malloc(n * 3 * sizeof(float));
    for (int above = 0; above <= 6; above++) {
        // Both panels face -X. Illuminate them first, then reverse the sun.
        at.sun[0] = above == 2 ? 0.8f : -0.8f;
        at.sun[1] = 0.6f; at.sun[2] = 0;
        if (above >= 3) { at.sun[0] = 0; at.sun[1] = 1; }
        if (above >= 4) {
            // A bank four blocks below the eye in a tall sheet. Vanilla sky light has run out.
            at.cam[3] = 0;
            __fp16 *map = malloc(256 * 256 * 2 * sizeof(*map));
            for (int i = 0; i < 256 * 256 * 2; i++) map[i] = above == 5 ? 90 : above == 6 ? 56 : 70;
            CHECK(pm_shaders_underwater(d, map, 1, 3, 5, 0, 0, 62), "sheet floor map");
            free(map);
            for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
                simd_float4 pt = simd_mul(inv, (simd_float4){(x+0.5f)*2/W-1, (y+0.5f)*2/H-1, 0.5f, 1});
                simd_float3 ray = simd_normalize(pt.xyz / pt.w);
                float depth = 0;
                if (ray.y < -0.1f) {
                    simd_float4 clip = simd_mul(vp, simd_make_float4(ray * (-4 / ray.y), 1));
                    depth = clip.z / clip.w;
                }
                z[y*W+x] = zo[y*W+x] = depth;
            }
        }
        if (above) { at.dim2[0] = -12.0f; at.cam[0] = 74.0f; at.haze[3] = 1.0f / fmaxf(at.sun[1], 0.15f); }
        if (above == 6) { at.dim2[0] = 2; at.cam[0] = 60; at.haze[3] = 0; }
        for (int k = 0; k < 2; k++) {
            for (size_t i = 0; i < 3*n; i++) in[i] = k ? 0.75f : 0.25f;
            pm_copy_buffer_to_texture(d, db, 0, W * 4, H, T.depth, 0, 0, 0, 0, W, H);
            pm_copy_buffer_to_texture(d, sb, 0, W * 4, H, d->shWaterSnapD, 0, 0, 0, 0, W, H);
            upload16(d, seq, T.color, W, H, in);
            d->shLightFresh = 0; d->shAtSnapFresh = 1;
            CHECK(pm_shaders_atmos(d, T.color, T.depth, &at, sizeof(at)), "wall lighting");
            readback16(d, seq, T.color, W, H, k ? out : dark);
        }
        int gain[2] = {0};
        for (size_t i = 0; i < n; i++) if (out[3*i+1] - dark[3*i+1] > 0.57f) gain[i % W >= W/2]++;
        if (above < 4) printf("  Caustic gain on water %d, on stone %d\n", gain[0], gain[1]);
        if (above >= 4) {
            printf("  Floor case %d, caustic gain %d\n", above, gain[0]+gain[1]);
            CHECK(above != 5 ? gain[0]+gain[1] > 1000 : gain[0]+gain[1] == 0, "sheet floor exposure");
            continue;
        }
        if (above == 2) {
            CHECK(!gain[0] && !gain[1], "backlit wall receives direct caustics");
            continue;
        }
        CHECK(!gain[0] && gain[1] > 1000, "wall receives caustics or stone lost them");
        if (above == 1) {
            int elevated = 0;
            for (int y = H/2-24; y < H/2+24; y++) for (int x = W/2; x < W; x++) {
                int i = 3*(y*W+x)+1;
                if (out[i] - dark[i] > 0.57f) elevated++;
            }
            printf("  Caustic gain on elevated stone %d\n", elevated);
            CHECK(elevated > 100, "no caustics on the submerged bank above the lake");
            // At the horizon the two adjacent rays hit the same sheet.
            // Neither ray should lose its entire shaft integral.
            int row = 0;
            float best = 1;
            for (int y = 1; y < H; y++) {
                simd_float4 pt = simd_mul(inv, (simd_float4){0, (float)y/H*2-1, 0.5f, 1});
                float dy = fabsf(simd_normalize(pt.xyz / pt.w).y - 0.001f);
                if (dy < best) { row = y; best = dy; }
            }
            double jump = 0;
            for (int x = 0; x < W/2; x++) {
                int i = 3*(row*W+x)+1;
                jump += fabsf(dark[i] - dark[i-3*W]);
            }
            printf("  Wall horizon mean jump %.6f\n", jump/(W/2));
            CHECK(jump/(W/2) < 0.005, "shaft cutoff at eye height");
        }
    }
    // Cross the adjacent lake height without leaving the vertical column.
    // The top half looks into open water and the bottom half at a fixed floor.
    float basin = 63.0f - 1.0f/9.0f;
    __fp16 *floorMap = malloc(256*256*2*sizeof(*floorMap));
    for (int i = 0; i < 256*256*2; i++) floorMap[i] = 58;
    CHECK(pm_shaders_underwater(d, floorMap, 1, 3, 5, 0, 0, basin), "crossing map");
    free(floorMap);
    at.sun[0] = 0.8f; at.sun[1] = 0.6f; at.sun[2] = 0;
    at.cam[3] = 1;
    d->shWater.amb[3] = -2;
    for (int k = 0; k < 3; k++) {
        float eye = basin + (k == 1 ? 0.001f : -0.001f);
        at.cam[0] = eye; at.dim2[0] = basin - eye;
        at.haze[3] = 1.0f / at.sun[1];
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            size_t i = y*W+x;
            simd_float4 pt = simd_mul(inv, (simd_float4){(x+0.5f)*2/W-1, (y+0.5f)*2/H-1, 0.5f, 1});
            simd_float3 ray = simd_normalize(pt.xyz / pt.w);
            float depth = 0;
            if (ray.y < -0.1f) {
                simd_float4 clip = simd_mul(vp, simd_make_float4(ray * ((58-eye)/ray.y), 1));
                depth = clip.z / clip.w;
            }
            z[i] = zo[i] = depth;
            for (int j = 0; j < 3; j++) in[3*i+j] = 0.4f;
        }
        pm_copy_buffer_to_texture(d, db, 0, W*4, H, T.depth, 0, 0, 0, 0, W, H);
        pm_copy_buffer_to_texture(d, sb, 0, W*4, H, d->shWaterSnapD, 0, 0, 0, 0, W, H);
        upload16(d, seq, T.color, W, H, in);
        d->shLightFresh = 0; d->shAtSnapFresh = 1;
        CHECK(pm_shaders_atmos(d, T.color, T.depth, &at, sizeof(at)), "sheet crossing");
        readback16(d, seq, T.color, W, H, k == 1 ? out : dark);
        if (k) {
            double diff[2] = {0}; int count[2] = {0};
            for (size_t i = 0; i < n; i++) {
                int floorHit = z[i] > 0;
                diff[floorHit] += fabsf(out[3*i+1] - dark[3*i+1]);
                count[floorHit]++;
            }
            printf("  Basin crossing %d: shafts %.6f floor %.6f\n", k, diff[0]/count[0], diff[1]/count[1]);
            CHECK(diff[0]/count[0] < 0.002 && diff[1]/count[1] < 0.005, "sheet lighting popped");
        }
    }
    free(dark);
    d->shWater = saved;
    g_uwForward = NULL;
    pm_release(db); pm_release(sb);
    free(in); free(out); free(kind);
    free_targets(d, &T);
}
static void take_totals(PMDevice *d, char *buf, double *bloom, double *shafts, double *haze);
static void test_underwater_light(PMDevice *d, uint64_t *seq, Pipes *P, const char *dir) {
    enum { VIEWS = 6 };
    const simd_float3 fwd[VIEWS] = { { 1.0f, -0.10f, -0.3f }, { 0.3f, 0.75f, -0.6f }, { 1.0f, 0.25f, 0.4f }, { 0.5f, -0.9f, 0.2f }, { 1.0f, -0.05f, -0.55f }, { 1.0f, 0.05f, -0.3f } };
    const int W = VW, H = VH;
    const size_t n = (size_t)W * H;
    Targets T = make_targets(d, W, H);
    float *a = malloc(n * 12), *b = malloc(n * 12);
    uint8_t *sheet = malloc(n * 4 * VIEWS), *one = malloc(n * 4);
    __fp16 *roof = malloc(256 * 256 * 4);
    PMAtmosParams at;
    double sum[5] = { 0 };
    for (int v = 0; v < VIEWS; v++) {
        g_uwForward = &fwd[v];
        g_uwWall = v == VIEWS - 2;
        render_world(d, seq, P, UNDERWATER, W, H, 0, 0, T.color, T.depth, T.hist, &at, 0.0f);
        g_uwWall = 0;
        uw_params(&at, 3.0f, 5.0f, v == VIEWS - 1 ? 0.0f : 1.0f);
        if (v == VIEWS - 1) { at.sun[1] = -fabsf(at.sun[1]); }
        CHECK(pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at)) != 0, "underwater light ran");
        readback16(d, seq, T.color, W, H, a);
        for (size_t i = 0; i < n * 3; i++) CHECK(isfinite(a[i]) && a[i] >= 0, "underwater light is finite");
        resolve8(d, seq, T.color, T.out8, W, H, blocks[UNDERWATER].grade, sheet + n * 4 * v, 1.0f / 255.0f);
    }
    g_uwForward = &fwd[2];
    const simd_float3 down = { 0.75f, -0.62f, 0.25f };
    for (int k = 0; k < 8; k++) {
        // 0 reference, 1 land over the water everywhere, 2 no sun, 3 one period away, 4 two blocks away, 5 half a pixel to the side
        // 6: the camera in a cave (a roof 10 blocks far around it), open water in front of it; 7: the edge of a roof on the ground, picture only
        if (k == 7) g_uwForward = &down;
        for (int i = 0; i < 256 * 256; i++) {
            int x = (i & 255) - 3, z = (i >> 8) - 5;
            roof[i * 2] = roof[i * 2 + 1] = (__fp16)(k == 1 || (k == 6 && abs(x) < 10 && abs(z) < 10) || (k == 7 && x + (z & ~3) / 2 < 6) ? 80.0f : -2048.0f);
        }
        CHECK(pm_shaders_underwater(d, roof, 1, 3, 5, 0.0f, 0.0f, 62.0f) != 0, "roof map stored");
        render_world(d, seq, P, UNDERWATER, W, H, k == 5 ? 1.0f / W : 0.0f, 0, T.color, T.depth, T.hist, &at, 0.0f);
        uw_params(&at, k == 3 ? 259.0f : k == 4 ? 5.0f : 3.0f, 5.0f, k == 2 ? 1e-6f : 1.0f);
        CHECK(pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at)) != 0, "underwater light ran");
        readback16(d, seq, T.color, W, H, k ? b : a);
        double df = 0, l = 0;
        for (size_t i = 0; i < n * 3; i++) { l += (k ? b : a)[i]; if (k) df += fabs(a[i] - b[i]); }
        if (k == 0) sum[0] = l;
        if (k == 1) sum[1] = l;
        if (k == 2) sum[2] = l;
        if (k == 6 && dir) {
            char path[1024];
            resolve8(d, seq, T.color, T.out8, W, H, blocks[UNDERWATER].grade, one, 1.0f / 255.0f);
            snprintf(path, sizeof(path), "%s/underwater_cave.png", dir);
            write_png(path, one, W, H);
        }
        if (k == 6) {
            sum[4] = l;
            CHECK(l > sum[2] * 1.01 && l < sum[0], "light in front of a cave stays, none inside it (%.4f of %.4f)", l / sum[2], sum[0] / sum[2]);
        }
        if (k == 3) CHECK(df / sum[0] < 0.004, "the pattern repeats after 256 blocks (%.4f)", df / sum[0]);
        if (k == 4 && at.dim2[3] > 0.0f) CHECK(df / sum[0] > 0.004, "the shafts stay in the world when the camera moves (%.4f)", df / sum[0]);
        if (k == 5) { sum[3] = df / sum[0]; CHECK(sum[3] < 0.02, "shimmer under a half pixel move (%.4f)", sum[3]); }
    }
    printf("  %s underwater light: sun %+.1f %%, under land %+.1f %%, half pixel move %.4f, from a cave %+.1f %%\n", d->m4 ? "Metal 4" : "Metal 3",
           100.0 * (sum[0] / sum[2] - 1.0), 100.0 * (sum[1] / sum[2] - 1.0), sum[3], 100.0 * (sum[4] / sum[2] - 1.0));
    if (!getenv("PM_ATMOS_UW_SUNY")) CHECK(sum[0] > sum[2] * 1.03 && fabs(sum[1] / sum[2] - 1.0) < 0.01, "shafts light open water and stop under land");
    if (dir) {
        char path[1024];
        snprintf(path, sizeof(path), "%s/underwater_light.png", dir);
        write_png(path, sheet, W, H * VIEWS);
        // The target still holds the shade edge on the ground.
        resolve8(d, seq, T.color, T.out8, W, H, blocks[UNDERWATER].grade, one, 1.0f / 255.0f);
        snprintf(path, sizeof(path), "%s/underwater_shade.png", dir);
        write_png(path, one, W, H);
    }
    if (pm_pass_timing_enable(d)) {
        enum { BW = 2940, BH = 1846 };
        Targets B = make_targets(d, BW, BH);
        char *buf = calloc(1, 1 << 16);
        pm_pass_timing_reset(d);
        for (int i = 0; i < 12; i++) {
            render_world(d, seq, P, UNDERWATER, BW, BH, 0, 0, B.color, B.depth, B.hist, &at, 0.0f);
            uw_params(&at, 3.0f, 5.0f, 1.0f);
            pm_shaders_atmos(d, B.color, B.depth, &at, (int)sizeof(at));
            submit_and_wait(d, seq);
        }
        double bl, sh, hz;
        take_totals(d, buf, &bl, &sh, &hz);
        printf("  %s underwater light at %dx%d: haze pass %.3f ms\n", d->m4 ? "Metal 4" : "Metal 3", BW, BH, hz);
        free(buf);
        free_targets(d, &B);
    }
    // A narrow room: two blocks in front of its walls the water is open, right in front of them it is not. The pattern leaves the walls.
    g_uwForward = &fwd[VIEWS - 2];
    g_uwWall = 1;
    double wall[3] = { 0 };
    for (int k = 0; k < 3; k++) { // 0 open, 1 only the roof itself says closed, 2 no light at all
        for (int i = 0; i < 256 * 256; i++) { roof[i * 2] = k == 2 ? 80.0f : -2048.0f; roof[i * 2 + 1] = k ? 80.0f : -2048.0f; }
        CHECK(pm_shaders_underwater(d, roof, 1, 3, 5, 0.0f, 0.0f, 62.0f) != 0, "roof map stored");
        render_world(d, seq, P, UNDERWATER, W, H, 0, 0, T.color, T.depth, T.hist, &at, 0.0f);
        uw_params(&at, 3.0f, 5.0f, 1.0f);
        CHECK(pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at)) != 0, "underwater light ran");
        readback16(d, seq, T.color, W, H, k ? b : a);
        if (k) for (size_t i = 0; i < n * 3; i++) wall[k] += fabs(a[i] - b[i]);
    }
    g_uwWall = 0;
    printf("  %s walls of a narrow room: %.1f %% of the light in view gone\n", d->m4 ? "Metal 4" : "Metal 3", 100.0 * wall[1] / wall[2]);
    CHECK(wall[1] > 0.01 * wall[2] && wall[1] < 0.9 * wall[2], "no pattern on the walls of a narrow room, the rest keeps its light");
    g_uwForward = NULL;
    pm_shaders_underwater(d, NULL, 0, 0, 0, 0, 0, 0);
    // Water Effects off: no sun, and vanilla's surface takes the color of the water (green to blue ratio).
    g_uwForward = &fwd[1];
    double gb[2] = { 0 };
    uint8_t *pair = malloc(n * 8);
    for (int k = 0; k < 2; k++) {
        render_world(d, seq, P, UNDERWATER, W, H, 0, 0, T.color, T.depth, T.hist, &at, 0.0f);
        uw_params(&at, 3.0f, 5.0f, 1.0f);
        at.dim2[1] = (float)k; at.dim2[3] = 0.0f;
        CHECK(pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at)) != 0, "plain water ran");
        readback16(d, seq, T.color, W, H, a);
        double g = 0, bl = 0;
        for (size_t i = 0; i < n; i++) { g += a[i * 3 + 1]; bl += a[i * 3 + 2]; }
        gb[k] = g / bl;
        resolve8(d, seq, T.color, T.out8, W, H, blocks[UNDERWATER].grade, pair + n * 4 * k, 1.0f / 255.0f);
    }
    double want = at.hazeCol[1] / at.hazeCol[2];
    printf("  %s vanilla surface, green to blue: %.3f, fitted %.3f, the water %.3f\n", d->m4 ? "Metal 4" : "Metal 3", gb[0], gb[1], want);
    CHECK(fabs(gb[1] - want) < 0.5 * fabs(gb[0] - want), "the vanilla surface fits the water");
    if (dir) {
        char path[1024];
        snprintf(path, sizeof(path), "%s/underwater_plain.png", dir);
        write_png(path, pair, W, H * 2);
    }
    g_uwForward = NULL;
    free(pair);
    free(roof);
    free(a); free(b); free(sheet); free(one);
    free_targets(d, &T);
}

// ---- 5: underwater and back: no state --------------------------------------------------------------------------------------------------------------
static void test_switch(PMDevice *d, uint64_t *seq, Pipes *P) {
    Targets T = make_targets(d, VW, VH);
    size_t n = (size_t)VW * VH;
    float *o1 = malloc(n * 12), *u1 = malloc(n * 12), *o2 = malloc(n * 12), *u2 = malloc(n * 12);
    frame(d, seq, P, &T, NOON, VW, VH, 0, 0, -1, 0, 0.0f, true, o1);
    frame(d, seq, P, &T, UNDERWATER, VW, VH, 0, 0, -1, 0, 0.0f, true, u1);
    frame(d, seq, P, &T, NOON, VW, VH, 0, 0, -1, 0, 0.0f, true, o2);
    frame(d, seq, P, &T, UNDERWATER, VW, VH, 0, 0, -1, 0, 0.0f, true, u2);
    CHECK(memcmp(o1, o2, n * 12) == 0 && memcmp(u1, u2, n * 12) == 0, "switching underwater and back changed the images");
    // The End and the Nether run without a sun (no shafts) and stay finite with a degenerate sun direction.
    PMAtmosParams at;
    for (int sc = NETHER; sc <= END; sc++) {
        render_world(d, seq, P, sc, VW, VH, 0, 0, T.color, T.depth, T.hist, &at, 0.0f);
        at.sun[0] = at.sun[1] = at.sun[2] = 0.0f;
        at.mode[1] = 15;
        int r = pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at));
        readback16(d, seq, T.color, VW, VH, o1);
        CHECK(r != 0 && (r & 2) == 0, "%s: no shafts", SCENES[sc]);
        for (size_t i = 0; i < n * 3; i++) CHECK(isfinite(o1[i]), "%s: non-finite with no sun", SCENES[sc]);
    }
    printf("  %s underwater / overworld switching: identical to fresh runs; Nether and End finite with no sun, no shafts\n", d->m4 ? "Metal 4" : "Metal 3");
    free(o1); free(u1); free(o2); free(u2);
    free_targets(d, &T);
}

// ---- 6: cost --------------------------------------------------------------------------------------------------------------------------------------------
static int cmpd(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }

static void take_totals(PMDevice *d, char *buf, double *bloom, double *shafts, double *haze) {
    usleep(3000);
    memset(buf, 0, 1 << 16);
    pm_take_pass_timing(d, buf, 1 << 16);
    *bloom = *shafts = *haze = 0.0;
    char *save = NULL;
    for (char *line = strtok_r(buf, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        char nm[96]; unsigned long long cnt, vns, fns, sns;
        if (sscanf(line, "%95[^\t]\t%llu\t%llu\t%llu\t%llu", nm, &cnt, &vns, &fns, &sns) != 5) continue;
        if (getenv("PM_ATMOS_RAW") && strstr(nm, "Pure Metal")) printf("    raw %s %llu %llu %llu %llu\n", nm, cnt, vns, fns, sns);
        if (strcmp(nm, "Pure Metal bloom") == 0) *bloom += (double)sns / 1e6;
        if (strcmp(nm, "Pure Metal shafts") == 0) *shafts += (double)sns / 1e6;
        if (strcmp(nm, "Pure Metal haze") == 0) *haze += (double)sns / 1e6;
    }
}

static void bench(PMDevice *d, uint64_t *seq, Pipes *P) {
    enum { BW = 2940, BH = 1846, N = 21 };
    if (!pm_pass_timing_enable(d)) { printf("  %s GPU pass counters unavailable\n", d->m4 ? "Metal 4" : "Metal 3"); return; }
    Targets T = make_targets(d, BW, BH);
    char *buf = calloc(1, 1 << 16);
    // PM_ATMOS_SNAP=1: with the opaque depth snapshot of the water path bound (the shaft mask reads it).
    void *snap = getenv("PM_ATMOS_SNAP") ? pm_retain(make_tex(d, MTLPixelFormatR32Float, BW, BH)) : NULL;
    // Configurations: 0 haze only (the composite alone), 1 haze + shafts, 2 haze + shafts + bloom (Medium and High run the same passes).
    const int flags[3] = { 1, 3, 7 };
    const char *names[3] = { "haze", "haze + shafts", "haze + shafts + bloom" };
    for (int scene = GOLDEN; scene <= NIGHT; scene += NIGHT - GOLDEN) {
        double comp[3][N], sh[N], bl[N];
        int nc[3] = { 0, 0, 0 }, ns = 0, nb = 0;
        PMAtmosParams at;
        bool snapDone = false;
        for (int i = -3; i < N; i++) {
            for (int c0 = 0; c0 < 3; c0++) {
                int c = (i & 1) ? 2 - c0 : c0;
                render_world(d, seq, P, scene, BW, BH, 0, 0, T.color, T.depth, T.hist, &at, 0.0f);
                submit_and_wait(d, seq);
                pm_pass_timing_reset(d);
                double b0, s0, h0;
                take_totals(d, buf, &b0, &s0, &h0);
                at.mode[1] = (float)flags[c];
                if (snap) {
                    if (!snapDone) {
                        void *db = pm_buffer_create(d, (size_t)BW * BH * 4);
                        pm_copy_texture_to_buffer(d, T.depth, 0, 0, 0, 0, BW, BH, db, 0, BW * 4);
                        pm_copy_buffer_to_texture(d, db, 0, BW * 4, BH, snap, 0, 0, 0, 0, BW, BH);
                        submit_and_wait(d, seq);
                        pm_release(db);
                        snapDone = true;
                    }
                    d->shWaterSnapD = snap; d->shWaterW = BW; d->shWaterH = BH; d->shAtSnapFresh = 1;
                }
                int r = pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at));
                if (snap) { d->shWaterSnapD = NULL; d->shWaterW = d->shWaterH = 0; }
                CHECK(r != 0, "bench atmosphere ran");
                submit_and_wait(d, seq);
                double b, s, h;
                take_totals(d, buf, &b, &s, &h);
                if (i < 0 || h <= 0) continue;
                comp[c][nc[c]++] = h;
                if (c == 2) { bl[nb++] = b; if (r & 2) sh[ns++] = s; }
            }
        }
        for (int c = 0; c < 3; c++) qsort(comp[c], nc[c], sizeof(double), cmpd);
        qsort(bl, nb, sizeof(double), cmpd);
        if (ns) qsort(sh, ns, sizeof(double), cmpd);
        CHECK(nc[0] > N / 2 && nb > N / 2, "timings missing");
        double total = comp[2][nc[2] / 2] + bl[nb / 2] + (ns ? sh[ns / 2] : 0.0);
        printf("  %s %dx%d %s: composite (\"haze\") %s %.3f ms, %s %.3f ms, %s %.3f ms; bloom chain %.3f ms (p10 %.3f p90 %.3f); shafts mask + blur %.3f ms; total %.3f ms\n",
               d->m4 ? "Metal 4" : "Metal 3", BW, BH, scene == GOLDEN ? "golden hour (trees, clouds, half sky)" : "night (lava, torches)", names[0], comp[0][nc[0] / 2],
               names[1], comp[1][nc[1] / 2], names[2], comp[2][nc[2] / 2], bl[nb / 2], bl[nb / 10], bl[nb * 9 / 10], ns ? sh[ns / 2] : 0.0, total);
    }
    free(buf);
    if (snap) pm_release(snap);
    free_targets(d, &T);
}

// A thin gap of sky near the sun: the rays must match a brute force average along the way to the sun, with one smooth streak. Gaps between the taps drew
// each outline again and again as evenly spaced lines. PM_ATMOS_LINES_ONLY=1 runs only this.
static void test_shaft_lines(PMDevice *d, uint64_t *seq, Pipes *P) {
    size_t n = (size_t)VW * VH;
    Targets T = make_targets(d, VW, VH);
    PMAtmosParams at;
    void *db = pm_buffer_create(d, n * 4), *snap = pm_retain(make_tex(d, MTLPixelFormatR32Float, VW, VH));
    float *dz = pm_buffer_contents(db), *img = malloc(n * 12);
    for (int taps = 8; taps <= 12; taps += 4) {
        render_world(d, seq, P, GOLDEN, VW, VH, 0, 0, T.color, T.depth, T.hist, &at, 0.0f);
        const float *m = at.viewProj;
        float cw = m[3] * at.sun[0] + m[7] * at.sun[1] + m[11] * at.sun[2];
        float su = (m[0] * at.sun[0] + m[4] * at.sun[1] + m[8] * at.sun[2]) / cw * 0.5f + 0.5f, sv = (m[1] * at.sun[0] + m[5] * at.sun[1] + m[9] * at.sun[2]) / cw * 0.5f + 0.5f;
        CHECK(cw > 0.0f && su > 0.0f && su < 1.0f && sv > 0.0f && sv < 1.0f, "the sun is off the screen");
        for (int y = 0; y < VH; y++) for (int x = 0; x < VW; x++) {
            float dx = x - su * VW, dy = y - sv * VH, r = sqrtf(dx * dx + dy * dy);
            dz[(size_t)y * VW + x] = r > 60.0f && r < 72.0f ? 0.0f : 0.01f; // a thin ring of sky: every ray to the sun crosses it once
        }
        pm_copy_buffer_to_texture(d, db, 0, VW * 4, VH, snap, 0, 0, 0, 0, VW, VH);
        submit_and_wait(d, seq);
        render_world(d, seq, P, GOLDEN, VW, VH, 0, 0, T.color, T.depth, T.hist, &at, 0.0f);
        at.mode[1] = 3; at.mode[2] = 2; at.dim2[2] = (float)taps;
        void *oldS = d->shWaterSnapD; NSUInteger oldW = d->shWaterW, oldH = d->shWaterH;
        d->shWaterSnapD = snap; d->shWaterW = VW; d->shWaterH = VH; d->shAtSnapFresh = 1; d->shCloudFresh = 0;
        CHECK(pm_shaders_atmos(d, T.color, T.depth, &at, (int)sizeof(at)) & 2, "shaft lines: no shafts");
        readback16(d, seq, T.color, VW, VH, img);
        d->shWaterSnapD = oldS; d->shWaterW = oldW; d->shWaterH = oldH;
        // Along 64 rays away from the sun: the shaft value against the brute force average, and how often it turns around (a single streak turns at most twice).
        double worst = 0.0, sum = 0.0; long cnt = 0; int turnsWorst = 0;
        for (int a = 0; a < 64; a++) {
            float ca = cosf(a * 0.0981748f), sa = sinf(a * 0.0981748f), prev = -1.0f, ext = 0.0f;
            int dir = 0, turns = 0;
            for (float r = 90.0f; r < 900.0f; r += 4.0f) {
                int x = (int)(su * VW + ca * r), y = (int)(sv * VH + sa * r);
                if (x < 8 || y < 8 || x >= VW - 8 || y >= VH - 8) break;
                float v = img[((size_t)y * VW + x) * 3];
                double acc = 0.0, ws = 0.0;
                for (int j = 0; j < 4000; j++) {
                    double t = 0.92 * (j + 0.5) / 4000.0, w = exp2(-at.sunCol[3] * t), q = r * (1.0 - t);
                    acc += w * (q > 60.0 && q < 72.0 ? 1.0 : 0.0); ws += w;
                }
                double want = fmin(fmax((acc / ws - 0.02) / 0.48, 0.0), 1.0); // the composite's own curve
                want = want * want * (3.0 - 2.0 * want);
                double e = fabs(v - want);
                if (e > worst) worst = e;
                if (getenv("PM_ATMOS_WHERE") && a % 16 == 0) printf("    angle %d r %.0f: %.3f (want %.3f)\n", a, r, v, want);
                sum += e; cnt++;
                if (prev < 0.0f) ext = v;
                else if (fabsf(v - ext) > 0.004f) { int s = v > ext ? 1 : -1; if (dir && s != dir) turns++; dir = s; ext = v; }
                else if ((dir > 0 && v > ext) || (dir < 0 && v < ext)) ext = v;
                prev = v;
            }
            if (turns > turnsWorst) turnsWorst = turns;
        }
        printf("  %s shaft lines, %d taps: against the brute force average %.4f mean, %.4f max; the streak turns around %d times at most\n", d->m4 ? "Metal 4" : "Metal 3", taps,
               sum / cnt, worst, turnsWorst);
        CHECK(turnsWorst <= 2 && sum / cnt < 0.02 && worst < 0.06, "shaft lines: %d turns, %.4f mean, %.4f max", turnsWorst, sum / cnt, worst);
    }
    free(img); pm_release(db); pm_release(snap);
    free_targets(d, &T);
}

int main(void) {
    @autoreleasepool {
        const char *dir = getenv("PM_ATMOS_DIR");
        CHECK(dir, "set PM_ATMOS_DIR (TestAtmosModel writes PM_ATMOS_DIR/blocks)");
        load_blocks(dir);
        for (int m4 = 0; m4 <= 1; m4++) {
            PMDevice *d = pm_device_create(1, m4);
            if (!d) { printf("SKIP %s (Metal unavailable)\n", m4 ? "Metal 4" : "Metal 3"); continue; }
            if (m4 && !d->m4) { printf("SKIP Metal 4 (%s)\n", d->m4Reason); pm_device_destroy(d); continue; }
            uint64_t seq = 0;
            NSError *err = nil;
            id<MTLLibrary> lib = pm_new_library(d, scene_source(), shaders_safe_options(), &err);
            CHECK(lib, "scene library: %s", err.localizedDescription.UTF8String);
            Pipes P;
            P.scene = scene_pipeline(d, lib, @"scene_fs", MTLPixelFormatRGBA16Float, true);
            P.hist = scene_pipeline(d, lib, @"cloudhist_fs", MTLPixelFormatRGBA16Float, false);
            P.ds = pm_depth_state_create(d, 1, 0, 1);
            test_underwater_edges(d, &seq, &P);
            test_underwater_line(d, &seq);
            test_underwater_light(d, &seq, &P, m4 ? NULL : dir);
            if (getenv("PM_ATMOS_UW_ONLY")) { pm_release(P.ds); pm_wait_idle(d); pm_device_destroy(d); printf("PASS underwater light\n"); continue; }
            test_shaft_lines(d, &seq, &P);
            if (getenv("PM_ATMOS_LINES_ONLY")) { pm_release(P.ds); pm_wait_idle(d); pm_device_destroy(d); continue; }
            test_looks(d, &seq, &P, m4 ? NULL : dir);
            test_haze(d, &seq, &P);
            test_bloom(d, &seq, &P);
            test_shafts(d, &seq, &P);
            test_strength(d, &seq, &P, m4 ? NULL : dir);
            test_switch(d, &seq, &P);
            test_underwater(d, &seq, &P, m4 ? NULL : dir);
            if (!getenv("PM_ATMOS_BENCH") || strcmp(getenv("PM_ATMOS_BENCH"), "0") != 0) bench(d, &seq, &P);
            pm_release(P.ds);
            pm_wait_idle(d);
            pm_device_destroy(d);
            printf("PASS shaders atmosphere (%s)\n", m4 ? "Metal 4" : "Metal 3");
        }
        (void)g_flags;
        return 0;
    }
}
