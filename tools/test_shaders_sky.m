// Offscreen regression for the Shaders phase 6 sky (folded into the P1 light pass) and the P2b grading (pm_shaders_resolve_graded), on the real entry points
// (the file includes puremetal.m), Metal 3 and Metal 4; run it with the debug layer. The sky parameter blocks come from the Java model (tools/TestSkyModel.java
// writes noon, golden, sunset, night and rain to a directory: PM_SKY_DIR). Checks:
//   1. the sky function over a 0.25 degree panorama per scene: finite, continuous (adjacent pixels, across the horizon and around the sun), plausible colors
//      (noon blue zenith and a horizon at the fog color, a warm sun side at sunset, a dark night, a greyer rain);
//   2. the real light pass with the sky flag on a perspective frame (ground drawn with depth and packed light, sky pixels holding the clear color plus additive
//      sprites): ground pixels keep their color bit for bit, sky pixels become the sky plus what vanilla added over its clear color; the sky view paints every
//      pixel; without a staged block or with a wrong size the plain light pass runs; the pass is labelled for PASS-TIMING;
//   3. grading: monotonic per channel over an HDR ramp, NaN and infinity never leak, black stays 0 and overbright white 255 in every frame, a dark gradient after
//      the 8-bit resolve has a local mean that steps by at most 1 LSB and follows the exact ramp within 0.15 LSB with dither (0.5 without), grading
//      off is byte identical to the ungraded resolve, the HDR Highlights weight is the pre-tonemap one on both the folded and the separate path;
//   4. GPU cost at 2940 x 1846 (PM_SKY_BENCH=0 skips): light pass with and without the sky, resolve with and without grading, interleaved, medians;
//   5. PM_SKY_DIR/<scene>_view.png and <scene>_panorama.png: the graded look images (plus rainbow_view.png, the golden hour rainbow, check 2b).
// clang -fobjc-arc -O2 -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface -framework CoreGraphics -framework ImageIO tools/test_shaders_sky.m -o /tmp/pm-shaders-sky
// MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog PM_SKY_DIR=/path/to/sky /tmp/pm-shaders-sky
#include "../src/main/native/puremetal.m"
#include <ImageIO/ImageIO.h>
#include <assert.h>
#include <math.h>
#include <simd/simd.h>
#include <stdio.h>
#include <string.h>

#define CHECK(cond, ...) do { if (!(cond)) { fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); exit(1); } } while (0)

enum { NOON, GOLDEN, SUNSET, NIGHT, RAIN, NSCENES };
static const char *SCENES[NSCENES] = { "noon", "golden", "sunset", "night", "rain" };
typedef struct { PMSkyParams sky; float grade[12]; } SceneBlock;
static SceneBlock blocks[NSCENES];

static void submit_and_wait(PMDevice *d, uint64_t *seq) {
    pm_submit(d, ++(*seq));
    assert(pm_wait(d, *seq, 5000000000LL) && !pm_device_failed(d));
}

static id<MTLTexture> make_tex(PMDevice *d, MTLPixelFormat fmt, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return [DEV_MTL(d) newTextureWithDescriptor:td];
}

static float h2f(uint16_t bits) { _Float16 h; memcpy(&h, &bits, 2); return (float)h; }
static uint16_t f2h(float f) { _Float16 h = (_Float16)f; uint16_t b; memcpy(&b, &h, 2); return b; }

static void load_blocks(const char *dir) {
    for (int i = 0; i < NSCENES; i++) {
        char path[1024];
        snprintf(path, sizeof(path), "%s/%s.bin", dir, SCENES[i]);
        FILE *f = fopen(path, "rb");
        CHECK(f, "missing %s (run TestSkyModel with this directory first)", path);
        CHECK(fread(&blocks[i], 1, sizeof(SceneBlock), f) == sizeof(SceneBlock), "short %s", path);
        fclose(f);
    }
}

// Camera: reverse Z perspective (near 1, far 0), looking along `fwd`, flipped in y to the convention of the game's effective matrix (pixel row 0 at ndc y -1).
static simd_float4x4 camera_vp(simd_float3 fwd, float fovY, float aspect) {
    fwd = simd_normalize(fwd);
    simd_float3 right = simd_normalize(simd_cross(fwd, (simd_float3){ 0, 1, 0 }));
    simd_float3 up = simd_cross(right, fwd);
    simd_float4x4 view = simd_matrix(
        (simd_float4){ right.x, up.x, -fwd.x, 0 }, (simd_float4){ right.y, up.y, -fwd.y, 0 },
        (simd_float4){ right.z, up.z, -fwd.z, 0 }, (simd_float4){ 0, 0, 0, 1 });
    float n = 0.05f, fa = 1000.0f, t = tanf(fovY * 0.5f);
    simd_float4x4 proj = simd_matrix(
        (simd_float4){ 1.0f / (t * aspect), 0, 0, 0 }, (simd_float4){ 0, -1.0f / t, 0, 0 },
        (simd_float4){ 0, 0, n / (fa - n), -1 }, (simd_float4){ 0, 0, n * fa / (fa - n), 0 });
    return simd_mul(proj, view);
}

static NSString *scene_source(void) {
    return @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     PM_SKY_FN
     "struct V { float4 pos [[position]]; };\n"
     "vertex V scene_vs(uint vid [[vertex_id]]) {\n"
     "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
     "  V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;\n"
     "}\n"
     "struct Cam { float4x4 vp; float4 a; float4 b; };\n"   // a: camera height, render distance, fog start, unused; b: sun sprite, moon sprite, stars
     "struct SO { float4 color [[color(0)]]; float depth [[depth(any)]]; };\n"
     "float sprite(float3 dir, float3 body, float hs) {\n"
     "  float w = dot(dir, body); if (w <= 0.0) return 0.0;\n"
     "  float3 t = normalize(cross(body, abs(body.y) < 0.99 ? float3(0, 1, 0) : float3(1, 0, 0)));\n"
     "  float3 bt = cross(body, t);\n"
     "  float2 uv = float2(dot(dir, t), dot(dir, bt)) / w / hs;\n"
     "  return all(abs(uv) < 1.0) ? 1.0 - 0.6 * max(abs(uv.x), abs(uv.y)) : 0.0;\n"
     "}\n"
     "fragment SO scene_fs(V in [[stage_in]], constant PMSky &k [[buffer(0)]], constant Cam &cam [[buffer(1)]]) {\n"
     "  float3 dir = pm_sky_view_dir(in.pos.xy, k);\n"
     "  float t = dir.y < -1e-4 ? cam.a.x / -dir.y : 1e9;\n"
     "  SO o;\n"
     "  if (t < cam.a.y) {\n"
     "    float3 p = dir * t;\n"
     "    float4 clip = cam.vp * float4(p, 1.0);\n"
     "    o.depth = clip.z / clip.w;\n"
     "    float2 b = floor(p.xz);\n"
     "    float chk = fract(sin(dot(b, float2(12.9898, 78.233))) * 43758.5453);\n"
     "    float3 base = float3(0.36, 0.55, 0.22) * (0.85 + 0.15 * chk);\n"
     "    float fogv = clamp((length(p.xz) - cam.a.z) / (cam.a.y - cam.a.z), 0.0, 1.0);\n"
     "    o.color = float4(mix(base, k.fog.rgb, fogv), float(15u << 3u) / 255.0);\n"
     "  } else {\n"
     "    o.depth = 0.0;\n"
     "    float3 c = k.fog.rgb;\n"
     "    c += float3(1.0, 0.92, 0.70) * (sprite(dir, k.sun.xyz, 0.15) * cam.b.x);\n"
     "    c += float3(0.80, 0.82, 0.85) * (sprite(dir, k.moon.xyz, 0.10) * cam.b.y);\n"
     "    float3 g = floor(dir * 180.0);\n"
     "    float st = fract(sin(dot(g, float3(12.9898, 78.233, 37.719))) * 43758.5453);\n"
     "    c += float3(st > 0.9985 && dir.y > 0.05 ? cam.b.z : 0.0);\n"
     "    o.color = float4(c, 0.0);\n"
     "  }\n"
     "  return o;\n"
     "}\n"
     // The panorama: 0.25 degrees per pixel, azimuth around the sun's, elevation -10..+90 from the bottom row up.
     "fragment float4 pano_fs(V in [[stage_in]], constant PMSky &k [[buffer(0)]]) {\n"
     "  float az0 = atan2(k.sun.z, k.sun.x);\n"
     "  float az = az0 + (in.pos.x / 1440.0 - 0.5) * 2.0 * M_PI_F;\n"
     "  float el = (-10.0 + (400.0 - in.pos.y) * 0.25) * M_PI_F / 180.0;\n"
     "  float3 dir = float3(cos(el) * cos(az), sin(el), cos(el) * sin(az));\n"
     "  return float4(pm_sky_color(dir, k), 1.0);\n"
     "}\n";
}

