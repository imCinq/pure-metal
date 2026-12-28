// The existing analytic fixture supplies camera matrices, lights and half-float readback.
// This test controls the P1.5 input exactly: a screen full of water marks behind a
// rectangular breakwater. No world, game assets, shader dumps or account are needed.
#define main analytic_water_main
#include "test_shaders_water.m"
#undef main

typedef enum { MIX, EQUAL, NO_WRITER, CLEAR_DEPTH, CHANGE_TARGET, UNDERWATER, COPY_DEPTH, ALWAYS_WRITE, ABANDON } Case;

static void seed(void *buffer, int width, int height, int percent, Case scene) {
    uint32_t *words = pm_buffer_contents(buffer);
    for (int y = 0; y < height; y++) for (int x = 0; x < width; x++) {
        float z = scene == EQUAL ? 0.01f : (x * 100 < width * percent ? 0.005f : 0.0125f);
        memcpy(words, &z, 4);
        words[1] = 0x80780000u | 16u | (58u << 6) | (56u << 13) | (scene == UNDERWATER ? 1u << 27 : 0u);
        words[2] = scene == UNDERWATER ? 0xffffffffu : 0x80008000u;
        words += 3;
    }
}

// A depth-writing overlay with CompareAlways can make water visible again.
static void lower_depth(PMDevice *d) {
    NSString *source = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "vertex float4 scene_vs(uint i [[vertex_id]]) {"
        "float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)};return float4(p[i],0,1);}"
        "fragment float4 deck_fs() {return float4(0.25,0.125,0.375,1);}";
    NSError *error = nil;
    id<MTLLibrary> lib = pm_new_library(d, source, nil, &error);
    CHECK(lib, "overlay: %s", error.localizedDescription.UTF8String);
    void *pipe = pm_retain(pipeline(d, lib, @"deck_fs", true));
    void *state = pm_depth_state_create(d, 1, 0, 1);
    pm_pass_set_pipeline(d, pipe, state, 0, 0, 0, 0);
    pm_pass_draw(d, 0, 3, 1, 0, 0);
    pm_release(state);
    pm_release(pipe);
}

static void one(PMDevice *d, uint64_t *seq, Img *im, void *marks, void *alt, Case scene, int flags, bool timed) {
    d->passTiming = 0;
    Frame f;
    int w = im->w, h = im->h;
    Look look = BASE;
    look.high = 2;
    if (scene == UNDERWATER) under_setup(&UNDER, w, h, 0, &f);
    else setup(&look, w, h, 0, 0, 1234.5, &f);
    // At zero thickness the resolved color can equal the deck. Use the water coverage view.
    if (scene == EQUAL) f.w.misc[0] = 13;
    void *colors[] = { im->color };
    float clear[] = { 0.25f, 0.125f, 0.375f, 1 };
    int load = 1;
    CHECK(pm_pass_begin(d, 1, colors, &load, clear, im->depth, 1, 0.01, w, h, 0, 0, w, h, "deck"), "deck");
    pm_pass_end(d);
    CHECK(pm_shaders_water_params(d, &f.w, sizeof(f.w), &f.k, sizeof(f.k)), "parameters");
    CHECK(pm_shaders_water_prep(d, im->color, im->depth), "snapshot");
    CHECK(pm_shaders_water_sky(d), "sky");
    if (flags & 4) CHECK(pm_shaders_water_inpass(d, 2), "OIT arm");
    load = 0;
    if (scene != NO_WRITER) {
        CHECK(pm_pass_begin(d, 1, colors, &load, clear, im->depth, 0, 0, w, h, 0, 0, w, h, "bind"), "mark pass");
        CHECK(pm_pass_bind_water(d), "bind");
        pm_pass_end(d);
        pm_copy_buffer(d, marks, 0, d->shWaterMark, 0, (uint64_t)w * h * 12);
    }
    if (scene == ABANDON) {
        CHECK(pm_shaders_water_params(d, &f.w, sizeof(f.w), &f.k, sizeof(f.k)), "re-arm");
        CHECK(pm_shaders_water_prep(d, im->color, im->depth), "abandoned marks");
        CHECK(pm_shaders_water_sky(d), "re-entry");
    }
    if (scene == COPY_DEPTH || scene == CHANGE_TARGET) {
        pm_clear_texture(d, alt, 0, 0, 0, 0, 0);
        if (scene == COPY_DEPTH) pm_copy_texture_to_texture(d, alt, im->depth, 0, 0, 0, 0, 0, w, h);
    }
    void *target = scene == CHANGE_TARGET ? alt : im->depth;
    int reset = scene == CLEAR_DEPTH;
    // Only instrument the resolve. Submit it together with the preceding work,
    // and measure its fragment stage separately from the whole encoder span.
    d->passTiming = timed;
    CHECK(pm_pass_begin(d, 1, colors, &load, clear, target, reset, 0, w, h, 0, 0, w, h, "water draw marked"), "resolve");
    if (scene == ALWAYS_WRITE) lower_depth(d);
    CHECK(pm_shaders_water_inpass(d, flags), "resolve or validated no-op");
    CHECK(!d->shWaterPrepared && !d->shWaterDirty, "prep left open or dirty");
    pm_pass_end(d);
    submit_and_wait(d, seq);
}

