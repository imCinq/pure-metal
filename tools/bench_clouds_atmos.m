// Standalone offline GPU bench and HDR look-proof harness for Clouds (phase 7) and Atmosphere (phase 9).
// Exercises all passes in scope at 2940x1846:
//   Clouds: cloud shadow, clouds (march), clouds temporal, cloud upsample (Medium, High, Ultra; Clear golden + Overcast rain)
//   Atmosphere: bloom prefilter, bloom downsample, bloom upsample, shafts mask, shafts blur (8-tap Medium/High and 12-tap Ultra),
//               haze composite (overworld golden shaft-facing, overworld bloom-only, night, nether, end, underwater).
// Supports --dump <dir> and --ref <dir> for exact FP32 HDR error comparison (still + 4-frame moving camera + disocclusion).
// Compile:
//   clang -fobjc-arc -O2 -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/bench_clouds_atmos.m -o /tmp/bench_ca
// Run:
//   PM_CLOUD_DIR=/tmp/pm-blocks/clouds PM_ATMOS_DIR=/tmp/pm-blocks/atmos /tmp/bench_ca [--m3] [--bench] [--dump dir | --ref dir]
#include "../src/main/native/puremetal.m"
#include <assert.h>
#include <math.h>
#include <simd/simd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(cond, ...) do { if (!(cond)) { fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); exit(1); } } while (0)

typedef struct { PMSkyParams sky; float grade[12]; PMCloudParams cloud[2]; } CloudSceneBlock;
typedef struct { PMAtmosParams at; PMSkyParams sky; float grade[12]; } AtmosSceneBlock;

static void submit_and_wait(PMDevice *d, uint64_t *seq) {
    pm_submit(d, ++(*seq));
    int ok = pm_wait(d, *seq, 10000000000LL) && !pm_device_failed(d);
    if (!ok) { char msg[512] = ""; pm_device_last_error(d, msg, sizeof(msg)); fprintf(stderr, "submit failed: %s\n", msg); }
    assert(ok);
}

static id<MTLTexture> make_tex(PMDevice *d, MTLPixelFormat fmt, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return [DEV_MTL(d) newTextureWithDescriptor:td];
}

static float h2f(uint16_t bits) { _Float16 h; memcpy(&h, &bits, 2); return (float)h; }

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