typedef struct { simd_float4x4 vp; float a[4]; float b[4]; } Cam;

static id<MTLRenderPipelineState> pipeline(PMDevice *d, id<MTLLibrary> lib, NSString *fs, MTLPixelFormat fmt, bool depth) {
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"scene_vs"];
    pd.fragmentFunction = [lib newFunctionWithName:fs];
    pd.colorAttachments[0].pixelFormat = fmt;
    if (depth) pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    NSError *err = nil;
    id<MTLRenderPipelineState> p = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:pd error:&err];
    CHECK(p, "pipeline %s: %s", fs.UTF8String, err.localizedDescription.UTF8String);
    return p;
}

static void write_png(const char *path, const uint8_t *rgba, int w, int h) {
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate((void *)rgba, w, h, 8, (size_t)w * 4, cs, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrderDefault);
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(dst, img, NULL);
    CHECK(CGImageDestinationFinalize(dst), "png %s", path);
    CFRelease(dst); CFRelease(url); CGImageRelease(img); CGContextRelease(ctx); CGColorSpaceRelease(cs);
}

static void draw_full(PMDevice *d, id<MTLRenderPipelineState> pipe, void *depthState, void *color, void *depth, int w, int h, const float clear[4],
                      const void *b0, int n0, const void *b1, int n1) {
    void *colors[1] = { color };
    int load[1] = { 1 };
    assert(pm_pass_begin(d, 1, colors, load, clear, depth, depth ? 1 : 0, 0.0, w, h, 0, 0, w, h, "scene") == 1);
    pm_pass_set_pipeline(d, (__bridge void *)pipe, depthState, 0, 0, 0.0f, 0.0f);
    pm_pass_set_viewport(d, 0, 0, w, h);
    if (b0) pm_pass_set_bytes(d, b0, n0, 0);
    if (b1) pm_pass_set_bytes(d, b1, n1, 1);
    pm_pass_draw(d, 0, 3, 1, 0, 0);
    pm_pass_end(d);
}

static float luma3(const float *c) { return 0.2126f * c[0] + 0.7152f * c[1] + 0.0722f * c[2]; }
static float sat3(const float *c) { float mx = fmaxf(c[0], fmaxf(c[1], c[2])), mn = fminf(c[0], fminf(c[1], c[2])); return (mx - mn) / fmaxf(mx, 1e-4f); }

