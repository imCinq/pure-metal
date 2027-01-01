// Switches one device between Metal 3 and Metal 4 again and again, as the Metal API option does in a running game: resources made on
// either one keep working, the pixels stay right, presenting goes on and memory does not grow. No window is opened.
// clang -fobjc-arc -O1 -g -fsanitize=address -arch arm64 -mmacosx-version-min=14.0 -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/test_metal4_switch.m -o /tmp/pm-metal4-switch && /tmp/pm-metal4-switch
#include "../src/main/native/puremetal.m"
#undef NDEBUG
#include <assert.h>
#include <mach/mach.h>
#include <stdio.h>

enum { W = 64, H = 64, FRAMES = 6 };

static uint64_t seq; // submit index, never reset: the switch must keep counting

static uint64_t footprint(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    assert(task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count) == KERN_SUCCESS);
    return info.phys_footprint;
}

// Like MetalCommandEncoder.submit: at most two submits are in flight.
static void submit(PMDevice *d) {
    pm_submit(d, ++seq);
    if (seq > 2) assert(pm_wait(d, seq - 2, 5000000000LL));
    assert(!pm_device_failed(d));
}

static void switch_to(PMDevice *d, PMSurface *s, int metal4) {
    char why[160] = {0};
    int rc = pm_metal4_switch(d, s, metal4, why, sizeof(why));
    if (rc != 1) fprintf(stderr, "switch to Metal %d: %d %s\n", metal4 ? 4 : 3, rc, why);
    assert(rc == 1 && d->m4 == metal4);
}

// Chunk builders and loaders create and release resources on other threads while the render thread switches.
static atomic_int stop;
static void *churn(void *arg) {
    PMDevice *d = arg;
    void *held[32] = {0};
    for (unsigned i = 0; !atomic_load(&stop); i++) {
        void **slot = &held[i % 32];
        pm_release(*slot);
        *slot = i & 1 ? pm_buffer_create(d, 4096) : pm_texture_create(d, 6, 16, 16, 1, 1, 7);
        assert(*slot);
        if (!(i & 63)) usleep(200);
    }
    for (int i = 0; i < 32; i++) pm_release(held[i]);
    return NULL;
}

