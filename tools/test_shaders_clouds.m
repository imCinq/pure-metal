// Offscreen regression for the Shaders phase 7 volumetric clouds and cloud shadows, on the real entry points (the file includes puremetal.m), Metal 3 and Metal 4;
// run it with the debug layer. The sky, grading and cloud parameter blocks come from the Java models (tools/TestCloudModel.java writes noon, golden, sunset,
// night, rain and new moon to a directory: PM_CLOUD_DIR). The world is a flat ground (packed light, vanilla style fog) under the analytic sky; the cloud passes
// run after the light pass exactly as in the game (pm_shaders_cloud_params, pm_shaders_cloud_shadow, pm_shaders_clouds). Checks:
//   1. coverage: the fraction of the cloud plane (at a height where the profile is 1) with density > 0 equals the weather value, 0..1 (linear, from the real
//      density function and noise textures);
//   2. no horizon stripes or combing: over many frames with sub-pixel camera motion the converged image has no row or column pattern near the horizon (second
//      difference energy against the smooth image) and frame to frame changes stay below a fraction of an 8-bit step;
//   3. history: a reset frame is the trace alone, a normal frame blends, a changed march limit (disocclusion) rejects per pixel;
//   4. no halo: terrain in front of the clouds is untouched next to its silhouette, the sky next to it has the clouds of a view without the terrain;
//   5. views from below, inside and above the slab have clouds where they must;
//   6. rain: more and darker clouds than the clear noon; 7. night: dark, moonlit (the full moon lights more than the new moon);
//   8. NaN and infinity are never written (garbage parameter blocks are refused, extreme cameras give finite output);
//   9. cloud shadow map: world locked under camera motion (sub texel moves give the same shadow at the same world point), smooth under wind;
//  10. GPU cost per pass at 2940 x 1846 on a realistic view (PM_CLOUD_BENCH=0 skips), Medium and High, interleaved, medians;
//  11. look images (PM_CLOUD_OUT): noon, golden hour, sunset, night, rain, looking up, the horizon, inside and above the slab, each beside a vanilla style box
//      cloud layer (PM_VANILLA_CLOUDS: the game's textures/environment/clouds.png), and one overview.
// clang -fobjc-arc -O2 -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface -framework CoreGraphics -framework ImageIO tools/test_shaders_clouds.m -o /tmp/pm-shaders-clouds
// MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog PM_CLOUD_DIR=/path/to/blocks PM_CLOUD_OUT=/path/to/images /tmp/pm-shaders-clouds
#include "../src/main/native/puremetal.m"
#include <ImageIO/ImageIO.h>
#include <assert.h>
#include <math.h>
#include <simd/simd.h>
#include <stdio.h>
#include <string.h>

#define CHECK(cond, ...) do { if (!(cond)) { fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); exit(1); } } while (0)

#define NBAND 5
#define BAND_ERR_MAX 0.12
#define BAND_STEP_EXTRA 0.0005
enum { NOON, GOLDEN, SUNSET, NIGHT, RAIN, NEWMOON, DAY10000, RAIN10000, NSCENES };
static const char *SCENES[NSCENES] = { "noon", "golden", "sunset", "night", "rain", "newmoon", "day10000", "rain10000" };
typedef struct { PMSkyParams sky; float grade[12]; PMCloudParams cloud[2]; } SceneBlock;
static SceneBlock blocks[NSCENES];
static uint8_t vanillaMask[256 * 256];
static int haveVanilla;

static void submit_and_wait(PMDevice *d, uint64_t *seq) {
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    pm_submit(d, ++(*seq));
    int ok = pm_wait(d, *seq, 10000000000LL) && !pm_device_failed(d);
    if (!ok) { char msg[512] = ""; pm_device_last_error(d, msg, sizeof(msg)); fprintf(stderr, "submit_and_wait failed after %.2f s: %s\n", CFAbsoluteTimeGetCurrent() - t0, msg[0] ? msg : "(timeout, no device error)"); }
    assert(ok);
}

static id<MTLTexture> make_tex(PMDevice *d, MTLPixelFormat fmt, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return [DEV_MTL(d) newTextureWithDescriptor:td];
}

static float h2f(uint16_t bits) { _Float16 h; memcpy(&h, &bits, 2); return (float)h; }

static void load_blocks(const char *dir) {
    for (int i = 0; i < NSCENES; i++) {
        char path[1024];
        snprintf(path, sizeof(path), "%s/%s.bin", dir, SCENES[i]);
        FILE *f = fopen(path, "rb");
        CHECK(f, "missing %s (run TestCloudModel with this directory first)", path);
        CHECK(fread(&blocks[i], 1, sizeof(SceneBlock), f) == sizeof(SceneBlock), "short %s", path);
        fclose(f);
    }
}