// ---- 1 + 5: panorama ----------------------------------------------------------------------------------------------------------------------------------
static void test_panorama(PMDevice *d, uint64_t *seq, id<MTLLibrary> lib, int scene, const char *dir) {
    enum { PW = 1440, PH = 400 };
    id<MTLRenderPipelineState> pipe = pipeline(d, lib, @"pano_fs", MTLPixelFormatRGBA16Float, false);
    void *tex = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, PW, PH));
    void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, PW, PH));
    void *rb = pm_buffer_create(d, (size_t)PW * PH * 8), *rb8 = pm_buffer_create(d, (size_t)PW * PH * 4);
    float clear[4] = { 0, 0, 0, 1 };
    PMSkyParams k = blocks[scene].sky;
    draw_full(d, pipe, NULL, tex, NULL, PW, PH, clear, &k, (int)sizeof(k), NULL, 0);
    pm_copy_texture_to_buffer(d, tex, 0, 0, 0, 0, PW, PH, rb, 0, PW * 8);
    float frame[40] = { 0 };
    assert(pm_shaders_resolve_graded(d, tex, out8, frame, 7, 1.0f / 255.0f, 0, blocks[scene].grade) == 1);
    pm_copy_texture_to_buffer(d, out8, 0, 0, 0, 0, PW, PH, rb8, 0, PW * 4);
    submit_and_wait(d, seq);
    const uint16_t *px = pm_buffer_contents(rb);
    float *c = malloc(sizeof(float) * PW * PH * 3);
    for (int i = 0; i < PW * PH; i++) for (int j = 0; j < 3; j++) {
        c[i * 3 + j] = h2f(px[i * 4 + j]);
        CHECK(isfinite(c[i * 3 + j]) && c[i * 3 + j] >= 0.0f, "%s: non-finite or negative sky at %d", SCENES[scene], i);
    }
    // Continuity: no step between neighbours beyond what a smooth sky gives at 0.25 degrees. Within 16 degrees of the sun the halo is steep by design (a
    // bloom-like core under the sprite), so a looser bound applies there.
    float worst = 0.0f, worstSun = 0.0f; int wx = 0, wy = 0;
    float sunEl = asinf(fminf(1.0f, k.sun[1]));
    for (int y = 0; y < PH; y++) for (int x = 0; x < PW; x++) {
        float az = ((x + 0.5f) / PW - 0.5f) * 2.0f * (float)M_PI, el = (-10.0f + (400.0f - y - 0.5f) * 0.25f) * (float)M_PI / 180.0f;
        bool nearSun = sinf(el) * sinf(sunEl) + cosf(el) * cosf(sunEl) * cosf(az) > cosf(16.0f * (float)M_PI / 180.0f);
        for (int j = 0; j < 3; j++) {
            float v = c[(y * PW + x) * 3 + j], dd = 0.0f;
            if (x + 1 < PW) dd = fmaxf(dd, fabsf(v - c[(y * PW + x + 1) * 3 + j]));
            if (y + 1 < PH) dd = fmaxf(dd, fabsf(v - c[((y + 1) * PW + x) * 3 + j]));
            if (nearSun) worstSun = fmaxf(worstSun, dd);
            else if (dd > worst) { worst = dd; wx = x; wy = y; }
        }
    }
    CHECK(worst < 0.03f, "%s: sky step %.4f at %d,%d (elevation %.2f)", SCENES[scene], worst, wx, wy, -10.0 + (400 - wy - 0.5) * 0.25);
    CHECK(worstSun < 0.08f, "%s: sky step %.4f near the sun", SCENES[scene], worstSun);
    // Across the horizon (rows at -0.125 and +0.125 degrees): continuous.
    int hRow = 400 - 40; // elevation 0 sits between rows 359 (+0.125) and 360 (-0.125)
    // Near a setting sun the corona itself is steep, so the step across the horizon is compared with the steps of the rows next to it.
    float hz = 0.0f, near = 0.0f;
    for (int x = 0; x < PW; x++) for (int j = 0; j < 3; j++) {
        hz = fmaxf(hz, fabsf(c[((hRow - 1) * PW + x) * 3 + j] - c[(hRow * PW + x) * 3 + j]));
        near = fmaxf(near, fabsf(c[((hRow - 2) * PW + x) * 3 + j] - c[((hRow - 1) * PW + x) * 3 + j]));
        near = fmaxf(near, fabsf(c[(hRow * PW + x) * 3 + j] - c[((hRow + 1) * PW + x) * 3 + j]));
    }
    CHECK(hz < fmaxf(0.01f, 1.5f * near), "%s: horizon seam %.4f (neighbour rows %.4f)", SCENES[scene], hz, near);
    // At and below the horizon (rows from -0.375 degrees down) the sky is exactly vanilla's fog color: the fogged far terrain meets it without a seam.
    float belowErr = 0.0f;
    for (int y = hRow + 1; y < PH; y++) for (int x = 0; x < PW; x++) for (int j = 0; j < 3; j++) belowErr = fmaxf(belowErr, fabsf(c[(y * PW + x) * 3 + j] - k.fog[j]));
    CHECK(belowErr < 2e-3f, "%s: below the horizon the sky differs from the fog color by %.4f", SCENES[scene], belowErr);
    #define AT(az, el) (&c[(((int)(400 - ((el) + 10.0) * 4.0)) * PW + (int)(((az) / 360.0 + 0.5) * PW) % PW) * 3])
    const float *F = k.fog;
    const float *zen = AT(180.0, 80.0), *hor = AT(180.0, 1.0), *sunSide = AT(0.0, 3.0), *antiSide = AT(180.0, 3.0), *mid = AT(120.0, 30.0);
    printf("  %s %s: zenith (%.3f %.3f %.3f) mid (%.3f %.3f %.3f) horizon (%.3f %.3f %.3f) sun side 3 deg (%.3f %.3f %.3f) fog (%.3f %.3f %.3f); max step %.4f (near the sun %.4f), horizon %.4f\n",
           d->m4 ? "Metal 4" : "Metal 3", SCENES[scene], zen[0], zen[1], zen[2], mid[0], mid[1], mid[2], hor[0], hor[1], hor[2], sunSide[0], sunSide[1], sunSide[2],
           F[0], F[1], F[2], worst, worstSun, hz);
    if (scene == NOON) {
        CHECK(zen[2] > zen[1] && zen[1] > zen[0], "noon zenith is blue");
        CHECK(fabsf(hor[0] - F[0]) < 0.08f && fabsf(hor[2] - F[2]) < 0.08f, "noon horizon is the fog color");
    }
    if (scene == SUNSET || scene == GOLDEN) {
        CHECK(sunSide[0] / fmaxf(sunSide[2], 1e-3f) > 1.3f * antiSide[0] / fmaxf(antiSide[2], 1e-3f), "sunset: the sun side is warmer");
        CHECK(zen[2] > zen[0], "sunset: the zenith stays blue");
    }
    // Night: dark, but a navy floor (vanilla's night sky color is 0).
    if (scene == NIGHT) CHECK(luma3(mid) < 0.08f && luma3(zen) < 0.08f && zen[2] > 0.05f && zen[2] > 2.0f * zen[0], "night is dark navy");
    if (scene == RAIN) {
        PMSkyParams kn = blocks[0].sky;
        (void)kn;
        CHECK(sat3(mid) < 0.3f, "rain is grey (saturation %.3f)", sat3(mid));
    }
    if (dir) {
        char path[1024];
        snprintf(path, sizeof(path), "%s/%s_panorama.png", dir, SCENES[scene]);
        write_png(path, pm_buffer_contents(rb8), PW, PH);
    }
    free(c);
    pm_release(tex); pm_release(out8); pm_release(rb); pm_release(rb8);
}

// ---- 2 + 5: the real light pass with the sky, then the graded resolve ------------------------------------------------------------------------------------
static void scene_camera(int scene, float w, float h, Cam *cam, PMSkyParams *k) {
    simd_float3 sun = { k->sun[0], k->sun[1], k->sun[2] };
    simd_float3 moon = { k->moon[0], k->moon[1], k->moon[2] };
    simd_float3 body = scene == NIGHT ? moon : sun;
    simd_float3 look = simd_normalize((simd_float3){ body.x, 0, body.z });
    float pitch = scene == SUNSET || scene == GOLDEN ? 0.10f : 0.40f;
    if (scene == NOON || scene == RAIN) look = simd_normalize((simd_float3){ body.x, 0, body.z }); // toward the sun's azimuth
    simd_float3 fwd = simd_normalize(look + (simd_float3){ 0, pitch, 0 });
    cam->vp = camera_vp(fwd, 70.0f * (float)M_PI / 180.0f, w / h);
    simd_float4x4 inv = simd_inverse(cam->vp);
    memcpy(k->invViewProj, &inv, 64);
    k->size[0] = w; k->size[1] = h;
    cam->a[0] = 1.62f; cam->a[1] = 192.0f; cam->a[2] = 192.0f * 0.9f; cam->a[3] = 0.0f;
    cam->b[0] = scene == RAIN || scene == NIGHT ? 0.0f : 1.0f;
    cam->b[1] = scene == NIGHT ? 1.0f : 0.0f;
    cam->b[2] = scene == NIGHT ? 0.8f : 0.0f;
}