// Synthetic game-like scene generator: hills, forest silhouettes (for shafts & disocclusion), torches/emissive patches, HDR sun sprite, packed light in alpha.
static NSString *bench_scene_msl(void) {
    return @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct V { float4 pos [[position]]; };\n"
    "vertex V b_vs(uint vid [[vertex_id]]) {\n"
    "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
    "  V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;\n"
    "}\n"
    "struct SceneP { float4x4 invVP; float4x4 vp; float4 sun; float4 fog; float4 info; };\n"
    // info: x = camY, y = mode (0 overworld, 1 night, 2 nether, 3 end, 4 underwater), z = wallX (for disocclusion), w = time/offset
    "struct SO { float4 col [[color(0)]]; float dep [[depth(any)]]; };\n"
    "float hash2(float2 p) { return fract(sin(dot(p, float2(127.1, 311.7))) * 43758.5453); }\n"
    "fragment SO b_scene_fs(V in [[stage_in]], constant SceneP &s [[buffer(0)]]) {\n"
    "  float2 sz = s.fog.zw;\n"
    "  float2 ndc = (floor(in.pos.xy) + 0.5) / sz * 2.0 - 1.0;\n"
    "  float4 a = s.invVP * float4(ndc, 1.0, 1.0), b = s.invVP * float4(ndc, 0.5, 1.0);\n"
    "  float3 dir = normalize((b.xyz * a.w - a.xyz * b.w) * sign(a.w * b.w));\n"
    "  float tHit = 1e9; int mat = 0;\n"
    "  // Ground plane + undulating hills\n"
    "  if (dir.y < -0.002) {\n"
    "    float tg = (64.0 - s.info.x) / dir.y;\n"
    "    if (tg > 0.2 && tg < 350.0) { tHit = tg; mat = 1; }\n"
    "  }\n"
    "  // Tree / pillar silhouettes along the horizon for shafts and cloud disocclusion\n"
    "  float az = atan2(dir.x, dir.z);\n"
    "  float cell = floor(az * 14.0);\n"
    "  float fz = fract(az * 14.0) - 0.5;\n"
    "  float htree = 0.05 + 0.16 * hash2(float2(cell, 1.0));\n"
    "  float distTree = 28.0 + 45.0 * hash2(float2(cell, 2.0));\n"
    "  if (dir.y > -0.15 && dir.y < htree) {\n"
    "    bool trunk = abs(fz) < 0.07 && dir.y < htree * 0.55;\n"
    "    bool crown = length(float2(fz * 2.2, (dir.y - htree * 0.65) * 6.0)) < 0.45;\n"
    "    if (crown) {\n"
    "      float hole = hash2(floor(float2(az * 190.0, dir.y * 190.0)));\n"
    "      if (hole < 0.35) crown = false;\n"
    "    }\n"
    "    if ((trunk || crown) && distTree < tHit) { tHit = distTree; mat = crown ? 2 : 1; }\n"
    "  }\n"
    "  // Optional moving wall for disocclusion\n"
    "  if (s.info.z > -50.0) {\n"
    "    float tw = 20.0 / max(dir.z, 1e-4);\n"
    "    float3 pw = dir * tw;\n"
    "    if (dir.z > 0.1 && pw.x > s.info.z && pw.x < s.info.z + 6.0 && pw.y > -2.0 && pw.y < 14.0 && tw < tHit) { tHit = tw; mat = 1; }\n"
    "  }\n"
    "  SO o;\n"
    "  if (tHit < 1e8) {\n"
    "    float3 P = dir * tHit;\n"
    "    float4 cl = s.vp * float4(P, 1.0);\n"
    "    o.dep = clamp(cl.z / cl.w, 1e-6, 1.0);\n"
    "    int skyL = 15, blkL = 0;\n"
    "    float3 col = mat == 2 ? float3(0.18, 0.34, 0.14) : float3(0.28, 0.36, 0.22);\n"
    "    if (s.info.y == 1.0) { col *= 0.25; }\n"
    "    else if (s.info.y == 2.0) { col = float3(0.35, 0.14, 0.10); skyL = 0; }\n"
    "    else if (s.info.y == 3.0) { col = float3(0.55, 0.52, 0.36); skyL = 0; }\n"
    "    else if (s.info.y == 4.0) { col = float3(0.22, 0.28, 0.24); }\n"
    "    // Emissive torches / lava patches\n"
    "    float2 gp = floor(P.xz * 0.25);\n"
    "    if (mat == 1 && hash2(gp + 3.0) > 0.92 && tHit < 80.0) { blkL = 7; col = float3(1.8, 0.95, 0.32); }\n"
    "    // Cave pocket on left side\n"
    "    if (ndc.x < -0.55 && ndc.y > 0.35 && mat == 1) { skyL = 2; col *= 0.4; }\n"
    "    float vf = saturate((tHit - s.fog.x) / max(s.fog.y - s.fog.x, 1.0));\n"
    "    float3 fogC = s.info.y == 2.0 ? float3(0.25, 0.06, 0.04) : (s.info.y == 4.0 ? float3(0.05, 0.18, 0.32) : float3(0.65, 0.74, 0.88));\n"
    "    col = mix(col, fogC, vf);\n"
    "    int packed = (skyL << 3) | blkL;\n"
    "    o.col = float4(col, float(packed) / 255.0);\n"
    "  } else {\n"
    "    o.dep = 0.0;\n"
    "    float3 skyC = s.info.y == 3.0 ? float3(0.04, 0.02, 0.06) : float3(0.42, 0.58, 0.85);\n"
    "    float cs = dot(dir, s.sun.xyz);\n"
    "    if (s.info.y < 1.5 && cs > 0.996) skyC += float3(3.5, 2.8, 1.8) * smoothstep(0.996, 0.9992, cs);\n"
    "    o.col = float4(skyC, 0.0);\n"
    "  }\n"
    "  return o;\n"
    "}\n";
}

typedef struct {
    id<MTLRenderPipelineState> scene;
    void *ds;
} BenchCtx;

static BenchCtx init_ctx(PMDevice *d) {
    NSError *err = nil;
    id<MTLLibrary> lib = pm_new_library(d, bench_scene_msl(), nil, &err);
    CHECK(lib != nil, "bench scene compile failed: %s", err ? err.localizedDescription.UTF8String : "");
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = [lib newFunctionWithName:@"b_vs"];
    p.fragmentFunction = [lib newFunctionWithName:@"b_scene_fs"];
    p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
    p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    BenchCtx x;
    x.scene = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&err];
    CHECK(x.scene != nil, "scene pso failed");
    x.ds = pm_depth_state_create(d, 1, 0, 1);
    return x;
}

typedef struct { float invVP[16], vp[16], sun[4], fog[4], info[4]; } SceneP;

