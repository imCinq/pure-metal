// Offscreen regression for the Shaders phase 1 P2b resolve (Metal 3 and Metal 4): the RGBA16F world target is resolved into the 8-bit
// main target by pm_shaders_resolve (clamp to [0, 1], triangular dither of one 8-bit step, alpha carried through). Checks, on the real
// native entry points (the file includes puremetal.m):
//   1. the same scene (gradient + two alpha-blended layers) drawn into an RGBA8Unorm target and into an RGBA16Float target + resolve
//      differs by at most 1/255 per channel without dither and at most 2/255 with it; alpha is never touched by the dither;
//   2. 8-bit exact values (k/255 for every k) survive 16F + resolve unchanged: same quantity, no re-encoding;
//   3. overbright and negative values clamp, black and white stay exactly black and white under dither;
//   4. NaN and infinity never reach the output as garbage (NaN -> 0 with alpha 1, +inf -> 1, -inf -> 0);
//   5. the dither is unbiased, changes every frame, and the test can fail (dither off differs from dither on);
//   6. the frame data reaches the device, the pass is exactly one encoder, bad inputs are refused with nothing encoded, and with the
//      feature unused nothing exists (no pipeline, no library);
//   7. MetalFX Temporal built for the 8-bit texture while the world is drawn into 16F (pm_temporal_prepare_spec) scales the resolved
//      8-bit texture, with the Metal debug layer on, and the scaler's color format is the 8-bit one.
// clang -fobjc-arc -O2 -fsanitize=address -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/test_shaders_resolve.m -o /tmp/pm-shaders-resolve
// MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog /tmp/pm-shaders-resolve
#include "../src/main/native/puremetal.m"
#include <assert.h>
#include <math.h>
#include <simd/simd.h>
#include <stdio.h>
#include <string.h>

enum { W = 96, H = 64, RAMP_W = 256, RAMP_H = 8 };

static void submit_and_wait(PMDevice *d, uint64_t *seq) {
    pm_submit(d, ++(*seq));
    assert(pm_wait(d, *seq, 5000000000LL) && !pm_device_failed(d));
}

static id<MTLTexture> make_private_tex(PMDevice *d, MTLPixelFormat fmt, NSUInteger w, NSUInteger h, MTLTextureUsage usage) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = usage;
    return [DEV_MTL(d) newTextureWithDescriptor:td];
}

typedef struct {
    float size[4];  // width, height, mode, unused
    float color[4];
} Params;

static NSString *const SCENE_SHADER =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct P { float4 size; float4 color; };\n"
     "struct VOut { float4 pos [[position]]; };\n"
     "vertex VOut tri_vs(uint vid [[vertex_id]]) {\n"
     "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
     "  VOut o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;\n"
     "}\n"
     "fragment float4 scene_fs(VOut in [[stage_in]], constant P &p [[buffer(0)]]) {\n"
     "  float2 uv = in.pos.xy / p.size.xy;\n"
     // mode 0: gradient with a smooth alpha ramp; 1: flat color; 2: special values per column; 3: every 8-bit value, no arithmetic
     "  if (p.size.z < 0.5) return float4(uv.x, uv.y, 0.5 + 0.5 * sin(in.pos.x * 0.21 + in.pos.y * 0.13), 0.25 + 0.75 * uv.x);\n"
     "  if (p.size.z < 1.5) return p.color;\n"
     "  if (p.size.z < 2.5) {\n"
     "    uint c = uint(in.pos.x) & 3u;\n"
     "    float nan = as_type<float>(0x7fc00000u), inf = as_type<float>(0x7f800000u);\n"
     "    if (c == 0u) return float4(nan, nan, nan, nan);\n"
     "    if (c == 1u) return float4(inf, -inf, 0.5, inf);\n"
     "    if (c == 2u) return float4(-inf, nan, 2.0, -inf);\n"
     "    return float4(1e30, -1e30, 7.0, 3.0);\n"
     "  }\n"
     "  uint k = uint(in.pos.x);\n"
     "  return float4(float(k) / 255.0, float(255u - k) / 255.0, float((k * 7u) & 255u) / 255.0, float((k * 3u) & 255u) / 255.0);\n"
     "}\n";

typedef struct {
    id<MTLRenderPipelineState> opaque8, blend8, opaque16, blend16;
    void *depthState;
} Pipes;