static void load_vanilla(void) {
    const char *path = getenv("PM_VANILLA_CLOUDS");
    if (!path) return;
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
    CGImageSourceRef src = CGImageSourceCreateWithURL(url, NULL);
    CFRelease(url);
    if (!src) return;
    CGImageRef img = CGImageSourceCreateImageAtIndex(src, 0, NULL);
    CFRelease(src);
    if (!img || CGImageGetWidth(img) != 256 || CGImageGetHeight(img) != 256) { if (img) CGImageRelease(img); return; }
    uint8_t *rgba = calloc(256 * 256, 4);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(rgba, 256, 256, 8, 256 * 4, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGContextDrawImage(ctx, CGRectMake(0, 0, 256, 256), img);
    for (int i = 0; i < 256 * 256; i++) vanillaMask[i] = rgba[i * 4 + 3] > 127;
    CGContextRelease(ctx); CGColorSpaceRelease(cs); CGImageRelease(img); free(rgba);
    haveVanilla = 1;
}

// Camera: reverse Z perspective (near 1, far 0), looking along `fwd`, flipped in y to the convention of the game's effective matrix (pixel row 0 at ndc y -1).
static simd_float4x4 camera_vp(simd_float3 fwd, float fovY, float aspect) {
    fwd = simd_normalize(fwd);
    simd_float3 right = simd_normalize(simd_cross(fwd, (simd_float3){ 0, 1, 0 }));
    simd_float3 up = simd_cross(right, fwd);
    simd_float4x4 view = simd_matrix(
        (simd_float4){ right.x, up.x, -fwd.x, 0 }, (simd_float4){ right.y, up.y, -fwd.y, 0 },
        (simd_float4){ right.z, up.z, -fwd.z, 0 }, (simd_float4){ 0, 0, 0, 1 });
    float n = 0.05f, fa = 2000.0f, t = tanf(fovY * 0.5f);
    simd_float4x4 proj = simd_matrix(
        (simd_float4){ 1.0f / (t * aspect), 0, 0, 0 }, (simd_float4){ 0, -1.0f / t, 0, 0 },
        (simd_float4){ 0, 0, n / (fa - n), -1 }, (simd_float4){ 0, 0, n * fa / (fa - n), 0 });
    return simd_mul(proj, view);
}

// The scene: ground (packed light, distance fog to the render distance) and sky (fog color plus a sun or moon sprite), optionally a wall (halo test). Vanilla style
// clouds: 12 block cells of the game's cloud texture, 4 blocks thick at the cloud height, shaded per face, alpha 0.8, faded to the cloud distance.
static NSString *scene_source(void) {
    return @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     PM_SKY_FN
     "struct V { float4 pos [[position]]; };\n"
     "vertex V scene_vs(uint vid [[vertex_id]]) {\n"
     "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
     "  V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;\n"
     "}\n"
     "struct Cam { float4x4 vp; float4 a; float4 b; float4 wall; };\n"   // a: camera height over the ground, render distance, fog start; b: sun, moon sprite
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
     "  float tw = 1e9;\n"
     // the wall: the half space x > wall.x (camera relative), up to wall.y blocks above the camera, across the whole view (a silhouette edge against the sky)
     "  if (cam.wall.w > 0.5 && dir.x > 1e-4) { float tx = cam.wall.x / dir.x; if (dir.y * tx < cam.wall.y && (cam.wall.z <= 0.0 || abs(dir.z * tx) < cam.wall.z)) tw = tx; }\n"
     "  SO o;\n"
     "  float tt = min(t, tw);\n"
     "  if (tt < cam.a.y) {\n"
     "    float3 p = dir * tt;\n"
     "    float4 clip = cam.vp * float4(p, 1.0);\n"
     "    o.depth = clip.z / clip.w;\n"
     "    float2 b = floor(tw < t ? p.yz : p.xz);\n"
     "    float chk = fract(sin(dot(b, float2(12.9898, 78.233))) * 43758.5453);\n"
     "    float3 base = (tw < t ? float3(0.45, 0.42, 0.40) : float3(0.36, 0.55, 0.22)) * (0.85 + 0.15 * chk);\n"
     "    float fogv = clamp((length(p.xz) - cam.a.z) / (cam.a.y - cam.a.z), 0.0, 1.0);\n"
     "    o.color = float4(mix(base, k.fog.rgb, fogv), float(15u << 3u) / 255.0);\n"
     "  } else {\n"
     "    o.depth = 0.0;\n"
     "    float3 c = k.fog.rgb;\n"
     "    c += float3(1.0, 0.92, 0.70) * (sprite(dir, k.sun.xyz, 0.08) * cam.b.x);\n"
     "    c += float3(0.80, 0.82, 0.85) * (sprite(dir, k.moon.xyz, 0.06) * cam.b.y);\n"
     "    o.color = float4(c, 0.0);\n"
     "  }\n"
     "  return o;\n"
     "}\n"
     // Vanilla style clouds over the finished image: march the 12 block cells of the slab [h, h + 4] (camera at height cam.b.w), first filled cell wins.
     "struct VC { float4 color; float4 misc; };\n"   // color: vanilla cloud color x alpha; misc: x camera height, y cloud height, z cloud distance
     "fragment float4 vanilla_fs(V in [[stage_in]], float4 dst [[color(0)]], texture2d<float, access::read> depth [[texture(0)]], constant PMSky &k [[buffer(0)]],\n"
     "                           constant VC &v [[buffer(1)]], device const uchar *mask [[buffer(2)]]) {\n"
     "  float3 dir = pm_sky_view_dir(in.pos.xy, k);\n"
     "  float z = depth.read(uint2(in.pos.xy)).x;\n"
     "  float D = 1e9;\n"
     "  if (z > 0.0) { float2 ndc = in.pos.xy / k.size.xy * 2.0 - 1.0; float4 h = k.invViewProj * float4(ndc, z, 1.0); D = length(h.xyz / h.w); }\n"
     "  float y0 = v.misc.y - v.misc.x, y1 = y0 + 4.0;\n"
     "  if (abs(dir.y) < 1e-5) return dst;\n"
     "  float ta = y0 / dir.y, tb = y1 / dir.y;\n"
     "  float t0 = max(min(ta, tb), 0.0), t1 = min(max(ta, tb), min(D, v.misc.z));\n"
     "  if (t1 <= t0) return dst;\n"
     "  float t = t0; float3 n = float3(0, dir.y > 0.0 ? -1.0 : 1.0, 0);\n"
     "  if (ta < 0.0 && tb < 0.0) return dst;\n"
     "  for (int i = 0; i < 400 && t < t1; i++) {\n"
     "    float3 p = dir * (t + 1e-3) + float3(1000.5, 0.0, -300.25);\n"
     "    int cx = int(floor(p.x / 12.0)), cz = int(floor(p.z / 12.0));\n"
     "    if (mask[(uint(cz) & 255u) * 256u + (uint(cx) & 255u)] != 0) {\n"
     "      float shade = n.y > 0.5 ? 1.0 : (n.y < -0.5 ? 0.7 : (abs(n.x) > 0.5 ? 0.9 : 0.8));\n"
     "      float fogA = 1.0 - clamp(t / v.misc.z, 0.0, 1.0);\n"
     "      return float4(mix(dst.rgb, v.color.rgb * shade, v.color.a * fogA), dst.a);\n"
     "    }\n"
     "    float nx = dir.x > 0.0 ? (float(cx) + 1.0) * 12.0 : float(cx) * 12.0;\n"
     "    float nz = dir.z > 0.0 ? (float(cz) + 1.0) * 12.0 : float(cz) * 12.0;\n"
     "    float tx = abs(dir.x) > 1e-6 ? (nx - p.x) / dir.x : 1e9, tz = abs(dir.z) > 1e-6 ? (nz - p.z) / dir.z : 1e9;\n"
     "    if (tx < tz) { t += tx; n = float3(dir.x > 0.0 ? -1.0 : 1.0, 0, 0); } else { t += tz; n = float3(0, 0, dir.z > 0.0 ? -1.0 : 1.0); }\n"
     "  }\n"
     "  return dst;\n"
     "}\n"
     ;
}
static NSString *probe_source(void) {
    return @""
     // Coverage probe: the real density at (x, z) on the plane hn (one pixel per sample), with the weather replaced by a constant coverage when cov >= 0.
     "struct CovP { float4 a; };\n"   // a: x coverage (or -1: the weather map), y hn, z sample spacing (blocks), w row offset
     "fragment float cov_fs(V in [[stage_in]], texture3d<float> shape [[texture(0)]], texture3d<float> detail [[texture(1)]], texture2d<float> weather [[texture(2)]],\n"
     "                      constant CloudP &c [[buffer(0)]], constant CovP &q [[buffer(1)]]) {\n"
     "  float2 n = (floor(in.pos.xy) + float2(0.37, q.a.w)) * q.a.z;\n"
     "  float h = c.slab.x + q.a.y * c.slab.y;\n"
     "  float cv = q.a.x >= 0.0 ? q.a.x : cl_cover(c, weather, n);\n"
     "  return cl_density(c, shape, detail, n, h, q.a.y, cv, c.cov.w, 24.0);\n"
     "}\n"
     "fragment float weather_fs(V in [[stage_in]], texture2d<float> weather [[texture(2)]], constant CloudP &c [[buffer(0)]], constant CovP &q [[buffer(1)]]) {\n"
     "  float2 n = (floor(in.pos.xy) + float2(0.37, q.a.w)) * q.a.z;\n"
     "  return cl_cover(c, weather, n);\n"
     "}\n"
     // High-step reference cloud shadow march (512 steps) for low-sun banding regression.
     "fragment float shadow_ref_fs(V in [[stage_in]], texture3d<float> shape [[texture(0)]], texture2d<float> weather [[texture(1)]], constant CloudP &c [[buffer(0)]]) {\n"
     "  float3 L = c.shadowL.xyz;\n"
     "  float texel = 1.0 / (c.shadow.z * 256.0);\n"
     "  float2 q = c.shadow.xy + (floor(in.pos.xy) + 0.5) * texel + c.cam.xz - c.wind.xy;\n"
     "  float B = c.slab.x, H = c.slab.y, ly = max(L.y, 0.03), len = H / ly;\n"
     "  uint n = 512u; float invN = 1.0 / float(n), ds = len * invN;\n"
     "  float2 dnx = L.xz * ds; float dh = ly * ds;\n"
     "  float3 dShapeUV = float3(dnx * c.scales.x, dh * c.scales.y); float2 dWeathUV = dnx * c.scales.w;\n"
     "  float2 nx0 = q - 0.25 * texel + L.xz * (0.25 * ds), nx1 = q + 0.25 * texel + L.xz * (0.75 * ds);\n"
     "  float3 sUV0 = float3(nx0 * c.scales.x, (B + 0.25 * dh) * c.scales.y), sUV1 = float3(nx1 * c.scales.x, (B + 0.75 * dh) * c.scales.y);\n"
     "  float2 wUV0 = nx0 * c.scales.w, wUV1 = nx1 * c.scales.w;\n"
     "  float covX = c.cov.x, covY = c.cov.y, tau = 0.0;\n"
     "  for (uint i = 0u; i < n; i++) {\n"
     "    float hn0 = (float(i) + 0.25) * invN, pr0 = cl_profile(hn0);\n"
     "    if (pr0 > 0.0) { float prof0 = saturate(covX + (weather.sample(cl_rep, wUV0).x - 0.5) * covY) * pr0; if (prof0 > 0.0) { float e0 = shape.sample(cl_rep, sUV0).x - (1.0 - prof0); if (e0 > 0.0) tau += saturate(e0 * 10.0) * (0.75 + 0.25 * hn0); } }\n"
     "    float hn1 = (float(i) + 0.75) * invN, pr1 = cl_profile(hn1);\n"
     "    if (pr1 > 0.0) { float prof1 = saturate(covX + (weather.sample(cl_rep, wUV1).x - 0.5) * covY) * pr1; if (prof1 > 0.0) { float e1 = shape.sample(cl_rep, sUV1).x - (1.0 - prof1); if (e1 > 0.0) tau += saturate(e1 * 10.0) * (0.75 + 0.25 * hn1); } }\n"
     "    sUV0 += dShapeUV; sUV1 += dShapeUV; wUV0 += dWeathUV; wUV1 += dWeathUV;\n"
     "  }\n"
     "  float tr = exp(-tau * (0.5 * ds * c.cov.z));\n"
     "  return cl_fin(tr) ? tr : 1.0;\n"
     "}\n";
}

typedef struct { simd_float4x4 vp; float a[4]; float b[4]; float wall[4]; } Cam;
typedef struct { float color[4]; float misc[4]; } VanillaP;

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
    CGContextRef ctx = CGBitmapContextCreate((void *)rgba, w, h, 8, (size_t)w * 4, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(dst, img, NULL);
    CHECK(CGImageDestinationFinalize(dst), "png %s", path);
    CFRelease(dst); CFRelease(url); CGImageRelease(img); CGContextRelease(ctx); CGColorSpaceRelease(cs);
}

static void draw_full(PMDevice *d, id<MTLRenderPipelineState> pipe, void *depthState, void *color, void *depth, int w, int h, const float clear[4],
                      const void *b0, int n0, const void *b1, int n1, bool load) {
    void *colors[1] = { color };
    int ld[1] = { load ? 0 : 1 };
    assert(pm_pass_begin(d, 1, colors, ld, clear, depth, depth ? 1 : 0, 0.0, w, h, 0, 0, w, h, "scene") == 1);
    pm_pass_set_pipeline(d, (__bridge void *)pipe, depthState, 0, 0, 0.0f, 0.0f);
    pm_pass_set_viewport(d, 0, 0, w, h);
    if (b0) pm_pass_set_bytes(d, b0, n0, 0);
    if (b1) pm_pass_set_bytes(d, b1, n1, 1);
    pm_pass_draw(d, 0, 3, 1, 0, 0);
    pm_pass_end(d);
}

static float luma3(const float *c) { return 0.2126f * c[0] + 0.7152f * c[1] + 0.0722f * c[2]; }

// ---- view setup -----------------------------------------------------------------------------------------------------------------------------------------
typedef struct {
    const char *name;
    int scene;
    float yaw;      // radians relative to the light's azimuth (sun, or moon at night)
    float pitch;    // radians
    float camY;     // camera height (world)
    int high;
} View;

typedef struct {
    Cam cam;
    PMSkyParams k;
    PMCloudParams c;
    float clear[4];
} Frame;

static simd_float3 view_dir(const View *v, const PMSkyParams *k) {
    simd_float3 body = v->scene == NIGHT || v->scene == NEWMOON ? (simd_float3){ k->moon[0], k->moon[1], k->moon[2] } : (simd_float3){ k->sun[0], k->sun[1], k->sun[2] };
    float az = atan2f(body.z, body.x) + v->yaw;
    return simd_normalize((simd_float3){ cosf(az) * cosf(v->pitch), sinf(v->pitch), sinf(az) * cosf(v->pitch) });
}

// Fills the scene camera, the sky block and the cloud block of a view at a render size (the full cloud pipeline of the game: the same inverse view-projection
// for the depth and the trace, no jitter).
static void setup_frame(const View *v, int w, int h, simd_float3 fwd, Frame *f) {
    memset(f, 0, sizeof(*f));
    f->k = blocks[v->scene].sky;
    f->c = blocks[v->scene].cloud[v->high == 1 ? 1 : 0]; // high: 0 Medium, 1 Ultra (the top tier's parameters, half resolution), 2 High (Medium's parameters, half resolution)
    simd_float4x4 vp = camera_vp(fwd, 70.0f * (float)M_PI / 180.0f, (float)w / h);
    simd_float4x4 inv = simd_inverse(vp);
    f->cam.vp = vp;
    memcpy(f->k.invViewProj, &inv, 64);
    f->k.size[0] = w; f->k.size[1] = h;
    float renderDist = 512.0f;
    f->cam.a[0] = v->camY - 64.0f; f->cam.a[1] = renderDist; f->cam.a[2] = renderDist * 0.9f;
    f->cam.b[0] = v->scene == RAIN || v->scene == NIGHT || v->scene == NEWMOON ? 0.0f : 1.0f;
    f->cam.b[1] = v->scene == NIGHT ? 1.0f : 0.0f;
    memcpy(f->c.invViewProj, &inv, 64);
    memcpy(f->c.viewProj, &vp, 64);
    memcpy(f->c.prevViewProj, &vp, 64);
    f->c.cam[1] = v->camY;
    f->c.size[0] = (float)(v->high ? fmax(ceil(w / 2.0), fmin(w, 480)) : fmax(ceil(w / 4.0), fmin(w, 480)));
    f->c.size[1] = (float)(v->high ? fmax(ceil(h / 2.0), fmin(h, 270)) : fmax(ceil(h / 4.0), fmin(h, 270)));
    f->c.size[2] = w; f->c.size[3] = h;
    f->c.haze[0] = renderDist;
    f->c.delta[0] = f->c.delta[1] = f->c.delta[2] = 0.0f;
    f->c.wind[2] = f->c.wind[3] = 0.0f;
    // The cloud shadow map follows the camera height of the view.
    float ly = fmaxf(f->c.shadowL[1], 0.03f);
    float refY = fminf(v->camY, f->c.slab[0] - 64.0f);
    float t = (f->c.slab[0] - refY) / ly;
    f->c.shadow[0] = floorf((f->c.cam[0] + f->c.shadowL[0] * t) / 4.0f) * 4.0f - 512.0f - f->c.cam[0];
    f->c.shadow[1] = floorf((f->c.cam[2] + f->c.shadowL[2] * t) / 4.0f) * 4.0f - 512.0f - f->c.cam[2];
    if (getenv("PM_CLOUD_X_LIGHT")) f->c.march[2] = atof(getenv("PM_CLOUD_X_LIGHT"));
    if (getenv("PM_CLOUD_X_STEPS")) f->c.march[1] = atof(getenv("PM_CLOUD_X_STEPS"));
    f->clear[0] = f->k.fog[0]; f->clear[1] = f->k.fog[1]; f->clear[2] = f->k.fog[2]; f->clear[3] = 0.0f;
}

typedef struct {
    id<MTLLibrary> lib;
    id<MTLRenderPipelineState> scene, vanilla;
    void *ds;
} Ctx;

static void wait_noise(PMDevice *d, uint64_t *seq) {
    for (int i = 0; i < 2000 && !pm_shaders_clouds_ready(d); i++) usleep(5000);
    CHECK(pm_shaders_clouds_ready(d), "the cloud noise was not built in time");
    // Upload: the first cloud pass uploads; a dummy shadow pass with a staged block is the cheapest way.
    (void)seq;
}

// Draws the scene and runs the light pass with the sky and the clouds (frames times, the history accumulating; the first frame resets). Returns 1 when the
// clouds were composited on the last frame.
static int render_clouds(PMDevice *d, uint64_t *seq, Ctx *x, Frame *f, void *color, void *depth, int w, int h, int frames, int firstFrame, bool resetFirst) {
    int ok = 0;
    for (int i = 0; i < frames; i++) {
        draw_full(d, x->scene, x->ds, color, depth, w, h, f->clear, &f->k, (int)sizeof(f->k), &f->cam, (int)sizeof(f->cam), false);
        CHECK(pm_shaders_sky_params(d, &f->k, (int)sizeof(f->k)) == 1, "sky params");
        CHECK(pm_shaders_light_pass(d, color, depth, 2) == 1, "light pass");
        PMCloudParams c = f->c;
        c.march[3] = fmodf((float)(firstFrame + i) * 0.6180339887f, 1.0f);
        c.delta[3] = (i == 0 && resetFirst) ? 1.0f : 0.0f;
        CHECK(pm_shaders_cloud_params(d, &c, (int)sizeof(c), &f->k, (int)sizeof(f->k)) == 1, "cloud params");
        pm_shaders_cloud_shadow(d);
        ok = pm_shaders_clouds(d, color, depth);
        submit_and_wait(d, seq);
    }
    return ok;
}

static void vanilla_pass(PMDevice *d, Ctx *x, Frame *f, const View *v, void *color, void *depth, void *maskBuf, int w, int h) {
    VanillaP vp;
    float cc[3] = { 1, 1, 1 };
    if (v->scene == SUNSET) { cc[0] = cc[1] = 0.687f; cc[2] = 0.705f; }
    if (v->scene == NIGHT || v->scene == NEWMOON) { cc[0] = cc[1] = 0.098f; cc[2] = 0.149f; }
    if (v->scene == RAIN) { cc[0] = cc[1] = cc[2] = 0.55f; }
    for (int i = 0; i < 3; i++) vp.color[i] = cc[i];
    vp.color[3] = 0.8f;
    vp.misc[0] = v->camY; vp.misc[1] = 192.33f; vp.misc[2] = 2048.0f; vp.misc[3] = 0;
    void *colors[1] = { color };
    int ld[1] = { 0 };
    float clear[4] = { 0 };
    assert(pm_pass_begin(d, 1, colors, ld, clear, NULL, 0, 0.0, w, h, 0, 0, w, h, "vanilla clouds") == 1);
    pm_pass_set_pipeline(d, (__bridge void *)x->vanilla, NULL, 0, 0, 0.0f, 0.0f);
    pm_pass_set_viewport(d, 0, 0, w, h);
    pm_pass_set_bytes(d, &f->k, (int)sizeof(f->k), 0);
    pm_pass_set_bytes(d, &vp, (int)sizeof(vp), 1);
    int kinds[2] = { 0, 1 }, idx[2] = { 2, 0 };
    void *objs[2] = { maskBuf, depth };
    uint64_t offs[2] = { 0, 0 };
    pm_pass_bind(d, 2, kinds, idx, objs, offs);
    pm_pass_draw(d, 0, 3, 1, 0, 0);
    pm_pass_end(d);
}

static void readback16(PMDevice *d, uint64_t *seq, void *tex, int w, int h, float *out) {
    void *rb = pm_buffer_create(d, (size_t)w * h * 8);
    pm_copy_texture_to_buffer(d, tex, 0, 0, 0, 0, w, h, rb, 0, w * 8);
    submit_and_wait(d, seq);
    const uint16_t *p = pm_buffer_contents(rb);
    for (size_t i = 0; i < (size_t)w * h * 4; i++) out[i] = h2f(p[i]);
    pm_release(rb);
}

static void graded8(PMDevice *d, uint64_t *seq, void *tex, void *out8, int w, int h, int scene, uint8_t *out) {
    void *rb = pm_buffer_create(d, (size_t)w * h * 4);
    float frame[40] = { 0 };
    assert(pm_shaders_resolve_graded(d, tex, out8, frame, 3, 1.0f / 255.0f, 0, blocks[scene].grade) == 1);
    pm_copy_texture_to_buffer(d, out8, 0, 0, 0, 0, w, h, rb, 0, w * 4);
    submit_and_wait(d, seq);
    memcpy(out, pm_buffer_contents(rb), (size_t)w * h * 4);
    pm_release(rb);
}

static void check_finite(const float *px, size_t n, const char *what) {
    for (size_t i = 0; i < n * 4; i++) CHECK(isfinite(px[i]) && px[i] >= 0.0f, "%s: non-finite or negative value at %zu (%f)", what, i / 4, px[i]);
}

// ---- 1: coverage ----------------------------------------------------------------------------------------------------------------------------------------
static void test_coverage(PMDevice *d, uint64_t *seq, Ctx *x) {
    enum { CW = 512, CH = 512 };
    id<MTLRenderPipelineState> pipe = pipeline(d, x->lib, @"cov_fs", MTLPixelFormatR32Float, false);
    id<MTLRenderPipelineState> wpipe = pipeline(d, x->lib, @"weather_fs", MTLPixelFormatR32Float, false);
    void *t = pm_retain(make_tex(d, MTLPixelFormatR32Float, CW, CH));
    void *rb = pm_buffer_create(d, CW * CH * 4);
    PMCloudParams c = blocks[NOON].cloud[0];
    float worst = 0.0f;
    printf("  %s coverage (fraction with density > 0 at a full profile height, constant weather):", d->m4 ? "Metal 4" : "Metal 3");
    for (int s = 0; s <= 10; s++) {
        float cov = s / 10.0f;
        float frac = 0.0f;
        for (int hi = 0; hi < 2; hi++) {
            struct { float a[4]; } q = { { cov, hi ? 0.25f : 0.12f, 7.31f, 0.71f } };
            void *colors[1] = { t };
            int ld[1] = { 1 };
            float clear[4] = { 0 };
            assert(pm_pass_begin(d, 1, colors, ld, clear, NULL, 0, 0.0, CW, CH, 0, 0, CW, CH, "coverage") == 1);
            pm_pass_set_pipeline(d, (__bridge void *)pipe, NULL, 0, 0, 0.0f, 0.0f);
            pm_pass_set_viewport(d, 0, 0, CW, CH);
            pm_pass_set_bytes(d, &c, (int)sizeof(c), 0);
            pm_pass_set_bytes(d, &q, (int)sizeof(q), 1);
            int kinds[3] = { 1, 1, 1 }, idx[3] = { 0, 1, 2 };
            void *objs[3] = { d->shCloudShape, d->shCloudDetail, d->shCloudWeather };
            uint64_t offs[3] = { 0, 0, 0 };
            pm_pass_bind(d, 3, kinds, idx, objs, offs);
            pm_pass_draw(d, 0, 3, 1, 0, 0);
            pm_pass_end(d);
            pm_copy_texture_to_buffer(d, t, 0, 0, 0, 0, CW, CH, rb, 0, CW * 4);
            submit_and_wait(d, seq);
            const float *v = pm_buffer_contents(rb);
            int on = 0;
            for (int i = 0; i < CW * CH; i++) { CHECK(isfinite(v[i]) && v[i] >= 0.0f && v[i] <= 1.0f, "density out of range"); on += v[i] > 0.0f; }
            frac += (float)on / (CW * CH) * 0.5f;
        }
        worst = fmaxf(worst, fabsf(frac - cov));
        printf(" %.1f->%.3f", cov, frac);
    }
    printf("; worst error %.3f\n", worst);
    CHECK(worst < 0.03f, "coverage is not linear in the weather value (worst error %.3f)", worst);
    // With the weather map: the covered fraction equals the mean of the local coverage.
    struct { float a[4]; } q = { { -1.0f, 0.3f, 41.3f, 0.5f } };
    double sumCov = 0.0, sumOn = 0.0;
    for (int pass = 0; pass < 2; pass++) {
        void *colors[1] = { t };
        int ld[1] = { 1 };
        float clear[4] = { 0 };
        assert(pm_pass_begin(d, 1, colors, ld, clear, NULL, 0, 0.0, CW, CH, 0, 0, CW, CH, "coverage") == 1);
        pm_pass_set_pipeline(d, (__bridge void *)(pass ? wpipe : pipe), NULL, 0, 0, 0.0f, 0.0f);
        pm_pass_set_viewport(d, 0, 0, CW, CH);
        pm_pass_set_bytes(d, &c, (int)sizeof(c), 0);
        pm_pass_set_bytes(d, &q, (int)sizeof(q), 1);
        int kinds[3] = { 1, 1, 1 }, idx[3] = { 0, 1, 2 };
        void *objs[3] = { d->shCloudShape, d->shCloudDetail, d->shCloudWeather };
        uint64_t offs[3] = { 0, 0, 0 };
        pm_pass_bind(d, 3, kinds, idx, objs, offs);
        pm_pass_draw(d, 0, 3, 1, 0, 0);
        pm_pass_end(d);
        pm_copy_texture_to_buffer(d, t, 0, 0, 0, 0, CW, CH, rb, 0, CW * 4);
        submit_and_wait(d, seq);
        const float *v = pm_buffer_contents(rb);
        for (int i = 0; i < CW * CH; i++) { if (pass) sumCov += v[i]; else sumOn += v[i] > 0.0f; }
    }
    double fOn = sumOn / (CW * CH), fCov = sumCov / (CW * CH);
    printf("  %s with the weather map (%.0f blocks across): covered %.3f, mean local coverage %.3f\n", d->m4 ? "Metal 4" : "Metal 3", CW * 41.3, fOn, fCov);
    CHECK(fabs(fOn - fCov) < 0.03, "covered fraction %.3f differs from the mean weather coverage %.3f", fOn, fCov);
    pm_release(t); pm_release(rb);
}


// ---- shared helpers for the image tests ------------------------------------------------------------------------------------------------------------------
enum { TW = 480, TH = 270 };
typedef struct { void *color, *depth; float *px, *base; } Img;

static void img_init(PMDevice *d, Img *m) {
    m->color = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, TW, TH));
    m->depth = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, TW, TH));
    m->px = malloc(sizeof(float) * TW * TH * 4);
    m->base = malloc(sizeof(float) * TW * TH * 4);
}
static void img_free(Img *m) { pm_release(m->color); pm_release(m->depth); free(m->px); free(m->base); }