static void render_bench_scene(PMDevice *d, BenchCtx *x, void *color, void *depth, int w, int h, simd_float4x4 vp, simd_float3 sun, float camY, int mode, float wallX) {
    void *colors[1] = { color };
    int ld[1] = { 1 };
    float clear[4] = { 0, 0, 0, 0 };
    CHECK(pm_pass_begin(d, 1, colors, ld, clear, depth, 1, 0.0, w, h, 0, 0, w, h, "bench scene") == 1, "pass_begin");
    pm_pass_set_pipeline(d, (__bridge void *)x->scene, x->ds, 0, 0, 0.0f, 0.0f);
    pm_pass_set_viewport(d, 0, 0, w, h);
    SceneP sp;
    simd_float4x4 inv = simd_inverse(vp);
    memcpy(sp.invVP, &inv, 64);
    memcpy(sp.vp, &vp, 64);
    sp.sun[0] = sun.x; sp.sun[1] = sun.y; sp.sun[2] = sun.z; sp.sun[3] = 0;
    sp.fog[0] = 140.0f; sp.fog[1] = 240.0f; sp.fog[2] = (float)w; sp.fog[3] = (float)h;
    sp.info[0] = camY; sp.info[1] = (float)mode; sp.info[2] = wallX; sp.info[3] = 0;
    pm_pass_set_bytes(d, &sp, (int)sizeof(sp), 0);
    pm_pass_draw(d, 0, 3, 1, 0, 0);
    pm_pass_end(d);
}

static void readback_rgba16f(PMDevice *d, uint64_t *seq, void *tex, int w, int h, float *out) {
    size_t rb = (size_t)w * 8;
    void *buf = pm_buffer_create(d, rb * (size_t)h);
    pm_copy_texture_to_buffer(d, tex, 0, 0, 0, 0, w, h, buf, 0, (int)rb);
    submit_and_wait(d, seq);
    const uint16_t *p = pm_buffer_contents(buf);
    for (size_t i = 0; i < (size_t)w * h * 4; i++) out[i] = h2f(p[i]);
    pm_release(buf);
}

static void readback_r16f(PMDevice *d, uint64_t *seq, void *tex, int w, int h, float *out) {
    size_t rb = (size_t)w * 2;
    void *buf = pm_buffer_create(d, rb * (size_t)h);
    pm_copy_texture_to_buffer(d, tex, 0, 0, 0, 0, w, h, buf, 0, (int)rb);
    submit_and_wait(d, seq);
    const uint16_t *p = pm_buffer_contents(buf);
    for (size_t i = 0; i < (size_t)w * h; i++) out[i] = h2f(p[i]);
    pm_release(buf);
}

static void check_or_dump(const char *dir, int isRef, const char *name, const float *data, size_t count, int channels) {
    if (!dir) return;
    char path[1024];
    snprintf(path, sizeof(path), "%s/%s.f32", dir, name);
    if (!isRef) {
        FILE *f = fopen(path, "wb");
        CHECK(f != NULL, "cannot write %s", path);
        CHECK(fwrite(data, sizeof(float), count, f) == count, "short write %s", path);
        fclose(f);
        printf("  dumped %s (%zu floats)\n", name, count);
    } else {
        FILE *f = fopen(path, "rb");
        CHECK(f != NULL, "missing ref %s", path);
        float *ref = malloc(count * sizeof(float));
        CHECK(fread(ref, sizeof(float), count, f) == count, "short read %s", path);
        fclose(f);
        double sumAbs = 0.0, maxAbs = 0.0, sumSq = 0.0;
        size_t gt1e4 = 0, gt5e4 = 0, gt1e3 = 0, gt8bit = 0;
        int maxLsb = 0;
        for (size_t i = 0; i < count; i++) {
            if (channels == 4 && (i & 3) == 3) continue; // skip alpha for world color
            float a = ref[i], b = data[i];
            CHECK(isfinite(b), "NaN/Inf in %s at %zu", name, i);
            double e = fabs((double)a - (double)b);
            sumAbs += e; sumSq += e * e;
            if (e > maxAbs) maxAbs = e;
            if (e > 1e-4) gt1e4++;
            if (e > 5e-4) gt5e4++;
            if (e > 1e-3) gt1e3++;
            int qa = (int)lrint(fmin(fmax((double)a, 0.0), 1.0) * 255.0);
            int qb = (int)lrint(fmin(fmax((double)b, 0.0), 1.0) * 255.0);
            int dl = abs(qa - qb);
            if (dl > maxLsb) maxLsb = dl;
            if (dl >= 2) gt8bit++;
        }
        size_t n = channels == 4 ? (count / 4) * 3 : count;
        printf("  HDR compare %-24s: mean %.6f  rms %.6f  max %.6f  >1e-4 %.3f%%  >5e-4 %.3f%%  >1e-3 %.3f%%  maxLSB %d (>=2: %zu)\n",
               name, sumAbs / n, sqrt(sumSq / n), maxAbs, 100.0 * gt1e4 / n, 100.0 * gt5e4 / n, 100.0 * gt1e3 / n, maxLsb, gt8bit);
        free(ref);
    }
}

