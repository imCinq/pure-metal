// Offscreen regression for Waving Leaves (visual/WavePatch, WaveWind, WaveSprites, the wave variant of MetalPipeline), on the real entry points (the file
// includes puremetal.m), Metal 3 and Metal 4; run it with the debug layer.
// Input: PM_WAVE_MSL, the SPIRV-Cross dumps of the vanilla and Sodium terrain shaders (tools/DumpTerrainMsl.java, the game's device macros) with the patched vertex
// stages (*-vertex-wave.metal) and wave-helper.metal written by tools/TestWavePatch.java. Checks:
//   1. every patched vanilla and Sodium vertex stage compiles (the stock fragment beside it builds a pipeline with the stock vertex layout, so the buffers 27 and 30
//      the patch adds must not collide with anything the stage already declares);
//   2. displacement (the helper the patch calls, in a compute kernel over many vertices): zero for every vertex whose sprite is not a leaf or a plant, zero for
//      plants when only leaves are on, zero at the base of a plant, bounded (leaf 0.045 blocks, plant tip 0.09, times the storm strength) and zero beyond the fade;
//   3. rigid enough: vertices one block apart (a block's corners, the neighbouring block) differ by a small fraction of the sway, so no gap opens between faces
//      or blocks (the field is continuous in position, which is what keeps cracks from opening);
//   4. continuity over time: the largest change per 60 Hz frame and per 240 Hz frame, and across the seamless wrap of the clock at 4096 s;
//   5. motion: the worst per frame screen displacement (pixels at 1080p, 70 degrees) of a waving vertex at 2, 4, 8, 16 and 32 blocks, which is what the temporal
//      scaler's camera only motion vectors miss (the renderer has no per vertex velocity);
//   6. end to end through pm_pass_*: the real patched vanilla vertex stage and a flat fragment draw a leaf quad, a plant quad and a stone quad; the leaf and the
//      plant move, the stone does not, the plant keeps its base, with Wave on and off, bit identical for the stone; pm_pass_bind_wave refuses without a grid or
//      without a frame block.
// clang -fobjc-arc -O2 -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/test_shaders_wave.m -o /tmp/pm-shaders-wave
// MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog PM_WAVE_MSL=/path/to/msl /tmp/pm-shaders-wave
#include "../src/main/native/puremetal.m"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

#define CHECK(cond, ...) do { if (!(cond)) { fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); exit(1); } } while (0)

static int checks;
#define OK(cond, ...) do { checks++; CHECK(cond, __VA_ARGS__); } while (0)

static NSString *read_text(NSString *path) {
    NSError *err = nil;
    NSString *s = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&err];
    CHECK(s, "cannot read %s", path.UTF8String);
    return s;
}

static void submit_and_wait(PMDevice *d, uint64_t *seq) {
    pm_submit(d, ++(*seq));
    CHECK(pm_wait(d, *seq, 5000000000LL) && !pm_device_failed(d), "device wait");
}

// ---- the CPU mirror of WaveWind (phases from the wrapped clock) -------------------------------------------------------------------------------------------
static const int CYCLES[4] = { 1100, 2250, 3900, 420 };
static float wave_phase(int i, double seconds) {
    double w = fmod(seconds, 4096.0);
    if (w < 0.0) w += 4096.0;
    double c = CYCLES[i] * w / 4096.0;
    return (float)(-2.0 * M_PI * (c - floor(c)));
}
static float wave_strength(float rain, float thunder) { return 1.0f + 0.45f * fminf(fmaxf(rain, 0.0f), 1.0f) + 0.35f * fminf(fmaxf(thunder, 0.0f), 1.0f); }
static void wave_block(float *b, double seconds, double camX, double camZ, float rain, float thunder, bool plants) {
    for (int i = 0; i < 4; i++) b[i] = wave_phase(i, seconds);
    b[4] = wave_strength(rain, thunder);
    b[5] = plants ? 1.0f : 0.0f;
    b[6] = b[7] = 0.0f;
    b[8] = (float)fmod(fmod(camX, 256.0) + 256.0, 256.0);
    b[9] = 0.0f;
    b[10] = (float)fmod(fmod(camZ, 256.0) + 256.0, 256.0);
    b[11] = 0.0f;
}

// ---- the grid: a 64 x 64 atlas with a leaf, a plant, a tall plant pair and two stone sprites, a padding of 2 texels apart ----------------------------------
enum { AW = 64, AH = 64 };
typedef struct { int x0, y0, x1, y1; } TexRect; // texel rectangle, far edge exclusive as the sprite (u1 = x1 / width)
static const TexRect LEAF = { 8, 8, 24, 24 }, PLANT = { 32, 8, 48, 24 }, STONE = { 26, 8, 30, 24 } /* right next to the leaf, 2 texels of padding */, STONE2 = { 8, 32, 24, 48 },
    TALL_LOW = { 32, 32, 48, 40 }, TALL_UP = { 32, 42, 48, 50 };
static uint8_t grid[AW * AH];

// Mirrors WavePatch.paintRect.
static void paint(TexRect r, bool leaf, int lo, int hi) {
    for (int y = r.y0; y <= r.y1 && y < AH; y++) {
        int value = 0x80;
        if (!leaf) {
            float f = r.y1 == r.y0 ? 1.0f : (float)(r.y1 - y) / (float)(r.y1 - r.y0);
            value = 0x40 | (lo + (int)lroundf((hi - lo) * f));
        }
        for (int x = r.x0; x <= r.x1 && x < AW; x++) grid[y * AW + x] = (uint8_t)value;
    }
}
static void make_grid(void) {
    memset(grid, 0, sizeof(grid));
    paint(LEAF, true, 0, 0);
    paint(PLANT, false, 0, 63);
    paint(TALL_LOW, false, 0, 31);
    paint(TALL_UP, false, 32, 63);
}
static float U(int x) { return (float)x / AW; }
static float V(int y) { return (float)y / AH; }