static void test_view(PMDevice *d, uint64_t *seq, id<MTLLibrary> lib, int scene, const char *dir) {
    enum { VW = 960, VH = 540 };
    id<MTLRenderPipelineState> pipe = pipeline(d, lib, @"scene_fs", MTLPixelFormatRGBA16Float, true);
    void *ds = pm_depth_state_create(d, 1, 0, 1); // always, write
    void *color = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, VW, VH));
    void *bare = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, VW, VH));
    void *depth = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, VW, VH));
    void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, VW, VH));
    size_t n = (size_t)VW * VH;
    void *rbBefore = pm_buffer_create(d, n * 8), *rbAfter = pm_buffer_create(d, n * 8), *rbBare = pm_buffer_create(d, n * 8);
    void *rbDepth = pm_buffer_create(d, n * 4), *rb8 = pm_buffer_create(d, n * 4);
    Cam cam; PMSkyParams k = blocks[scene].sky;
    scene_camera(scene, VW, VH, &cam, &k);
    float clear[4] = { k.fog[0], k.fog[1], k.fog[2], 0.0f };
    draw_full(d, pipe, ds, color, depth, VW, VH, clear, &k, (int)sizeof(k), &cam, (int)sizeof(cam));
    pm_copy_texture_to_buffer(d, color, 0, 0, 0, 0, VW, VH, rbBefore, 0, VW * 8);
    pm_copy_texture_to_buffer(d, depth, 0, 0, 0, 0, VW, VH, rbDepth, 0, VW * 4);
    // Without a staged block the sky flag runs the plain light pass.
    assert(pm_shaders_light_pass(d, color, depth, 2) == 1 && d->shSkyDrawn == 0);
    // A block of the wrong size is refused and stages nothing; a block for another render size is not used.
    assert(pm_shaders_sky_params(d, &k, (int)sizeof(k) - 4) == 0 && d->shSkyValid == 0);
    PMSkyParams other = k; other.size[0] = VW + 1;
    assert(pm_shaders_sky_params(d, &other, (int)sizeof(other)) == 1);
    assert(pm_shaders_light_pass(d, color, depth, 2) == 1 && d->shSkyDrawn == 0 && d->shSkyValid == 0);
    PMSkyParams bad = k; bad.fog[1] = NAN;
    assert(pm_shaders_sky_params(d, &bad, (int)sizeof(bad)) == 0);
    draw_full(d, pipe, ds, color, depth, VW, VH, clear, &k, (int)sizeof(k), &cam, (int)sizeof(cam));
    assert(pm_shaders_sky_params(d, &k, (int)sizeof(k)) == 1);
    assert(pm_shaders_light_pass(d, color, depth, 2) == 1 && d->shSkyDrawn == 1);
    pm_copy_texture_to_buffer(d, color, 0, 0, 0, 0, VW, VH, rbAfter, 0, VW * 8);
    // The sky view: the bare sky on every pixel.
    draw_full(d, pipe, ds, bare, depth, VW, VH, clear, &k, (int)sizeof(k), &cam, (int)sizeof(cam));
    assert(pm_shaders_sky_params(d, &k, (int)sizeof(k)) == 1);
    assert(pm_shaders_light_pass(d, bare, depth, 6) == 1 && d->shSkyDrawn == 1);
    pm_copy_texture_to_buffer(d, bare, 0, 0, 0, 0, VW, VH, rbBare, 0, VW * 8);
    float frame[40] = { 0 };
    assert(pm_shaders_resolve_graded(d, color, out8, frame, 11, 1.0f / 255.0f, 0, blocks[scene].grade) == 1);
    pm_copy_texture_to_buffer(d, out8, 0, 0, 0, 0, VW, VH, rb8, 0, VW * 4);
    submit_and_wait(d, seq);
    const uint16_t *before = pm_buffer_contents(rbBefore), *after = pm_buffer_contents(rbAfter), *bareP = pm_buffer_contents(rbBare);
    const float *z = pm_buffer_contents(rbDepth);
    int skyPx = 0, groundPx = 0;
    float worst = 0.0f;
    for (size_t i = 0; i < n; i++) {
        if (z[i] > 0.0f) {
            groundPx++;
            CHECK(memcmp(before + i * 4, after + i * 4, 6) == 0, "%s: ground pixel %zu changed by the sky", SCENES[scene], i);
            CHECK(after[i * 4 + 3] == 0x3C00, "packed ground alpha restored to 1");
        } else {
            skyPx++;
            CHECK(after[i * 4 + 3] == before[i * 4 + 3], "sky alpha kept");
            for (int j = 0; j < 3; j++) {
                float want = fmaxf(h2f(bareP[i * 4 + j]) + (h2f(before[i * 4 + j]) - k.fog[j]), 0.0f);
                float got = h2f(after[i * 4 + j]);
                float e = fabsf(got - want) / fmaxf(1.0f, want);
                worst = fmaxf(worst, e);
                CHECK(e < 4e-3f, "%s: sky pixel %zu channel %d: %f, expected sky + residual %f", SCENES[scene], i, j, got, want);
            }
        }
    }
    CHECK(skyPx > 1000 && groundPx > 1000, "the view has both sky and ground");
    printf("  %s %s view: %d sky pixels = sky + vanilla residual (max rel. error %.5f), %d ground pixels unchanged\n", d->m4 ? "Metal 4" : "Metal 3", SCENES[scene], skyPx,
           worst, groundPx);
    if (dir) {
        char path[1024];
        snprintf(path, sizeof(path), "%s/%s_view.png", dir, SCENES[scene]);
        write_png(path, pm_buffer_contents(rb8), VW, VH);
    }
    pm_release(color); pm_release(bare); pm_release(depth); pm_release(out8);
    pm_release(rbBefore); pm_release(rbAfter); pm_release(rbBare); pm_release(rbDepth); pm_release(rb8);
    pm_release(ds);
}

// ---- 2b: the rainbow (misc.z < 0), fast and slow sky paths ---------------------------------------------------------------------------------------------
// Golden hour, looking away from the sun: with misc.z = -1 the sky gains a bow at 42 degrees from the antisolar point (red outside, violet inside) and a
// fainter one at 51 degrees; nothing changes outside 37..56 degrees, below the horizon or on the ground; the fast path (production) and the slow path (the
// sky view) add the same bow.
static void rainbow_ray(const PMSkyParams *k, float x, float y, int w, int h, simd_float3 *dir) {
    simd_float4x4 inv; memcpy(&inv, k->invViewProj, 64);
    float nx = (x + 0.5f) / w * 2.0f - 1.0f, ny = (y + 0.5f) / h * 2.0f - 1.0f;
    simd_float4 a = simd_mul(inv, (simd_float4){ nx, ny, 1.0f, 1.0f }), b = simd_mul(inv, (simd_float4){ nx, ny, 0.5f, 1.0f });
    simd_float3 dd = (b.xyz * a.w - a.xyz * b.w) * (a.w * b.w < 0.0f ? -1.0f : 1.0f);
    *dir = simd_normalize(dd);
}