// The scene and light pass without clouds (the reference the clouds are measured against).
static void render_base(PMDevice *d, uint64_t *seq, Ctx *x, Frame *f, Img *m) {
    draw_full(d, x->scene, x->ds, m->color, m->depth, TW, TH, f->clear, &f->k, (int)sizeof(f->k), &f->cam, (int)sizeof(f->cam), false);
    assert(pm_shaders_sky_params(d, &f->k, (int)sizeof(f->k)) == 1);
    assert(pm_shaders_light_pass(d, m->color, m->depth, 2) == 1);
    submit_and_wait(d, seq);
    readback16(d, seq, m->color, TW, TH, m->base);
}

// Cloud statistics over the image: fraction of pixels the clouds changed (by more than 2 % of the base luminance plus 0.003) and the mean luminance there.
typedef struct { double covered, lum, maxLum; } Stats;
static Stats cloud_stats(const Img *m) {
    Stats s = { 0, 0, 0 };
    int n = 0;
    for (int i = 0; i < TW * TH; i++) {
        float a = luma3(m->px + i * 4), b = luma3(m->base + i * 4);
        if (fabsf(a - b) > 0.02f * b + 0.003f) { n++; s.lum += a; if (a > s.maxLum) s.maxLum = a; }
    }
    s.covered = (double)n / (TW * TH);
    s.lum = n ? s.lum / n : 0.0;
    return s;
}

static void set_cam_xz(Frame *f, float x, float z) {
    f->c.cam[0] = x; f->c.cam[2] = z;
    float ly = fmaxf(f->c.shadowL[1], 0.03f);
    float t = (f->c.slab[0] - fminf(f->c.cam[1], f->c.slab[0] - 64.0f)) / ly;
    f->c.shadow[0] = floorf((x + f->c.shadowL[0] * t) / 4.0f) * 4.0f - 512.0f - x;
    f->c.shadow[1] = floorf((z + f->c.shadowL[2] * t) / 4.0f) * 4.0f - 512.0f - z;
}

// ---- 2: stripes, combing and flicker ---------------------------------------------------------------------------------------------------------------------
static void test_stability(PMDevice *d, uint64_t *seq, Ctx *x) {
    Img m; img_init(d, &m);
    for (int run = 0; run < 4; run++) {
        int high = run & 1;
        float panPx = run < 2 ? 0.0f : 0.1f;
        View v = { "horizon", NOON, 1.6f, 0.06f, 72.0f, high };
        simd_float3 fwd0 = view_dir(&v, &blocks[NOON].sky);
        Frame f;
        setup_frame(&v, TW, TH, fwd0, &f);
        render_base(d, seq, x, &f, &m);
        render_clouds(d, seq, x, &f, m.color, m.depth, TW, TH, 32, 0, true);
        // 64 more frames, the camera turning by a tenth of a pixel per frame (a slow pan): previous and current view-projection both set, like the game.
        float *prev = malloc(sizeof(float) * TW * TH * 4), *acc = calloc((size_t)TW * TH, sizeof(float));
        double flick = 0.0, flickMax = 0.0;
        int nfl = 0;
        float pix = 70.0f * (float)M_PI / 180.0f / TH;
        simd_float4x4 prevVP;
        memcpy(&prevVP, f.c.viewProj, 64);
        for (int i = 0; i < 64; i++) {
            float yaw = 1.6f + pix * panPx * (i + 1);
            View vi = v; vi.yaw = yaw;
            Frame g;
            setup_frame(&vi, TW, TH, view_dir(&vi, &blocks[NOON].sky), &g);
            memcpy(g.c.prevViewProj, &prevVP, 64);
            memcpy(&prevVP, g.c.viewProj, 64);
            render_clouds(d, seq, x, &g, m.color, m.depth, TW, TH, 1, 32 + i, false);
            readback16(d, seq, m.color, TW, TH, m.px);
            check_finite(m.px, (size_t)TW * TH, "stability");
            if (getenv("PM_CLOUD_TRACE_PX") && run == 0) {
                int tx = 0, ty = 0; sscanf(getenv("PM_CLOUD_TRACE_PX"), "%d,%d", &tx, &ty);
                const float *q = m.px + (ty * TW + tx) * 4;
                float hd[4];
                void *hb = pm_buffer_create(d, 8);
                pm_copy_texture_to_buffer(d, d->shCloudHistD[d->shCloudCur], 0, 0, tx, ty, 1, 1, hb, 0, 8);
                submit_and_wait(d, seq);
                for (int c = 0; c < 4; c++) hd[c] = h2f(((const uint16_t *)pm_buffer_contents(hb))[c]);
                pm_release(hb);
                printf("    frame %d px %d,%d: %.4f %.4f %.4f depth %.1f %.1f %.1f path %.0f\n", i, tx, ty, q[0], q[1], q[2], hd[0], hd[1], hd[2], hd[3]);
            }
            if (i > 0) {
                double sum = 0.0; int n = 0;
                for (int p = 0; p < TW * TH; p++) {
                    float a = luma3(m.px + p * 4), b = luma3(prev + p * 4);
                    if (fabsf(a - luma3(m.base + p * 4)) > 0.01f) { double dl = fabs(a - b) / fmax(b, 0.05); sum += dl; n++; if (dl > flickMax && i > 8) { flickMax = dl; if (getenv("PM_CLOUD_DIFF_PNG")) printf("    worst at %d,%d frame %d: %.4f -> %.4f\n", p % TW, p / TW, i, b, a); } }
                }
                if (n) { flick += sum / n; nfl++; }
            }
            if (i == 63 && getenv("PM_CLOUD_DIFF_PNG")) {
                uint8_t *img = malloc(TW * TH * 2 * 4);
                for (int p = 0; p < TW * TH; p++) {
                    float a = luma3(m.px + p * 4), b = luma3(prev + p * 4);
                    float dv = fminf(fabsf(a - b) / fmaxf(b, 0.05f) * 10.0f, 1.0f);
                    float g = fminf(sqrtf(a), 1.0f);
                    uint8_t *o = img + p * 4, *o2 = img + (TW * TH + p) * 4;
                    o[0] = (uint8_t)(dv * 255); o[1] = o[2] = (uint8_t)(g * 128); o[3] = 255;
                    o2[0] = o2[1] = o2[2] = (uint8_t)(g * 255); o2[3] = 255;
                }
                char path[512]; snprintf(path, sizeof(path), "%s_%d.png", getenv("PM_CLOUD_DIFF_PNG"), run);
                write_png(path, img, TW, TH * 2);
                free(img);
            }
            memcpy(prev, m.px, sizeof(float) * TW * TH * 4);
            for (int p = 0; p < TW * TH; p++) acc[p] += luma3(m.px + p * 4) / 64.0f;
        }
        flick /= nfl;
        // Horizontal stripes (step banding) and combing (column patterns) survive averaging along a whole row or column, real clouds do not: the second
        // difference of the row means (near the horizon) and of the column means, against the mean level.
        // Reference: the same still view marched with 9 block steps (no stripes possible), converged; the pattern is measured on the difference.
        {
            Frame r;
            setup_frame(&v, TW, TH, fwd0, &r);
            r.c.march[0] = 9.0f; r.c.march[1] = 256.0f;   // the same reach (48 x 48 = 9 x 256 blocks)
            pm_shaders_clouds_release(d);
            render_clouds(d, seq, x, &r, m.color, m.depth, TW, TH, 32, 0, true);
            readback16(d, seq, m.color, TW, TH, m.px);
            pm_shaders_clouds_release(d);
            if (panPx == 0.0f) for (int p = 0; p < TW * TH; p++) acc[p] -= luma3(m.px + p * 4);
            else for (int p = 0; p < TW * TH; p++) acc[p] = 0.0f;   // the pan's average is not comparable to a still reference: flicker only
        }
        double e2 = 0.0, eb = 0.0, c2 = 0.0;
        int y0 = TH / 2 - 60, y1 = TH / 2 - 2;
        float rows[TH], cols[TW];
        for (int y = 0; y < TH; y++) { rows[y] = 0; for (int xx = 0; xx < TW; xx++) rows[y] += acc[y * TW + xx] / TW; }
        for (int xx = 0; xx < TW; xx++) { cols[xx] = 0; for (int y = y0; y < y1; y++) cols[xx] += acc[y * TW + xx] / (y1 - y0); }
        for (int y = y0; y < y1; y++) { float dd = rows[y - 1] + rows[y + 1] - 2 * rows[y]; e2 += dd * dd; }
        for (int p = y0 * TW; p < y1 * TW; p++) eb += luma3(m.px + p * 4) * luma3(m.px + p * 4) / TW;
        for (int xx = 1; xx < TW - 1; xx++) { float dd = cols[xx - 1] + cols[xx + 1] - 2 * cols[xx]; c2 += dd * dd; }
        e2 = fmax(e2 / (y1 - y0), c2 / (TW - 2)) / (eb / (y1 - y0));
        double rel = sqrt(e2);
        printf("  %s %s %s: mean frame to frame change %.4f (relative), worst pixel %.3f, row or column pattern %.5f\n", d->m4 ? "Metal 4" : "Metal 3",
               high ? "High" : "Medium", panPx > 0.0f ? "slow pan" : "still", flick, flickMax, rel);
        CHECK(flick < (panPx > 0.0f ? 0.006 : 0.003), "clouds flicker (%.4f)", flick);
        CHECK(flickMax < 0.25, "a pixel sparkles (%.3f)", flickMax);
        CHECK(rel < 0.004, "horizon stripes or combing (%.5f)", rel);
        free(prev); free(acc);
    }
    img_free(&m);
}