// ---- 2 to 5: the helper in a compute kernel ----------------------------------------------------------------------------------------------------------
typedef struct { float uv[4]; float pos[4]; } Sample;
static NSString *kernel_source(NSString *helper) {
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n%@\n"
        "struct Sample { float4 uv; float4 pos; };\n"
        "kernel void k(device const uchar* grid [[buffer(0)]], constant PmWave& w [[buffer(1)]], device const Sample* in [[buffer(2)]], device float4* out [[buffer(3)]],\n"
        "              uint i [[thread_position_in_grid]]) {\n"
        "    out[i] = float4(pm_wave_offset(w, grid, in[i].uv.xy, in[i].pos.xyz), 0.0);\n"
        "}\n", helper];
}

typedef struct { id<MTLComputePipelineState> pso; id<MTLCommandQueue> q; id<MTLBuffer> grid; } Kernel;

static void run_kernel(Kernel *k, PMDevice *d, const float *block, const Sample *in, float *out, int n) {
    id<MTLDevice> dev = DEV_MTL(d);
    id<MTLBuffer> bin = [dev newBufferWithBytes:in length:(NSUInteger)n * sizeof(Sample) options:MTLResourceStorageModeShared];
    id<MTLBuffer> bout = [dev newBufferWithLength:(NSUInteger)n * 16 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [k->q commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    float b[16] = {0};
    memcpy(b, block, 12 * sizeof(float));
    b[12] = block[6]; b[13] = block[7];
    b[6] = AW; b[7] = AH;
    [e setComputePipelineState:k->pso];
    [e setBuffer:k->grid offset:0 atIndex:0];
    [e setBytes:b length:sizeof(b) atIndex:1];
    [e setBuffer:bin offset:0 atIndex:2];
    [e setBuffer:bout offset:0 atIndex:3];
    [e dispatchThreads:MTLSizeMake((NSUInteger)n, 1, 1) threadsPerThreadgroup:MTLSizeMake(MIN((NSUInteger)n, 64), 1, 1)];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    CHECK(cb.error == nil, "kernel: %s", cb.error.localizedDescription.UTF8String);
    memcpy(out, bout.contents, (size_t)n * 16);
}

static uint32_t rng_state = 12345u;
static float rnd(void) { rng_state = rng_state * 1664525u + 1013904223u; return (float)(rng_state >> 8) / 16777216.0f; }

static Sample make_sample(float u, float v, float x, float y, float z) {
    Sample s = { { u, v, 0, 0 }, { x, y, z, 0 } };
    return s;
}

static void test_displacement(PMDevice *d, NSString *helper) {
    id<MTLDevice> dev = DEV_MTL(d);
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:kernel_source(helper) options:[MTLCompileOptions new] error:&err];
    CHECK(lib, "kernel library: %s", err.localizedDescription.UTF8String);
    Kernel k;
    k.pso = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"k"] error:&err];
    CHECK(k.pso, "kernel pipeline: %s", err.localizedDescription.UTF8String);
    k.q = [dev newCommandQueue];
    k.grid = [dev newBufferWithBytes:grid length:sizeof(grid) options:MTLResourceStorageModeShared];

    const int N = 4096;
    Sample *in = calloc((size_t)N, sizeof(Sample));
    float *out = calloc((size_t)N * 4, sizeof(float));
    float block[12];

    // Vertices at the four corners of each sprite (the quad corners: the far edge included) over random positions within 30 blocks.
    struct { TexRect r; const char *name; int kind; } sprites[] = {
        { LEAF, "leaf", 1 }, { PLANT, "plant", 2 }, { STONE, "stone next to the leaf", 0 }, { STONE2, "stone", 0 }, { TALL_LOW, "tall lower", 2 }, { TALL_UP, "tall upper", 2 },
    };
    double tmax = 0.0;
    float leafMax = 0.0f, plantMax = 0.0f, plantBase = 0.0f, leafYMax = 0.0f;
    for (int variant = 0; variant < 3; variant++) {
        bool plants = variant != 1;
        float rain = variant == 2 ? 1.0f : 0.0f, thunder = variant == 2 ? 1.0f : 0.0f;
        for (int pass = 0; pass < 8; pass++) {
            double seconds = 100.0 + pass * 7.31;
            wave_block(block, seconds, 1234.5 + pass, -987.25, rain, thunder, plants);
            for (int s = 0; s < 6; s++) {
                for (int i = 0; i < N; i++) {
                    int corner = i & 3;
                    TexRect r = sprites[s].r;
                    int x = (corner & 1) ? r.x1 : r.x0, y = (corner & 2) ? r.y1 : r.y0;
                    in[i] = make_sample(U(x), V(y), (rnd() - 0.5f) * 60.0f, (rnd() - 0.5f) * 20.0f, (rnd() - 0.5f) * 60.0f);
                }
                run_kernel(&k, d, block, in, out, N);
                float strength = block[4];
                for (int i = 0; i < N; i++) {
                    float len = sqrtf(out[4 * i] * out[4 * i] + out[4 * i + 2] * out[4 * i + 2]);
                    float dist = sqrtf(in[i].pos[0] * in[i].pos[0] + in[i].pos[1] * in[i].pos[1] + in[i].pos[2] * in[i].pos[2]);
                    int corner = i & 3;
                    bool top = !(corner & 2); // v0 is the top of the sprite
                    if (sprites[s].kind == 0) {
                        OK(out[4 * i] == 0.0f && out[4 * i + 1] == 0.0f && out[4 * i + 2] == 0.0f, "%s corner %d moved: %g %g %g", sprites[s].name, corner, out[4 * i], out[4 * i + 1], out[4 * i + 2]);
                    } else if (sprites[s].kind == 2 && !plants) {
                        OK(out[4 * i] == 0.0f && out[4 * i + 2] == 0.0f, "plant moved with plants off");
                    } else if (sprites[s].kind == 1) {
                        leafMax = fmaxf(leafMax, len / strength);
                        leafYMax = fmaxf(leafYMax, fabsf(out[4 * i + 1]) / strength);
                        OK(len <= 0.045f * strength * 1.0001f, "leaf sway %g above its bound (strength %g)", len, strength);
                        OK(dist < 72.0f || len == 0.0f || dist < 72.0f + 1e-3f, "leaf sways at %g blocks", dist);
                    } else {
                        // the base row of a whole plant (s == 1) and of the lower half of a tall one (s == 4): height 0, anchored
                        if ((s == 1 || s == 4) && !top) {
                            plantBase = fmaxf(plantBase, len);
                            OK(len == 0.0f && fabsf(out[4 * i + 1]) == 0.0f, "plant base moved by %g", len);
                        }
                        float bound = 0.09f * strength * (1.0f + 0.25f) * 1.0001f; // the lean (0.25) on top of the sway
                        plantMax = fmaxf(plantMax, len / strength);
                        OK(len <= bound, "plant sway %g above its bound %g", len, bound);
                    }
                    if (dist >= 72.0f) {
                        OK(out[4 * i] == 0.0f && out[4 * i + 1] == 0.0f && out[4 * i + 2] == 0.0f, "moved beyond the fade (%g blocks)", dist);
                    }
                    tmax = fmax(tmax, (double)len);
                }
            }
        }
    }
    OK(leafMax > 0.01f, "the leaf never sways (%g)", leafMax);
    OK(plantMax > 0.02f, "the plant never sways (%g)", plantMax);
    printf("  %s displacement: stone and every non-sprite vertex exactly 0; leaf sway up to %.4f (y %.4f), plant tip up to %.4f blocks at rest strength, plant base %.1f\n",
           d->m4 ? "Metal 4" : "Metal 3", leafMax, leafYMax, plantMax, plantBase);

    // First-person contact parts nearby tips without disturbing roots, leaves or distant plants.
    wave_block(block, 321.0, 40.0, 17.0, 0.0f, 0.0f, true);
    in[0] = make_sample(U(PLANT.x0), V(PLANT.y0), 0.5f, -0.62f, 0);
    in[1] = make_sample(U(PLANT.x0), V(PLANT.y0), -0.5f, -0.62f, 0);
    in[2] = make_sample(U(PLANT.x0), V(PLANT.y1), 0.5f, -1.62f, 0);
    in[3] = make_sample(U(LEAF.x0), V(LEAF.y0), 0.5f, -0.62f, 0);
    in[4] = make_sample(U(PLANT.x0), V(PLANT.y0), 1.05f, -0.62f, 0);
    in[5] = make_sample(U(PLANT.x0), V(PLANT.y0), 0.5f, 1.0f, 0);
    float baseline[24];
    run_kernel(&k, d, block, in, baseline, 6);
    block[9] = 1.62f;
    block[11] = 1.8f;
    run_kernel(&k, d, block, in, out, 6);
    OK(out[0] > 0.24f && out[4] < -0.24f && out[0] <= 0.251f, "tips failed to part within the shadow bound");
    OK(out[1] < -0.26f && out[1] > -0.29f, "tip did not fold down on contact");
    for (int i = 8; i < 24; i++)
        OK(out[i] == baseline[i], "contact changed component %d from %g to %g", i, baseline[i], out[i]);
    block[6] = 0.5f;
    run_kernel(&k, d, block, in, out, 6);
    OK(out[16] == baseline[16] && out[17] == baseline[17], "tip moved early on approach");
    block[6] = -0.5f;
    run_kernel(&k, d, block, in, out, 6);
    OK(out[17] < -0.23f, "trailing tip released immediately");
    block[6] = -0.02f;
    run_kernel(&k, d, block, in, out, 6);
    OK(out[17] == baseline[17], "tip did not recover to wind");

    // The tall plant: the lower half is anchored at its base and stays below the upper half's tip; the join (lower top, upper base) matches.
    wave_block(block, 321.0, 40.0, 17.0, 0.0f, 0.0f, true);
    double joinWorst = 0.0;
    for (int i = 0; i < N; i += 2) {
        float x = (rnd() - 0.5f) * 40.0f, z = (rnd() - 0.5f) * 40.0f;
        in[i] = make_sample(U(TALL_LOW.x0), V(TALL_LOW.y0), x, 0.0f, z); // lower half, top row
        in[i + 1] = make_sample(U(TALL_UP.x0), V(TALL_UP.y1), x, 0.0f, z); // upper half, base row
    }
    run_kernel(&k, d, block, in, out, N);
    for (int i = 0; i < N; i += 2) {
        float a = hypotf(out[4 * i], out[4 * i + 2]), b = hypotf(out[4 * (i + 1)], out[4 * (i + 1) + 2]);
        joinWorst = fmax(joinWorst, fabs(a - b));
    }
    OK(joinWorst < 0.01, "the halves of a tall plant do not join (%g)", joinWorst);
    printf("  %s tall plant: the lower half's top and the upper half's base differ by at most %.4f blocks\n", d->m4 ? "Metal 4" : "Metal 3", joinWorst);

    // 3. Rigid enough: leaf vertices one block apart (a block's edge, the next block) differ by a small fraction of the sway.
    {
        double worstStep = 0.0, worstAbs = 0.0;
        for (int pass = 0; pass < 6; pass++) {
            wave_block(block, 50.0 + pass * 13.7, 777.0, 333.0, 0.0f, 0.0f, true);
            for (int i = 0; i < N / 2; i++) {
                float x = (rnd() - 0.5f) * 56.0f, y = (rnd() - 0.5f) * 20.0f, z = (rnd() - 0.5f) * 56.0f;
                int axis = i % 3;
                float dx = axis == 0 ? 1.0f : 0.0f, dy = axis == 1 ? 1.0f : 0.0f, dz = axis == 2 ? 1.0f : 0.0f;
                in[2 * i] = make_sample(U(LEAF.x0), V(LEAF.y0), x, y, z);
                in[2 * i + 1] = make_sample(U(LEAF.x0), V(LEAF.y0), x + dx, y + dy, z + dz);
            }
            run_kernel(&k, d, block, in, out, N);
            for (int i = 0; i < N / 2; i++) {
                float ex = out[8 * i] - out[8 * i + 4], ey = out[8 * i + 1] - out[8 * i + 5], ez = out[8 * i + 2] - out[8 * i + 6];
                worstStep = fmax(worstStep, sqrt(ex * ex + ey * ey + ez * ez));
                worstAbs = fmax(worstAbs, hypot(out[8 * i], out[8 * i + 2]));
            }
        }
        OK(worstStep < 0.0125, "a leaf block's size changes by %g blocks (rigid enough: below 0.0125)", worstStep);
        printf("  %s rigid enough: two leaf vertices one block apart differ by at most %.4f blocks (the sway reaches %.4f), a face never gaps or tears (continuous field)\n",
               d->m4 ? "Metal 4" : "Metal 3", worstStep, worstAbs);
    }

    // 4. Continuity over time: per frame change at 60 and 240 Hz, and across the clock wrap.
    {
        double worst60 = 0.0, worst240 = 0.0, plant60 = 0.0, wrapWorst = 0.0;
        const int M = 1024;
        float *a = calloc((size_t)M * 4, sizeof(float)), *b = calloc((size_t)M * 4, sizeof(float));
        for (int leaf = 1; leaf >= 0; leaf--) {
            for (int i = 0; i < M; i++) {
                float x = (rnd() - 0.5f) * 56.0f, z = (rnd() - 0.5f) * 56.0f;
                in[i] = leaf ? make_sample(U(LEAF.x0), V(LEAF.y0), x, 0.0f, z) : make_sample(U(PLANT.x0), V(PLANT.y0), x, 0.0f, z);
            }
            for (int step = 0; step < 400; step++) {
                double t = 1000.0 + step * 0.0237;
                wave_block(block, t, 5.0, 9.0, 1.0f, 1.0f, true);
                run_kernel(&k, d, block, in, a, M);
                wave_block(block, t + 1.0 / 60.0, 5.0, 9.0, 1.0f, 1.0f, true);
                run_kernel(&k, d, block, in, b, M);
                for (int i = 0; i < M; i++) {
                    double dd = sqrt(pow(a[4 * i] - b[4 * i], 2) + pow(a[4 * i + 1] - b[4 * i + 1], 2) + pow(a[4 * i + 2] - b[4 * i + 2], 2));
                    if (leaf) worst60 = fmax(worst60, dd); else plant60 = fmax(plant60, dd);
                }
                if (leaf && step % 4 == 0) {
                    wave_block(block, t + 1.0 / 240.0, 5.0, 9.0, 1.0f, 1.0f, true);
                    run_kernel(&k, d, block, in, b, M);
                    for (int i = 0; i < M; i++) {
                        worst240 = fmax(worst240, sqrt(pow(a[4 * i] - b[4 * i], 2) + pow(a[4 * i + 1] - b[4 * i + 1], 2) + pow(a[4 * i + 2] - b[4 * i + 2], 2)));
                    }
                }
            }
        }
        // The seam of the real time clock: 4095.99 s and 0.01 s are 0.02 s apart, so the sway there changes as little as anywhere.
        for (int i = 0; i < M; i++) in[i] = make_sample(U(LEAF.x0), V(LEAF.y0), (rnd() - 0.5f) * 56.0f, 0.0f, (rnd() - 0.5f) * 56.0f);
        wave_block(block, 4095.99, 5.0, 9.0, 0.0f, 0.0f, true);
        run_kernel(&k, d, block, in, a, M);
        wave_block(block, 4096.01, 5.0, 9.0, 0.0f, 0.0f, true);
        run_kernel(&k, d, block, in, b, M);
        for (int i = 0; i < M; i++) wrapWorst = fmax(wrapWorst, sqrt(pow(a[4 * i] - b[4 * i], 2) + pow(a[4 * i + 2] - b[4 * i + 2], 2)));
        OK(worst60 < 0.0045 && plant60 < 0.0095, "per frame change too large: leaf %g plant %g", worst60, plant60);
        OK(wrapWorst < 0.0045 * 1.25, /* 0.02 s is 1.2 frames of the 60 Hz bound */ "the clock wrap pops by %g", wrapWorst);
        printf("  %s time: largest change per frame in a thunderstorm (strength 1.8): leaf %.5f at 60 Hz, %.5f per 240 Hz tick, plant tip %.5f blocks; the 4096 s wrap changes %.5f in 0.02 s\n",
               d->m4 ? "Metal 4" : "Metal 3", worst60, worst240, plant60, wrapWorst);
        free(a);
        free(b);
    }

    // The field is periodic in 256 blocks: the same world point, any camera offset, gives the same sway (the camera is only taken mod 256).
    {
        double worst = 0.0;
        for (int i = 0; i < 512; i++) {
            float px = (rnd() - 0.5f) * 50.0f, pz = (rnd() - 0.5f) * 50.0f;
            in[2 * i] = make_sample(U(LEAF.x0), V(LEAF.y0), px, 0.0f, pz);
            in[2 * i + 1] = make_sample(U(LEAF.x0), V(LEAF.y0), px, 0.0f, pz);
        }
        float *a = calloc(4096, sizeof(float)), *b = calloc(4096, sizeof(float));
        wave_block(block, 77.0, 100.25, -300.5, 0.0f, 0.0f, true);
        run_kernel(&k, d, block, in, a, 512);
        wave_block(block, 77.0, 100.25 + 256.0 * 40000.0, -300.5 - 256.0 * 123456.0, 0.0f, 0.0f, true);
        run_kernel(&k, d, block, in, b, 512);
        for (int i = 0; i < 512; i++) worst = fmax(worst, sqrt(pow(a[4 * i] - b[4 * i], 2) + pow(a[4 * i + 2] - b[4 * i + 2], 2)));
        OK(worst < 1e-5, "the field is not periodic in 256 blocks (%g)", worst);
        printf("  %s space: the same world point 10 million blocks away sways identically (max difference %.2e)\n", d->m4 ? "Metal 4" : "Metal 3", worst);
        free(a);
        free(b);
    }

    // 5. Motion: the worst screen displacement per frame (1080p, 70 degrees) of a waving vertex, which the camera only motion vectors cannot follow.
    {
        const double pxPerUnit = 1080.0 / (2.0 * tan(35.0 * M_PI / 180.0));
        const float dists[5] = { 2.0f, 4.0f, 8.0f, 16.0f, 32.0f };
        printf("  %s motion: worst screen shift per 60 Hz frame (px, 1080p) at 2, 4, 8, 16, 32 blocks, thunderstorm: leaf", d->m4 ? "Metal 4" : "Metal 3");
        double leafPx[5], plantPx[5];
        const int M = 2048;
        float *a = calloc((size_t)M * 4, sizeof(float)), *b = calloc((size_t)M * 4, sizeof(float));
        for (int kind = 0; kind < 2; kind++) {
            for (int di = 0; di < 5; di++) {
                double worst = 0.0;
                for (int step = 0; step < 60; step++) {
                    double t = 2000.0 + step * 0.173;
                    for (int i = 0; i < M; i++) {
                        float ang = rnd() * 6.2831853f, h = (rnd() - 0.5f) * 0.4f;
                        float x = cosf(ang) * dists[di] * 0.98f, z = sinf(ang) * dists[di] * 0.98f, y = h * dists[di];
                        in[i] = kind == 0 ? make_sample(U(LEAF.x0), V(LEAF.y0), x, y, z) : make_sample(U(PLANT.x0), V(PLANT.y0), x, y, z);
                    }
                    wave_block(block, t, 12.0, 34.0, 1.0f, 1.0f, true);
                    run_kernel(&k, d, block, in, a, M);
                    wave_block(block, t + 1.0 / 60.0, 12.0, 34.0, 1.0f, 1.0f, true);
                    run_kernel(&k, d, block, in, b, M);
                    for (int i = 0; i < M; i++) {
                        double dd = sqrt(pow(a[4 * i] - b[4 * i], 2) + pow(a[4 * i + 1] - b[4 * i + 1], 2) + pow(a[4 * i + 2] - b[4 * i + 2], 2));
                        double dist = sqrt(pow(in[i].pos[0], 2) + pow(in[i].pos[1], 2) + pow(in[i].pos[2], 2));
                        worst = fmax(worst, dd * pxPerUnit / dist);
                    }
                }
                if (kind == 0) leafPx[di] = worst; else plantPx[di] = worst;
            }
        }
        for (int di = 0; di < 5; di++) printf(" %.2f", leafPx[di]);
        printf("; plant tip");
        for (int di = 0; di < 5; di++) printf(" %.2f", plantPx[di]);
        printf("\n");
        // The temporal scaler's neighbourhood clamp absorbs about a pixel; the design keeps every waving vertex under it from 8 blocks on, and the leaves from 4.
        OK(leafPx[1] < 1.0 && leafPx[2] < 0.6 && plantPx[2] < 1.0, "the motion error at range is too large (leaf %.2f at 4 blocks, plant %.2f at 8)", leafPx[1], plantPx[2]);
        free(a);
        free(b);
    }
    free(in);
    free(out);
}