int main(int argc, char **argv) {
    int switches = argc > 1 ? atoi(argv[1]) : 120;
    @autoreleasepool {
        PMDevice *d = pm_device_create(0, 0);
        if (!d || !d->m4Tracked) { puts("SKIP: Metal 4 unavailable"); if (d) pm_device_destroy(d); return 0; }
        CAMetalLayer *layer = [CAMetalLayer layer];
        PMSurface *s = pm_surface_create(d, (__bridge void *)layer, 0);
        assert(s);
        pm_surface_configure(s, W, H, 0, 0);

        char err[512] = {0};
        void *lib = pm_library_create(d, "#include <metal_stdlib>\nusing namespace metal;\n"
            "vertex float4 v(uint i [[vertex_id]]) { float2 p[3] = {float2(-1,-1),float2(3,-1),float2(-1,3)}; return float4(p[i],0,1); }\n"
            "fragment float4 f(float4 p [[position]], constant float4 &a [[buffer(0)]], constant float4 &b [[buffer(1)]],\n"
            "  texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) { return a + b + t.sample(s, p.xy / 64.0); }\n", err, sizeof(err), 0);
        if (!lib) fprintf(stderr, "%s\n", err);
        assert(lib);
        void *vs = pm_library_function(lib, "v"), *fs = pm_library_function(lib, "f");
        int desc[5 + 9] = {0, -1, 0, 0, 1, 6, 15, 0, 0, 0, 0, 0, 0, 0};
        void *pipe = pm_pipeline_create(d, vs, fs, desc, "switch", err, sizeof(err));
        PMBindMask mask;
        assert(pipe && pm_pipeline_bind_mask(pipe, &mask)); // built on Metal 3, ready for Metal 4
        void *sampler = pm_sampler_create(d, 1, 1, 0, 0, 0, 1, 0.0f, 0.0f);
        void *target = pm_texture_create(d, 6, W, H, 1, 1, 15);
        void *tex = pm_texture_create(d, 6, W, H, 1, 1, 7); // filled once, on Metal 3
        void *staging = pm_buffer_create(d, W * H * 4), *back = pm_buffer_create(d, W * H * 4);
        void *uploaded = pm_buffer_create(d, 256);
        assert(sampler && target && tex && staging && back && uploaded);
        uint8_t *fill = pm_buffer_contents(staging);
        for (int i = 0; i < W * H; i++) { fill[i * 4] = 0; fill[i * 4 + 1] = 0; fill[i * 4 + 2] = 51; fill[i * 4 + 3] = 255; }
        pm_copy_buffer_to_texture(d, staging, 0, W * 4, H, tex, 0, 0, 0, 0, W, H);
        submit(d);

        pthread_t worker;
        assert(pthread_create(&worker, NULL, churn, d) == 0);
        uint64_t before = 0, allocated = 0;
        double slowest = 0, total = 0;
        int warm = switches / 4;
        for (int n = 0; n <= switches; n++) @autoreleasepool {
            if (n == warm) { before = footprint(); allocated = pm_device_allocated_size(d); }
            for (int f = 0; f < FRAMES; f++) {
                float red[4] = { (float)((n + f) % 5) * 0.2f, 0, 0, 0 }, green[4] = { 0, (float)(n % 4) * 0.2f, 0, 0 }, clear[4] = {0, 0, 0, 1};
                void *fresh = pm_buffer_create(d, 256); // released while the frame is in flight, like a transient buffer
                memcpy(pm_buffer_contents(fresh), green, sizeof(green));
                pm_copy_buffer_early(d, fresh, 0, uploaded, 0, 16);
                void *colors[] = { target }, *objs[] = { uploaded, tex };
                int load = 1, kinds[] = { 0, 1 }, indices[] = { 1, 0 };
                uint64_t offsets[] = { 0, 0 };
                assert(pm_pass_begin(d, 1, colors, &load, clear, NULL, 0, 0, W, H, 0, 0, W, H, "switch"));
                pm_pass_set_pipeline(d, pipe, NULL, 0, 0, 0, 0);
                pm_pass_set_bytes(d, red, sizeof(red), 0);
                pm_pass_bind(d, 2, kinds, indices, objs, offsets);
                int samplerKind = 2, samplerIndex = 0;
                pm_pass_bind(d, 1, &samplerKind, &samplerIndex, &sampler, offsets);
                pm_pass_draw(d, 0, 3, 1, 0, 0);
                pm_pass_end(d);
                pm_copy_texture_to_buffer(d, target, 0, 0, 0, 0, W, H, back, 0, W * 4);
                pm_surface_blit(d, s, target, err, sizeof(err), n & 2 ? 1 : 0); // copied, or shown in place
                pm_release(fresh);
                submit(d);
                if (f == 0 || f == FRAMES - 2) {
                    assert(pm_wait(d, seq, 5000000000LL));
                    const uint8_t *px = pm_buffer_contents(back);
                    int want[4] = { (int)lroundf(red[0] * 255), (int)lroundf(green[1] * 255), 51, 255 };
                    for (int i = 0; i < W * H * 4; i++) {
                        if (abs(px[i] - want[i & 3]) > 1) {
                            fprintf(stderr, "switch %d frame %d Metal %d byte %d: %d, want %d\n", n, f, d->m4 ? 4 : 3, i, px[i], want[i & 3]);
                            abort();
                        }
                    }
                }
            }
            if (n == switches) break;
            double start = CACurrentMediaTime();
            switch_to(d, s, !d->m4); // with a frame still on the GPU and a present on its way
            double took = CACurrentMediaTime() - start;
            total += took;
            slowest = fmax(slowest, took);
            if (@available(macOS 26.0, *)) {
                pthread_mutex_lock(&d->m4Lock);
                assert(!d->m4 || [PM_OBJ(id<MTLResidencySet>, d->m4Residency) containsAllocation:PM_OBJ(id<MTLTexture>, tex)]);
                pthread_mutex_unlock(&d->m4Lock);
            }
        }
        int64_t grown = (int64_t)footprint() - (int64_t)before, more = (int64_t)pm_device_allocated_size(d) - (int64_t)allocated;
        int64_t presents = (int64_t)atomic_load(&s->stats[2]);
        // While something is being recorded the switch is refused, and works after the submit.
        pm_copy_buffer(d, staging, 0, back, 0, 16);
        assert(pm_metal4_switch(d, s, !d->m4, err, sizeof(err)) == -1);
        submit(d);
        atomic_store(&stop, 1);
        pthread_join(worker, NULL);
        switch_to(d, s, 1);
        submit(d);
        assert(pm_surface_destroy(s) == 1);
        void *all[] = { pipe, vs, fs, lib, sampler, target, tex, staging, back, uploaded };
        for (size_t i = 0; i < sizeof(all) / sizeof(all[0]); i++) pm_release(all[i]);
        pm_device_destroy(d);
        printf("%d switches: %.1f ms each, slowest %.1f ms, %lld presents, footprint %+.1f MB, GPU memory %+.1f MB\n", switches,
               total * 1e3 / switches, slowest * 1e3, presents, grown / 1048576.0, more / 1048576.0);
        assert(presents > 0);
        assert(more < 16 << 20);
        puts("PASS: switching between Metal 3 and Metal 4");
    }
    return 0;
}