static void test_rainbow(PMDevice *d, uint64_t *seq, id<MTLLibrary> lib, const char *dir) {
    enum { VW = 960, VH = 540 };
    id<MTLRenderPipelineState> pipe = pipeline(d, lib, @"scene_fs", MTLPixelFormatRGBA16Float, true);
    void *ds = pm_depth_state_create(d, 1, 0, 1);
    void *color = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, VW, VH));
    void *depth = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, VW, VH));
    void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, VW, VH));
    size_t n = (size_t)VW * VH;
    void *rb[4], *rbDepth = pm_buffer_create(d, n * 4), *rb8 = pm_buffer_create(d, n * 4);
    Cam cam; PMSkyParams k = blocks[GOLDEN].sky;
    scene_camera(GOLDEN, VW, VH, &cam, &k);
    simd_float3 sun = simd_normalize((simd_float3){ k.sun[0], k.sun[1], k.sun[2] });
    simd_float3 fwd = simd_normalize(simd_normalize((simd_float3){ -sun.x, 0, -sun.z }) + (simd_float3){ 0, 0.30f, 0 });
    cam.vp = camera_vp(fwd, 70.0f * (float)M_PI / 180.0f, (float)VW / VH);
    simd_float4x4 inv = simd_inverse(cam.vp);
    memcpy(k.invViewProj, &inv, 64);
    float clear[4] = { k.fog[0], k.fog[1], k.fog[2], 0.0f };
    // 0: fast without, 1: fast with, 2: slow (sky view) without, 3: slow with.
    for (int i = 0; i < 4; i++) {
        rb[i] = pm_buffer_create(d, n * 8);
        PMSkyParams kk = k;
        kk.misc[2] = (i & 1) ? -1.0f : 0.0f;
        draw_full(d, pipe, ds, color, depth, VW, VH, clear, &kk, (int)sizeof(kk), &cam, (int)sizeof(cam));
        assert(pm_shaders_sky_params(d, &kk, (int)sizeof(kk)) == 1);
        assert(pm_shaders_light_pass(d, color, depth, i < 2 ? 2 : 6) == 1 && d->shSkyDrawn == 1);
        pm_copy_texture_to_buffer(d, color, 0, 0, 0, 0, VW, VH, rb[i], 0, VW * 8);
        if (i == 0) pm_copy_texture_to_buffer(d, depth, 0, 0, 0, 0, VW, VH, rbDepth, 0, VW * 4);
        if (i == 1) {
            float frame[40] = { 0 };
            assert(pm_shaders_resolve_graded(d, color, out8, frame, 11, 1.0f / 255.0f, 0, blocks[GOLDEN].grade) == 1);
            pm_copy_texture_to_buffer(d, out8, 0, 0, 0, 0, VW, VH, rb8, 0, VW * 4);
        }
        submit_and_wait(d, seq);
    }
    const uint16_t *p[4];
    for (int i = 0; i < 4; i++) p[i] = pm_buffer_contents(rb[i]);
    const float *z = pm_buffer_contents(rbDepth);
    double outerR = 0, outerB = 0, innerR = 0, innerB = 0, prim = 0, sec = 0, gap = 0, in = 0;
    int nOuter = 0, nInner = 0, nPrim = 0, nSec = 0, nGap = 0, nIn = 0, sky = 0;
    float worstPath = 0.0f;
    for (int y = 0; y < VH; y++) {
        for (int x = 0; x < VW; x++) {
            size_t i = (size_t)y * VW + x;
            if (z[i] > 0.0f) {
                CHECK(memcmp(p[0] + i * 4, p[1] + i * 4, 8) == 0, "rainbow: ground pixel %zu changed", i);
                continue;
            }
            sky++;
            simd_float3 dv; rainbow_ray(&k, x, y, VW, VH, &dv);
            float ang = acosf(fminf(fmaxf(-simd_dot(dv, sun), -1.0f), 1.0f)) * 57.29578f;
            float df[3], ds2[3];
            for (int j = 0; j < 3; j++) {
                df[j] = h2f(p[1][i * 4 + j]) - h2f(p[0][i * 4 + j]);
                ds2[j] = h2f(p[3][i * 4 + j]) - h2f(p[2][i * 4 + j]);
                CHECK(isfinite(df[j]) && isfinite(ds2[j]), "rainbow: non-finite at %zu", i);
                worstPath = fmaxf(worstPath, fabsf(df[j] - ds2[j]));
            }
            // Away from the bows (with a margin for the ray rounding) and below the horizon nothing changes, on both paths.
            if (dv.y < -0.002f || ang < 21.8f || ang > 57.2f) {
                CHECK(df[0] == 0.0f && df[1] == 0.0f && df[2] == 0.0f, "rainbow: fast path changed pixel %d,%d at %.2f degrees", x, y, ang);
                CHECK(ds2[0] == 0.0f && ds2[1] == 0.0f && ds2[2] == 0.0f, "rainbow: slow path changed pixel %d,%d at %.2f degrees", x, y, ang);
            }
            if (dv.y < 0.12f) continue;
            float sum = df[0] + df[1] + df[2];
            if (ang > 42.0f && ang < 42.6f) { outerR += df[0]; outerB += df[2]; nOuter++; }
            if (ang > 40.3f && ang < 40.9f) { innerR += df[0]; innerB += df[2]; nInner++; }
            if (ang > 40.0f && ang < 43.0f) { prim += sum; nPrim++; }
            if (ang > 50.0f && ang < 54.0f) { sec += sum; nSec++; }
            if (ang > 45.0f && ang < 48.0f) { gap += sum; nGap++; }
            if (ang > 30.0f && ang < 37.0f) { in += sum; nIn++; }
        }
    }
    CHECK(nOuter > 50 && nInner > 50 && nPrim > 200 && nSec > 200 && nGap > 100, "rainbow: the view holds both bows (%d %d %d %d %d)", nOuter, nInner, nPrim, nSec, nGap);
    outerR /= nOuter; outerB /= nOuter; innerR /= nInner; innerB /= nInner; prim /= nPrim; sec /= nSec; gap /= nGap;
    CHECK(outerR > 2.0 * outerB && outerR > 0.02, "rainbow: red outside (r %.4f b %.4f)", outerR, outerB);
    CHECK(innerB > 2.0 * innerR && innerB > 0.02, "rainbow: violet inside (r %.4f b %.4f)", innerR, innerB);
    CHECK(sec > 0.0 && sec < 0.5 * prim, "rainbow: secondary fainter (%.4f vs %.4f)", sec, prim);
    CHECK(gap < 0.0, "rainbow: darker band between the bows (%.5f)", gap);
    in /= nIn;
    CHECK(nIn > 100 && in > 0.0 && in < prim, "rainbow: sky inside the bow a little brighter (%.5f vs primary %.5f)", in, prim);
    CHECK(prim < 1.2, "rainbow: not glowing (primary adds %.4f)", prim);
    CHECK(worstPath < 0.02f, "rainbow: fast and slow paths differ by %.4f", worstPath);
    printf("  %s rainbow: %d sky pixels, primary +%.4f (outer r %.4f b %.4f, inner r %.4f b %.4f), secondary +%.4f, fast vs slow %.5f\n",
           d->m4 ? "Metal 4" : "Metal 3", sky, prim, outerR, outerB, innerR, innerB, sec, worstPath);
    if (dir) {
        char path[1024];
        snprintf(path, sizeof(path), "%s/rainbow_view.png", dir);
        write_png(path, pm_buffer_contents(rb8), VW, VH);
    }
    for (int i = 0; i < 4; i++) pm_release(rb[i]);
    pm_release(color); pm_release(depth); pm_release(out8); pm_release(rbDepth); pm_release(rb8); pm_release(ds);
}

// ---- 3: grading ------------------------------------------------------------------------------------------------------------------------------------
enum { GW = 1024, GH = 64 };

static void resolve_buffer(PMDevice *d, uint64_t *seq, const uint16_t *src, uint8_t *dst, const float *grade, float amp, uint32_t frameIndex) {
    void *in = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, GW, GH));
    void *out = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, GW, GH));
    void *up = pm_buffer_create(d, (size_t)GW * GH * 8), *rb = pm_buffer_create(d, (size_t)GW * GH * 4);
    memcpy(pm_buffer_contents(up), src, (size_t)GW * GH * 8);
    pm_copy_buffer_to_texture(d, up, 0, GW * 8, GH, in, 0, 0, 0, 0, GW, GH);
    float frame[40] = { 0 };
    if (grade == (const float *)1) assert(pm_shaders_resolve(d, in, out, frame, frameIndex, amp, 0) == 1);
    else assert(pm_shaders_resolve_graded(d, in, out, frame, frameIndex, amp, 0, grade) == 1);
    pm_copy_texture_to_buffer(d, out, 0, 0, 0, 0, GW, GH, rb, 0, GW * 4);
    submit_and_wait(d, seq);
    memcpy(dst, pm_buffer_contents(rb), (size_t)GW * GH * 4);
    pm_release(in); pm_release(out); pm_release(up); pm_release(rb);
}