static void verify(PMDevice *d, uint64_t *seq, Img *im, void *alt, Case scene, int percent, FILE *dump) {
    size_t n = (size_t)im->w * im->h;
    void *copy = pm_buffer_create(d, n * 12);
    pm_copy_buffer(d, d->shWaterMark, 0, copy, 0, n * 12);
    submit_and_wait(d, seq);
    const uint32_t *words = pm_buffer_contents(copy);
    for (size_t i = 0; i < 3 * n; i++) CHECK(words[i] == 0, "stale mark word %zu", i);
    pm_release(copy);
    img_read(d, seq, im);
    if (scene == CHANGE_TARGET) readback_depth(d, seq, alt, im->w, im->h, im->z);
    check_finite(im->px, n, "breakwater");
    for (size_t i = 0; i < n; i++) {
        bool hidden = scene == NO_WRITER || scene == ABANDON || (scene == MIX && (i % im->w) * 100 < im->w * percent);
        float *rgb = im->px + 4 * i;
        bool same = rgb[0] == 0.25f && rgb[1] == 0.125f && rgb[2] == 0.375f;
        if (hidden) CHECK(same && im->z[i] == 0.01f, "covered pixel %zu", i);
        if (scene == CLEAR_DEPTH || scene == CHANGE_TARGET || scene == COPY_DEPTH || scene == ALWAYS_WRITE)
            CHECK(im->z[i] == 0.005f && !same, "stale snapshot in case %d at %zu", scene, i);
        if (scene == MIX && !hidden) CHECK(im->z[i] == 0.0125f, "visible pixel %zu", i);
        if (scene == EQUAL) CHECK(im->z[i] == 0.01f && rgb[0] == 0.5f && rgb[1] == 0.5f && rgb[2] == 0.5f,
                                  "equal depth was dropped at %zu", i);
    }
    if (scene == MIX && percent == 100) {
        const uint32_t *gate = [PM_OBJ(id<MTLBuffer>, d->shWaterGate) contents];
        CHECK(gate[8] == 1u, "occlusion must not change the next SSR gate");
    }
    CHECK(fwrite(im->px, sizeof(float) * 4, n, dump) == n, "write color");
    CHECK(fwrite(im->z, sizeof(float), n, dump) == n, "write depth");
}

int main(int argc, char **argv) { @autoreleasepool {
    CHECK(argc == 4, "usage: test blocks output.raw bench(0/1)");
    load_blocks(argv[1]);
    FILE *dump = fopen(argv[2], "wb");
    CHECK(dump, "output");
    bool bench = atoi(argv[3]) != 0;
    int w = bench ? 1537 : 193, h = bench ? 865 : 109;
    for (int m4 = 0; m4 <= (bench ? 0 : 1); m4++) {
        PMDevice *d = pm_device_create(1, m4);
        if (m4 && (!d || !d->m4)) { if (d) pm_device_destroy(d); puts("SKIP Metal 4 unavailable"); continue; }
        CHECK(d, "Metal device unavailable");
        uint64_t seq = 0;
        Img im;
        img_init(d, &im, w, h);
        void *marks = pm_buffer_create(d, (uint64_t)w * h * 12);
        void *alt = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, w, h));
        if (bench) CHECK(pm_pass_timing_enable(d), "GPU counters unavailable");
        const Case cases[] = { MIX, MIX, MIX, MIX, NO_WRITER, EQUAL, CLEAR_DEPTH, CHANGE_TARGET, UNDERWATER, COPY_DEPTH, ALWAYS_WRITE, ABANDON, MIX };
        const int percent[] = { 0, 50, 95, 100, 0, 0, 100, 100, 0, 100, 100, 0, 0 };
        _Static_assert(sizeof(cases) / sizeof(*cases) == sizeof(percent) / sizeof(*percent), "case counts");
        int count = bench ? 4 : (int)(sizeof(cases) / sizeof(*cases));
        for (int i = 0; i < count; i++) {
            seed(marks, w, h, percent[i], cases[i]);
            if (!bench) {
                for (int oit = 0; oit < 2; oit++) {
                    one(d, &seq, &im, marks, alt, cases[i], oit * 4, false);
                    verify(d, &seq, &im, alt, cases[i], percent[i], dump);
                }
            } else {
                for (int j = 0; j < 10; j++) one(d, &seq, &im, marks, alt, cases[i], 0, true);
                for (int round = 0; round < 7; round++) {
                    pm_pass_timing_reset(d);
                    for (int j = 0; j < 12; j++) one(d, &seq, &im, marks, alt, cases[i], 0, true);
                    char buf[4096];
                    unsigned long long passes = 0, ns = 0, fragment = 0;
                    for (int poll = 0; poll < 100 && passes < 12; poll++) {
                        int n = pm_take_pass_timing(d, buf, sizeof(buf));
                        buf[n] = 0;
                        unsigned long long count, v, f, span;
                        if (sscanf(buf, "water draw marked%*[^\t]%llu%llu%llu%llu", &count, &v, &f, &span) == 4) {
                            passes += count;
                            ns += span;
                            fragment += f;
                        }
                        if (passes < 12) usleep(1000);
                    }
                    CHECK(passes == 12 && ns && fragment && !pm_take_pass_timing_dropped(d, 0) && !pm_take_pass_timing_dropped(d, 1),
                          "missing or partial counters (%llu/12 at %d%%)", passes, percent[i]);
                    printf("sample,%d,%d,%.6f,%.6f\n", percent[i], round, ns / 12e6, fragment / 12e6);
                }
            }
        }
        pm_release(alt);
        pm_release(marks);
        img_free(&im);
        pm_device_destroy(d);
        printf("PASS Metal %d %s %dx%d\n", m4 ? 4 : 3, bench ? "benchmark" : "breakwater", w, h);
    }
    CHECK(!fclose(dump), "close");
    return 0;
} }
