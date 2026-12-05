// Off identity check across two builds of the native library (phase 6 changed shader sources that the Off path also uses: the upscale shader and the HDR
// Highlights alpha pass got a graded variant, the resolve got the grading). Compiled once against a base revision's puremetal.m and once against the working
// tree, it dumps the bytes of every pass Shaders Off (and Low without grading) runs through those shaders; the two dumps must be identical:
//   1. bilinear upscale with sharpening, the HDR Highlights weight folded into it (pm_clear_alpha on the pending stretch);
//   2. the HDR Highlights alpha pass on a stored target (pm_clear_alpha fallback pass) and folded into the parked world pass;
//   3. the ungraded Shaders resolve with dither (Low with -Dpuremetal.shadersGrading=false) and the P1 light pass without the sky.
// clang -fobjc-arc -O2 -mmacosx-version-min=14.0 -Wall -Werror -DPM_SOURCE='"/path/to/puremetal.m"' -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/test_shaders_off_identity.m -o /tmp/pm-off-new
// /tmp/pm-off-new /tmp/off-new.bin (and the same for the base revision), then cmp the two files. Metal 3 and Metal 4 are both dumped.
#ifndef PM_SOURCE
#define PM_SOURCE "../src/main/native/puremetal.m"
#endif
#include PM_SOURCE
#include <assert.h>
#include <stdio.h>

enum { W = 320, H = 180, SW = 640, SH = 360 };

static void submit_and_wait(PMDevice *d, uint64_t *seq) {
    pm_submit(d, ++(*seq));
    assert(pm_wait(d, *seq, 5000000000LL) && !pm_device_failed(d));
}

static id<MTLTexture> tex(PMDevice *d, MTLPixelFormat f, int w, int h) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return [DEV_MTL(d) newTextureWithDescriptor:td];
}

static void upload(PMDevice *d, void *t, int w, int h, int bpp, uint32_t seed) {
    void *b = pm_buffer_create(d, (size_t)w * h * bpp);
    uint8_t *p = pm_buffer_contents(b);
    uint32_t s = seed;
    for (size_t i = 0; i < (size_t)w * h * bpp; i++) {
        s = s * 1664525u + 1013904223u;
        p[i] = (uint8_t)(s >> 24);
    }
    if (bpp == 8) { // RGBA16F: finite values 0..1.5 with a few specials
        uint16_t *q = (uint16_t *)p;
        for (size_t i = 0; i < (size_t)w * h * 4; i++) {
            _Float16 v = (_Float16)((q[i] % 1500) / 1000.0f);
            memcpy(&q[i], &v, 2);
        }
    }
    pm_copy_buffer_to_texture(d, b, 0, w * bpp, h, t, 0, 0, 0, 0, w, h);
    pm_release(b);
}

static void dump(PMDevice *d, uint64_t *seq, void *t, int w, int h, int bpp, FILE *out) {
    void *b = pm_buffer_create(d, (size_t)w * h * bpp);
    pm_copy_texture_to_buffer(d, t, 0, 0, 0, 0, w, h, b, 0, w * bpp);
    submit_and_wait(d, seq);
    fwrite(pm_buffer_contents(b), 1, (size_t)w * h * bpp, out);
    pm_release(b);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        assert(argc == 2);
        FILE *out = fopen(argv[1], "wb");
        assert(out);
        for (int m4 = 0; m4 <= 1; m4++) {
            PMDevice *d = pm_device_create(1, m4);
            if (!d || (m4 && !d->m4)) { if (d) pm_device_destroy(d); continue; }
            uint64_t seq = 0;
            // 1. upscale with sharpening, HDR weight folded into the pending stretch
            void *src = pm_retain(tex(d, MTLPixelFormatRGBA8Unorm, W, H)), *dst = pm_retain(tex(d, MTLPixelFormatRGBA8Unorm, SW, SH));
            upload(d, src, W, H, 4, 1);
            submit_and_wait(d, &seq);
            assert(pm_upscale(d, src, dst, 0, 0.2f, 0) >= 0);
            pm_clear_alpha(d, dst);
            dump(d, &seq, dst, SW, SH, 4, out);
            // 2a. the HDR alpha pass on a stored target (fallback pass)
            upload(d, dst, SW, SH, 4, 2);
            submit_and_wait(d, &seq);
            pm_clear_alpha(d, dst);
            dump(d, &seq, dst, SW, SH, 4, out);
            // 2b. folded into a parked world pass
            void *colors[1] = { dst };
            int load[1] = { 0 };
            float clear[4] = { 0, 0, 0, 0 };
            upload(d, dst, SW, SH, 4, 3);
            assert(pm_pass_begin(d, 1, colors, load, clear, NULL, 0, 0.0, SW, SH, 0, 0, SW, SH, "world") == 1);
            pm_pass_end(d);
            pm_clear_alpha(d, dst);
            dump(d, &seq, dst, SW, SH, 4, out);
            // 3. ungraded resolve with dither, and the light pass without the sky
            void *hdr = pm_retain(tex(d, MTLPixelFormatRGBA16Float, SW, SH)), *depth = pm_retain(tex(d, MTLPixelFormatDepth32Float, SW, SH));
            upload(d, hdr, SW, SH, 8, 4);
            upload(d, depth, SW, SH, 4, 5);
            submit_and_wait(d, &seq);
            assert(pm_shaders_light_pass(d, hdr, depth, 0) == 1);
            dump(d, &seq, hdr, SW, SH, 8, out);
            float frame[40] = { 0 };
            assert(pm_shaders_resolve(d, hdr, dst, frame, 9, 1.0f / 255.0f, 0) == 1);
            dump(d, &seq, dst, SW, SH, 4, out);
            pm_release(src); pm_release(dst); pm_release(hdr); pm_release(depth);
            pm_wait_idle(d);
            pm_device_destroy(d);
            printf("dumped %s\n", m4 ? "Metal 4" : "Metal 3");
        }
        fclose(out);
        return 0;
    }
}