static float curve(float x) {
    const float k = 0.70f;
    if (x <= k) return x;
    float t = fminf((x - k) / (2.0f * (1.0f - k)), 1.0f);
    return k + (1.0f - k) * (1.0f - (1.0f - t) * (1.0f - t));
}

static void test_grading(PMDevice *d, uint64_t *seq) {
    uint16_t *src = malloc((size_t)GW * GH * 8);
    uint8_t *a = malloc((size_t)GW * GH * 4), *b = malloc((size_t)GW * GH * 4);
    // Monotonic over an HDR ramp (0..1.5), grey and coloured rows, with every scene's grading, no dither.
    for (int y = 0; y < GH; y++) for (int x = 0; x < GW; x++) {
        float v = 1.5f * x / (GW - 1);
        float tint[3] = { 1.0f, 1.0f, 1.0f };
        int row = y / 8;
        if (row == 1) { tint[0] = 1.0f; tint[1] = 0.6f; tint[2] = 0.25f; }   // torch warm
        if (row == 2) { tint[0] = 0.55f; tint[1] = 0.75f; tint[2] = 1.0f; }  // shade blue
        if (row == 3) { tint[0] = 0.36f; tint[1] = 0.55f; tint[2] = 0.22f; } // grass
        if (row == 4) { tint[0] = 0.0f; tint[1] = 0.0f; tint[2] = 1.0f; }    // pure blue
        uint16_t *p = src + ((size_t)y * GW + x) * 4;
        for (int j = 0; j < 3; j++) p[j] = f2h(v * tint[j]);
        p[3] = f2h(1.0f);
    }
    for (int s = 0; s < NSCENES; s++) {
        resolve_buffer(d, seq, src, a, blocks[s].grade, 0.0f, 1);
        for (int y = 0; y < GH; y++) for (int x = 1; x < GW; x++) for (int j = 0; j < 3; j++) {
            CHECK(a[((size_t)y * GW + x) * 4 + j] >= a[((size_t)y * GW + x - 1) * 4 + j], "%s grading not monotonic at %d,%d channel %d", SCENES[s], x, y, j);
        }
        CHECK(a[0] == 0 && a[1] == 0 && a[2] == 0, "black stays black");
        // Overbright grey reaches exactly white (gains keep the luminance; at noon they are neutral).
        if (s == 0) CHECK(a[(GW - 1) * 4] == 255 && a[(GW - 1) * 4 + 1] == 255 && a[(GW - 1) * 4 + 2] == 255, "overbright white is exactly white");
    }
    // Special values, with dither, over four frames: NaN -> 0 (alpha 1), +inf -> 255, -inf -> 0, 0 -> 0, 5.0 -> 255, never anything else.
    for (int i = 0; i < GW * GH; i++) {
        uint16_t *p = src + (size_t)i * 4;
        int c = i % 5;
        uint16_t v = c == 0 ? 0x7E00 : c == 1 ? 0x7C00 : c == 2 ? 0xFC00 : c == 3 ? 0x0000 : f2h(5.0f);
        p[0] = p[1] = p[2] = v;
        p[3] = c == 0 ? 0x7E00 : f2h(1.0f);
    }
    for (int f = 0; f < 4; f++) {
        resolve_buffer(d, seq, src, a, blocks[0].grade, 1.0f / 255.0f, 100 + f);
        for (int i = 0; i < GW * GH; i++) {
            int c = i % 5;
            uint8_t want = (c == 1 || c == 4) ? 255 : 0;
            for (int j = 0; j < 3; j++) CHECK(a[(size_t)i * 4 + j] == want, "special value %d -> %d, expected %d", c, a[(size_t)i * 4 + j], want);
            if (c == 0) CHECK(a[(size_t)i * 4 + 3] == 255, "NaN alpha -> 1");
        }
    }
    // Banding: a dark gradient (0.02..0.06, 10 LSB over 1024 columns) with neutral grading.
    const float neutral[12] = { 1, 1, 1, 1, 1, 1, 1, 0, 1, 0, 0, 0 };
    for (int y = 0; y < GH; y++) for (int x = 0; x < GW; x++) {
        float v = 0.02f + 0.04f * x / (GW - 1);
        uint16_t *p = src + ((size_t)y * GW + x) * 4;
        p[0] = p[1] = p[2] = f2h(v);
        p[3] = f2h(1.0f);
    }
    // What the eye integrates is the local mean: per column over 64 rows and 4 frames (256 samples). With dither the mean follows the exact ramp and steps by at most
    // 1 LSB between columns; each pixel stays within the triangular dither's bound (1 LSB of noise plus the 0.5 LSB of rounding).
    float colErr[2] = { 0, 0 }, pixErr = 0.0f, colStep = 0.0f;
    static double mean[GW];
    for (int dith = 0; dith < 2; dith++) {
        memset(mean, 0, sizeof(mean));
        for (int f = 0; f < 4; f++) {
            resolve_buffer(d, seq, src, a, neutral, dith ? 1.0f / 255.0f : 0.0f, 33 + f);
            for (int x = 0; x < GW; x++) {
                float exact = h2f(src[(size_t)x * 4]) * 255.0f;
                for (int y = 0; y < GH; y++) {
                    float o = a[((size_t)y * GW + x) * 4 + 1];
                    mean[x] += o / (4.0 * GH);
                    if (dith) pixErr = fmaxf(pixErr, fabsf(o - exact));
                }
            }
        }
        for (int x = 0; x < GW; x++) {
            colErr[dith] = fmaxf(colErr[dith], (float)fabs(mean[x] - h2f(src[(size_t)x * 4]) * 255.0f));
            if (dith && x > 0) colStep = fmaxf(colStep, (float)fabs(mean[x] - mean[x - 1]));
        }
    }
    printf("  %s dark gradient after the 8-bit resolve, with dither: max step of the local mean %.3f LSB, mean error %.3f LSB (without dither %.3f), per pixel %.3f LSB\n",
           d->m4 ? "Metal 4" : "Metal 3", colStep, colErr[1], colErr[0], pixErr);
    CHECK(colStep <= 1.0f, "dithered gradient steps by %.3f LSB", colStep);
    CHECK(pixErr <= 1.5f + 1e-3f, "dither error above its bound: %.3f", pixErr);
    CHECK(colErr[1] < 0.15f, "dithered gradient bands: mean error %.3f", colErr[1]);
    CHECK(colErr[0] > 0.4f, "the banding test cannot fail (undithered mean error %.3f)", colErr[0]);
    // Night sky banding with the night grading (gain, cool balance): the navy gradient from the zenith to the low sky (0.020 0.032 0.075 -> 0.05 0.075 0.15,
    // about 19 LSB of blue over 1024 columns) keeps a local mean (64 rows x 8 frames) that steps by at most 0.25 LSB per column in every channel with dither;
    // without dither the same mean jumps by whole steps (the test can fail).
    float nightStep[2] = { 0, 0 };
    for (int y = 0; y < GH; y++) for (int x = 0; x < GW; x++) {
        float t = (float)x / (GW - 1);
        uint16_t *p = src + ((size_t)y * GW + x) * 4;
        p[0] = f2h(0.020f + 0.030f * t); p[1] = f2h(0.032f + 0.043f * t); p[2] = f2h(0.075f + 0.075f * t);
        p[3] = f2h(1.0f);
    }
    static double nmean[GW][3];
    for (int dith = 0; dith < 2; dith++) {
        memset(nmean, 0, sizeof(nmean));
        for (int f = 0; f < 8; f++) {
            resolve_buffer(d, seq, src, a, blocks[NIGHT].grade, dith ? 1.0f / 255.0f : 0.0f, 300 + f);
            for (int x = 0; x < GW; x++) for (int y = 0; y < GH; y++) for (int j = 0; j < 3; j++) nmean[x][j] += a[((size_t)y * GW + x) * 4 + j] / (8.0 * GH);
        }
        for (int x = 1; x < GW; x++) for (int j = 0; j < 3; j++) nightStep[dith] = fmaxf(nightStep[dith], (float)fabs(nmean[x][j] - nmean[x - 1][j]));
    }
    printf("  %s night sky gradient, night grading: max step of the local mean %.3f LSB with dither (%.3f without)\n", d->m4 ? "Metal 4" : "Metal 3",
           nightStep[1], nightStep[0]);
    CHECK(nightStep[1] <= 0.25f, "night gradient bands: local mean step %.3f LSB", nightStep[1]);
    CHECK(nightStep[0] >= 0.99f, "the night banding test cannot fail (%.3f)", nightStep[0]);
    // Grading off is byte identical to the ungraded resolve (same frame, same dither).
    for (int i = 0; i < GW * GH; i++) {
        uint16_t *p = src + (size_t)i * 4;
        p[0] = f2h(fmodf(i * 0.0037f, 1.3f)); p[1] = f2h(fmodf(i * 0.0011f, 1.1f)); p[2] = f2h(fmodf(i * 0.0071f, 0.9f)); p[3] = f2h(0.5f);
    }
    resolve_buffer(d, seq, src, a, NULL, 1.0f / 255.0f, 77);
    resolve_buffer(d, seq, src, b, (const float *)1, 1.0f / 255.0f, 77);
    CHECK(memcmp(a, b, (size_t)GW * GH * 4) == 0, "grading off differs from the ungraded resolve");
    // Grading on changes the image (the test can fail), and the curve maps 1.0 to 0.925.
    resolve_buffer(d, seq, src, b, neutral, 0.0f, 77);
    CHECK(memcmp(a, b, (size_t)GW * GH * 4) != 0, "grading had no effect");
    CHECK(fabsf(curve(1.0f) - 0.925f) < 1e-6f, "curve(1)");
    free(src); free(a); free(b);
}