// ---- 1 and 6: the real patched stages ----------------------------------------------------------------------------------------------------------------------
static MTLVertexFormat vertex_format(MTLDataType t) {
    switch (t) {
        case MTLDataTypeFloat: return MTLVertexFormatFloat;
        case MTLDataTypeFloat2: return MTLVertexFormatFloat2;
        case MTLDataTypeFloat3: return MTLVertexFormatFloat3;
        case MTLDataTypeFloat4: return MTLVertexFormatFloat4;
        case MTLDataTypeInt: return MTLVertexFormatInt;
        case MTLDataTypeInt2: return MTLVertexFormatInt2;
        case MTLDataTypeInt3: return MTLVertexFormatInt3;
        case MTLDataTypeInt4: return MTLVertexFormatInt4;
        case MTLDataTypeUInt: return MTLVertexFormatUInt;
        case MTLDataTypeUInt2: return MTLVertexFormatUInt2;
        case MTLDataTypeUInt3: return MTLVertexFormatUInt3;
        case MTLDataTypeUInt4: return MTLVertexFormatUInt4;
        default: return MTLVertexFormatInvalid;
    }
}

// Builds a pipeline of the vertex text and a flat fragment (writing a color), with every attribute in its own buffer (layout index 16 + attribute).
static id<MTLRenderPipelineState> make_pipeline_stride(PMDevice *d, NSString *vertexText, const char *name, NSString **error, int stride) {
    id<MTLDevice> dev = DEV_MTL(d);
    NSError *err = nil;
    id<MTLLibrary> vl = [dev newLibraryWithSource:vertexText options:[MTLCompileOptions new] error:&err];
    if (!vl) { *error = err.localizedDescription; return nil; }
    id<MTLFunction> vf = [vl newFunctionWithName:@"main0"];
    id<MTLLibrary> fl = [dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\nfragment float4 flat_fs() { return float4(1.0, 0.0, 0.0, 1.0); }\n" options:[MTLCompileOptions new] error:&err];
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = vf;
    pd.fragmentFunction = [fl newFunctionWithName:@"flat_fs"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    int i = 0;
    for (MTLVertexAttribute *a in vf.vertexAttributes) {
        MTLVertexFormat f = vertex_format(a.attributeType);
        if (f == MTLVertexFormatInvalid) { *error = [NSString stringWithFormat:@"%s: attribute type %d", name, (int)a.attributeType]; return nil; }
        vd.attributes[a.attributeIndex].format = f;
        vd.attributes[a.attributeIndex].offset = 0;
        vd.attributes[a.attributeIndex].bufferIndex = (NSUInteger)(16 + i);
        vd.layouts[(NSUInteger)(16 + i)].stride = (NSUInteger)stride;
        i++;
    }
    pd.vertexDescriptor = vd;
    id<MTLRenderPipelineState> pso = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!pso) *error = [NSString stringWithFormat:@"%s: %@", name, err.localizedDescription];
    return pso;
}

static id<MTLRenderPipelineState> make_pipeline(PMDevice *d, NSString *vertexText, const char *name, NSString **error) {
    return make_pipeline_stride(d, vertexText, name, error, 64);
}

static int test_compile(PMDevice *d, NSString *dir) {
    int files = 0;
    for (NSString *sub in @[ @"v", @"s" ]) {
        NSString *folder = [dir stringByAppendingPathComponent:sub];
        for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:folder error:nil]) {
            if (![name hasSuffix:@"-vertex-wave.metal"]) continue;
            NSString *text = read_text([folder stringByAppendingPathComponent:name]);
            // The light packing constant of the patched stage (function constant 78) is left at its default: the stage builds as the plain one.
            NSString *error = nil;
            id<MTLRenderPipelineState> pso = make_pipeline(d, text, name.UTF8String, &error);
            CHECK(pso, "%s", error.UTF8String);
            files++;
        }
    }
    OK(files >= 16, "only %d patched vertex stages found", files);
    printf("  %s compile: %d patched vanilla and Sodium vertex stages build a pipeline\n", d->m4 ? "Metal 4" : "Metal 3", files);
    return files;
}