// ---- 3: history -----------------------------------------------------------------------------------------------------------------------------------------
static void test_history(PMDevice *d, uint64_t *seq, Ctx *x) {
    Img m; img_init(d, &m);
    View v = { "hist", NOON, 0.6f, 0.22f, 72.0f, 0 };
    Frame f;
    setup_frame(&v, TW, TH, view_dir(&v, &blocks[NOON].sky), &f);
    float *fresh = malloc(sizeof(float) * TW * TH * 4);
    // A reset frame is the trace alone: after 30 frames of history, frame 40 with reset equals frame 40 rendered from nothing.
    render_clouds(d, seq, x, &f, m.color, m.depth, TW, TH, 30, 0, true);
    render_clouds(d, seq, x, &f, m.color, m.depth, TW, TH, 1, 40, true);
    readback16(d, seq, m.color, TW, TH, m.px);
    pm_shaders_clouds_release(d);
    render_clouds(d, seq, x, &f, m.color, m.depth, TW, TH, 1, 40, true);
    readback16(d, seq, m.color, TW, TH, fresh);
    CHECK(memcmp(m.px, fresh, sizeof(float) * TW * TH * 4) == 0, "a reset frame still uses the history");
    // Without the reset the history blends: frames 41 to 44 continue the cycle, so frame 44 traces the same pixels (phase 0: even x and y, the trace is at full
    // resolution here) as a fresh reset frame 44; at those pixels a blended result differs from the fresh trace, an unblended one would equal it.
    render_clouds(d, seq, x, &f, m.color, m.depth, TW, TH, 4, 41, false);
    readback16(d, seq, m.color, TW, TH, m.px);
    pm_shaders_clouds_release(d);
    render_clouds(d, seq, x, &f, m.color, m.depth, TW, TH, 1, 44, true);
    readback16(d, seq, m.color, TW, TH, fresh);
    {
        render_base(d, seq, x, &f, &m);
        int traced = 0, blended = 0;
        for (int y = 0; y < TH; y += 2) for (int xx = 0; xx < TW; xx += 2) {
            int i = y * TW + xx;
            if (luma3(fresh + i * 4) == luma3(m.base + i * 4)) continue; // no cloud
            traced++;
            blended += memcmp(m.px + i * 4, fresh + i * 4, 12) != 0;
        }
        printf("  %s history: %d of %d traced cloud pixels blend with their history\n", d->m4 ? "Metal 4" : "Metal 3", blended, traced);
        CHECK(traced > 1000 && blended > traced * 0.8, "the history is never used (%d of %d)", blended, traced);
    }
    // Disocclusion: a wall stands for 30 frames, then goes (no reset): the sky it uncovers equals a fresh trace there; elsewhere the history stays.
    Frame w = f;
    w.cam.wall[0] = 80.0f; w.cam.wall[1] = 400.0f; w.cam.wall[3] = 1.0f;   // tall enough to hide the clouds on the right
    // put the light direction on the right: yaw so that +x is in view
    View vw = { "wall", NOON, 0.0f, 0.25f, 72.0f, 0 };
    simd_float3 fw = simd_normalize((simd_float3){ 1.0f, 0.35f, 0.25f });
    Frame open;
    setup_frame(&vw, TW, TH, fw, &open);
    setup_frame(&vw, TW, TH, fw, &w); w.cam.wall[0] = 80.0f; w.cam.wall[1] = 400.0f; w.cam.wall[2] = 40.0f; w.cam.wall[3] = 1.0f;
    pm_shaders_clouds_release(d);
    render_clouds(d, seq, x, &w, m.color, m.depth, TW, TH, 32, 0, true);   // 32: the open frame is at the start of the interleave cycle, like the fresh frame it is compared with
    float *wallZ = malloc(TW * TH * 4), *openZ = malloc(TW * TH * 4);
    void *zrb = pm_buffer_create(d, TW * TH * 4);
    render_base(d, seq, x, &w, &m);
    pm_copy_texture_to_buffer(d, m.depth, 0, 0, 0, 0, TW, TH, zrb, 0, TW * 4);
    submit_and_wait(d, seq);
    memcpy(wallZ, pm_buffer_contents(zrb), TW * TH * 4);
    render_clouds(d, seq, x, &open, m.color, m.depth, TW, TH, 1, 32, false);
    readback16(d, seq, m.color, TW, TH, m.px);
    pm_shaders_clouds_release(d);
    render_clouds(d, seq, x, &open, m.color, m.depth, TW, TH, 1, 32, true);
    readback16(d, seq, m.color, TW, TH, fresh);
    render_base(d, seq, x, &open, &m);
    pm_copy_texture_to_buffer(d, m.depth, 0, 0, 0, 0, TW, TH, zrb, 0, TW * 4);
    submit_and_wait(d, seq);
    memcpy(openZ, pm_buffer_contents(zrb), TW * TH * 4);
    pm_release(zrb);
    // Uncovered: wall pixels (wall base differs from open base) at least 3 trace texels inside the wall.
    int unc = 0, same = 0, kept = 0, keptDiff = 0;
    for (int y = 3; y < TH - 3; y++) for (int xx = 3; xx < TW - 3; xx++) {
        int i = y * TW + xx;
        int wallHere = 1, open3 = 1;
        for (int j = -3; j <= 3; j++) for (int k = -3; k <= 3; k++) {
            int q = (y + j) * TW + xx + k;
            int wq = wallZ[q] != openZ[q];
            wallHere &= wq; open3 &= !wq;
        }
        // equal up to the neighbour clamp of the new sample (a rejected pixel is the clamped trace; a reset frame is the raw trace)
        bool eq = fabsf(luma3(m.px + i * 4) - luma3(fresh + i * 4)) <= 1e-4f * fmaxf(luma3(fresh + i * 4), 0.1f);
        if (wallHere && luma3(fresh + i * 4) != luma3(m.base + i * 4)) { unc++; same += eq; }
        if (open3 && luma3(fresh + i * 4) != luma3(m.base + i * 4)) { kept++; keptDiff += memcmp(m.px + i * 4, fresh + i * 4, 12) != 0; }
    }
    printf("  %s disocclusion: %d uncovered cloud pixels, %.1f %% equal to a fresh trace; %.1f %% of the other %d cloud pixels keep history\n",
           d->m4 ? "Metal 4" : "Metal 3", unc, 100.0 * same / fmax(unc, 1), 100.0 * keptDiff / fmax(kept, 1), kept);
    CHECK(unc > 1000 && same > unc * 0.9, "disoccluded pixels reuse stale history (%d of %d fresh)", same, unc);
    CHECK(keptDiff > kept / 2, "history dropped outside the disocclusion");
    // Resize: new targets, first frame is the trace alone.
    free(fresh); free(wallZ); free(openZ);
    img_free(&m);
}


// ---- camera: view bob and MetalFX jitter ------------------------------------------------------------------------------------------------------------------
// Bob: the projection carries a translation (vanilla's bobbing), in the depth camera and the trace camera alike: the clouds on sky pixels must not move.
// Jitter: the depth camera (scene, sky block) moves by a sub-pixel offset each frame, the trace camera does not: sky pixels next to a ridge must stay steady.
static void bob_frame(Frame *f, simd_float3 bw) {
    simd_float4x4 vp; memcpy(&vp, f->c.viewProj, 64);
    simd_float4x4 t = matrix_identity_float4x4; t.columns[3] = (simd_float4){ bw.x, bw.y, bw.z, 1 };
    vp = simd_mul(vp, t);
    simd_float4x4 inv = simd_inverse(vp);
    f->cam.vp = vp;
    memcpy(f->k.invViewProj, &inv, 64);
    memcpy(f->c.viewProj, &vp, 64); memcpy(f->c.prevViewProj, &vp, 64); memcpy(f->c.invViewProj, &inv, 64);
}
static void jitter_frame(Frame *f, const simd_float4x4 *base, float jx, float jy) {
    simd_float4x4 j = matrix_identity_float4x4;
    j.columns[2].x = 0; j.columns[3].x = 0;
    simd_float4x4 vp = *base;
    // ndc offset of (jx, jy) pixels: x' = x + 2 jx / W * w
    j.columns[3] = (simd_float4){ 0, 0, 0, 1 };
    simd_float4x4 tr = matrix_identity_float4x4;
    tr.columns[3] = (simd_float4){ 0, 0, 0, 1 };
    vp.columns[0].x += vp.columns[0].w * 2.0f * jx / TW; vp.columns[1].x += vp.columns[1].w * 2.0f * jx / TW;
    vp.columns[2].x += vp.columns[2].w * 2.0f * jx / TW; vp.columns[3].x += vp.columns[3].w * 2.0f * jx / TW;
    vp.columns[0].y += vp.columns[0].w * 2.0f * jy / TH; vp.columns[1].y += vp.columns[1].w * 2.0f * jy / TH;
    vp.columns[2].y += vp.columns[2].w * 2.0f * jy / TH; vp.columns[3].y += vp.columns[3].w * 2.0f * jy / TH;
    simd_float4x4 inv = simd_inverse(vp);
    f->cam.vp = vp;
    memcpy(f->k.invViewProj, &inv, 64);
}

