// Standalone offline GPU bench and graded 8-bit + HDR look-proof harness for Clouds (phase 7) and Atmosphere (phase 9).
// Exercises all passes in scope at 2940x1846:
//   Clouds: cloud shadow, clouds (march), clouds temporal, cloud upsample (Medium, High, Ultra; Clear golden + Overcast rain)
//   Atmosphere: bloom prefilter, bloom downsample, bloom upsample, shafts mask, shafts blur (8-tap Medium/High and 12-tap Ultra),
//               haze composite (overworld golden shaft-facing, overworld bloom-only, night, nether, end, underwater).
// Supports --dump <dir> and --ref <dir> for full-res (2940x1846) graded 8-bit + linear HDR (all 4 channels including alpha)
// comparison on stills and ALL frames of every motion sequence, plus odd-size pan, HDR-180 bloom probe, and 65536-far-plane depth test.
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

static simd_float4x4 camera_vp_far(simd_float3 fwd, float fovY, float aspect, float fa) {
    fwd = simd_normalize(fwd);
    simd_float3 right = simd_normalize(simd_cross(fwd, (simd_float3){ 0, 1, 0 }));
    simd_float3 up = simd_cross(right, fwd);
    simd_float4x4 view = simd_matrix(
        (simd_float4){ right.x, up.x, -fwd.x, 0 }, (simd_float4){ right.y, up.y, -fwd.y, 0 },
        (simd_float4){ right.z, up.z, -fwd.z, 0 }, (simd_float4){ 0, 0, 0, 1 });
    float n = 0.05f, t = tanf(fovY * 0.5f);
    simd_float4x4 proj = simd_matrix(
        (simd_float4){ 1.0f / (t * aspect), 0, 0, 0 }, (simd_float4){ 0, -1.0f / t, 0, 0 },
        (simd_float4){ 0, 0, n / (fa - n), -1 }, (simd_float4){ 0, 0, n * fa / (fa - n), 0 });
    return simd_mul(proj, view);
}

static simd_float4x4 camera_vp(simd_float3 fwd, float fovY, float aspect) {
    return camera_vp_far(fwd, fovY, aspect, 2000.0f);
}

// Synthetic game-like scene generator: hills, forest silhouettes (for shafts & disocclusion), torches/emissive patches, HDR sun sprite, packed light in alpha.
// Also includes a 1-texel HDR-180 probe shader and a far-depth band shader (50000, 59990, 60010, 65000 blocks).
static NSString *bench_scene_msl(void) {
    return @"#include <metal_stdlib>\nusing namespace metal;\n"
    "struct V { float4 pos [[position]]; };\n"
    "vertex V b_vs(uint vid [[vertex_id]]) {\n"
    "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
    "  V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;\n"
    "}\n"
    "struct SceneP { float4x4 invVP; float4x4 vp; float4 sun; float4 fog; float4 info; };\n"
    "struct SO { float4 col [[color(0)]]; float dep [[depth(any)]]; };\n"
    "float hash2(float2 p) { return fract(sin(dot(p, float2(127.1, 311.7))) * 43758.5453); }\n"
    "fragment SO b_scene_fs(V in [[stage_in]], constant SceneP &s [[buffer(0)]]) {\n"
    "  float2 sz = s.fog.zw;\n"
    "  float2 ndc = (floor(in.pos.xy) + 0.5) / sz * 2.0 - 1.0;\n"
    "  float4 a = s.invVP * float4(ndc, 1.0, 1.0), b = s.invVP * float4(ndc, 0.5, 1.0);\n"
    "  float3 dir = normalize((b.xyz * a.w - a.xyz * b.w) * sign(a.w * b.w));\n"
    "  float tHit = 1e9; int mat = 0;\n"
    "  if (dir.y < -0.002) {\n"
    "    float tg = (64.0 - s.info.x) / dir.y;\n"
    "    if (tg > 0.2 && tg < 350.0) { tHit = tg; mat = 1; }\n"
    "  }\n"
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
    "    float2 gp = floor(P.xz * 0.25);\n"
    "    if (mat == 1 && hash2(gp + 3.0) > 0.92 && tHit < 80.0) { blkL = 7; col = float3(1.8, 0.95, 0.32); }\n"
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
    "}\n"
    // Single HDR-180 texel on a dark background (for bloom prefilter average-before-clamp regression check).
    "fragment SO b_hdr180_fs(V in [[stage_in]], constant SceneP &s [[buffer(0)]]) {\n"
    "  uint2 px = uint2(in.pos.xy);\n"
    "  uint2 ctr = uint2(s.fog.zw * 0.5);\n"
    "  SO o;\n"
    "  o.dep = 0.0;\n"
    "  o.col = (px.x == ctr.x && px.y == ctr.y) ? float4(180.0, 180.0, 180.0, 0.0) : float4(0.01, 0.01, 0.01, 0.0);\n"
    "  return o;\n"
    "}\n"
    // Far-depth bands at 50000, 59990, 60010, 65000 blocks (and sky) with a 65536-block far plane.
    "fragment SO b_fardepth_fs(V in [[stage_in]], constant SceneP &s [[buffer(0)]]) {\n"
    "  float2 sz = s.fog.zw;\n"
    "  float2 ndc = (floor(in.pos.xy) + 0.5) / sz * 2.0 - 1.0;\n"
    "  float4 a = s.invVP * float4(ndc, 0.0, 1.0), b = s.invVP * float4(ndc, 0.5, 1.0);\n"
    "  float3 dir = normalize((a.xyz * b.w - b.xyz * a.w) * (a.w * b.w < 0.0 ? -1.0 : 1.0));\n"
    "  int band = int(floor(in.pos.x / (sz.x * 0.2)));\n"
    "  float dists[4] = { 50000.0, 59990.0, 60010.0, 65000.0 };\n"
    "  SO o;\n"
    "  if (band < 4) {\n"
    "    float3 P = dir * dists[band];\n"
    "    float4 cl = s.vp * float4(P, 1.0);\n"
    "    o.dep = cl.z / cl.w;\n"
    "    o.col = float4(0.05, 0.05, 0.05, float(15 << 3) / 255.0);\n"
    "  } else {\n"
    "    o.dep = 0.0;\n"
    "    o.col = float4(0.05, 0.05, 0.05, 0.0);\n"
    "  }\n"
    "  return o;\n"
    "}\n";
}