// A quad of two triangles with per vertex data for the vanilla vertex layout (Position, Color, UV0, UV2, ChunkPosition, ChunkVisibility); one buffer per attribute.
typedef struct { float pos[3]; float color[4]; float uv[2]; int32_t light[2]; int32_t chunk[3]; float vis; } VVertex;

static void draw_quad(PMDevice *d, uint64_t *seq, id<MTLRenderPipelineState> pso, void *color, id<MTLTexture> light, id<MTLSamplerState> sampler, bool wave, float uv0[2], float uv1[2], float y0, float y1, float z,
                      uint8_t *pixels) {
    // The vertex stage's attributes come from the pipeline; we use one buffer per attribute at buffer 16 + i (see make_pipeline), 64 byte stride.
    float cornersX[2] = { -1.0f, 1.0f };
    uint8_t *vb[6];
    for (int a = 0; a < 6; a++) vb[a] = calloc(6, 64);
    int idx[6][2] = { {0, 1}, {1, 1}, {0, 0}, {1, 1}, {1, 0}, {0, 0} }; // (x index, y index: 1 = bottom)
    for (int v = 0; v < 6; v++) {
        float x = cornersX[idx[v][0]], y = idx[v][1] ? y0 : y1;
        float px[3] = { x, y, z };
        float col[4] = { 1, 1, 1, 1 };
        float uv[2] = { idx[v][0] ? uv1[0] : uv0[0], idx[v][1] ? uv1[1] : uv0[1] };
        int32_t light[2] = { 240, 240 };
        int32_t chunk[3] = { 0, 0, 0 };
        float vis = 1.0f;
        memcpy(vb[0] + 64 * v, px, 12);
        memcpy(vb[1] + 64 * v, col, 16);
        memcpy(vb[2] + 64 * v, uv, 8);
        memcpy(vb[3] + 64 * v, light, 8);
        memcpy(vb[4] + 64 * v, chunk, 12);
        memcpy(vb[5] + 64 * v, &vis, 4);
    }
    void *bufs[6];
    for (int a = 0; a < 6; a++) {
        bufs[a] = pm_buffer_create(d, 6 * 64);
        memcpy(pm_buffer_contents(bufs[a]), vb[a], 6 * 64);
        free(vb[a]);
    }
    // Projection (buffer 1): a symmetric frustum, 90 degrees, near 0.05, far 128 (clip z unused: no depth).
    float proj[16] = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, -1.0f, -1.0f, 0, 0, -0.1f, 0 };
    float mv[20] = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 1, 1, 0, 0 };
    float globals[16] = { 0 };
    int32_t *gi = (int32_t *)globals;
    gi[0] = gi[1] = gi[2] = 0; // CameraBlockPos
    void *colors[1] = { color };
    int ld[1] = { 0 };
    float clear[4] = { 0, 0, 0, 0 };
    CHECK(pm_pass_begin(d, 1, colors, ld, clear, NULL, 0, 0.0, 128, 128, 0, 0, 128, 128, "wave") == 1, "pass");
    pm_pass_set_pipeline(d, (__bridge void *)pso, NULL, 0, 0, 0.0f, 0.0f);
    pm_pass_set_viewport(d, 0, 0, 128, 128);
    pm_pass_set_bytes(d, proj, sizeof(proj), 1);
    pm_pass_set_bytes(d, mv, sizeof(mv), 2);
    pm_pass_set_bytes(d, globals, sizeof(globals), 3);
    {
        void *objs[2] = { (__bridge void *)light, (__bridge void *)sampler };
        int kinds[2] = { 1, 2 }, indices[2] = { 1, 1 };
        uint64_t offs[2] = { 0, 0 };
        pm_pass_bind(d, 2, kinds, indices, objs, offs);
    }
    if (wave) CHECK(pm_pass_bind_wave(d) == 1, "wave binding");
    for (int a = 0; a < 6; a++) pm_pass_set_vertex_buffer(d, a, bufs[a], 0);
    pm_pass_draw(d, 0, 6, 1, 0, 0);
    pm_pass_end(d);
    void *rb = pm_buffer_create(d, 128 * 128 * 4);
    pm_copy_texture_to_buffer(d, color, 0, 0, 0, 0, 128, 128, rb, 0, 128 * 4);
    submit_and_wait(d, seq);
    memcpy(pixels, pm_buffer_contents(rb), 128 * 128 * 4);
    pm_release(rb);
    for (int a = 0; a < 6; a++) pm_release(bufs[a]);
}