// HDR Highlights: the weight is the pre-tonemap one, on the folded path (pending resolve) and on the separate pass, and they agree; with dither, the folded
// weight of a steady pixel is steady (taken before the dither).
static void test_hdr_weight(PMDevice *d, uint64_t *seq) {
    enum { HW = 64, HH = 16 };
    void *in = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, HW, HH));
    void *out = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, HW, HH));
    void *up = pm_buffer_create(d, HW * HH * 8), *rb = pm_buffer_create(d, HW * HH * 4);
    uint16_t *p = pm_buffer_contents(up);
    for (int i = 0; i < HW * HH; i++) { p[i * 4] = p[i * 4 + 1] = p[i * 4 + 2] = f2h(1.0f); p[i * 4 + 3] = f2h(1.0f); }
    const float neutral[12] = { 1, 1, 1, 1, 1, 1, 1, 0, 1, 0, 0, 0 };
    float frame[40] = { 0 };
    uint8_t alpha[3];
    for (int path = 0; path < 3; path++) {
        pm_copy_buffer_to_texture(d, up, 0, HW * 8, HH, in, 0, 0, 0, 0, HW, HH);
        submit_and_wait(d, seq);
        assert(pm_shaders_resolve_graded(d, in, out, frame, 5, 0.0f, 0, neutral) == 1);
        if (path == 0) {
            pm_clear_alpha_graded(d, out, 1); // folds into the pending resolve
        } else {
            submit_and_wait(d, seq);           // the resolve lands as its own pass first
            pm_clear_alpha_graded(d, out, path == 1 ? 1 : 0);
        }
        pm_copy_texture_to_buffer(d, out, 0, 0, 0, 0, HW, HH, rb, 0, HW * 4);
        submit_and_wait(d, seq);
        const uint8_t *o = pm_buffer_contents(rb);
        CHECK(o[0] == 236, "1.0 graded to %d", o[0]);
        alpha[path] = o[3];
    }
    printf("  %s HDR weight of a graded 1.0 (pre-tonemap white): alpha %d folded, %d separate pass, %d from the graded value (ungraded weight)\n",
           d->m4 ? "Metal 4" : "Metal 3", alpha[0], alpha[1], alpha[2]);
    // Diffuse white leaves room for stronger light. The separate path
    // reconstructs this part of the curve from quantized RGB.
    CHECK(alpha[0] >= 173 && alpha[0] <= 177 && abs((int)alpha[0] - (int)alpha[1]) <= 2, "scene white on both paths");
    CHECK(alpha[2] > alpha[0] + 40, "the ungraded weight differs (the test can fail)");
    // Dither on: a steady near-white pixel (pre-curve 0.9591, on the steep part of the inverted shoulder) keeps its folded weight over frames.
    for (int i = 0; i < HW * HH; i++) { p[i * 4] = p[i * 4 + 1] = p[i * 4 + 2] = f2h(0.9591f); p[i * 4 + 3] = f2h(1.0f); }
    int lo = 255, hi = 0, rgbLo = 255, rgbHi = 0;
    for (uint32_t f = 0; f < 16; f++) {
        pm_copy_buffer_to_texture(d, up, 0, HW * 8, HH, in, 0, 0, 0, 0, HW, HH);
        submit_and_wait(d, seq);
        assert(pm_shaders_resolve_graded(d, in, out, frame, f, 1.0f / 255.0f, 0, neutral) == 1);
        pm_clear_alpha_graded(d, out, 1);
        pm_copy_texture_to_buffer(d, out, 0, 0, 0, 0, HW, HH, rb, 0, HW * 4);
        submit_and_wait(d, seq);
        const uint8_t *o = pm_buffer_contents(rb);
        for (int i = 0; i < HW * HH; i++) {
            lo = o[i * 4 + 3] < lo ? o[i * 4 + 3] : lo; hi = o[i * 4 + 3] > hi ? o[i * 4 + 3] : hi;
            rgbLo = o[i * 4] < rgbLo ? o[i * 4] : rgbLo; rgbHi = o[i * 4] > rgbHi ? o[i * 4] : rgbHi;
        }
    }
    printf("  %s HDR weight of a steady near-white pixel with dither: alpha %d..%d over 16 frames (color %d..%d, dithered)\n",
           d->m4 ? "Metal 4" : "Metal 3", lo, hi, rgbLo, rgbHi);
    CHECK(rgbHi > rgbLo, "the dither did not move the color (the test can fail)");
    CHECK(hi - lo <= 1, "the folded HDR weight follows the dither: alpha %d..%d", lo, hi);
    pm_release(in); pm_release(out); pm_release(up); pm_release(rb);
}

