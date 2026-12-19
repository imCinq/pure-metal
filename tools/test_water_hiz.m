// Ultra reflection Hi-Z: standalone offscreen correctness and GPU A/B. Wait for the asynchronously built gather pipeline before timing either path.
// From the repo root, on Apple silicon with Xcode command line tools:
// xcrun clang -O2 -Wall -Werror -fobjc-arc -mmacosx-version-min=14.0 -framework Foundation -framework Metal -framework MetalFX -framework QuartzCore -framework AppKit -framework IOSurface tools/test_water_hiz.m -o /tmp/pm-hiz
// MTL_DEBUG_LAYER=1 /tmp/pm-hiz
// MTL_DEBUG_LAYER=0 /tmp/pm-hiz --bench
// No game, Java fixtures, network or cache files needed. Only the six gated reduction passes are timed.
// Synthetic depth, not a game benchmark. Disable gather with PUREMETAL_WATER_HIZ_GATHER=0.
#include "../src/main/native/puremetal.m"
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#define REQUIRE(x, ...) do { if (!(x)) { fprintf(stderr, "FAIL: "); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); exit(1); } } while (0)

static void finish_frame(PMDevice *d, uint64_t *seq) {
    pm_submit(d, ++*seq);
    REQUIRE(pm_wait(d, *seq, 10000000000LL) && !pm_device_failed(d), "GPU submission");
}

static uint32_t *gate_words(PMDevice *d) {
    return (uint32_t *)pm_buffer_contents(d->shWaterGate);
}

// Inject an opaque snapshot, avoiding all unrelated world draws. Use the actual indirect path and per-mip views.
static void draw_pyramid(PMDevice *d, uint64_t *seq, bool gather) {
    d->shWaterPrepared = 1;
    d->shWaterClouds = 0;
    d->shWaterSky.zenith[3] = 0.1f;
    d->shWater.misc[3] = 96.0f;
    d->shWaterHizGather = gather;
    REQUIRE(pm_shaders_water_sky(d) == 1 && d->shWaterHizBuilt, "Hi-Z encoding");
    REQUIRE(d->shWaterHizGather == gather && d->shWaterPipe[gather ? 25 : 4], "pipeline missing or fallback");
    finish_frame(d, seq);
    REQUIRE(gate_words(d)[0] == 3, "unexpected empty indirect draw");
}

static void check_pyramid(PMDevice *d, uint64_t *seq, int w, int h, bool gather, int border) {
    REQUIRE(ensure_water_targets(d, w, h, true) && d->shWaterHizLevels >= 2, "targets %dx%d", w, h);
    size_t bytes = (size_t)w * h * sizeof(float);
    void *upload = pm_buffer_create(d, bytes);
    void *result = pm_buffer_create(d, bytes);
    REQUIRE(upload && result, "test buffers");
    float *src = pm_buffer_contents(upload);
    uint32_t seed = 0xbceb531u;
    for (int i = 0; i < w * h; i++) {
        seed = seed * 1664525u + 1013904223u;
        src[i] = border ? (i % w == w - 1 ? 0.5f : 0.0f) + (i / w == h - 1 ? 0.25f : 0.0f)
                        : (seed >> 8) * (1.0f / 16777216.0f);
    }
    pm_copy_buffer_to_texture(d, upload, 0, w * 4, h, d->shWaterSnapD, 0, 0, 0, 0, w, h);
    finish_frame(d, seq);
    gate_words(d)[8] = 1; // queue idle: simulate a preceding frame with shaded water
    draw_pyramid(d, seq, gather);
    for (int n = 1; n < d->shWaterHizLevels; n++) {
        int dw = w > 1 ? w / 2 : 1, dh = h > 1 ? h / 2 : 1;
        pm_copy_texture_to_buffer(d, d->shWaterHizView[n], 0, 0, 0, 0, dw, dh, result, 0, dw * 4);
        finish_frame(d, seq);
        const float *got = pm_buffer_contents(result);
        // In-place CPU oracle: writes only to values already consumed. The last footprint absorbs the odd edge.
        for (int y = 0; y < dh; y++) for (int x = 0; x < dw; x++) {
            float expected = 0;
            int xend = x == dw - 1 ? w : x * 2 + 2;
            int yend = y == dh - 1 ? h : y * 2 + 2;
            for (int j = 2 * y; j < yend; j++) for (int i = 2 * x; i < xend; i++) expected = fmaxf(expected, src[j * w + i]);
            int k = y * dw + x;
            REQUIRE(memcmp(&expected, &got[k], sizeof(float)) == 0,
                    "%s mip %d (%dx%d) [%d,%d] got %g expected %g", gather ? "gather" : "stock", n, dw, dh, x, y, got[k], expected);
            src[k] = expected;
        }
        w = dw; h = dh;
    }
    pm_release(upload);
    pm_release(result);
}