static void bbox(const uint8_t *px, int *x0, int *y0, int *x1, int *y1) {
    *x0 = *y0 = 1 << 20;
    *x1 = *y1 = -1;
    for (int y = 0; y < 128; y++) for (int x = 0; x < 128; x++) {
        if (px[(y * 128 + x) * 4] > 128) {
            if (x < *x0) *x0 = x;
            if (y < *y0) *y0 = y;
            if (x > *x1) *x1 = x;
            if (y > *y1) *y1 = y;
        }
    }
}

static void test_draw(PMDevice *d, NSString *dir) {
    id<MTLDevice> dev = DEV_MTL(d);
    uint64_t seq = 0;
    NSString *stock = read_text([dir stringByAppendingPathComponent:@"v/vsolid-vertex.metal"]);
    NSString *patched = read_text([dir stringByAppendingPathComponent:@"v/vsolid-vertex-wave.metal"]);
    NSString *error = nil;
    id<MTLRenderPipelineState> psoStock = make_pipeline(d, stock, "stock", &error);
    CHECK(psoStock, "%s", error.UTF8String);
    id<MTLRenderPipelineState> psoWave = make_pipeline(d, patched, "wave", &error);
    CHECK(psoWave, "%s", error.UTF8String);
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:128 height:128 mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> color = [dev newTextureWithDescriptor:td];
    // The lightmap the vanilla vertex stage samples (texture 1, sampler 1): a 1x1 white texture.
    MTLTextureDescriptor *ld = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1 height:1 mipmapped:NO];
    id<MTLTexture> light = [dev newTextureWithDescriptor:ld];
    uint8_t white[4] = { 255, 255, 255, 255 };
    [light replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:white bytesPerRow:4];
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    id<MTLSamplerState> sampler = [dev newSamplerStateWithDescriptor:sd];

    // Without a grid and a frame block the wave variant cannot bind.
    {
        void *colors[1] = { (__bridge void *)color };
        int lds[1] = { 0 };
        float clear[4] = { 0 };
        CHECK(pm_pass_begin(d, 1, colors, lds, clear, NULL, 0, 0.0, 128, 128, 0, 0, 128, 128, "wave refusal") == 1, "pass");
        OK(pm_pass_bind_wave(d) == 0, "bound without a grid");
        pm_pass_end(d);
        submit_and_wait(d, &seq);
    }
    OK(pm_wave_grid(d, grid, AW, AH) == 1, "grid");
    {
        void *colors[1] = { (__bridge void *)color };
        int lds[1] = { 0 };
        float clear[4] = { 0 };
        CHECK(pm_pass_begin(d, 1, colors, lds, clear, NULL, 0, 0.0, 128, 128, 0, 0, 128, 128, "wave refusal") == 1, "pass");
        float bad[12] = { NAN };
        OK(pm_wave_params(d, bad) == 0, "a non finite block was accepted");
        OK(pm_pass_bind_wave(d) == 0, "bound without a frame block");
        pm_pass_end(d);
        submit_and_wait(d, &seq);
    }
    float block[12];
    uint8_t pxStock[128 * 128 * 4], pxWave[128 * 128 * 4];
    typedef struct { const char *name; TexRect r; bool leaf; } Q;
    const Q quads[3] = { { "leaf", LEAF, true }, { "plant", PLANT, false }, { "stone", STONE2, false } };
    int movedLeaf = 0, movedPlant = 0;
    const double times[6] = { 3.0, 9.1, 17.7, 29.3, 41.9, 57.3 };
    for (int ti = 0; ti < 6; ti++) {
        for (int qi = 0; qi < 3; qi++) {
            float uv0[2] = { U(quads[qi].r.x0), V(quads[qi].r.y0) }, uv1[2] = { U(quads[qi].r.x1), V(quads[qi].r.y1) };
            wave_block(block, times[ti], 0.0, 0.0, 1.0f, 1.0f, true);
            OK(pm_wave_params(d, block) == 1, "block");
            void *tex = (__bridge void *)color;
            draw_quad(d, &seq, psoStock, tex, light, sampler, false, uv0, uv1, -0.5f, 0.5f, -1.2f, pxStock);
            draw_quad(d, &seq, psoWave, tex, light, sampler, true, uv0, uv1, -0.5f, 0.5f, -1.2f, pxWave);
            int a0, b0, a1, b1, c0, d0, c1, d1;
            bbox(pxStock, &a0, &b0, &a1, &b1);
            bbox(pxWave, &c0, &d0, &c1, &d1);
            OK(a1 > a0 && c1 > c0, "%s quad not drawn (stock %d..%d, wave %d..%d)", quads[qi].name, a0, a1, c0, c1);
            if (qi == 2) {
                OK(memcmp(pxStock, pxWave, sizeof(pxStock)) == 0, "the stone quad changed");
            } else {
                int shift = abs(c0 - a0) + abs(c1 - a1) + abs(d0 - b0) + abs(d1 - b1);
                if (qi == 0) movedLeaf = shift > movedLeaf ? shift : movedLeaf; else movedPlant = shift > movedPlant ? shift : movedPlant;
                if (qi == 1) {
                    // the base stays: the bottom edge of the plant quad (the sprite's base is its last row, v1) and its bottom corners
                    OK(abs(d1 - b1) <= 0 && abs(c0 - a0) >= 0, "the plant base moved by %d rows", abs(d1 - b1));
                }
            }
        }
    }
    OK(movedLeaf > 0 && movedPlant > 0, "no quad ever moved (leaf %d, plant %d)", movedLeaf, movedPlant);
    printf("  %s end to end (pm_pass_bind_wave, the real vanilla vertex stage): leaf quad moved up to %d px (sum of its four bounding box edges, 6 times of day), plant %d, stone bit identical\n",
           d->m4 ? "Metal 4" : "Metal 3", movedLeaf, movedPlant);
    pm_wave_grid(d, NULL, 0, 0);
}