static void test_camera(PMDevice *d, uint64_t *seq, Ctx *x) {
    Img m; img_init(d, &m);
    const char *tag = d->m4 ? "Metal 4" : "Metal 3";
    View v = { "bob", NOON, 0.6f, 0.3f, 72.0f, 0 };
    Frame f, g;
    setup_frame(&v, TW, TH, view_dir(&v, &blocks[NOON].sky), &f);
    pm_shaders_clouds_release(d);
    render_clouds(d, seq, x, &f, m.color, m.depth, TW, TH, 8, 0, true);
    float *a = malloc(sizeof(float) * TW * TH * 4);
    readback16(d, seq, m.color, TW, TH, a);
    g = f; bob_frame(&g, (simd_float3){ 0.08f, 0.05f, -0.06f });
    pm_shaders_clouds_release(d);
    render_clouds(d, seq, x, &g, m.color, m.depth, TW, TH, 8, 0, true);
    readback16(d, seq, m.color, TW, TH, m.px);
    double sum = 0; int n = 0;
    for (int y = 2; y < TH / 2; y++) for (int xx = 0; xx < TW; xx++) { int i = y * TW + xx; double b = luma3(a + i * 4); sum += fabs(luma3(m.px + i * 4) - b) / fmax(b, 0.05); n++; }
    printf("  %s view bob (0.1 block): sky with clouds moves by %.5f (relative, mean)\n", tag, sum / n);
    CHECK(sum / n < 0.002, "view bob shifts the clouds (%.5f)", sum / n);
    // Jitter along a thin silhouette, at 1440 x 810 (the trace stays at its 480 x 270 floor: 3 pixels per trace texel, like Medium in the game).
    enum { JW = 1440, JH = 810 };
    void *jc = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, JW, JH)), *jd = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, JW, JH));
    float *jpx = malloc(sizeof(float) * JW * JH * 4);
    View vw = { "ridge", NOON, 0.0f, 0.25f, 72.0f, 0 };
    simd_float3 fw = simd_normalize((simd_float3){ 1.0f, 0.35f, 0.25f });
    setup_frame(&vw, JW, JH, fw, &f);
    f.cam.wall[0] = 80.0f; f.cam.wall[1] = 60.0f; f.cam.wall[2] = 0.12f; f.cam.wall[3] = 1.0f;   // a thin pole: 0.24 blocks wide (3 pixels, one trace texel), 60 high
    simd_float4x4 base = f.cam.vp;
    const float jit[8][2] = { { 0.0f, -0.17f }, { -0.25f, 0.17f }, { 0.25f, -0.39f }, { -0.38f, -0.06f }, { 0.12f, 0.28f }, { -0.12f, -0.28f }, { 0.38f, 0.06f }, { -0.44f, 0.39f } };
    void *zrb = pm_buffer_create(d, JW * JH * 4);
    float *z0 = malloc(JW * JH * 4), *z1 = malloc(JW * JH * 4), *prev = malloc(sizeof(float) * JW * JH * 4);
    pm_shaders_clouds_release(d);
    double flick = 0; int nf = 0;
    for (int i = 0; i < 48; i++) {
        g = f; jitter_frame(&g, &base, jit[i & 7][0] * TW / JW, jit[i & 7][1] * TH / JH);
        render_clouds(d, seq, x, &g, jc, jd, JW, JH, 1, i, i == 0);
        readback16(d, seq, jc, JW, JH, jpx);
        pm_copy_texture_to_buffer(d, jd, 0, 0, 0, 0, JW, JH, zrb, 0, JW * 4);
        submit_and_wait(d, seq);
        memcpy(z1, pm_buffer_contents(zrb), JW * JH * 4);
        if (i >= 16) {
            double s2 = 0; int k = 0;
            for (int y = 3; y < JH - 3; y++) for (int xx = 3; xx < JW - 3; xx++) {
                int p = y * JW + xx;
                bool sky = true, near = false;
                for (int dy = -2; dy <= 2; dy++) for (int dx = -2; dx <= 2; dx++) { int q = p + dy * JW + dx; if (z0[q] > 0 || z1[q] > 0) sky = false; }
                for (int dy = -6; dy <= 6 && !near; dy++) for (int dx = -6; dx <= 6; dx++) { int q = (y + dy < 0 || y + dy >= JH || xx + dx < 0 || xx + dx >= JW) ? p : p + dy * JW + dx; if (z1[q] > 0) { near = true; break; } }
                if (!sky || !near) continue;
                double b = luma3(prev + p * 4);
                s2 += fabs(luma3(jpx + p * 4) - b) / fmax(b, 0.05); k++;
            }
            if (k) { flick += s2 / k; nf++; }
        }
        memcpy(prev, jpx, sizeof(float) * JW * JH * 4);
        memcpy(z0, z1, JW * JH * 4);
    }
    printf("  %s MetalFX jitter: sky next to a thin pillar changes by %.4f per frame (relative, mean)\n", tag, flick / fmax(nf, 1));
    CHECK(nf > 0 && flick / nf < 0.01, "clouds flicker along a silhouette under jitter (%.4f)", flick / fmax(nf, 1));
    pm_release(zrb); pm_release(jc); pm_release(jd); free(jpx); free(z0); free(z1); free(prev); free(a);
    img_free(&m);
}

// ---- 4: halo ---------------------------------------------------------------------------------------------------------------------------------------------
static void test_halo(PMDevice *d, uint64_t *seq, Ctx *x) {
    Img m; img_init(d, &m);
    View vw = { "wall", NOON, 0.0f, 0.25f, 72.0f, 0 };
    simd_float3 fw = simd_normalize((simd_float3){ 1.0f, 0.35f, 0.25f });
    Frame w; setup_frame(&vw, TW, TH, fw, &w);
    w.cam.wall[0] = 80.0f; w.cam.wall[1] = 60.0f; w.cam.wall[3] = 1.0f;   // a ridge 60 blocks above the camera (the clouds start 120 above)
    Frame open = w; open.cam.wall[3] = 0.0f;
    pm_shaders_clouds_release(d);
    render_clouds(d, seq, x, &open, m.color, m.depth, TW, TH, 16, 0, true);
    float *openPx = malloc(sizeof(float) * TW * TH * 4);
    readback16(d, seq, m.color, TW, TH, openPx);
    pm_shaders_clouds_release(d);
    render_base(d, seq, x, &w, &m);
    render_clouds(d, seq, x, &w, m.color, m.depth, TW, TH, 16, 0, true);
    readback16(d, seq, m.color, TW, TH, m.px);
    // Terrain pixels (base differs from the open base's sky... simpler: depth buffer) stay exactly as without clouds.
    void *rb = pm_buffer_create(d, TW * TH * 4);
    pm_copy_texture_to_buffer(d, m.depth, 0, 0, 0, 0, TW, TH, rb, 0, TW * 4);
    submit_and_wait(d, seq);
    const float *z = pm_buffer_contents(rb);
    int terr = 0, terrDiff = 0, edge = 0;
    double edgeErr = 0.0, edgeMax = 0.0;
    for (int y = 1; y < TH - 1; y++) for (int xx = 1; xx < TW - 1; xx++) {
        int i = y * TW + xx;
        if (z[i] > 0.0f) {
            terr++;
            // within two half float steps (the Catmull-Rom history tap of a texel at the silhouette carries a trace of its sky neighbour: 1e-4)
            for (int c = 0; c < 3; c++) if (fabsf(m.px[i * 4 + c] - m.base[i * 4 + c]) > 2e-3f * fmaxf(m.base[i * 4 + c], 0.01f)) {
                if (terrDiff < 4 && getenv("PM_CLOUD_DIFF_PNG")) printf("    terrain %d,%d z %g: %g %g %g vs %g %g %g\n", xx, y, z[i], m.px[i*4], m.px[i*4+1], m.px[i*4+2], m.base[i*4], m.base[i*4+1], m.base[i*4+2]);
                terrDiff++; break;
            }
        } else if (z[i - 1] > 0.0f || z[i + 1] > 0.0f || z[i - TW] > 0.0f || z[i + TW] > 0.0f) {
            // sky next to the silhouette: the clouds of the view without the ridge
            float a = luma3(m.px + i * 4), b = luma3(openPx + i * 4);
            double e = fabs(a - b) / fmax(b, 0.05);
            edgeErr += e; edge++; if (e > edgeMax) edgeMax = e;
        }
    }
    printf("  %s halo: %d terrain pixels, %d changed by the clouds (more than 0.2 %%); sky at the silhouette (%d px) differs from the open view by %.4f mean, %.3f max\n",
           d->m4 ? "Metal 4" : "Metal 3", terr, terrDiff, edge, edgeErr / fmax(edge, 1), edgeMax);
    CHECK(terr > 10000 && terrDiff == 0, "clouds drawn over terrain below them");
    CHECK(edge > 200 && edgeErr / edge < 0.02 && edgeMax < 0.15, "halo at the silhouette");
    pm_release(rb); free(openPx);
    img_free(&m);
}

// ---- 5-8: views, rain, night, NaN -------------------------------------------------------------------------------------------------------------------------
static Stats view_stats(PMDevice *d, uint64_t *seq, Ctx *x, Img *m, const View *v) {
    Frame f;
    setup_frame(v, TW, TH, view_dir(v, &blocks[v->scene].sky), &f);
    pm_shaders_clouds_release(d);
    render_base(d, seq, x, &f, m);
    CHECK(render_clouds(d, seq, x, &f, m->color, m->depth, TW, TH, 16, 0, true) == 1, "%s not drawn", v->name);
    readback16(d, seq, m->color, TW, TH, m->px);
    check_finite(m->px, (size_t)TW * TH, v->name);
    return cloud_stats(m);
}

static void test_views(PMDevice *d, uint64_t *seq, Ctx *x) {
    Img m; img_init(d, &m);
    const char *tag = d->m4 ? "Metal 4" : "Metal 3";
    View below = { "below", NOON, 0.6f, 0.4f, 72.0f, 0 }, inside = { "inside", NOON, 1.2f, 0.05f, 300.0f, 0 }, above = { "above", NOON, 2.2f, -0.5f, 800.0f, 0 };
    Stats sb = view_stats(d, seq, x, &m, &below), si = view_stats(d, seq, x, &m, &inside), sa = view_stats(d, seq, x, &m, &above);
    printf("  %s views: below %.2f covered (lum %.3f), inside %.2f (%.3f), above %.2f (%.3f)\n", tag, sb.covered, sb.lum, si.covered, si.lum, sa.covered, sa.lum);
    // Inside the layer the camera sits in a gap between separate puffs more often (coverage 0.30, spread 0.75): a lower bound there.
    CHECK(sb.covered > 0.2 && si.covered > 0.1 && sa.covered > 0.2, "a view has no clouds");
    View noon = { "noon", NOON, 0.6f, 0.3f, 72.0f, 0 }, rain = noon, night = noon, newm = noon;
    rain.scene = RAIN; night.scene = NIGHT; newm.scene = NEWMOON;
    Stats sn = view_stats(d, seq, x, &m, &noon), sr = view_stats(d, seq, x, &m, &rain), sg = view_stats(d, seq, x, &m, &night), sm = view_stats(d, seq, x, &m, &newm);
    printf("  %s weather: noon %.2f covered lum %.3f, rain %.2f lum %.3f; night lum %.4f (max %.4f), new moon lum %.4f\n", tag, sn.covered, sn.lum, sr.covered, sr.lum,
           sg.lum, sg.maxLum, sm.lum);
    CHECK(sr.covered > sn.covered + 0.1 && sr.lum < sn.lum * 0.6, "rain is not denser and darker");
    CHECK(sg.maxLum < 0.25 && sg.lum < sn.lum * 0.08, "night clouds are too bright");
    CHECK(sg.lum > sm.lum * 1.2, "the moon does not light the clouds");
    // Garbage blocks are refused; extreme cameras stay finite.
    Frame f;
    setup_frame(&noon, TW, TH, view_dir(&noon, &blocks[NOON].sky), &f);
    PMCloudParams bad = f.c;
    bad.light[0] = NAN;
    CHECK(pm_shaders_cloud_params(d, &bad, (int)sizeof(bad), &f.k, (int)sizeof(f.k)) == 0, "a NaN block was accepted");
    bad = f.c; bad.slab[1] = INFINITY;
    CHECK(pm_shaders_cloud_params(d, &bad, (int)sizeof(bad), &f.k, (int)sizeof(f.k)) == 0, "an infinite block was accepted");
    CHECK(pm_shaders_cloud_params(d, &f.c, 100, &f.k, (int)sizeof(f.k)) == 0, "a short block was accepted");
    const float ys[] = { -64.0f, 192.0f, 192.4f, 320.0f, 448.0f, 20000.0f };
    for (int i = 0; i < 6; i++) for (int p = 0; p < 3; p++) {
        View e = { "extreme", i % 2 ? NIGHT : SUNSET, 0.3f * i, p == 0 ? -1.5f : (p == 1 ? 0.0f : 1.5f), ys[i], i % 2 };
        view_stats(d, seq, x, &m, &e);
    }
    printf("  %s NaN and infinity: garbage blocks refused, 18 extreme views finite\n", tag);
    img_free(&m);
}