static id<MTLRenderPipelineState> make_pipe(PMDevice *d, id<MTLLibrary> lib, MTLPixelFormat fmt, BOOL blend) {
    NSError *err = nil;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"tri_vs"];
    pd.fragmentFunction = [lib newFunctionWithName:@"scene_fs"];
    pd.colorAttachments[0].pixelFormat = fmt;
    if (blend) {
        pd.colorAttachments[0].blendingEnabled = YES;
        pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
        pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    }
    id<MTLRenderPipelineState> rps = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:pd error:&err];
    assert(rps && !err);
    return rps;
}

static void draw(PMDevice *d, id<MTLRenderPipelineState> pipe, void *depthState, const Params *p) {
    pm_pass_set_pipeline(d, (__bridge void *)pipe, depthState, 0, 0, 0.0f, 0.0f);
    pm_pass_set_bytes(d, p, sizeof(*p), 0);
    pm_pass_draw(d, 0, 3, 1, 0, 0);
}

// The scene: gradient, then two alpha-blended flat layers (each limited by a scissor), into one target of either format.
static void render_scene(PMDevice *d, const Pipes *pp, void *target, BOOL sixteen) {
    void *colors[1] = { target };
    int clearLoad[1] = { 1 };
    float clear[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
    assert(pm_pass_begin(d, 1, colors, clearLoad, clear, NULL, 0, 0.0, W, H, 0, 0, W, H, "scene") == 1);
    pm_pass_set_viewport(d, 0, 0, W, H);
    Params gradient = { { W, H, 0, 0 }, { 0, 0, 0, 0 } };
    draw(d, sixteen ? pp->opaque16 : pp->opaque8, pp->depthState, &gradient);
    Params a = { { W, H, 1, 0 }, { 0.9f, 0.2f, 0.1f, 0.35f } };
    pm_pass_set_scissor(d, 8, 6, 60, 40);
    draw(d, sixteen ? pp->blend16 : pp->blend8, pp->depthState, &a);
    Params b = { { W, H, 1, 0 }, { 0.1f, 0.3f, 0.95f, 0.6f } };
    pm_pass_set_scissor(d, 30, 20, 60, 40);
    draw(d, sixteen ? pp->blend16 : pp->blend8, pp->depthState, &b);
    pm_pass_end(d);
}

static void readback(PMDevice *d, uint64_t *seq, void *tex, int w, int h, uint8_t *out) {
    void *rb = pm_buffer_create(d, (uint64_t)w * h * 4);
    pm_copy_texture_to_buffer(d, tex, 0, 0, 0, 0, w, h, rb, 0, w * 4);
    submit_and_wait(d, seq);
    memcpy(out, pm_buffer_contents(rb), (size_t)w * h * 4);
    pm_release(rb);
}

static void make_frame(float *f) {
    memset(f, 0, 40 * sizeof(float));
    f[0] = 123.5f;
    f[2] = W;
    f[3] = H;
    f[4] = 0.25f; f[5] = 0.5f; f[6] = 0.75f;
    for (int i = 0; i < 16; i++) { f[8 + i] = (float)(i + 1); f[24 + i] = -(float)(i + 1); }
}

static void resolve(PMDevice *d, uint64_t *seq, void *src, void *dst, uint32_t frame, float amp, uint8_t *out, int w, int h) {
    float f[40];
    make_frame(f);
    assert(pm_shaders_resolve(d, src, dst, f, frame, amp, 1) == 1);
    readback(d, seq, dst, w, h, out);
}

static int max_diff(const uint8_t *a, const uint8_t *b, size_t n, size_t stride, size_t skip) {
    int m = 0;
    for (size_t i = 0; i < n; i++) {
        if (stride && i % stride == skip) continue;
        int dv = abs((int)a[i] - (int)b[i]);
        if (dv > m) m = dv;
    }
    return m;
}

static void run_suite(PMDevice *d, uint64_t *seq) {
    const char *mode = d->m4 ? "Metal 4" : "Metal 3";
    // With the feature unused nothing of it exists.
    assert(d->shResolvePipeline == NULL && d->shResolveLibrary == NULL);

    NSError *err = nil;
    id<MTLLibrary> lib = pm_new_library(d, SCENE_SHADER, shaders_safe_options(), &err);
    assert(lib && !err);
    Pipes pp = {
        .opaque8 = make_pipe(d, lib, MTLPixelFormatRGBA8Unorm, NO), .blend8 = make_pipe(d, lib, MTLPixelFormatRGBA8Unorm, YES),
        .opaque16 = make_pipe(d, lib, MTLPixelFormatRGBA16Float, NO), .blend16 = make_pipe(d, lib, MTLPixelFormatRGBA16Float, YES),
        .depthState = pm_depth_state_create(d, 0, 0, 0),
    };
    const MTLTextureUsage usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    void *t8 = pm_retain(make_private_tex(d, MTLPixelFormatRGBA8Unorm, W, H, usage));
    void *t16 = pm_retain(make_private_tex(d, MTLPixelFormatRGBA16Float, W, H, usage));
    void *dst = pm_retain(make_private_tex(d, MTLPixelFormatRGBA8Unorm, W, H, usage));
    void *dstBig = pm_retain(make_private_tex(d, MTLPixelFormatRGBA8Unorm, W + 1, H, usage));

    // The pipeline is built ahead of the first HDR frame, once.
    assert(pm_shaders_resolve_prepare(d) == 1 && d->shResolvePipeline != NULL);
    void *pipelineBefore = d->shResolvePipeline;

    // 1. Same scene, 8-bit direct versus 16F + resolve.
    static uint8_t direct[W * H * 4], plain[W * H * 4], dithered[W * H * 4], dithered2[W * H * 4];
    render_scene(d, &pp, t8, NO);
    readback(d, seq, t8, W, H, direct);
    render_scene(d, &pp, t16, YES);
    (void)pm_take_stat(d, 0);
    resolve(d, seq, t16, dst, 1, 0.0f, plain, W, H);
    assert(pm_take_stat(d, 0) >= 1);
    int plainDiff = max_diff(direct, plain, sizeof(plain), 0, 0);
    assert(plainDiff <= 1);
    int differing = 0;
    for (size_t i = 0; i < sizeof(plain); i++) differing += plain[i] != direct[i];
    assert(differing > 0); // double rounding of the 8-bit blends really does differ: the comparison is not trivially identical

    resolve(d, seq, t16, dst, 1, 1.0f / 255.0f, dithered, W, H);
    resolve(d, seq, t16, dst, 2, 1.0f / 255.0f, dithered2, W, H);
    int ditherDiff = max_diff(direct, dithered, sizeof(dithered), 0, 0);
    assert(ditherDiff <= 2);
    assert(max_diff(plain, dithered, sizeof(plain), 4, 3) <= 1); // against the same resolve without dither: one step
    // Alpha is carried through unchanged: dither never touches it.
    for (size_t i = 3; i < sizeof(plain); i += 4) assert(plain[i] == dithered[i] && plain[i] == dithered2[i]);
    // The dither works, differs from frame to frame, and is unbiased.
    size_t changed = 0, changedFrames = 0;
    double sum = 0.0;
    size_t samples = 0;
    for (size_t i = 0; i < sizeof(plain); i++) {
        if (i % 4 == 3) continue;
        changed += dithered[i] != plain[i];
        changedFrames += dithered[i] != dithered2[i];
        sum += (double)dithered[i] - (double)plain[i];
        samples++;
    }
    assert(changed > samples / 10 && changedFrames > samples / 10);
    assert(fabs(sum / (double)samples) < 0.06);

    // 2. Every 8-bit value survives 16F + resolve exactly (no dither): the 16F texture holds the same quantity, no encoding.
    void *r16 = pm_retain(make_private_tex(d, MTLPixelFormatRGBA16Float, RAMP_W, RAMP_H, usage));
    void *r8 = pm_retain(make_private_tex(d, MTLPixelFormatRGBA8Unorm, RAMP_W, RAMP_H, usage));
    {
        void *colors[1] = { r16 };
        int clearLoad[1] = { 1 };
        float clear[4] = { 0, 0, 0, 0 };
        assert(pm_pass_begin(d, 1, colors, clearLoad, clear, NULL, 0, 0.0, RAMP_W, RAMP_H, 0, 0, RAMP_W, RAMP_H, "ramp") == 1);
        pm_pass_set_viewport(d, 0, 0, RAMP_W, RAMP_H);
        Params ramp = { { RAMP_W, RAMP_H, 3, 0 }, { 0, 0, 0, 0 } };
        draw(d, pp.opaque16, pp.depthState, &ramp);
        pm_pass_end(d);
    }
    static uint8_t ramp[RAMP_W * RAMP_H * 4];
    resolve(d, seq, r16, r8, 3, 0.0f, ramp, RAMP_W, RAMP_H);
    for (int y = 0; y < RAMP_H; y++) {
        for (int x = 0; x < RAMP_W; x++) {
            const uint8_t *px = ramp + (y * RAMP_W + x) * 4;
            assert(px[0] == x && px[1] == 255 - x && px[2] == ((x * 7) & 255) && px[3] == ((x * 3) & 255));
        }
    }

    // 3. Overbright and negative values clamp; the ends of the range stay exact under dither.
    {
        void *colors[1] = { t16 };
        int clearLoad[1] = { 1 };
        float clear[4] = { 2.5f, -0.5f, 0.5f, 0.25f };
        assert(pm_pass_begin(d, 1, colors, clearLoad, clear, NULL, 0, 0.0, W, H, 0, 0, W, H, "overbright") == 1);
        pm_pass_end(d);
    }
    static uint8_t over[W * H * 4];
    resolve(d, seq, t16, dst, 4, 0.0f, over, W, H);
    for (int i = 0; i < W * H; i++) {
        assert(over[i * 4] == 255 && over[i * 4 + 1] == 0 && (over[i * 4 + 2] == 127 || over[i * 4 + 2] == 128) && over[i * 4 + 3] == 64);
    }
    resolve(d, seq, t16, dst, 5, 1.0f / 255.0f, over, W, H);
    int changedMid = 0;
    for (int i = 0; i < W * H; i++) {
        assert(over[i * 4] == 255 && over[i * 4 + 1] == 0 && over[i * 4 + 3] == 64);
        assert(abs((int)over[i * 4 + 2] - 128) <= 2);
        changedMid += over[i * 4 + 2] != over[0 * 4 + 2];
    }
    assert(changedMid > 0);

    // 4. NaN and infinity.
    {
        void *colors[1] = { t16 };
        int clearLoad[1] = { 1 };
        float clear[4] = { 0, 0, 0, 1 };
        assert(pm_pass_begin(d, 1, colors, clearLoad, clear, NULL, 0, 0.0, W, H, 0, 0, W, H, "special") == 1);
        pm_pass_set_viewport(d, 0, 0, W, H);
        Params special = { { W, H, 2, 0 }, { 0, 0, 0, 0 } };
        draw(d, pp.opaque16, pp.depthState, &special);
        pm_pass_end(d);
    }
    static uint8_t special[W * H * 4];
    for (int pass = 0; pass < 2; pass++) {
        resolve(d, seq, t16, dst, 6 + (uint32_t)pass, pass ? 1.0f / 255.0f : 0.0f, special, W, H);
        for (int y = 0; y < H; y++) {
            for (int x = 0; x < W; x++) {
                const uint8_t *px = special + (y * W + x) * 4;
                switch (x & 3) {
                    case 0: assert(px[0] == 0 && px[1] == 0 && px[2] == 0 && px[3] == 255); break;   // NaN: black, alpha opaque
                    case 1: assert(px[0] == 255 && px[1] == 0 && abs((int)px[2] - 128) <= 2 && px[3] == 255); break;
                    case 2: assert(px[0] == 0 && px[1] == 0 && px[2] == 255 && px[3] == 0); break;
                    default: assert(px[0] == 255 && px[1] == 0 && px[2] == 255 && px[3] == 255); break;
                }
            }
        }
    }

    // 5. Frame data reached the device (the layout Java fills), and the resolve is exactly one encoder.
    float f[40];
    make_frame(f);
    (void)pm_take_stat(d, 0);
    assert(pm_shaders_resolve(d, t16, dst, f, 4242u, 1.0f / 255.0f, 1) == 1);
    // Folded: nothing is encoded until a pass loads the target or something reads it; then it is exactly one encoder.
    assert(pm_take_stat(d, 0) == 0 && d->bgResolve && d->bgDst != NULL);
    (void)current_cb(d);
    assert(pm_take_stat(d, 0) == 1 && !d->bgDst && !d->bgResolve);
    submit_and_wait(d, seq);
    assert(d->shFrame.frameIndex == 4242u && d->shFrame.time == 123.5f && d->shFrame.renderSize[0] == W && d->shFrame.renderSize[1] == H);
    assert(d->shFrame.cameraFrac[0] == 0.25f && d->shFrame.cameraFrac[1] == 0.5f && d->shFrame.cameraFrac[2] == 0.75f);
    assert(d->shFrame.projection[0] == 1.0f && d->shFrame.projection[15] == 16.0f);
    assert(d->shFrame.inverseProjection[0] == -1.0f && d->shFrame.inverseProjection[15] == -16.0f);
    assert(sizeof(PMShFrame) == 40 * sizeof(float));

    // Bad inputs are refused with nothing encoded: wrong size, a source that is not RGBA16Float, null views.
    (void)pm_take_stat(d, 0);
    assert(pm_shaders_resolve(d, t16, dstBig, f, 1, 0.0f, 1) == 0);
    assert(pm_shaders_resolve(d, t8, dst, f, 1, 0.0f, 1) == 0);
    assert(pm_shaders_resolve(d, NULL, dst, f, 1, 0.0f, 1) == 0);
    assert(pm_take_stat(d, 0) == 0);
    assert(d->shResolvePipeline == pipelineBefore); // the pipeline was built once and kept

    // 5b. The folded resolve (first draw of the pass that loads the 8-bit target, like the HUD) equals the resolve as a pass of its own,
    // the world pass that ends at the resolve may drop its depth, and HDR Highlights' alpha replacement folds in too.
    {
        void *depthTex = pm_retain(make_private_tex(d, MTLPixelFormatDepth32Float, W, H, usage));
        id<MTLRenderPipelineState> depthPipe = nil;
        {
            MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [lib newFunctionWithName:@"tri_vs"];
            pd.fragmentFunction = [lib newFunctionWithName:@"scene_fs"];
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
            pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            depthPipe = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:pd error:&err];
            assert(depthPipe && !err);
        }
        static uint8_t folded[2][W * H * 4], own[2][W * H * 4];
        for (int variant = 0; variant < 2; variant++) {
            for (int fold = 1; fold >= 0; fold--) {
                d->foldUpscale = fold != 0;
                void *wc[1] = { t16 };
                int wl[1] = { 1 };
                float wclear[4] = { 0, 0, 0, 1 };
                assert(pm_pass_begin(d, 1, wc, wl, wclear, depthTex, 1, 0.0, W, H, 0, 0, W, H, "world") == 1);
                pm_pass_set_viewport(d, 0, 0, W, H);
                Params gradient = { { W, H, 0, 0 }, { 0, 0, 0, 0 } };
                draw(d, depthPipe, pp.depthState, &gradient);
                pm_pass_end(d);
                float ff[40];
                make_frame(ff);
                assert(pm_shaders_resolve(d, t16, dst, ff, 77u, 1.0f / 255.0f, 0) == 1);
                assert(d->bgResolve == (fold != 0));
                if (variant) pm_clear_alpha(d, dst);
                void *hc[1] = { dst };
                int hl[1] = { 0 };
                float hclear[4] = { 0, 0, 0, 0 };
                assert(pm_pass_begin(d, 1, hc, hl, hclear, depthTex, 1, 0.0, W, H, 0, 0, W, H, "hud") == 1);
                pm_pass_end(d);
                assert(!d->bgDst);
                readback(d, seq, dst, W, H, fold ? folded[variant] : own[variant]);
            }
            int worst = max_diff(folded[variant], own[variant], sizeof(folded[variant]), 0, 0);
            if (!(variant ? worst <= 2 : worst == 0)) printf("fold mismatch variant %d worst %d\n", variant, worst);
            assert(variant ? worst <= 2 : worst == 0);
        }
        d->foldUpscale = true;
        pm_release(depthTex);
    }

    // 6. MetalFX Temporal built for the 8-bit texture while the world is drawn into RGBA16F.
    if (pm_temporal_supported(d)) {
        const NSUInteger in = 90, out = 128;
        void *c16 = pm_retain(make_private_tex(d, MTLPixelFormatRGBA16Float, in, in, usage));
        void *c8 = pm_retain(make_private_tex(d, MTLPixelFormatRGBA8Unorm, in, in, usage));
        void *z = pm_retain(make_private_tex(d, MTLPixelFormatDepth32Float, in, in, usage));
        void *full = pm_retain(make_private_tex(d, MTLPixelFormatRGBA8Unorm, out, out, usage | MTLTextureUsageShaderWrite));
        void *colors[1] = { c16 };
        int clearLoad[1] = { 1 };
        float clear[4] = { 0.2f, 0.4f, 0.8f, 1.0f };
        assert(pm_pass_begin(d, 1, colors, clearLoad, clear, z, 1, 0.0, (int)in, (int)in, 0, 0, (int)in, (int)in, "world16") == 1);
        pm_pass_end(d);
        simd_float4x4 proj = {{ { 1, 0, 0, 0 }, { 0, 1, 0, 0 }, { 0, 0, 0.001f, -1 }, { 0, 0, 0.05f, 0 } }};
        simd_float4x4 inv = simd_inverse(proj);
        float params[38];
        memset(params, 0, sizeof(params));
        memcpy(&params[0], &inv, sizeof(inv));
        memcpy(&params[16], &proj, sizeof(proj));
        params[36] = 1.0f;
        assert(pm_temporal_prepare_spec(d, z, c16, c8, full, params, 0) == 1);
        assert(d->txColorFormat == MTLPixelFormatRGBA8Unorm); // built for the 8-bit texture, not for the 16F one
        float g[40];
        make_frame(g);
        g[2] = (float)in; g[3] = (float)in;
        assert(pm_shaders_resolve(d, c16, c8, g, 9, 1.0f / 255.0f, 1) == 1);
        assert(pm_temporal_upscale(d, c8, NULL, full, 0.0f, 0.0f, 1) == 1);
        submit_and_wait(d, seq);
        uint8_t px[4 * 128 * 128];
        void *rb = pm_buffer_create(d, sizeof(px));
        pm_copy_texture_to_buffer(d, full, 0, 0, 0, 0, (int)out, (int)out, rb, 0, (int)out * 4);
        submit_and_wait(d, seq);
        memcpy(px, pm_buffer_contents(rb), sizeof(px));
        const uint8_t *mid = px + (64 * out + 64) * 4;
        assert(abs((int)mid[0] - 51) <= 4 && abs((int)mid[1] - 102) <= 4 && abs((int)mid[2] - 204) <= 4);
        pm_release(rb);
        // The reactive mask is read from the 16F source (its alpha holds the opaque marks) while the scaler stays an 8-bit one.
        if (temporal_reactive_supported()) {
            params[35] = 0.85f;
            assert(pm_temporal_prepare_spec(d, z, c16, c8, full, params, 2 | 4) == 1);
            assert(d->txReactive != NULL && d->txColorFormat == MTLPixelFormatRGBA8Unorm);
            assert(pm_shaders_resolve(d, c16, c8, g, 10, 1.0f / 255.0f, 1) == 1);
            assert(pm_temporal_upscale(d, c8, NULL, full, 0.0f, 0.0f, 1) == 1);
            submit_and_wait(d, seq);
            params[35] = 0.0f;
        }
        // The same entry point without a spec texture is the old behavior: the 8-bit world builds the scaler for itself.
        assert(pm_temporal_prepare(d, z, c8, full, params, 0) == 1 && d->txColorFormat == MTLPixelFormatRGBA8Unorm);
        pm_release(c16); pm_release(c8); pm_release(z); pm_release(full);
        printf("  temporal spec: scaler built for RGBA8Unorm with an RGBA16F source (%s)\n", mode);
    } else {
        printf("  SKIP temporal spec (%s, MetalFX temporal unsupported)\n", mode);
    }

    pm_release(t8); pm_release(t16); pm_release(dst); pm_release(dstBig); pm_release(r16); pm_release(r8);
    pm_release(pp.depthState);
    printf("PASS shaders resolve (%s): scene max diff %d/255 (dither %d/255), %d channels differ from the 8-bit render (double rounding), "
           "ramp exact, clamp, NaN/Inf, alpha untouched, frame data, one encoder\n",
           mode, plainDiff, ditherDiff, differing);
}

int main(void) {
    @autoreleasepool {
        for (int m4 = 0; m4 <= 1; m4++) {
            PMDevice *d = pm_device_create(1, m4);
            if (!d) {
                printf("SKIP %s (Metal unavailable)\n", m4 ? "Metal 4" : "Metal 3");
                continue;
            }
            if (m4 && !d->m4) {
                printf("SKIP Metal 4 (%s)\n", d->m4Reason);
                pm_device_destroy(d);
                continue;
            }
            uint64_t seq = 0;
            run_suite(d, &seq);
            pm_device_destroy(d);
        }
    }
    return 0;
}