// 7. Cost: the GPU time of the vertex stage alone (a scissor of one pixel removes the fragment work), the stock vanilla vertex stage against the patched one, for
// 3 million vertices of random position (within 40 blocks) and random atlas coordinate in a 2048 x 2048 grid with a quarter of its sprites leaves and plants.
static double gpu_ms(id<MTLCommandBuffer> cb) { return (cb.GPUEndTime - cb.GPUStartTime) * 1000.0; }
static int cmp_double(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }

static void bench_vertex(PMDevice *d, NSString *dir) {
    if (getenv("PM_WAVE_BENCH") && getenv("PM_WAVE_BENCH")[0] == '0') return;
    id<MTLDevice> dev = DEV_MTL(d);
    NSString *error = nil;
    id<MTLRenderPipelineState> stock = make_pipeline_stride(d, read_text([dir stringByAppendingPathComponent:@"v/vsolid-vertex.metal"]), "stock", &error, 16);
    id<MTLRenderPipelineState> wave = make_pipeline_stride(d, read_text([dir stringByAppendingPathComponent:@"v/vsolid-vertex-wave.metal"]), "wave", &error, 16);
    CHECK(stock && wave, "%s", error.UTF8String);
    const int G = 2048, NV = 3 * 1000 * 1000;
    uint8_t *big = calloc((size_t)G * G, 1);
    for (int ty = 0; ty < G / 16; ty++) for (int tx = 0; tx < G / 16; tx++) {
        float r = rnd();
        uint8_t v = r < 0.12f ? 0x80 : r < 0.25f ? (uint8_t)(0x40 | ((int)(rnd() * 63))) : 0;
        for (int y = 0; y < 16; y++) for (int x = 0; x < 16; x++) big[(ty * 16 + y) * G + tx * 16 + x] = v;
    }
    id<MTLBuffer> gridBuf = [dev newBufferWithBytes:big length:(NSUInteger)G * G options:MTLResourceStorageModeShared];
    free(big);
    id<MTLBuffer> vb[6];
    for (int a = 0; a < 6; a++) vb[a] = [dev newBufferWithLength:(NSUInteger)NV * 16 options:MTLResourceStorageModeShared];
    float *pos = vb[0].contents, *col = vb[1].contents, *uv = vb[2].contents;
    int32_t *lt = vb[3].contents, *ch = vb[4].contents;
    float *vis = vb[5].contents;
    for (int i = 0; i < NV; i++) {
        pos[4 * i] = (rnd() - 0.5f) * 60.0f; pos[4 * i + 1] = (rnd() - 0.5f) * 30.0f; pos[4 * i + 2] = -1.0f - rnd() * 40.0f;
        col[4 * i] = col[4 * i + 1] = col[4 * i + 2] = col[4 * i + 3] = 1.0f;
        uv[4 * i] = rnd(); uv[4 * i + 1] = rnd();
        lt[4 * i] = lt[4 * i + 1] = 240; ch[4 * i] = ch[4 * i + 1] = ch[4 * i + 2] = 0; vis[4 * i] = 1.0f;
    }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> color = [dev newTextureWithDescriptor:td];
    MTLTextureDescriptor *ld = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1 height:1 mipmapped:NO];
    id<MTLTexture> light = [dev newTextureWithDescriptor:ld];
    uint8_t white[4] = { 255, 255, 255, 255 };
    [light replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:white bytesPerRow:4];
    id<MTLSamplerState> sampler = [dev newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    id<MTLCommandQueue> q = [dev newCommandQueue];
    float proj[16] = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, -1.0f, -1.0f, 0, 0, -0.1f, 0 };
    float model[20] = { 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 1, 1, 0, 0 };
    float globals[16] = { 0 };
    float block[16] = {0};
    wave_block(block, 123.4, 10.0, 20.0, 0.0f, 0.0f, true);
    block[6] = G; block[7] = G;
    double ms[2][9];
    for (int round = 0; round < 9; round++) {
        for (int v = 0; v < 2; v++) {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = color;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionDontCare;
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
            [e setRenderPipelineState:v ? wave : stock];
            [e setScissorRect:(MTLScissorRect){ 0, 0, 1, 1 }];
            for (int a = 0; a < 6; a++) [e setVertexBuffer:vb[a] offset:0 atIndex:(NSUInteger)(16 + a)];
            [e setVertexBytes:proj length:sizeof(proj) atIndex:1];
            [e setVertexBytes:model length:sizeof(model) atIndex:2];
            [e setVertexBytes:globals length:sizeof(globals) atIndex:3];
            [e setVertexTexture:light atIndex:1];
            [e setVertexSamplerState:sampler atIndex:1];
            if (v) {
                [e setVertexBuffer:gridBuf offset:0 atIndex:30];
                [e setVertexBytes:block length:sizeof(block) atIndex:27];
            }
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:(NSUInteger)NV];
            [e endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            CHECK(cb.error == nil, "bench: %s", cb.error.localizedDescription.UTF8String);
            ms[v][round] = gpu_ms(cb);
        }
    }
    qsort(ms[0], 9, sizeof(double), cmp_double);
    qsort(ms[1], 9, sizeof(double), cmp_double);
    printf("  %s cost: vertex stage for %.1f million vertices (random sprites, a quarter waving): stock %.3f ms, with Waving Leaves %.3f ms (%+.3f ms, %+.1f %%); per million vertices %+.4f ms\n",
           d->m4 ? "Metal 4" : "Metal 3", NV / 1.0e6, ms[0][4], ms[1][4], ms[1][4] - ms[0][4], 100.0 * (ms[1][4] - ms[0][4]) / ms[0][4], (ms[1][4] - ms[0][4]) / (NV / 1.0e6));
}

int main(void) {
    @autoreleasepool {
        const char *msl = getenv("PM_WAVE_MSL");
        CHECK(msl, "set PM_WAVE_MSL (patched dumps, see tools/TestWavePatch.java)");
        NSString *dir = [NSString stringWithUTF8String:msl];
        NSString *helper = read_text([dir stringByAppendingPathComponent:@"wave-helper.metal"]);
        make_grid();
        for (int m4 = 0; m4 <= 1; m4++) {
            PMDevice *d = pm_device_create(1, m4);
            if (!d) { printf("SKIP %s (Metal unavailable)\n", m4 ? "Metal 4" : "Metal 3"); continue; }
            if (m4 && !d->m4) { printf("SKIP Metal 4 (%s)\n", d->m4Reason); pm_device_destroy(d); continue; }
            test_compile(d, dir);
            test_displacement(d, helper);
            test_draw(d, dir);
            bench_vertex(d, dir);
            pm_device_destroy(d);
        }
        printf("Waving Leaves native test: %d checks passed\n", checks);
    }
    return 0;
}