// ---- 9: cloud shadow map ----------------------------------------------------------------------------------------------------------------------------------
static void shadow_read(PMDevice *d, uint64_t *seq, float *out) {
    void *rb = pm_buffer_create(d, 256 * 256 * 2);
    pm_copy_texture_to_buffer(d, d->shCloudShadowMap, 0, 0, 0, 0, 256, 256, rb, 0, 256 * 2);
    submit_and_wait(d, seq);
    const uint16_t *p = pm_buffer_contents(rb);
    for (int i = 0; i < 256 * 256; i++) out[i] = h2f(p[i]);
    pm_release(rb);
}

static void shadow_frame(PMDevice *d, uint64_t *seq, Frame *f) {
    CHECK(pm_shaders_cloud_params(d, &f->c, (int)sizeof(f->c), &f->k, (int)sizeof(f->k)) == 1, "params");
    CHECK(pm_shaders_cloud_shadow(d) == 1, "shadow pass");
    submit_and_wait(d, seq);
}

static void test_shadow(PMDevice *d, uint64_t *seq, Ctx *x) {
    (void)x;
    View v = { "shadow", GOLDEN, 0.0f, 0.2f, 72.0f, 0 };
    Frame f;
    setup_frame(&v, TW, TH, view_dir(&v, &blocks[GOLDEN].sky), &f);
    CHECK(f.c.shadow[3] > 0.0f, "golden hour has no cloud shadow strength");
    float *a = malloc(256 * 256 * 4), *b = malloc(256 * 256 * 4);
    set_cam_xz(&f, 1000.5f, -300.25f);
    shadow_frame(d, seq, &f); shadow_read(d, seq, a);
    double mean = 0, mn = 1, mx = 0;
    for (int i = 0; i < 256 * 256; i++) { CHECK(isfinite(a[i]) && a[i] >= 0.0f && a[i] <= 1.0f, "shadow value out of range"); mean += a[i]; mn = fmin(mn, a[i]); mx = fmax(mx, a[i]); }
    // Sub texel moves: the snapped origin stays, so does every texel.
    float worstSub = 0.0f;
    for (int s = 1; s <= 6; s++) {
        float ox = floorf((1000.5f + f.c.shadowL[0] * ((f.c.slab[0] - fminf(72.0f, f.c.slab[0] - 64.0f)) / fmaxf(f.c.shadowL[1], 0.03f))) / 4.0f) * 4.0f;
        (void)ox;
        set_cam_xz(&f, 1000.5f + 0.37f * s, -300.25f + 0.21f * s);
        float o0 = f.c.shadow[0] + f.c.cam[0], o1 = f.c.shadow[1] + f.c.cam[2];
        Frame g = f; set_cam_xz(&g, 1000.5f, -300.25f);
        if (o0 != g.c.shadow[0] + g.c.cam[0] || o1 != g.c.shadow[1] + g.c.cam[2]) continue;   // crossed a texel line: covered below
        shadow_frame(d, seq, &f); shadow_read(d, seq, b);
        for (int i = 0; i < 256 * 256; i++) worstSub = fmaxf(worstSub, fabsf(a[i] - b[i]));
    }
    // A whole texel move: the map shifts by one texel, the shared texels keep their values.
    set_cam_xz(&f, 1004.5f, -300.25f);
    shadow_frame(d, seq, &f); shadow_read(d, seq, b);
    float worstShift = 0.0f;
    for (int y = 0; y < 256; y++) for (int xx = 0; xx < 255; xx++) worstShift = fmaxf(worstShift, fabsf(a[y * 256 + xx + 1] - b[y * 256 + xx]));
    // Wind: one 60 fps frame of the fastest drift (7 blocks/s, 0.125 block) changes texels only a little (moving shadows glide, no texel pops). The puffs
    // have crisp edges since the look pass, so a half block step is a real edge move, not a pop.
    set_cam_xz(&f, 1000.5f, -300.25f);
    f.c.wind[0] += 0.125f;
    shadow_frame(d, seq, &f); shadow_read(d, seq, b);
    float worstWind = 0.0f;
    for (int i = 0; i < 256 * 256; i++) worstWind = fmaxf(worstWind, fabsf(a[i] - b[i]));
    printf("  %s cloud shadow: mean %.3f (%.3f..%.3f); sub texel camera moves change %.5f, one texel move shifts exactly (%.5f), 0.125 block of wind changes %.4f\n",
           d->m4 ? "Metal 4" : "Metal 3", mean / 65536, mn, mx, worstSub, worstShift, worstWind);
    CHECK(mx - mn > 0.3, "the cloud shadow map is flat");
    // Noon: the lit fraction of the ground follows the clear sky coverage (about 1 - 0.42), golden hour sees more of the slab along the light.
    {
        View vn = { "shadow", NOON, 0.0f, 0.2f, 72.0f, 0 };
        Frame fn; setup_frame(&vn, TW, TH, view_dir(&vn, &blocks[NOON].sky), &fn);
        shadow_frame(d, seq, &fn); shadow_read(d, seq, b);
        double mnoon = 0; int lit = 0;
        for (int i = 0; i < 65536; i++) { mnoon += b[i] / 65536.0; lit += b[i] > 0.5f; }
        printf("  %s cloud shadow at noon: mean transmittance %.3f, %.1f %% of the ground lit\n", d->m4 ? "Metal 4" : "Metal 3", mnoon, lit / 655.36);
        CHECK(mnoon > 0.4 && mnoon < 0.8, "noon cloud shadow coverage off (%.3f)", mnoon);
    }
    // /time set 10000, clear and rain: what the ground gets (1 - strength x (1 - T)), how patchy it is, and how much of it changes over 9.5 s of wind.
    for (int sc = DAY10000; sc <= RAIN10000; sc++) {
        View vt = { "shadow", sc, 0.0f, 0.2f, 72.0f, 0 };
        Frame ft; setup_frame(&vt, TW, TH, view_dir(&vt, &blocks[sc].sky), &ft);
        shadow_frame(d, seq, &ft); shadow_read(d, seq, a);
        double speed = 4.0 + 3.0 * (sc == RAIN10000);   // CloudModel.WIND_SPEED, WIND_SPEED_RAIN
        ft.c.wind[0] += (float)(0.94 * speed * 9.5); ft.c.wind[1] += (float)(0.342 * speed * 9.5);
        shadow_frame(d, seq, &ft); shadow_read(d, seq, b);
        float str = ft.c.shadow[3];
        double g = 0, g2 = 0; int moved = 0;
        for (int i = 0; i < 65536; i++) {
            double v = 1.0 - str * (1.0 - a[i]); g += v; g2 += v * v;
            moved += fabsf(a[i] - b[i]) * str > 0.1f;
        }
        g /= 65536; g2 = sqrt(fmax(g2 / 65536 - g * g, 0));
        printf("  %s cloud shadow %s: strength %.2f, ground factor mean %.3f (spread %.3f), %.1f %% of the ground changes by more than 0.1 over 9.5 s\n",
               d->m4 ? "Metal 4" : "Metal 3", SCENES[sc], str, g, g2, moved / 655.36);
        if (sc == DAY10000) CHECK(str > 0.5 && g2 > 0.15 && moved > 6553, "cloud shadows at 10000 are not patchy or do not drift");
    }
    CHECK(worstSub < 2e-3f && worstShift < 2e-3f, "the cloud shadow map is not world locked");
    CHECK(worstWind < 0.08f, "the cloud shadow map pops under wind");
    free(a); free(b);
}

static void shadow_ref_read(PMDevice *d, uint64_t *seq, void *pipe, void *tex, const PMCloudParams *cp, float *out) {
    end_blit(d);
    id<MTLCommandBuffer> cb = current_cb(d);
    assert(cb);
    id<MTLRenderCommandEncoder> e = sun_open_pass(d, cb, PM_OBJ(id<MTLTexture>, tex), nil, false, "Pure Metal shadow ref", PM_OBJ(id<MTLRenderPipelineState>, pipe));
    assert(e);
    bind_texture(d, e, PM_STAGE_FRAGMENT, PM_OBJ(id<MTLTexture>, d->shCloudShape), 0);
    bind_texture(d, e, PM_STAGE_FRAGMENT, PM_OBJ(id<MTLTexture>, d->shCloudWeather), 1);
    bind_bytes(d, e, PM_STAGE_FRAGMENT, cp, sizeof(*cp), 0);
    cloud_close(d, e);
    void *rb = pm_buffer_create(d, 256 * 256 * 2);
    pm_copy_texture_to_buffer(d, tex, 0, 0, 0, 0, 256, 256, rb, 0, 256 * 2);
    submit_and_wait(d, seq);
    const uint16_t *p = pm_buffer_contents(rb);
    for (int i = 0; i < 65536; i++) out[i] = h2f(p[i]);
    pm_release(rb);
}

static void test_shadow_low_sun(PMDevice *d, uint64_t *seq, Ctx *x) {
    void *refPipe = pm_retain(pipeline(d, x->lib, @"shadow_ref_fs", MTLPixelFormatR16Float, false));
    void *refTex = pm_retain(make_tex(d, MTLPixelFormatR16Float, 256, 256));
    float *a = malloc(65536 * sizeof(float)), *b = malloc(65536 * sizeof(float)), *ref = malloc(65536 * sizeof(float));

    // Time 11500: sunAngle = (11500 - 6000) / 24000 * 2*pi = 82.5 deg, tilted 30 deg -> elevation 6.49 deg.
    // Scattered cloud region (2048, 7168) in the real weather map so clouds cast long shadows across the map.
    const double sunAngle = (11500.0 - 6000.0) / 24000.0 * 2.0 * M_PI;
    const double tilt = 30.0 * M_PI / 180.0;
    const float lx = (float)(-sin(sunAngle)), ly = (float)(cos(sunAngle) * cos(tilt)), lz = (float)(cos(sunAngle) * sin(tilt));
    const float tiers[2] = { 16.0f, 12.0f }; // Ultra (32 steps), High/Medium (24 steps)
    const char *tnames[2] = { "Ultra", "High" };

    for (int ti = 0; ti < 2; ti++) {
        Frame f;
        View v = { "lowsun", GOLDEN, 0.0f, 0.2f, 80.0f, ti == 0 ? 1 : 0 };
        setup_frame(&v, TW, TH, view_dir(&v, &blocks[GOLDEN].sky), &f);
        f.c.cam[0] = 2048.0f; f.c.cam[1] = 80.0f; f.c.cam[2] = 7168.0f;
        f.c.shadowL[0] = lx; f.c.shadowL[1] = ly; f.c.shadowL[2] = lz; f.c.shadowL[3] = tiers[ti];
        f.c.shadow[0] = -512.0f; f.c.shadow[1] = -512.0f; f.c.shadow[2] = 1.0f / 1024.0f; f.c.shadow[3] = 0.217f;
        shadow_frame(d, seq, &f); shadow_read(d, seq, a);
        shadow_ref_read(d, seq, refPipe, refTex, &f.c, ref);

        double rms = 0, maxe = 0, d2a = 0, d2r = 0;
        int n = (int)fminf(fmaxf(tiers[ti] * 2.0f, 16.0f), 32.0f);
        int lag = (int)lround((256.0 / ly) / (2.0 * n) / 8.0); // half of the step period in 4-block texels
        if (lag < 1) lag = 1;
        int bc = 0;
        for (int y = 0; y < 256; y++) {
            for (int xx = 0; xx < 256; xx++) {
                double e = a[y * 256 + xx] - ref[y * 256 + xx];
                rms += e * e;
                if (fabs(e) > maxe) maxe = fabs(e);
                if (xx >= lag && xx + lag < 256) {
                    double va = a[y * 256 + xx - lag] - 2.0 * a[y * 256 + xx] + a[y * 256 + xx + lag];
                    double vr = ref[y * 256 + xx - lag] - 2.0 * ref[y * 256 + xx] + ref[y * 256 + xx + lag];
                    d2a += va * va;
                    d2r += vr * vr;
                    bc++;
                }
            }
        }
        rms = sqrt(rms / 65536.0);
        d2a = sqrt(d2a / bc);
        d2r = sqrt(d2r / bc);
        double excess = d2a - d2r;
        printf("  %s low-sun cloud shadow (%s, t=11500, elev=6.49 deg, lag=%d): RMS=%.4f max=%.4f d2=%.4f (ref %.4f, excess %+.4f)\n",
               d->m4 ? "Metal 4" : "Metal 3", tnames[ti], lag, rms, maxe, d2a, d2r, excess);
        CHECK(rms < 0.055 && excess < 0.025,
              "low-sun cloud shadow banding (%s): RMS=%.4f d2=%.4f (ref %.4f, excess %+.4f)", tnames[ti], rms, d2a, d2r, excess);

        if (ti == 0) {
            // World-locking at low sun: whole-texel shift must match across all 256x255 shared texels.
            Frame f2 = f; f2.c.cam[0] += 4.0f;
            shadow_frame(d, seq, &f2); shadow_read(d, seq, b);
            float worstShift = 0.0f;
            for (int y = 0; y < 256; y++) for (int xx = 0; xx < 255; xx++)
                worstShift = fmaxf(worstShift, fabsf(a[y * 256 + xx + 1] - b[y * 256 + xx]));
            // Continuous sun-elevation sweep: no step-count pop as elevation changes smoothly.
            double jumps[21];
            double maxJump = 0.0;
            for (int s = 0; s <= 21; s++) {
                double el = (6.49 + 0.005 * s) * M_PI / 180.0;
                double sly = sin(el), slz = sly * tan(tilt), slx = -sqrt(fmax(0.0, 1.0 - sly * sly - slz * slz));
                Frame fs = f;
                fs.c.shadowL[0] = (float)slx; fs.c.shadowL[1] = (float)sly; fs.c.shadowL[2] = (float)slz;
                shadow_frame(d, seq, &fs); shadow_read(d, seq, b);
                if (s > 0) {
                    double j = 0.0;
                    for (int i = 0; i < 65536; i++) { double dd = b[i] - a[i]; j += dd * dd; }
                    jumps[s - 1] = sqrt(j / 65536.0);
                    if (jumps[s - 1] > maxJump) maxJump = jumps[s - 1];
                }
                memcpy(a, b, 65536 * sizeof(float));
            }
            for (int i = 0; i < 21; i++) for (int k = i + 1; k < 21; k++) if (jumps[k] < jumps[i]) { double t = jumps[i]; jumps[i] = jumps[k]; jumps[k] = t; }
            double medJump = jumps[10];
            double ratio = medJump > 1e-6 ? maxJump / medJump : 1.0;
            printf("  %s low-sun cloud shadow continuity: shift=%.5f, elev-step RMS med=%.5f max=%.5f (ratio=%.2fx)\n",
                   d->m4 ? "Metal 4" : "Metal 3", worstShift, medJump, maxJump, ratio);
            CHECK(worstShift < 2e-3f, "low-sun cloud shadow not world locked (%.5f)", worstShift);
            CHECK(maxJump < 0.02 && ratio < 2.5, "low-sun cloud shadow pops with sun elevation (max=%.5f ratio=%.2fx)", maxJump, ratio);
        }
    }

    // High sun (60 deg): unchanged and close to reference.
    {
        Frame fn;
        View vn = { "highsun", NOON, 0.0f, 0.2f, 80.0f, 1 };
        setup_frame(&vn, TW, TH, view_dir(&vn, &blocks[NOON].sky), &fn);
        fn.c.cam[0] = 2048.0f; fn.c.cam[1] = 80.0f; fn.c.cam[2] = 7168.0f;
        fn.c.shadow[0] = -512.0f; fn.c.shadow[1] = -512.0f; fn.c.shadow[2] = 1.0f / 1024.0f; fn.c.shadow[3] = 0.58f;
        shadow_frame(d, seq, &fn); shadow_read(d, seq, a);
        shadow_ref_read(d, seq, refPipe, refTex, &fn.c, ref);
        double rms = 0;
        for (int i = 0; i < 65536; i++) { double e = a[i] - ref[i]; rms += e * e; }
        rms = sqrt(rms / 65536.0);
        printf("  %s high-sun cloud shadow (60 deg): RMS=%.4f\n", d->m4 ? "Metal 4" : "Metal 3", rms);
        CHECK(rms < 0.02, "high-sun cloud shadow degraded (RMS=%.4f)", rms);
    }

    pm_release(refPipe);
    pm_release(refTex);
    free(a); free(b); free(ref);
}