// ---- 4: cost --------------------------------------------------------------------------------------------------------------------------------------------
static int cmpd(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }

static double take_span(PMDevice *d, const char *name, char *buf) {
    usleep(3000);
    memset(buf, 0, 1 << 16);
    pm_take_pass_timing(d, buf, 1 << 16);
    char *save = NULL;
    double ms = -1.0;
    for (char *line = strtok_r(buf, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        char nm[96]; unsigned long long cnt, vns, fns, sns;
        if (sscanf(line, "%95[^\t]\t%llu\t%llu\t%llu\t%llu", nm, &cnt, &vns, &fns, &sns) == 5 && cnt > 0 && strncmp(nm, name, strlen(name)) == 0) ms = (double)sns / 1e6 / cnt;
    }
    return ms;
}

static void bench(PMDevice *d, uint64_t *seq, id<MTLLibrary> lib) {
    enum { BW = 2940, BH = 1846, N = 30 };
    if (!pm_pass_timing_enable(d)) { printf("  %s GPU pass counters unavailable\n", d->m4 ? "Metal 4" : "Metal 3"); return; }
    id<MTLRenderPipelineState> pipe = pipeline(d, lib, @"scene_fs", MTLPixelFormatRGBA16Float, true);
    void *ds = pm_depth_state_create(d, 1, 0, 1);
    void *color = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, BW, BH));
    void *depth = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, BW, BH));
    void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, BW, BH));
    char *buf = calloc(1, 1 << 16);
    for (int view = 0; view < 2; view++) {
        Cam cam; PMSkyParams k = blocks[0].sky;
        scene_camera(0, BW, BH, &cam, &k);
        if (view == 1) { // looking up: all sky, the worst case
            simd_float3 fwd = simd_normalize((simd_float3){ k.sun[0], 2.5f, k.sun[2] });
            cam.vp = camera_vp(fwd, 70.0f * (float)M_PI / 180.0f, (float)BW / BH);
            simd_float4x4 inv = simd_inverse(cam.vp);
            memcpy(k.invViewProj, &inv, 64);
        }
        float clear[4] = { k.fog[0], k.fog[1], k.fog[2], 0.0f };
        double light[N], sky[N], res[N], grade[N];
        int nl = 0, ns = 0, nr = 0, ng = 0;
        float frame[40] = { 0 };
        for (int i = -3; i < N; i++) {
            for (int mode = 0; mode < 2; mode++) {
                int m = (i & 1) ? 1 - mode : mode; // interleaved, order alternating
                draw_full(d, pipe, ds, color, depth, BW, BH, clear, &k, (int)sizeof(k), &cam, (int)sizeof(cam));
                submit_and_wait(d, seq);
                pm_pass_timing_reset(d);
                take_span(d, "x", buf);
                if (m == 1) assert(pm_shaders_sky_params(d, &k, (int)sizeof(k)) == 1);
                assert(pm_shaders_light_pass(d, color, depth, m == 1 ? 2 : 0) == 1);
                submit_and_wait(d, seq);
                double ms = take_span(d, m == 1 ? "Pure Metal sky" : "Pure Metal shaders light", buf);
                if (i >= 0 && ms > 0) { if (m == 1) sky[ns++] = ms; else light[nl++] = ms; }
                assert(pm_shaders_resolve_graded(d, color, out8, frame, (uint32_t)i, 1.0f / 255.0f, 0, m == 1 ? blocks[0].grade : NULL) == 1);
                submit_and_wait(d, seq);
                ms = take_span(d, m == 1 ? "Pure Metal grading" : "Pure Metal shaders resolve", buf);
                if (ms < 0 && m == 0) ms = take_span(d, "Pure Metal upscale", buf);
                if (i >= 0 && ms > 0) { if (m == 1) grade[ng++] = ms; else res[nr++] = ms; }
            }
        }
        CHECK(nl > N / 2 && ns > N / 2 && nr > N / 2 && ng > N / 2, "timings missing (%d %d %d %d)", nl, ns, nr, ng);
        qsort(light, nl, sizeof(double), cmpd); qsort(sky, ns, sizeof(double), cmpd); qsort(res, nr, sizeof(double), cmpd); qsort(grade, ng, sizeof(double), cmpd);
        printf("  %s %dx%d %s: light pass %.3f ms (p10 %.3f p90 %.3f), with sky %.3f ms (p10 %.3f p90 %.3f): sky +%.3f ms; resolve %.3f ms, graded %.3f ms: grading +%.3f ms; sky + grading +%.3f ms\n",
               d->m4 ? "Metal 4" : "Metal 3", BW, BH, view ? "all sky (looking up)" : "noon view (about 80% sky)", light[nl / 2], light[nl / 10], light[nl * 9 / 10],
               sky[ns / 2], sky[ns / 10], sky[ns * 9 / 10], sky[ns / 2] - light[nl / 2], res[nr / 2], grade[ng / 2], grade[ng / 2] - res[nr / 2],
               sky[ns / 2] - light[nl / 2] + grade[ng / 2] - res[nr / 2]);
    }
    free(buf);
    pm_release(color); pm_release(depth); pm_release(out8); pm_release(ds);
}

int main(void) {
    @autoreleasepool {
        const char *dir = getenv("PM_SKY_DIR");
        CHECK(dir, "set PM_SKY_DIR to the directory TestSkyModel wrote");
        load_blocks(dir);
        for (int m4 = 0; m4 <= 1; m4++) {
            PMDevice *d = pm_device_create(1, m4);
            if (!d) { printf("SKIP %s (Metal unavailable)\n", m4 ? "Metal 4" : "Metal 3"); continue; }
            if (m4 && !d->m4) { printf("SKIP Metal 4 (%s)\n", d->m4Reason); pm_device_destroy(d); continue; }
            uint64_t seq = 0;
            NSError *err = nil;
            id<MTLLibrary> lib = pm_new_library(d, scene_source(), shaders_safe_options(), &err);
            CHECK(lib, "scene library: %s", err.localizedDescription.UTF8String);
            for (int s = 0; s < NSCENES; s++) test_panorama(d, &seq, lib, s, m4 ? NULL : dir);
            for (int s = 0; s < NSCENES; s++) test_view(d, &seq, lib, s, m4 ? NULL : dir);
            test_rainbow(d, &seq, lib, m4 ? NULL : dir);
            test_grading(d, &seq);
            test_hdr_weight(d, &seq);
            if (!getenv("PM_SKY_BENCH") || strcmp(getenv("PM_SKY_BENCH"), "0") != 0) bench(d, &seq, lib);
            pm_wait_idle(d);
            pm_device_destroy(d);
            printf("PASS shaders sky and grading (%s)\n", m4 ? "Metal 4" : "Metal 3");
        }
        return 0;
    }
}