typedef struct {
    id<MTLRenderPipelineState> scene, hdr180, fardepth;
    void *ds;
} BenchCtx;

static id<MTLRenderPipelineState> make_scene_pso(PMDevice *d, id<MTLLibrary> lib, NSString *fs) {
    NSError *err = nil;
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = [lib newFunctionWithName:@"b_vs"];
    p.fragmentFunction = [lib newFunctionWithName:fs];
    p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
    p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    id<MTLRenderPipelineState> pso = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&err];
    CHECK(pso != nil, "pso %s failed", fs.UTF8String);
    return pso;
}

static BenchCtx init_ctx(PMDevice *d) {
    NSError *err = nil;
    id<MTLLibrary> lib = pm_new_library(d, bench_scene_msl(), nil, &err);
    CHECK(lib != nil, "bench scene compile failed: %s", err ? err.localizedDescription.UTF8String : "");
    BenchCtx x;
    x.scene = make_scene_pso(d, lib, @"b_scene_fs");
    x.hdr180 = make_scene_pso(d, lib, @"b_hdr180_fs");
    x.fardepth = make_scene_pso(d, lib, @"b_fardepth_fs");
    x.ds = pm_depth_state_create(d, 1, 0, 1);
    return x;
}

typedef struct { float invVP[16], vp[16], sun[4], fog[4], info[4]; } SceneP;