// ---- 10: cost ---------------------------------------------------------------------------------------------------------------------------------------------
static int cmpd(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }

static void take_ms(PMDevice *d, char *buf, double out[4]) {
    usleep(3000);
    memset(buf, 0, 1 << 16);
    pm_take_pass_timing(d, buf, 1 << 16);
    out[0] = out[1] = out[2] = out[3] = 0.0;
    char *save = NULL;
    for (char *line = strtok_r(buf, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        char nm[96]; unsigned long long cnt, vns, fns, sns;
        if (sscanf(line, "%95[^\t]\t%llu\t%llu\t%llu\t%llu", nm, &cnt, &vns, &fns, &sns) != 5 || cnt == 0) continue;
        double ms = (double)sns / 1e6 / cnt;
        if (getenv("PM_CLOUD_RAW")) printf("    raw %s %llu %.3f\n", nm, cnt, ms);
        if (!strcmp(nm, "Pure Metal cloud shadow")) out[0] += ms;
        else if (!strcmp(nm, "Pure Metal clouds")) out[1] += ms;
        else if (!strcmp(nm, "Pure Metal clouds temporal")) out[3] += ms;
        else if (!strcmp(nm, "Pure Metal cloud upsample")) out[2] += ms;
    }
}

static void bench(PMDevice *d, uint64_t *seq, Ctx *x) {
    if (!pm_pass_timing_enable(d)) { printf("  %s GPU pass counters unavailable\n", d->m4 ? "Metal 4" : "Metal 3"); return; }
    enum { BW = 2940, BH = 1846, ROUNDS = 7, FR = 8 };
    void *color = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, BW, BH));
    void *depth = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, BW, BH));
    char *buf = malloc(1 << 16);
    double r[3][4][ROUNDS];
    // A realistic view: golden hour toward the sun, 30 % sky, broken cumulus (the trace is the costly pass where it sees the most cloud).
    for (int round = 0; round < ROUNDS; round++) for (int high = 0; high <= 2; high++) {
        View v = { "bench", GOLDEN, 0.3f, 0.12f, 72.0f, high };
        Frame f;
        setup_frame(&v, BW, BH, view_dir(&v, &blocks[GOLDEN].sky), &f);
        pm_shaders_clouds_release(d);
        render_clouds(d, seq, x, &f, color, depth, BW, BH, 3, 0, true);
        pm_pass_timing_reset(d);
        render_clouds(d, seq, x, &f, color, depth, BW, BH, FR, 3, false);
        double ms[4];
        take_ms(d, buf, ms);
        for (int k = 0; k < 4; k++) r[high][k][round] = ms[k];
    }
    // The shadow pass alone (the pass counters report it as 0 on this GPU: too short a pass for the stage boundary samples): wall clock of 32 passes in one
    // command buffer minus an empty submit, medians of 7.
    {
        View v = { "bench", GOLDEN, 0.3f, 0.12f, 72.0f, 0 };
        Frame f;
        setup_frame(&v, BW, BH, view_dir(&v, &blocks[GOLDEN].sky), &f);
        double t[ROUNDS], e[ROUNDS];
        for (int round = 0; round < ROUNDS; round++) {
            for (int pass = 0; pass < 2; pass++) {
                CHECK(pm_shaders_cloud_params(d, &f.c, (int)sizeof(f.c), &f.k, (int)sizeof(f.k)) == 1, "params");
                double t0 = CFAbsoluteTimeGetCurrent();
                for (int i = 0; i < 32 && pass == 0; i++) { d->shCloudValid = 1; pm_shaders_cloud_shadow(d); }
                submit_and_wait(d, seq);
                (pass ? e : t)[round] = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
            }
        }
        qsort(t, ROUNDS, sizeof(double), cmpd); qsort(e, ROUNDS, sizeof(double), cmpd);
        double sh = (t[ROUNDS / 2] - e[ROUNDS / 2]) / 32.0;
        printf("  %s cloud shadow pass (golden hour, 256x256, wall clock): %.3f ms\n", d->m4 ? "Metal 4" : "Metal 3", sh);
        for (int high = 0; high <= 2; high++) for (int round = 0; round < ROUNDS; round++) r[high][0][round] = sh;
    }
    const char *nm[4] = { "cloud shadow", "clouds (trace)", "cloud upsample", "clouds temporal" };
    for (int high = 0; high <= 2; high++) {
        double tot = 0.0;
        printf("  %s cost %s at %dx%d:", d->m4 ? "Metal 4" : "Metal 3", high == 2 ? "High" : high ? "Ultra" : "Medium", BW, BH);
        for (int k = 0; k < 4; k++) {
            qsort(r[high][k], ROUNDS, sizeof(double), cmpd);
            printf(" %s %.3f ms (%.3f..%.3f)", nm[k], r[high][k][ROUNDS / 2], r[high][k][0], r[high][k][ROUNDS - 1]);
            tot += r[high][k][ROUNDS / 2];
        }
        printf("; total %.3f ms\n", tot);
    }
    free(buf);
    pm_release(color); pm_release(depth);
}

// ---- 12: banding (phase 10): the light march of a low sun must not posterize the clouds ---------------------------------------------------------------------
// The sun low ahead (sunset, golden hour) at the game's size 2940 x 1846, Medium. The light march has 4 steps of up to 150 blocks; at a low sun the light path runs
// along the slab and each step crosses many puff edges, so a hard (24 per unit) density edge sampled at one point per step made the light jump: hard contours
// with dark and bright blotches (seen in game). Reference: 16 light steps of the same function (converged within a few percent). Checks, over the cloud pixels
// (|image - cloud free image| > 0.01): the Medium image stays within a mean relative luminance error (0.12, graded 8-bit; the pre-fix hard edge gives 0.17 at sunset) of the reference and has no hard steps
// (neighbouring pixels whose luminance differs by more than 12 %, a fraction of at most the reference's plus 0.05 %); the reference's own energy is kept
// (mean luminance within 12 % of the reference, the softer edges must not wash the clouds out or darken them).
static void banding_render(PMDevice *d, uint64_t *seq, Ctx *x, const View *v, int W, int H, int lightSteps, int frames, bool clouds, float *px) {
    void *color = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, W, H));
    void *depth = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, W, H));
    Frame f;
    setup_frame(v, W, H, view_dir(v, &blocks[v->scene].sky), &f);
    f.c.march[2] = lightSteps > 0 ? (float)lightSteps : 4.0f; // Medium is pinned to its 4 light steps after setup_frame, so PM_CLOUD_X_LIGHT cannot turn the test into a self comparison
    if (clouds) {
        CHECK(render_clouds(d, seq, x, &f, color, depth, W, H, frames, 0, true) == 1, "%s: clouds not drawn", v->name);
    } else {
        draw_full(d, x->scene, x->ds, color, depth, W, H, f.clear, &f.k, (int)sizeof(f.k), &f.cam, (int)sizeof(f.cam), false);
        CHECK(pm_shaders_sky_params(d, &f.k, (int)sizeof(f.k)) == 1, "sky params");
        CHECK(pm_shaders_light_pass(d, color, depth, 2) == 1, "light pass");
        submit_and_wait(d, seq);
    }
    // The metric runs on what the player sees: the graded 8-bit output (rgb 0..1 in px).
    void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, W, H));
    uint8_t *q8 = malloc((size_t)W * H * 4);
    graded8(d, seq, color, out8, W, H, v->scene, q8);
    for (size_t i = 0; i < (size_t)W * H * 4; i++) px[i] = q8[i] * (1.0f / 255.0f);
    free(q8);
    pm_release(out8); pm_release(color); pm_release(depth);
    pm_wait_idle(d); // let the deferred releases of these 2940 x 1846 targets run before the next set is allocated
}

static void test_banding(PMDevice *d, uint64_t *seq, Ctx *x, const char *outDir) {
    enum { W = 2940, H = 1846 };
    static const View views[NBAND] = { { "sunset", SUNSET, 0.0f, 0.08f, 72.0f, 0 }, { "golden", GOLDEN, 0.25f, 0.10f, 72.0f, 0 }, { "golden side", GOLDEN, 1.6f, 0.10f, 72.0f, 0 },
                                       { "sunset side", SUNSET, -1.2f, 0.10f, 72.0f, 0 }, { "day 10000", DAY10000, 0.0f, 0.12f, 72.0f, 0 } };
    size_t n = (size_t)W * H;
    float *sky = malloc(n * 16), *ref = malloc(n * 16), *med = malloc(n * 16);
    for (int vi = 0; vi < NBAND; vi++) {
        const View *v = &views[vi];
        banding_render(d, seq, x, v, W, H, 0, 1, false, sky);
        banding_render(d, seq, x, v, W, H, 16, 40, true, ref);
        banding_render(d, seq, x, v, W, H, 0, 40, true, med);
        double err = 0.0, lm = 0.0, lr = 0.0;
        size_t cnt = 0, stepsM = 0, stepsR = 0, pairs = 0;
        for (size_t i = 0; i < n; i++) {
            float ls = luma3(&sky[i * 4]), lrf = luma3(&ref[i * 4]), lmd = luma3(&med[i * 4]);
            if (fabsf(lrf - ls) <= 0.01f && fabsf(lmd - ls) <= 0.01f) continue;
            cnt++;
            err += fabs(lmd - lrf) / (lrf + 0.05f);
            lm += lmd; lr += lrf;
            size_t px = i % W, py = i / W;
            for (int dir = 0; dir < 2; dir++) {
                if ((dir == 0 && px + 1 >= W) || (dir == 1 && py + 1 >= H)) continue;
                size_t j = dir == 0 ? i + 1 : i + W;
                float a = luma3(&med[i * 4]), b = luma3(&med[j * 4]), ra = lrf, rb = luma3(&ref[j * 4]);
                if (fabsf(luma3(&sky[j * 4]) - luma3(&sky[i * 4])) > 0.02f) continue;
                pairs++;
                if (fabsf(a - b) > 0.12f * (fminf(a, b) + 0.05f)) stepsM++;
                if (fabsf(ra - rb) > 0.12f * (fminf(ra, rb) + 0.05f)) stepsR++;
            }
        }
        CHECK(cnt > n / 50, "%s: too few cloud pixels (%zu)", v->name, cnt);
        double meanErr = err / (double)cnt, fm = (double)stepsM / (double)pairs, fr = (double)stepsR / (double)pairs, ratio = lm / lr;
        printf("  %s banding %s (%dx%d, %zu cloud pixels): Medium vs 16 light steps: mean relative error %.3f, hard steps %.4f (reference %.4f), mean luminance x%.3f\n",
               d->m4 ? "Metal 4" : "Metal 3", v->name, W, H, cnt, meanErr, fm, fr, ratio);
        if (outDir && !d->m4) {
            // Crops (the upper left 1000 x 600 of the cloud bank, 1:1) of Medium and the reference, side by side, graded.
            enum { CW = 900, CH = 560 };
            uint8_t *pair = calloc((size_t)CW * 2 * CH, 4);
            for (int side = 0; side < 2; side++) {
                const float *src = side ? ref : med;
                for (int yy = 0; yy < CH; yy++) for (int xx = 0; xx < CW; xx++) for (int c = 0; c < 3; c++) {
                    float vv = src[((size_t)(yy + 300) * W + xx + 600) * 4 + c];
                    vv = vv < 0.0f ? 0.0f : vv > 1.0f ? 1.0f : vv;
                    pair[((size_t)yy * CW * 2 + side * CW + xx) * 4 + c] = (uint8_t)(powf(vv, 1.0f / 2.2f) * 255.0f + 0.5f);
                }
            }
            for (size_t i = 0; i < (size_t)CW * 2 * CH; i++) pair[i * 4 + 3] = 255;
            char path[1024];
            snprintf(path, sizeof(path), "%s/band_%s.png", outDir, v->name);
            write_png(path, pair, CW * 2, CH);
            free(pair);
        }
        CHECK(meanErr < BAND_ERR_MAX, "%s: Medium differs from the converged light by %.3f", v->name, meanErr);
        CHECK(fm <= fr + BAND_STEP_EXTRA, "%s: hard steps %.4f against %.4f of the reference", v->name, fm, fr);
        CHECK(fabs(ratio - 1.0) < 0.12, "%s: mean cloud luminance x%.3f of the reference", v->name, ratio);
    }
    free(sky); free(ref); free(med);
}