enum { FRAMES = 16, ROUNDS = 12 };
static double timed_batch(PMDevice *d, uint64_t *seq, bool gather) {
    gate_words(d)[8] = 1;
    draw_pyramid(d, seq, gather); // warm-up, restart the countdown; FRAMES < PM_WATER_GATE_HOLD
    pm_pass_timing_reset(d);
    for (int i = 0; i < FRAMES; i++) draw_pyramid(d, seq, gather);
    const unsigned expected = (unsigned)(FRAMES * (d->shWaterHizLevels - 1));
    unsigned long long count = 0, ns = 0;
    for (int poll = 0; poll < 100 && count < expected; ++poll) {
        char buf[16384];
        int n = pm_take_pass_timing(d, buf, sizeof(buf));
        buf[n] = 0;
        char *save = NULL;
        for (char *s = strtok_r(buf, "\n", &save); s; s = strtok_r(NULL, "\n", &save)) {
            char name[96];
            unsigned long long c, vert, frag, span;
            if (sscanf(s, "%95[^\t]\t%llu\t%llu\t%llu\t%llu", name, &c, &vert, &frag, &span) == 5 && !strcmp(name, "Pure Metal water ssr")) {
                count += c; ns += span;
            }
        }
        if (count < expected) usleep(1000);
    }
    REQUIRE(count == expected && ns && !pm_take_pass_timing_dropped(d, 0) && !pm_take_pass_timing_dropped(d, 1),
            "missing/partial GPU counters (%llu of %u passes); no timing result", count, expected);
    return ns * 1.0e-6 / FRAMES;
}

static int compare_ms(const void *pa, const void *pb) {
    double a = *(const double *)pa, b = *(const double *)pb;
    return (a > b) - (a < b);
}

static double median_ms(double *samples) {
    qsort(samples, ROUNDS, sizeof(double), compare_ms);
    return (samples[ROUNDS / 2 - 1] + samples[ROUNDS / 2]) * 0.5;
}

static void benchmark(PMDevice *d, uint64_t *seq) {
    REQUIRE(d->shWaterW == 2940 && d->shWaterH == 1846 && d->shWaterHizLevels == 7, "unexpected benchmark dimensions");
    REQUIRE(pm_pass_timing_enable(d), "GPU counters unavailable");
    double ms[2][ROUNDS], ratio[ROUNDS];
    for (int r = 0; r < ROUNDS; r++) {
        for (int j = 0; j < 2; j++) {
            int b = (r + j) & 1;
            ms[b][r] = timed_batch(d, seq, b != 0);
        }
        ratio[r] = ms[1][r] / ms[0][r];
        printf("  pair %02d: stock %.5f, gather %.5f ms\n", r + 1, ms[0][r], ms[1][r]);
    }
    double rel = median_ms(ratio);
    printf("Metal %d Hi-Z only 2940x1846: median stock %.5f, gather %.5f ms. Median paired time reduction %.2f%% (50%% target: %s)\n",
           d->m4 ? 4 : 3, median_ms(ms[0]), median_ms(ms[1]), 100 * (1 - rel), rel <= 0.5 ? "met" : "not met");
}

int main(int argc, char **argv) {
    bool bench = argc == 2 && !strcmp(argv[1], "--bench");
    REQUIRE(argc == 1 || bench, "usage: pm-hiz [--bench]");
    REQUIRE(!bench || !getenv("MTL_DEBUG_LAYER") || !strcmp(getenv("MTL_DEBUG_LAYER"), "0"), "turn Metal validation off for timing");
    const int sizes[][2] = {{1, 7}, {7, 1}, {3, 5}, {5, 3}, {5, 7}, {8, 8}, {31, 32}, {64, 65},
                            {16384, 5}, {7, 16383}, {1919, 1079}, {2940, 1846}};
    for (int m4 = 0; m4 < 2; m4++) @autoreleasepool {
        PMDevice *d = pm_device_create(1, m4);
        if (m4 && (!d || !d->m4)) {
            printf("SKIP Metal 4 unavailable\n");
            if (d) pm_device_destroy(d);
            continue;
        }
        REQUIRE(d, "Metal 3 unavailable");
        // The first request starts an asynchronous compile and may return nil.
        // Do not silently time two identical fallback pipelines.
        for (int i = 0; i < 2000 && !ensure_water_pipeline(d, 25) && !d->shWaterPipeFailed[25]; i++) usleep(5000);
        REQUIRE(d->shWaterPipe[25], "Metal %d: gather pipeline failed or timed out", m4 ? 4 : 3);
        uint64_t seq = 0;
        for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++) {
            for (int opt = 0; opt < 2; opt++) for (int border = 1; border >= 0; border--) @autoreleasepool {
                check_pyramid(d, &seq, sizes[i][0], sizes[i][1], opt != 0, border);
            }
        }
        printf("PASS Metal %d: both reductions match every CPU mip bit for bit, 12 sizes x 2 patterns.\n", m4 ? 4 : 3);
        if (bench) benchmark(d, &seq);
        pm_device_destroy(d);
    }
    return 0;
}