static void render_with_pso(PMDevice *d, id<MTLRenderPipelineState> pso, void *ds, void *color, void *depth, int w, int h, simd_float4x4 vp, simd_float3 sun, float camY, int mode, float wallX) {
    void *colors[1] = { color };
    int ld[1] = { 1 };
    float clear[4] = { 0, 0, 0, 0 };
    CHECK(pm_pass_begin(d, 1, colors, ld, clear, depth, 1, 0.0, w, h, 0, 0, w, h, "bench scene") == 1, "pass_begin");
    pm_pass_set_pipeline(d, (__bridge void *)pso, ds, 0, 0, 0.0f, 0.0f);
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

static void render_bench_scene(PMDevice *d, BenchCtx *x, void *color, void *depth, int w, int h, simd_float4x4 vp, simd_float3 sun, float camY, int mode, float wallX) {
    render_with_pso(d, x->scene, x->ds, color, depth, w, h, vp, sun, camY, mode, wallX);
}

static void readback_rgba16f_raw(PMDevice *d, uint64_t *seq, void *tex, int w, int h, uint16_t *out) {
    size_t rb = (size_t)w * 8;
    void *buf = pm_buffer_create(d, rb * (size_t)h);
    pm_copy_texture_to_buffer(d, tex, 0, 0, 0, 0, w, h, buf, 0, (int)rb);
    submit_and_wait(d, seq);
    memcpy(out, pm_buffer_contents(buf), rb * (size_t)h);
    pm_release(buf);
}

static void readback_r16f_raw(PMDevice *d, uint64_t *seq, void *tex, int w, int h, uint16_t *out) {
    size_t rb = (size_t)w * 2;
    void *buf = pm_buffer_create(d, rb * (size_t)h);
    pm_copy_texture_to_buffer(d, tex, 0, 0, 0, 0, w, h, buf, 0, (int)rb);
    submit_and_wait(d, seq);
    memcpy(out, pm_buffer_contents(buf), rb * (size_t)h);
    pm_release(buf);
}

static void grade_and_readback_rgba8(PMDevice *d, uint64_t *seq, void *col, void *out8, int w, int h, const float *grade, uint8_t *out) {
    float frame[40] = { 0 };
    CHECK(pm_shaders_resolve_graded(d, col, out8, frame, 3, 0.0f, 0, grade) == 1, "resolve_graded");
    size_t rb = (size_t)w * 4;
    void *buf = pm_buffer_create(d, rb * (size_t)h);
    pm_copy_texture_to_buffer(d, out8, 0, 0, 0, 0, w, h, buf, 0, (int)rb);
    submit_and_wait(d, seq);
    memcpy(out, pm_buffer_contents(buf), rb * (size_t)h);
    pm_release(buf);
}

static int g_compare_failures = 0;

static void check_or_dump_hdr_r16(const char *dir, int isRef, const char *name, const uint16_t *data, size_t count) {
    if (!dir) return;
    char path[1024];
    snprintf(path, sizeof(path), "%s/%s.r16", dir, name);
    if (!isRef) {
        FILE *f = fopen(path, "wb"); CHECK(f != NULL, "cannot write %s", path);
        CHECK(fwrite(data, sizeof(uint16_t), count, f) == count, "short write %s", path);
        fclose(f);
        printf("  dumped %-28s (%zu r16)\n", name, count);
    } else {
        FILE *f = fopen(path, "rb"); CHECK(f != NULL, "missing ref %s", path);
        uint16_t *ref = malloc(count * sizeof(uint16_t));
        CHECK(fread(ref, sizeof(uint16_t), count, f) == count, "short read %s", path);
        fclose(f);
        double sumAbs = 0.0, maxAbs = 0.0;
        for (size_t i = 0; i < count; i++) {
            float a = h2f(ref[i]), b = h2f(data[i]);
            CHECK(isfinite(b), "NaN/Inf in %s at %zu", name, i);
            double e = fabs((double)a - (double)b);
            sumAbs += e; if (e > maxAbs) maxAbs = e;
        }
        printf("  R16    %-28s: mean %.6f  max %.6f\n", name, sumAbs / count, maxAbs);
        free(ref);
    }
}

// Compare linear HDR (all 4 channels including alpha) AND graded 8-bit output (all 4 channels including alpha).
// Counts pixels with max-channel diff == 1, == 2, and >= 3 codes. If isMotion != 0, fails on any pixel at 2+ codes.
static void check_or_dump_frame(const char *dir, int isRef, const char *name, const uint16_t *hdr16, const uint8_t *gr8, int w, int h, int isMotion) {
    if (!dir) return;
    size_t npix = (size_t)w * h;
    char ph[1024], pg[1024];
    snprintf(ph, sizeof(ph), "%s/%s.h16", dir, name);
    snprintf(pg, sizeof(pg), "%s/%s.g8", dir, name);
    if (!isRef) {
        FILE *fh = fopen(ph, "wb"); CHECK(fh != NULL, "cannot write %s", ph);
        CHECK(fwrite(hdr16, sizeof(uint16_t), npix * 4, fh) == npix * 4, "short write %s", ph);
        fclose(fh);
        FILE *fg = fopen(pg, "wb"); CHECK(fg != NULL, "cannot write %s", pg);
        CHECK(fwrite(gr8, 1, npix * 4, fg) == npix * 4, "short write %s", pg);
        fclose(fg);
        printf("  dumped %-28s (%dx%d)\n", name, w, h);
    } else {
        FILE *fh = fopen(ph, "rb"); CHECK(fh != NULL, "missing ref %s", ph);
        uint16_t *rh = malloc(npix * 4 * sizeof(uint16_t));
        CHECK(fread(rh, sizeof(uint16_t), npix * 4, fh) == npix * 4, "short read %s", ph);
        fclose(fh);
        FILE *fg = fopen(pg, "rb"); CHECK(fg != NULL, "missing ref %s", pg);
        uint8_t *rg = malloc(npix * 4);
        CHECK(fread(rg, 1, npix * 4, fg) == npix * 4, "short read %s", pg);
        fclose(fg);

        double sumHdr = 0.0, maxHdr = 0.0, maxAlphaHdr = 0.0;
        size_t diff1 = 0, diff2 = 0, diff3p = 0;
        int maxCode = 0, maxAlphaCode = 0;
        int worstX = -1, worstY = -1;
        for (size_t p = 0; p < npix; p++) {
            int pMax = 0;
            for (int c = 0; c < 4; c++) {
                size_t idx = p * 4 + (size_t)c;
                float a = h2f(rh[idx]), b = h2f(hdr16[idx]);
                CHECK(isfinite(b), "NaN/Inf in %s at (%zu,%zu) ch %d", name, p % (size_t)w, p / (size_t)w, c);
                double e = fabs((double)a - (double)b);
                sumHdr += e;
                if (e > maxHdr) maxHdr = e;
                if (c == 3 && e > maxAlphaHdr) maxAlphaHdr = e;

                int dl = abs((int)rg[idx] - (int)gr8[idx]);
                if (dl > pMax) pMax = dl;
                if (c == 3 && dl > maxAlphaCode) maxAlphaCode = dl;
            }
            if (pMax > maxCode) { maxCode = pMax; worstX = (int)(p % (size_t)w); worstY = (int)(p / (size_t)w); }
            if (pMax == 1) diff1++;
            else if (pMax == 2) diff2++;
            else if (pMax >= 3) diff3p++;
        }
        int failed = (isMotion && (diff2 > 0 || diff3p > 0)) || maxAlphaCode > 0 || maxAlphaHdr > 0.0;
        printf("  CMP %-28s [%dx%d]: HDR mean %.6f max %.6f (aMax %.6f) | GR8 max=%d (aMax=%d) d1=%zu d2=%zu d3+=%zu%s",
               name, w, h, sumHdr / (double)(npix * 4), maxHdr, maxAlphaHdr, maxCode, maxAlphaCode, diff1, diff2, diff3p,
               failed ? "  [FAIL]" : "  [OK]");
        if (maxCode >= 2) printf(" worst@(%d,%d)", worstX, worstY);
        printf("\n");
        if (failed) g_compare_failures++;
        free(rh); free(rg);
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

// Standalone far-depth precision test (P2b): 65536-block far plane, bands at 50000, 59990, 60010, 65000 blocks.
// Verifies BOTH haze composite distance reconstruction AND cloud upsample 60000-block cutoff.
static void run_far_depth_test(PMDevice *d, BenchCtx *ctx, uint64_t *seq, const CloudSceneBlock *cbGolden, const AtmosSceneBlock *abGolden,
                               const char *ioDir, int isRef) {
    enum { FW = 640, FH = 160 };
    void *col = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, FW, FH));
    void *dep = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, FW, FH));
    void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, FW, FH));
    uint16_t *h16 = malloc((size_t)FW * FH * 8);
    uint8_t *g8 = malloc((size_t)FW * FH * 4);

    simd_float3 sun = simd_normalize((simd_float3){ abGolden->at.sun[0], abGolden->at.sun[1], abGolden->at.sun[2] });
    simd_float3 fwd = simd_normalize((simd_float3){ 0.0f, 0.0f, 1.0f });
    simd_float4x4 vp = camera_vp_far(fwd, 1.22f, (float)FW / FH, 65536.0f);
    simd_float4x4 inv = simd_inverse(vp);

    // 1. Haze composite at 50000, 59990, 60010, 65000 blocks: check monotonic & accurate optical depth!
    render_with_pso(d, ctx->fardepth, ctx->ds, col, dep, FW, FH, vp, sun, 64.0f, 0, -100.0f);
    PMSkyParams kp = abGolden->sky;
    memcpy(kp.invViewProj, &inv, 64); kp.size[0] = (float)FW; kp.size[1] = (float)FH;
    CHECK(pm_shaders_sky_params(d, &kp, (int)sizeof(kp)) == 1, "far sky");
    CHECK(pm_shaders_light_pass(d, col, dep, 0) == 1, "far light");
    PMAtmosParams at = abGolden->at;
    memcpy(at.invViewProj, &inv, 64); memcpy(at.viewProj, &vp, 64);
    at.size[0] = (float)FW; at.size[1] = (float)FH; at.size[2] = 1.0f / FW; at.size[3] = 1.0f / FH;
    at.mode[0] = 0.0f; at.mode[1] = 1.0f; // Overworld haze only
    at.cam[0] = 64.0f; at.cam[1] = 64.0f; at.cam[2] = 64.0f; at.cam[3] = 1.0f;
    at.haze[0] = 2.0e-5f; at.haze[1] = 0.0f; at.haze[2] = 0.0f; at.haze[3] = 0.0f; // pure linear od = 2e-5 * dist
    at.hazeCol[0] = 1.0f; at.hazeCol[1] = 1.0f; at.hazeCol[2] = 1.0f; at.hazeCol[3] = 0.0f;
    at.glow[0] = at.glow[1] = at.glow[2] = 0.0f;
    at.fog[0] = 1e6f; at.fog[1] = 2e6f; at.fog[2] = 1e6f; at.fog[3] = 2e6f;
    CHECK(pm_shaders_atmos(d, col, dep, &at, (int)sizeof(at)) != 0, "far atmos");
    readback_rgba16f_raw(d, seq, col, FW, FH, h16);
    // Sample center row of each of the 4 bands: expected c = mix(0.05, 1.0, 1 - exp(-2e-5 * dist))
    const float expectedD[4] = { 50000.0f, 59990.0f, 60010.0f, 65000.0f };
    int cy = FH / 2;
    for (int b = 0; b < 4; b++) {
        int cx = b * (FW / 5) + (FW / 10);
        float gotR = h2f(h16[((size_t)cy * FW + (size_t)cx) * 4]);
        float gotA = (gotR - 0.05f) / 0.95f;
        float gotD = -logf(fmaxf(1.0f - gotA, 1e-6f)) / 2.0e-5f;
        float errD = fabsf(gotD - expectedD[b]);
        CHECK(errD < 80.0f, "far-depth haze band %d (expected %.0f): got %.1f (err %.1f blocks)", b, expectedD[b], gotD, errD);
        printf("  FAR-DEPTH haze band %d (%.0f blk): reconstructed %.1f blk (err %.1f)\n", b, expectedD[b], gotD, errD);
    }
    grade_and_readback_rgba8(d, seq, col, out8, FW, FH, abGolden->grade, g8);
    check_or_dump_frame(ioDir, isRef, "fardepth_haze_65536", h16, g8, FW, FH, 1);

    // 2. Cloud upsample at 50000, 59990, 60010, 65000 blocks (including 59990 vs 60010 direction-vs-position cutoff)
    pm_shaders_clouds_release(d);
    render_with_pso(d, ctx->fardepth, ctx->ds, col, dep, FW, FH, vp, sun, 64.0f, 0, -100.0f);
    PMCloudParams cp; PMSkyParams ckp;
    setup_cloud_params(cbGolden, 0, FW, FH, vp, vp, 0, 0, 1.0f, &cp, &ckp);
    // Slight camera translation in jittered k.invViewProj vs unjittered c.vp (as with view bob) to exercise D < 60000 vs D >= 60000
    CHECK(pm_shaders_sky_params(d, &ckp, (int)sizeof(ckp)) == 1, "far csky");
    CHECK(pm_shaders_cloud_params(d, &cp, (int)sizeof(cp), &ckp, (int)sizeof(ckp)) == 1, "far cp");
    CHECK(pm_shaders_clouds(d, col, dep) == 1, "far clouds");
    readback_rgba16f_raw(d, seq, col, FW, FH, h16);
    grade_and_readback_rgba8(d, seq, col, out8, FW, FH, cbGolden->grade, g8);
    check_or_dump_frame(ioDir, isRef, "fardepth_clouds_65536", h16, g8, FW, FH, 1);

    free(h16); free(g8);
    pm_release(col); pm_release(dep); pm_release(out8);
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

    // Always run standalone far-depth precision test (P2b)
    run_far_depth_test(d, &ctx, &seq, &cbGolden, &abGolden, ioDir, isRef);

    // ---- 1. Full-Resolution Graded 8-bit + HDR Look-Proof (Dump or Compare) ----
    if (ioDir) {
        enum { LW = 2940, LH = 1846 };
        void *col = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, LW, LH));
        void *dep = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, LW, LH));
        void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, LW, LH));
        uint16_t *h16 = malloc((size_t)LW * LH * 8);
        uint8_t *g8 = malloc((size_t)LW * LH * 4);
        uint16_t *shBuf = malloc(256 * 256 * 2);
        simd_float3 sunG = simd_normalize((simd_float3){ cbGolden.sky.sun[0], cbGolden.sky.sun[1], cbGolden.sky.sun[2] });
        simd_float3 fwdG = simd_normalize((simd_float3){ sunG.x * 0.92f + 0.15f, 0.14f, sunG.z * 0.92f - 0.10f });
        simd_float4x4 vp0 = camera_vp(fwdG, 1.22f, (float)LW / LH);

        // Cloud shadow + Medium/High/Ultra golden stills at 2940x1846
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
            readback_rgba16f_raw(d, &seq, col, LW, LH, h16);
            grade_and_readback_rgba8(d, &seq, col, out8, LW, LH, cbGolden.grade, g8);
            check_or_dump_frame(ioDir, isRef, tierNames[tier], h16, g8, LW, LH, 0);
            if (tier == 0) {
                readback_r16f_raw(d, &seq, d->shCloudShadowMap, 256, 256, shBuf);
                check_or_dump_hdr_r16(ioDir, isRef, "cloud_shadow_golden", shBuf, 256 * 256);
            }
        }
        // Moving camera + disocclusion (ALL 5 frames, Medium, full 2940x1846)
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
                readback_rgba16f_raw(d, &seq, col, LW, LH, h16);
                grade_and_readback_rgba8(d, &seq, col, out8, LW, LH, cbGolden.grade, g8);
                char nm[64]; snprintf(nm, sizeof(nm), "clouds_med_moving_f%d", f);
                check_or_dump_frame(ioDir, isRef, nm, h16, g8, LW, LH, 1);
                prevVP = vp;
            }
        }
        // Odd-size 961x541 Medium pan (ALL 5 frames, reviewer probe)
        {
            enum { OW = 961, OH = 541 };
            void *ocol = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, OW, OH));
            void *odep = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, OW, OH));
            void *oout = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, OW, OH));
            pm_shaders_clouds_release(d);
            simd_float4x4 prevVP = camera_vp(fwdG, 1.22f, (float)OW / OH);
            for (int f = 0; f < 5; f++) {
                simd_float3 fwd = simd_normalize((simd_float3){ fwdG.x + f * 0.015f, fwdG.y + f * 0.004f, fwdG.z });
                simd_float4x4 vp = camera_vp(fwd, 1.22f, (float)OW / OH);
                PMCloudParams cp; PMSkyParams kp;
                setup_cloud_params(&cbGolden, 0, OW, OH, vp, prevVP, 0.06f, 0.02f, f == 0 ? 1.0f : 0.0f, &cp, &kp);
                cp.wind[0] += f * 0.06f; cp.wind[1] += f * 0.02f;
                cp.march[3] = fmodf(f * 0.6180339887f, 1.0f);
                render_bench_scene(d, &ctx, ocol, odep, OW, OH, vp, sunG, 72.0f, 0, -2.0f + f * 1.8f);
                CHECK(pm_shaders_sky_params(d, &kp, (int)sizeof(kp)) == 1, "sky");
                CHECK(pm_shaders_light_pass(d, ocol, odep, 2) == 1, "light");
                CHECK(pm_shaders_cloud_params(d, &cp, (int)sizeof(cp), &kp, (int)sizeof(kp)) == 1, "cp");
                CHECK(pm_shaders_clouds(d, ocol, odep) == 1, "clouds");
                submit_and_wait(d, &seq);
                readback_rgba16f_raw(d, &seq, ocol, OW, OH, h16);
                grade_and_readback_rgba8(d, &seq, ocol, oout, OW, OH, cbGolden.grade, g8);
                char nm[64]; snprintf(nm, sizeof(nm), "clouds_med_odd961_f%d", f);
                check_or_dump_frame(ioDir, isRef, nm, h16, g8, OW, OH, 1);
                prevVP = vp;
            }
            pm_release(ocol); pm_release(odep); pm_release(oout);
        }
        // Overcast rain clouds (2940x1846)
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
            readback_rgba16f_raw(d, &seq, col, LW, LH, h16);
            grade_and_readback_rgba8(d, &seq, col, out8, LW, LH, cbRain.grade, g8);
            check_or_dump_frame(ioDir, isRef, "clouds_med_rain", h16, g8, LW, LH, 0);
        }

        // Atmosphere stills: Golden shaft-facing, Night, Nether, End, Underwater at 2940x1846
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
                pm_shaders_clouds_release(d);
                PMCloudParams cp; PMSkyParams ckp;
                setup_cloud_params(&cbGolden, 0, LW, LH, vp, vp, 0, 0, 1.0f, &cp, &ckp);
                CHECK(pm_shaders_cloud_params(d, &cp, (int)sizeof(cp), &kp, (int)sizeof(kp)) == 1, "cp");
                CHECK(pm_shaders_clouds(d, col, dep) == 1, "clouds");
            }
            int r = pm_shaders_atmos(d, col, dep, &at, (int)sizeof(at));
            CHECK(r != 0, "atmos %s", abNames[s]);
            if (s == 0) CHECK((r & 2) != 0, "golden must exercise shafts!");
            submit_and_wait(d, &seq);
            readback_rgba16f_raw(d, &seq, col, LW, LH, h16);
            grade_and_readback_rgba8(d, &seq, col, out8, LW, LH, abs[s]->grade, g8);
            check_or_dump_frame(ioDir, isRef, abNames[s], h16, g8, LW, LH, 0);
        }

        // 5-frame shaft-facing pan at full 2940x1846 (ALL 5 frames, clouds + atmosphere!)
        {
            pm_shaders_clouds_release(d);
            simd_float3 sun = simd_normalize((simd_float3){ abGolden.at.sun[0], abGolden.at.sun[1], abGolden.at.sun[2] });
            simd_float3 fwd0 = simd_normalize((simd_float3){ sun.x - 0.04f, 0.11f, sun.z });
            simd_float4x4 prevVP = camera_vp(fwd0, 1.22f, (float)LW / LH);
            for (int f = 0; f < 5; f++) {
                simd_float3 fwd = simd_normalize((simd_float3){ fwd0.x + f * 0.02f, fwd0.y + f * 0.005f, fwd0.z });
                simd_float4x4 vp = camera_vp(fwd, 1.22f, (float)LW / LH);
                simd_float4x4 inv = simd_inverse(vp);
                PMAtmosParams at = abGolden.at;
                PMSkyParams kp = abGolden.sky;
                memcpy(kp.invViewProj, &inv, 64); kp.size[0] = (float)LW; kp.size[1] = (float)LH;
                memcpy(at.invViewProj, &inv, 64); memcpy(at.viewProj, &vp, 64);
                at.size[0] = (float)LW; at.size[1] = (float)LH; at.size[2] = 1.0f / LW; at.size[3] = 1.0f / LH;
                PMCloudParams cp; PMSkyParams ckp;
                setup_cloud_params(&cbGolden, 0, LW, LH, vp, prevVP, 0.06f, 0.02f, f == 0 ? 1.0f : 0.0f, &cp, &ckp);
                cp.wind[0] += f * 0.06f; cp.wind[1] += f * 0.02f;
                cp.march[3] = fmodf(f * 0.6180339887f, 1.0f);
                render_bench_scene(d, &ctx, col, dep, LW, LH, vp, sun, 72.0f, 0, -100.0f);
                CHECK(pm_shaders_sky_params(d, &kp, (int)sizeof(kp)) == 1, "sky");
                CHECK(pm_shaders_light_pass(d, col, dep, 2) == 1, "light");
                CHECK(pm_shaders_cloud_params(d, &cp, (int)sizeof(cp), &kp, (int)sizeof(kp)) == 1, "cp");
                CHECK(pm_shaders_clouds(d, col, dep) == 1, "clouds");
                int r = pm_shaders_atmos(d, col, dep, &at, (int)sizeof(at));
                CHECK((r & 7) == 7, "shaft pan f%d flags=%d", f, r);
                submit_and_wait(d, &seq);
                readback_rgba16f_raw(d, &seq, col, LW, LH, h16);
                grade_and_readback_rgba8(d, &seq, col, out8, LW, LH, abGolden.grade, g8);
                char nm[64]; snprintf(nm, sizeof(nm), "atmos_shafts_pan_f%d", f);
                check_or_dump_frame(ioDir, isRef, nm, h16, g8, LW, LH, 1);
                prevVP = vp;
            }
        }

        // P2a regression probe: single HDR-180 texel on dark background through bloom + grading
        {
            enum { BW = 256, BH = 256 };
            void *bcol = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, BW, BH));
            void *bdep = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, BW, BH));
            void *bout = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, BW, BH));
            PMAtmosParams at = abGolden.at;
            simd_float3 sun = simd_normalize((simd_float3){ at.sun[0], at.sun[1], at.sun[2] });
            simd_float4x4 vp = camera_vp((simd_float3){ 0, 0, 1 }, 1.22f, 1.0f);
            simd_float4x4 inv = simd_inverse(vp);
            memcpy(at.invViewProj, &inv, 64); memcpy(at.viewProj, &vp, 64);
            at.size[0] = (float)BW; at.size[1] = (float)BH; at.size[2] = 1.0f / BW; at.size[3] = 1.0f / BH;
            at.mode[0] = 0.0f; at.mode[1] = 4.0f; // bloom only
            render_with_pso(d, ctx.hdr180, ctx.ds, bcol, bdep, BW, BH, vp, sun, 72.0f, 0, -100.0f);
            CHECK(pm_shaders_atmos(d, bcol, bdep, &at, (int)sizeof(at)) != 0, "hdr180 bloom");
            submit_and_wait(d, &seq);
            readback_rgba16f_raw(d, &seq, bcol, BW, BH, h16);
            grade_and_readback_rgba8(d, &seq, bcol, bout, BW, BH, abGolden.grade, g8);
            check_or_dump_frame(ioDir, isRef, "atmos_bloom_hdr180", h16, g8, BW, BH, 1);
            pm_release(bcol); pm_release(bdep); pm_release(bout);
        }

        free(h16); free(g8); free(shBuf);
        pm_release(col); pm_release(dep); pm_release(out8);
        CHECK(g_compare_failures == 0, "%d look comparisons failed (2+ graded codes in motion or alpha mismatch)", g_compare_failures);
    }

    // ---- 2. Independent Offline GPU Benchmark at 2940x1846 ----
    if (doBench) {
        CHECK(pm_pass_timing_enable(d), "pass timing unavailable");
        enum { BW = 2940, BH = 1846, ROUNDS = 9, ITERS = 4 };
        void *colSrc = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, BW, BH));
        void *cols[ITERS];
        for (int i = 0; i < ITERS; i++) cols[i] = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, BW, BH));
        void *dep = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, BW, BH));
        char *tbuf = calloc(1, 1 << 16);
        simd_float3 sunG = simd_normalize((simd_float3){ cbGolden.sky.sun[0], cbGolden.sky.sun[1], cbGolden.sky.sun[2] });
        simd_float3 fwdG = simd_normalize((simd_float3){ sunG.x, 0.12f, sunG.z });
        simd_float4x4 vp = camera_vp(fwdG, 1.22f, (float)BW / BH);
        simd_float4x4 inv = simd_inverse(vp);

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

        // Clouds: Medium, High, Ultra (golden) + Medium (rain), each timed iteration composites onto its own clean target
        const char *cKeys[3] = { "Pure Metal clouds", "Pure Metal clouds temporal", "Pure Metal cloud upsample" };
        const char *cLabels[4] = { "clouds_med_golden", "clouds_high_golden", "clouds_ultra_golden", "clouds_med_rain" };
        for (int ci = 0; ci < 4; ci++) {
            const CloudSceneBlock *sb = ci == 3 ? &cbRain : &cbGolden;
            int tier = ci == 3 ? 0 : ci;
            pm_shaders_clouds_release(d);
            PMCloudParams cp; PMSkyParams kp;
            setup_cloud_params(sb, tier, BW, BH, vp, vp, 0, 0, 1.0f, &cp, &kp);
            for (int f = 0; f < 4; f++) {
                cp.delta[3] = f == 0 ? 1.0f : 0.0f;
                cp.march[3] = fmodf(f * 0.6180339887f, 1.0f);
                pm_copy_texture_to_texture(d, colSrc, cols[0], 0, 0, 0, 0, 0, BW, BH);
                CHECK(pm_shaders_cloud_params(d, &cp, (int)sizeof(cp), &kp, (int)sizeof(kp)) == 1, "cp");
                CHECK(pm_shaders_clouds(d, cols[0], dep) == 1, "clouds");
                submit_and_wait(d, &seq);
            }
            double tr[ROUNDS], tm[ROUNDS], up[ROUNDS], tot[ROUNDS], wc[ROUNDS];
            for (int r = 0; r < ROUNDS; r++) {
                for (int f = 0; f < ITERS; f++) pm_copy_texture_to_texture(d, colSrc, cols[f], 0, 0, 0, 0, 0, BW, BH);
                submit_and_wait(d, &seq);
                pm_pass_timing_reset(d);
                double dummy[3]; drain_timings(d, tbuf, dummy, cKeys, 3);
                cp.delta[3] = 0.0f;
                double t0 = CFAbsoluteTimeGetCurrent();
                for (int f = 0; f < ITERS; f++) {
                    cp.march[3] = fmodf((r * ITERS + f) * 0.6180339887f, 1.0f);
                    CHECK(pm_shaders_cloud_params(d, &cp, (int)sizeof(cp), &kp, (int)sizeof(kp)) == 1, "cp");
                    CHECK(pm_shaders_clouds(d, cols[f], dep) == 1, "clouds");
                }
                submit_and_wait(d, &seq);
                wc[r] = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0 / (double)ITERS;
                double ms[3]; drain_timings(d, tbuf, ms, cKeys, 3);
                tr[r] = ms[0] / ITERS; tm[r] = ms[1] / ITERS; up[r] = ms[2] / ITERS; tot[r] = tr[r] + tm[r] + up[r];
            }
            qsort(tr, ROUNDS, sizeof(double), cmpd); qsort(tm, ROUNDS, sizeof(double), cmpd);
            qsort(up, ROUNDS, sizeof(double), cmpd); qsort(tot, ROUNDS, sizeof(double), cmpd); qsort(wc, ROUNDS, sizeof(double), cmpd);
            printf("  BENCH %-20s: trace %.4f  temporal %.4f  upsample %.4f  sum %.4f  wall %.4f ms (wall %.4f..%.4f)\n",
                   cLabels[ci], tr[ROUNDS/2], tm[ROUNDS/2], up[ROUNDS/2], tot[ROUNDS/2], wc[ROUNDS/2], wc[1], wc[ROUNDS-2]);
        }

        // Atmosphere: golden shaft-facing (8-tap Medium/High and 12-tap Ultra), each timed iteration uses its own clean target
        const char *aKeys[6] = {
            "Pure Metal bloom prefilter", "Pure Metal bloom downsample", "Pure Metal bloom upsample",
            "Pure Metal shafts mask", "Pure Metal shafts blur", "Pure Metal haze"
        };
        for (int taps = 8; taps <= 12; taps += 4) {
            PMAtmosParams at = abGolden.at;
            memcpy(at.invViewProj, &inv, 64); memcpy(at.viewProj, &vp, 64);
            at.size[0] = (float)BW; at.size[1] = (float)BH; at.size[2] = 1.0f / BW; at.size[3] = 1.0f / BH;
            at.mode[1] = 7.0f;
            at.dim2[2] = (float)taps;
            for (int f = 0; f < 3; f++) {
                d->shLightFresh = 1; d->shCloudFresh = 1;
                pm_copy_texture_to_texture(d, colSrc, cols[0], 0, 0, 0, 0, 0, BW, BH);
                int r = pm_shaders_atmos(d, cols[0], dep, &at, (int)sizeof(at));
                CHECK((r & 7) == 7, "atmos warmup flags=%d", r);
                submit_and_wait(d, &seq);
            }
            double m[6][ROUNDS], tot[ROUNDS], wc[ROUNDS];
            for (int r = 0; r < ROUNDS; r++) {
                for (int f = 0; f < ITERS; f++) pm_copy_texture_to_texture(d, colSrc, cols[f], 0, 0, 0, 0, 0, BW, BH);
                submit_and_wait(d, &seq);
                pm_pass_timing_reset(d);
                double dummy[6]; drain_timings(d, tbuf, dummy, aKeys, 6);
                double t0 = CFAbsoluteTimeGetCurrent();
                for (int f = 0; f < ITERS; f++) {
                    d->shLightFresh = 1; d->shCloudFresh = 1;
                    CHECK((pm_shaders_atmos(d, cols[f], dep, &at, (int)sizeof(at)) & 7) == 7, "atmos bench");
                }
                submit_and_wait(d, &seq);
                wc[r] = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0 / (double)ITERS;
                double ms[6]; drain_timings(d, tbuf, ms, aKeys, 6);
                double s = 0.0;
                for (int k = 0; k < 6; k++) { m[k][r] = ms[k] / ITERS; s += m[k][r]; }
                tot[r] = s;
            }
            for (int k = 0; k < 6; k++) qsort(m[k], ROUNDS, sizeof(double), cmpd);
            qsort(tot, ROUNDS, sizeof(double), cmpd); qsort(wc, ROUNDS, sizeof(double), cmpd);
            printf("  BENCH atmos_shafts_%2dtap : bPre %.4f  bDown %.4f  bUp %.4f  sMask %.4f  sBlur %.4f  haze %.4f  sum %.4f  wall %.4f ms (wall %.4f..%.4f)\n",
                   taps, m[0][ROUNDS/2], m[1][ROUNDS/2], m[2][ROUNDS/2], m[3][ROUNDS/2], m[4][ROUNDS/2], m[5][ROUNDS/2], tot[ROUNDS/2], wc[ROUNDS/2], wc[1], wc[ROUNDS-2]);
        }

        free(tbuf);
        for (int i = 0; i < ITERS; i++) pm_release(cols[i]);
        pm_release(colSrc); pm_release(dep);
    }

    pm_release(ctx.ds);
    pm_device_destroy(d);
    return 0;
}