// ---- 11: look images ------------------------------------------------------------------------------------------------------------------------------------
static const View LOOKS[] = {
    { "noon", NOON, 0.6f, 0.22f, 72.0f, 0 },
    { "golden", GOLDEN, 0.25f, 0.10f, 72.0f, 0 },
    { "sunset", SUNSET, 0.0f, 0.08f, 72.0f, 0 },
    { "night", NIGHT, 0.4f, 0.30f, 72.0f, 0 },
    { "rain", RAIN, 0.6f, 0.20f, 72.0f, 0 },
    { "up", NOON, 2.5f, 1.15f, 72.0f, 0 },
    { "horizon", NOON, 1.6f, 0.03f, 72.0f, 0 },
    { "inside", NOON, 1.2f, 0.05f, 300.0f, 0 },
    { "above", NOON, 2.2f, -0.30f, 800.0f, 0 },
    { "high_noon", NOON, 0.6f, 0.22f, 72.0f, 1 },
};
enum { NLOOKS = sizeof(LOOKS) / sizeof(LOOKS[0]) };

static void test_looks(PMDevice *d, uint64_t *seq, Ctx *x, const char *outDir) {
    enum { VW = 960, VH = 540 };
    void *color = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, VW, VH));
    void *depth = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, VW, VH));
    void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, VW, VH));
    void *maskBuf = pm_buffer_create(d, sizeof(vanillaMask));
    memcpy(pm_buffer_contents(maskBuf), vanillaMask, sizeof(vanillaMask));
    uint8_t *ours = malloc(VW * VH * 4), *van = malloc(VW * VH * 4);
    float *px = malloc(sizeof(float) * VW * VH * 4);
    enum { OW = VW, OH = VH / 2 * NLOOKS };
    uint8_t *overview = outDir ? calloc((size_t)OW * OH, 4) : NULL;
    for (int li = 0; li < NLOOKS; li++) {
        const View *v = &LOOKS[li];
        Frame f;
        setup_frame(v, VW, VH, view_dir(v, &blocks[v->scene].sky), &f);
        CHECK(render_clouds(d, seq, x, &f, color, depth, VW, VH, 48, 0, true) == 1, "%s: clouds not drawn", v->name);
        readback16(d, seq, color, VW, VH, px);
        check_finite(px, (size_t)VW * VH, v->name);
        graded8(d, seq, color, out8, VW, VH, v->scene, ours);
        // vanilla: the same scene and sky, box clouds instead
        draw_full(d, x->scene, x->ds, color, depth, VW, VH, f.clear, &f.k, (int)sizeof(f.k), &f.cam, (int)sizeof(f.cam), false);
        assert(pm_shaders_sky_params(d, &f.k, (int)sizeof(f.k)) == 1);
        assert(pm_shaders_light_pass(d, color, depth, 2) == 1);
        if (haveVanilla) vanilla_pass(d, x, &f, v, color, depth, maskBuf, VW, VH);
        submit_and_wait(d, seq);
        graded8(d, seq, color, out8, VW, VH, v->scene, van);
        if (outDir) {
            uint8_t *pair = malloc((size_t)VW * 2 * VH * 4);
            for (int y = 0; y < VH; y++) {
                memcpy(pair + (size_t)y * VW * 2 * 4, ours + (size_t)y * VW * 4, VW * 4);
                memcpy(pair + ((size_t)y * VW * 2 + VW) * 4, van + (size_t)y * VW * 4, VW * 4);
            }
            for (int y = 0; y < VH; y++) for (int xx = 0; xx < VW * 2; xx++) pair[((size_t)y * VW * 2 + xx) * 4 + 3] = 255;
            char path[1024];
            snprintf(path, sizeof(path), "%s/%02d_%s.png", outDir, li + 1, v->name);
            write_png(path, pair, VW * 2, VH);
            // overview: half size pairs, one row per view
            for (int y = 0; y < VH / 2; y++) for (int xx = 0; xx < VW; xx++) {
                const uint8_t *s = pair + ((size_t)(y * 2) * VW * 2 + (size_t)xx * 2) * 4;
                uint8_t *o = overview + ((size_t)(li * VH / 2 + y) * OW + xx) * 4;
                memcpy(o, s, 4);
            }
            free(pair);
        }
        printf("  %s look %s rendered\n", d->m4 ? "Metal 4" : "Metal 3", v->name);
    }
    if (outDir) {
        char path[1024];
        snprintf(path, sizeof(path), "%s/00_overview.png", outDir);
        write_png(path, overview, OW, OH);
        free(overview);
    }
    free(ours); free(van); free(px);
    pm_release(color); pm_release(depth); pm_release(out8); pm_release(maskBuf);
}

// The full suite exercises reuse of a depth texture's resource ID after the benchmark. Also check the cache directly so the
// regression can fail even on a driver that does not happen to recycle that ID.
API_AVAILABLE(macos(26.0))
static void test_texture_table_retirement(PMDevice *d) {
    void *retired = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, 64, 36));
    void *live = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, 64, 36));
    CHECK(retired && live, "allocate texture table regression targets");
    m4_table_texture(d, 0, PM_OBJ(id<MTLTexture>, retired));
    m4_table_texture(d, 1, PM_OBJ(id<MTLTexture>, live));
    m4_table_texture(d, 4, PM_OBJ(id<MTLTexture>, retired));
    const uint32_t retiredSlots = (1u << 0) | (1u << 4);
    const uint32_t liveSlot = 1u << 1;
    pm_release(retired);
    m4_sync(d, true); // the caller drained the queue
    CHECK(!(d->m4Cache.textureSet & retiredSlots), "retired depth texture must invalidate both cached slots");
    CHECK(d->m4Cache.textureSet & liveSlot, "live depth texture must keep its cached slot");
    pm_release(live);
    // Samplers and buffers recycle their IDs and addresses the same way: a slot written for a retired one is dropped, a live one is kept.
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.supportArgumentBuffers = YES;
    void *sRetired = pm_retain([DEV_MTL(d) newSamplerStateWithDescriptor:sd]);
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear; // a different state: identical descriptors share one sampler
    void *sLive = pm_retain([DEV_MTL(d) newSamplerStateWithDescriptor:sd]);
    void *bRetired = pm_retain([DEV_MTL(d) newBufferWithLength:4096 options:MTLResourceStorageModePrivate]);
    void *bLive = pm_retain([DEV_MTL(d) newBufferWithLength:4096 options:MTLResourceStorageModePrivate]);
    CHECK(sRetired && sLive && bRetired && bLive, "allocate sampler and buffer regression targets");
    m4_table_sampler(d, 0, PM_OBJ(id<MTLSamplerState>, sRetired));
    m4_table_sampler(d, 1, PM_OBJ(id<MTLSamplerState>, sLive));
    m4_table_address(d, 0, [PM_OBJ(id<MTLBuffer>, bRetired) gpuAddress] + 256); // address + offset, like a draw's binding
    m4_table_address(d, 1, [PM_OBJ(id<MTLBuffer>, bLive) gpuAddress]);
    pm_release(sRetired);
    pm_release(bRetired);
    m4_sync(d, true);
    CHECK(!(d->m4Cache.samplerSet & 1u) && (d->m4Cache.samplerSet & 2u), "retired sampler must invalidate its cached slot, a live one keeps it");
    CHECK(!(d->m4Cache.bufferSet & 1u) && (d->m4Cache.bufferSet & 2u), "retired buffer must invalidate its cached slot, a live one keeps it");
    pm_release(sLive);
    pm_release(bLive);
}

int main(void) {
    @autoreleasepool {
        const char *dir = getenv("PM_CLOUD_DIR");
        CHECK(dir, "set PM_CLOUD_DIR to the directory TestCloudModel wrote");
        load_blocks(dir);
        load_vanilla();
        const char *only = getenv("PM_CLOUD_ONLY");
        if (only && !*only) only = NULL;
        for (int m4 = 0; m4 <= 1; m4++) {
            if (getenv("PM_CLOUD_M3_ONLY") && m4) break;
            PMDevice *d = pm_device_create(1, m4);
            if (!d) { printf("SKIP %s (Metal unavailable)\n", m4 ? "Metal 4" : "Metal 3"); continue; }
            if (m4 && !d->m4) { printf("SKIP Metal 4 (%s)\n", d->m4Reason); pm_device_destroy(d); continue; }
            uint64_t seq = 0;
            NSError *err = nil;
            Ctx x;
            NSString *src = [[scene_source() stringByAppendingString:SHADERS_CLOUD_SHADER] stringByAppendingString:probe_source()];
            x.lib = pm_new_library(d, src, shaders_sun_options(), &err);
            CHECK(x.lib, "scene library: %s", err.localizedDescription.UTF8String);
            x.scene = pipeline(d, x.lib, @"scene_fs", MTLPixelFormatRGBA16Float, true);
            x.vanilla = pipeline(d, x.lib, @"vanilla_fs", MTLPixelFormatRGBA16Float, false);
            x.ds = pm_depth_state_create(d, 1, 0, 1);
            wait_noise(d, &seq);
            // Upload the noise: a cloud pass with a staged block uploads it first.
            {
                Frame f; View v = LOOKS[0];
                setup_frame(&v, 64, 36, view_dir(&v, &blocks[0].sky), &f);
                void *c = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, 64, 36)), *z = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, 64, 36));
                render_clouds(d, &seq, &x, &f, c, z, 64, 36, 1, 0, true);
                CHECK(d->shCloudShape && d->shCloudDetail && d->shCloudWeather, "noise uploaded");
                pm_release(c); pm_release(z);
            }
            if (!only || strstr(only, "coverage")) test_coverage(d, &seq, &x);
            if (!only || strstr(only, "stab")) test_stability(d, &seq, &x);
            if (!only || strstr(only, "hist")) test_history(d, &seq, &x);
            if (!only || strstr(only, "halo")) test_halo(d, &seq, &x);
            if (!only || strstr(only, "camera")) test_camera(d, &seq, &x);
            if (!only || strstr(only, "view")) test_views(d, &seq, &x);
            if (!only || strstr(only, "shadow")) test_shadow(d, &seq, &x);
            if (!only || strstr(only, "shadow") || strstr(only, "lowsun")) test_shadow_low_sun(d, &seq, &x);
            if ((!only || strstr(only, "bench")) && !(getenv("PM_CLOUD_BENCH") && !strcmp(getenv("PM_CLOUD_BENCH"), "0"))) bench(d, &seq, &x);
            if (!only || strstr(only, "band")) test_banding(d, &seq, &x, m4 ? NULL : getenv("PM_CLOUD_OUT"));
            if (!only || strstr(only, "look")) test_looks(d, &seq, &x, m4 ? NULL : getenv("PM_CLOUD_OUT"));
            CHECK(pm_wait_idle(d), "drain the cloud test queue");
            PM_IF_M4(d) {
                if (!only || strstr(only, "retire")) test_texture_table_retirement(d);
            }
            pm_release(x.ds);
            pm_device_destroy(d);
            printf("PASS shaders clouds (%s)\n", m4 ? "Metal 4" : "Metal 3");
        }
        return 0;
    }
}