static int cmpd(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }

static void drain_timings(PMDevice *d, char *buf, double *out, const char *const *keys, int nkeys) {
    usleep(2000);
    memset(buf, 0, 1 << 16);
    pm_take_pass_timing(d, buf, 1 << 16);
    for (int i = 0; i < nkeys; i++) out[i] = 0.0;
    char *save = NULL;
    for (char *line = strtok_r(buf, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        char nm[96]; unsigned long long cnt, vns, fns, sns;
        if (sscanf(line, "%95[^\t]\t%llu\t%llu\t%llu\t%llu", nm, &cnt, &vns, &fns, &sns) != 5 || cnt == 0) continue;
        for (int i = 0; i < nkeys; i++) {
            if (strcmp(nm, keys[i]) == 0) out[i] += (double)sns / 1e6;
        }
    }
}

static void load_cloud_block(const char *dir, const char *name, CloudSceneBlock *out) {
    char p[1024]; snprintf(p, sizeof(p), "%s/%s.bin", dir, name);
    FILE *f = fopen(p, "rb"); CHECK(f != NULL, "missing %s", p);
    CHECK(fread(out, 1, sizeof(*out), f) == sizeof(*out), "short %s", p);
    fclose(f);
}

static void load_atmos_block(const char *dir, const char *name, AtmosSceneBlock *out) {
    char p[1024]; snprintf(p, sizeof(p), "%s/blocks/%s.bin", dir, name);
    FILE *f = fopen(p, "rb"); CHECK(f != NULL, "missing %s", p);
    CHECK(fread(out, 1, sizeof(*out), f) == sizeof(*out), "short %s", p);
    fclose(f);
}

static void setup_cloud_params(const CloudSceneBlock *sb, int tier, int w, int h, simd_float4x4 vp, simd_float4x4 prevVP, float windDx, float windDz, float reset, PMCloudParams *c, PMSkyParams *k) {
    *k = sb->sky;
    *c = sb->cloud[tier == 2 ? 1 : 0]; // 0=Medium, 1=High (halfRes + Medium march), 2=Ultra
    simd_float4x4 inv = simd_inverse(vp);
    memcpy(k->invViewProj, &inv, 64);
    k->size[0] = (float)w; k->size[1] = (float)h;
    memcpy(c->invViewProj, &inv, 64);
    memcpy(c->viewProj, &vp, 64);
    memcpy(c->prevViewProj, &prevVP, 64);
    int div = tier == 0 ? 4 : 2;
    int tw = (w + div - 1) / div; if (tw < 480 && w >= 480) tw = 480;
    int th = (h + div - 1) / div; if (th < 270 && h >= 270) th = 270;
    c->size[0] = (float)tw; c->size[1] = (float)th; c->size[2] = (float)w; c->size[3] = (float)h;
    c->wind[2] = windDx; c->wind[3] = windDz;
    c->delta[0] = c->delta[1] = c->delta[2] = 0.0f; c->delta[3] = reset;
}

int main(int argc, char **argv) {
    const char *cdir = getenv("PM_CLOUD_DIR"), *adir = getenv("PM_ATMOS_DIR");
    CHECK(cdir && adir, "set PM_CLOUD_DIR and PM_ATMOS_DIR");
    int useM4 = 1, doBench = 0, isRef = 0;
    const char *ioDir = NULL;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--m3")) useM4 = 0;
        else if (!strcmp(argv[i], "--bench")) doBench = 1;
        else if (!strcmp(argv[i], "--dump") && i + 1 < argc) { ioDir = argv[++i]; isRef = 0; }
        else if (!strcmp(argv[i], "--ref") && i + 1 < argc) { ioDir = argv[++i]; isRef = 1; }
    }
    PMDevice *d = pm_device_create(1, useM4);
    CHECK(d != NULL, "Metal unavailable");
    printf("=== bench_clouds_atmos (%s) ===\n", d->m4 ? "Metal 4" : "Metal 3");
    // Wait for cloud noise worker
    while (!pm_shaders_clouds_ready(d)) usleep(2000);
    BenchCtx ctx = init_ctx(d);
    uint64_t seq = 0;

    CloudSceneBlock cbGolden, cbRain;
    load_cloud_block(cdir, "golden", &cbGolden);
    load_cloud_block(cdir, "rain", &cbRain);
    AtmosSceneBlock abGolden, abNight, abNether, abEnd, abUnder;
    load_atmos_block(adir, "golden", &abGolden);
    load_atmos_block(adir, "night", &abNight);
    load_atmos_block(adir, "nether", &abNether);
    load_atmos_block(adir, "end", &abEnd);
    load_atmos_block(adir, "underwater", &abUnder);

    // ---- 1. HDR Look-Proof (Dump or Compare) ----
    if (ioDir) {
        enum { LW = 960, LH = 540 };
        void *col = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, LW, LH));
        void *dep = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, LW, LH));
        float *buf4 = malloc((size_t)LW * LH * 16);
        float *shBuf = malloc(256 * 256 * 4);
        simd_float3 sunG = simd_normalize((simd_float3){ cbGolden.sky.sun[0], cbGolden.sky.sun[1], cbGolden.sky.sun[2] });
        simd_float3 fwdG = simd_normalize((simd_float3){ sunG.x * 0.92f + 0.15f, 0.14f, sunG.z * 0.92f - 0.10f });
        simd_float4x4 vp0 = camera_vp(fwdG, 1.22f, (float)LW / LH);

        // Cloud shadow + Medium/High/Ultra golden + Medium rain + 4-frame moving camera & disocclusion
        const char *tierNames[3] = { "clouds_med_golden", "clouds_high_golden", "clouds_ultra_golden" };
        for (int tier = 0; tier < 3; tier++) {
            pm_shaders_clouds_release(d);
            PMCloudParams cp; PMSkyParams kp;
            setup_cloud_params(&cbGolden, tier, LW, LH, vp0, vp0, 0, 0, 1.0f, &cp, &kp);
            for (int f = 0; f < 6; f++) {
                cp.delta[3] = f == 0 ? 1.0f : 0.0f;
                cp.march[3] = fmodf(f * 0.6180339887f, 1.0f);
                render_bench_scene(d, &ctx, col, dep, LW, LH, vp0, sunG, 72.0f, 0, -100.0f);
                CHECK(pm_shaders_sky_params(d, &kp, (int)sizeof(kp)) == 1, "sky");
                CHECK(pm_shaders_light_pass(d, col, dep, 2) == 1, "light");
                CHECK(pm_shaders_cloud_params(d, &cp, (int)sizeof(cp), &kp, (int)sizeof(kp)) == 1, "cp");
                if (tier == 0 && f == 0) { CHECK(pm_shaders_cloud_shadow(d) == 1, "cshad"); }
                CHECK(pm_shaders_clouds(d, col, dep) == 1, "clouds");
                submit_and_wait(d, &seq);
            }
            readback_rgba16f(d, &seq, col, LW, LH, buf4);
            check_or_dump(ioDir, isRef, tierNames[tier], buf4, (size_t)LW * LH * 4, 4);
            if (tier == 0) {
                readback_r16f(d, &seq, d->shCloudShadowMap, 256, 256, shBuf);
                check_or_dump(ioDir, isRef, "cloud_shadow_golden", shBuf, 256 * 256, 1);
            }
        }
        // Moving camera + disocclusion (4 frames, Medium)
        {
            pm_shaders_clouds_release(d);
            simd_float4x4 prevVP = vp0;
            for (int f = 0; f < 5; f++) {
                simd_float3 fwd = simd_normalize((simd_float3){ fwdG.x + f * 0.015f, fwdG.y + f * 0.004f, fwdG.z });
                simd_float4x4 vp = camera_vp(fwd, 1.22f, (float)LW / LH);
                PMCloudParams cp; PMSkyParams kp;
                setup_cloud_params(&cbGolden, 0, LW, LH, vp, prevVP, 0.06f, 0.02f, f == 0 ? 1.0f : 0.0f, &cp, &kp);
                cp.wind[0] += f * 0.06f; cp.wind[1] += f * 0.02f;
                cp.march[3] = fmodf(f * 0.6180339887f, 1.0f);
                render_bench_scene(d, &ctx, col, dep, LW, LH, vp, sunG, 72.0f, 0, -2.0f + f * 1.8f);
                CHECK(pm_shaders_sky_params(d, &kp, (int)sizeof(kp)) == 1, "sky");
                CHECK(pm_shaders_light_pass(d, col, dep, 2) == 1, "light");
                CHECK(pm_shaders_cloud_params(d, &cp, (int)sizeof(cp), &kp, (int)sizeof(kp)) == 1, "cp");
                CHECK(pm_shaders_clouds(d, col, dep) == 1, "clouds");
                submit_and_wait(d, &seq);
                prevVP = vp;
            }
            readback_rgba16f(d, &seq, col, LW, LH, buf4);
            check_or_dump(ioDir, isRef, "clouds_med_moving", buf4, (size_t)LW * LH * 4, 4);
        }
        // Overcast rain clouds
        {
            pm_shaders_clouds_release(d);
            PMCloudParams cp; PMSkyParams kp;
            setup_cloud_params(&cbRain, 0, LW, LH, vp0, vp0, 0, 0, 1.0f, &cp, &kp);
            for (int f = 0; f < 4; f++) {
                cp.delta[3] = f == 0 ? 1.0f : 0.0f;
                render_bench_scene(d, &ctx, col, dep, LW, LH, vp0, sunG, 72.0f, 0, -100.0f);
                CHECK(pm_shaders_sky_params(d, &kp, (int)sizeof(kp)) == 1, "sky");
                CHECK(pm_shaders_light_pass(d, col, dep, 2) == 1, "light");
                CHECK(pm_shaders_cloud_params(d, &cp, (int)sizeof(cp), &kp, (int)sizeof(kp)) == 1, "cp");
                CHECK(pm_shaders_clouds(d, col, dep) == 1, "clouds");
                submit_and_wait(d, &seq);
            }
            readback_rgba16f(d, &seq, col, LW, LH, buf4);
            check_or_dump(ioDir, isRef, "clouds_med_rain", buf4, (size_t)LW * LH * 4, 4);
        }

        // Atmosphere scenes: Golden shaft-facing (8-tap and 12-tap), Night, Nether, End, Underwater
        const AtmosSceneBlock *abs[5] = { &abGolden, &abNight, &abNether, &abEnd, &abUnder };
        const char *abNames[5] = { "atmos_golden_shafts", "atmos_night", "atmos_nether", "atmos_end", "atmos_underwater" };
        int abModes[5] = { 0, 1, 2, 3, 4 };
        for (int s = 0; s < 5; s++) {
            PMAtmosParams at = abs[s]->at;
            PMSkyParams kp = abs[s]->sky;
            simd_float3 sun = simd_normalize((simd_float3){ at.sun[0], at.sun[1], at.sun[2] });
            simd_float3 fwd = s == 0 ? simd_normalize((simd_float3){ sun.x, 0.12f, sun.z }) : simd_normalize((simd_float3){ 0.2f, 0.06f, 0.98f });
            simd_float4x4 vp = camera_vp(fwd, 1.22f, (float)LW / LH);
            simd_float4x4 inv = simd_inverse(vp);
            memcpy(kp.invViewProj, &inv, 64); kp.size[0] = (float)LW; kp.size[1] = (float)LH;
            memcpy(at.invViewProj, &inv, 64); memcpy(at.viewProj, &vp, 64);
            at.size[0] = (float)LW; at.size[1] = (float)LH; at.size[2] = 1.0f / LW; at.size[3] = 1.0f / LH;
            render_bench_scene(d, &ctx, col, dep, LW, LH, vp, sun, 72.0f, abModes[s], -100.0f);
            CHECK(pm_shaders_sky_params(d, &kp, (int)sizeof(kp)) == 1, "sky");
            CHECK(pm_shaders_light_pass(d, col, dep, s == 0 ? 2 : 0) == 1, "light");
            if (s == 0) {
                // Also run clouds so shafts read real cloud transmittance!
                PMCloudParams cp; PMSkyParams ckp;
                setup_cloud_params(&cbGolden, 0, LW, LH, vp, vp, 0, 0, 1.0f, &cp, &ckp);
                CHECK(pm_shaders_cloud_params(d, &cp, (int)sizeof(cp), &kp, (int)sizeof(kp)) == 1, "cp");
                CHECK(pm_shaders_clouds(d, col, dep) == 1, "clouds");
            }
            int r = pm_shaders_atmos(d, col, dep, &at, (int)sizeof(at));
            CHECK(r != 0, "atmos %s", abNames[s]);
            if (s == 0) CHECK((r & 2) != 0, "golden must exercise shafts!");
            submit_and_wait(d, &seq);
            readback_rgba16f(d, &seq, col, LW, LH, buf4);
            check_or_dump(ioDir, isRef, abNames[s], buf4, (size_t)LW * LH * 4, 4);
        }
        free(buf4); free(shBuf);
        pm_release(col); pm_release(dep);
    }

    // ---- 2. Offline GPU Benchmark at 2940x1846 ----
    if (doBench) {
        CHECK(pm_pass_timing_enable(d), "pass timing unavailable");
        enum { BW = 2940, BH = 1846, ROUNDS = 9 };
        void *col = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, BW, BH));
        void *dep = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, BW, BH));
        char *tbuf = calloc(1, 1 << 16);
        simd_float3 sunG = simd_normalize((simd_float3){ cbGolden.sky.sun[0], cbGolden.sky.sun[1], cbGolden.sky.sun[2] });
        simd_float3 fwdG = simd_normalize((simd_float3){ sunG.x, 0.12f, sunG.z });
        simd_float4x4 vp = camera_vp(fwdG, 1.22f, (float)BW / BH);
        simd_float4x4 inv = simd_inverse(vp);

        // Prepare scene once (color+depth+light)
        void *colSrc = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, BW, BH));
        render_bench_scene(d, &ctx, colSrc, dep, BW, BH, vp, sunG, 72.0f, 0, -100.0f);
        PMSkyParams kp0 = cbGolden.sky;
        memcpy(kp0.invViewProj, &inv, 64); kp0.size[0] = (float)BW; kp0.size[1] = (float)BH;
        CHECK(pm_shaders_sky_params(d, &kp0, (int)sizeof(kp0)) == 1, "sky");
        CHECK(pm_shaders_light_pass(d, colSrc, dep, 2) == 1, "light");
        submit_and_wait(d, &seq);

        // Cloud shadow wall clock (32 passes)
        {
            PMCloudParams cp; PMSkyParams kp;
            setup_cloud_params(&cbGolden, 0, BW, BH, vp, vp, 0, 0, 1.0f, &cp, &kp);
            double wt[ROUNDS], we[ROUNDS];
            for (int r = -1; r < ROUNDS; r++) {
                CHECK(pm_shaders_cloud_params(d, &cp, (int)sizeof(cp), &kp, (int)sizeof(kp)) == 1, "cp");
                double t0 = CFAbsoluteTimeGetCurrent();
                for (int i = 0; i < 32; i++) { d->shCloudValid = 1; pm_shaders_cloud_shadow(d); }
                submit_and_wait(d, &seq);
                double dt = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0;
                double e0 = CFAbsoluteTimeGetCurrent();
                submit_and_wait(d, &seq);
                double de = (CFAbsoluteTimeGetCurrent() - e0) * 1000.0;
                if (r >= 0) { wt[r] = dt; we[r] = de; }
            }
            qsort(wt, ROUNDS, sizeof(double), cmpd); qsort(we, ROUNDS, sizeof(double), cmpd);
            printf("  BENCH cloud_shadow_256  : %.4f ms (p10 %.4f p90 %.4f)\n", (wt[ROUNDS/2] - we[ROUNDS/2]) / 32.0, (wt[1] - we[ROUNDS/2]) / 32.0, (wt[ROUNDS-2] - we[ROUNDS/2]) / 32.0);
        }

        // Clouds: Medium, High, Ultra (golden) + Medium (rain)
        const char *cKeys[3] = { "Pure Metal clouds", "Pure Metal clouds temporal", "Pure Metal cloud upsample" };
        const char *cLabels[4] = { "clouds_med_golden", "clouds_high_golden", "clouds_ultra_golden", "clouds_med_rain" };
        for (int ci = 0; ci < 4; ci++) {
            const CloudSceneBlock *sb = ci == 3 ? &cbRain : &cbGolden;
            int tier = ci == 3 ? 0 : ci;
            pm_shaders_clouds_release(d);
            PMCloudParams cp; PMSkyParams kp;
            setup_cloud_params(sb, tier, BW, BH, vp, vp, 0, 0, 1.0f, &cp, &kp);
            // Warmup 4 frames
            for (int f = 0; f < 4; f++) {
                cp.delta[3] = f == 0 ? 1.0f : 0.0f;
                cp.march[3] = fmodf(f * 0.6180339887f, 1.0f);
                pm_copy_texture_to_texture(d, colSrc, col, 0, 0, 0, 0, 0, BW, BH);
                CHECK(pm_shaders_cloud_params(d, &cp, (int)sizeof(cp), &kp, (int)sizeof(kp)) == 1, "cp");
                CHECK(pm_shaders_clouds(d, col, dep) == 1, "clouds");
                submit_and_wait(d, &seq);
            }
            double tr[ROUNDS], tm[ROUNDS], up[ROUNDS], tot[ROUNDS], wc[ROUNDS];
            for (int r = 0; r < ROUNDS; r++) {
                pm_pass_timing_reset(d);
                double dummy[3]; drain_timings(d, tbuf, dummy, cKeys, 3);
                cp.delta[3] = 0.0f;
                double t0 = CFAbsoluteTimeGetCurrent();
                for (int f = 0; f < 4; f++) {
                    cp.march[3] = fmodf((r * 4 + f) * 0.6180339887f, 1.0f);
                    CHECK(pm_shaders_cloud_params(d, &cp, (int)sizeof(cp), &kp, (int)sizeof(kp)) == 1, "cp");
                    CHECK(pm_shaders_clouds(d, col, dep) == 1, "clouds");
                }
                submit_and_wait(d, &seq);
                wc[r] = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0 / 4.0;
                double ms[3]; drain_timings(d, tbuf, ms, cKeys, 3);
                tr[r] = ms[0] / 4.0; tm[r] = ms[1] / 4.0; up[r] = ms[2] / 4.0; tot[r] = tr[r] + tm[r] + up[r];
            }
            qsort(tr, ROUNDS, sizeof(double), cmpd); qsort(tm, ROUNDS, sizeof(double), cmpd);
            qsort(up, ROUNDS, sizeof(double), cmpd); qsort(tot, ROUNDS, sizeof(double), cmpd); qsort(wc, ROUNDS, sizeof(double), cmpd);
            printf("  BENCH %-20s: trace %.4f  temporal %.4f  upsample %.4f  sum %.4f  wall %.4f ms (wall %.4f..%.4f)\n",
                   cLabels[ci], tr[ROUNDS/2], tm[ROUNDS/2], up[ROUNDS/2], tot[ROUNDS/2], wc[ROUNDS/2], wc[1], wc[ROUNDS-2]);
        }

        // Atmosphere: golden shaft-facing (8-tap Medium/High and 12-tap Ultra)
        const char *aKeys[6] = {
            "Pure Metal bloom prefilter", "Pure Metal bloom downsample", "Pure Metal bloom upsample",
            "Pure Metal shafts mask", "Pure Metal shafts blur", "Pure Metal haze"
        };
        for (int taps = 8; taps <= 12; taps += 4) {
            PMAtmosParams at = abGolden.at;
            memcpy(at.invViewProj, &inv, 64); memcpy(at.viewProj, &vp, 64);
            at.size[0] = (float)BW; at.size[1] = (float)BH; at.size[2] = 1.0f / BW; at.size[3] = 1.0f / BH;
            at.mode[1] = 7.0f; // haze + shafts + bloom
            at.dim2[2] = (float)taps;
            // Warmup
            for (int f = 0; f < 3; f++) {
                d->shLightFresh = 1; d->shCloudFresh = 1;
                pm_copy_texture_to_texture(d, colSrc, col, 0, 0, 0, 0, 0, BW, BH);
                int r = pm_shaders_atmos(d, col, dep, &at, (int)sizeof(at));
                CHECK((r & 7) == 7, "atmos warmup flags=%d", r);
                submit_and_wait(d, &seq);
            }
            double m[6][ROUNDS], tot[ROUNDS], wc[ROUNDS];
            for (int r = 0; r < ROUNDS; r++) {
                pm_pass_timing_reset(d);
                double dummy[6]; drain_timings(d, tbuf, dummy, aKeys, 6);
                double t0 = CFAbsoluteTimeGetCurrent();
                for (int f = 0; f < 4; f++) {
                    d->shLightFresh = 1; d->shCloudFresh = 1;
                    CHECK((pm_shaders_atmos(d, col, dep, &at, (int)sizeof(at)) & 7) == 7, "atmos bench");
                }
                submit_and_wait(d, &seq);
                wc[r] = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0 / 4.0;
                double ms[6]; drain_timings(d, tbuf, ms, aKeys, 6);
                double s = 0.0;
                for (int k = 0; k < 6; k++) { m[k][r] = ms[k] / 4.0; s += m[k][r]; }
                tot[r] = s;
            }
            for (int k = 0; k < 6; k++) qsort(m[k], ROUNDS, sizeof(double), cmpd);
            qsort(tot, ROUNDS, sizeof(double), cmpd); qsort(wc, ROUNDS, sizeof(double), cmpd);
            printf("  BENCH atmos_shafts_%2dtap : bPre %.4f  bDown %.4f  bUp %.4f  sMask %.4f  sBlur %.4f  haze %.4f  sum %.4f  wall %.4f ms (wall %.4f..%.4f)\n",
                   taps, m[0][ROUNDS/2], m[1][ROUNDS/2], m[2][ROUNDS/2], m[3][ROUNDS/2], m[4][ROUNDS/2], m[5][ROUNDS/2], tot[ROUNDS/2], wc[ROUNDS/2], wc[1], wc[ROUNDS-2]);
        }

        free(tbuf);
        pm_release(colSrc); pm_release(col); pm_release(dep);
    }

    pm_release(ctx.ds);
    pm_device_destroy(d);
    return 0;
}
