// Offscreen regression for MetalFX Temporal reactive mask capture, compute patching, anti-ghosting, and dynamic/OIT flows (Metal 3 & Metal 4).
// clang -fobjc-arc -O2 -fsanitize=address -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/test_temporal_reactive.m -o /tmp/pm-temporal-reactive
// MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog /tmp/pm-temporal-reactive
#include "../src/main/native/puremetal.m"
#include <assert.h>
#include <math.h>
#include <simd/simd.h>
#include <stdio.h>
#include <string.h>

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

static simd_float4x4 revz_perspective(float fovy, float aspect, float zNear, float zFar) {
    float f = 1.0f / tanf(fovy * 0.5f);
    float m22 = zNear / (zFar - zNear);
    float m32 = (zNear * zFar) / (zFar - zNear);
    return (simd_float4x4){{
        { f / aspect, 0, 0, 0 },
        { 0, f, 0, 0 },
        { 0, 0, m22, -1 },
        { 0, 0, m32, 0 }
    }};
}

static float halton_seq(int index, int base) {
    float f = 1.0f, r = 0.0f;
    while (index > 0) {
        f /= (float)base;
        r += f * (float)(index % base);
        index /= base;
    }
    return r;
}

static id<MTLRenderPipelineState> make_quad_pipeline(
    PMDevice *d, id<MTLLibrary> lib, NSString *fragName,
    MTLPixelFormat colorFmt, MTLPixelFormat depthFmt,
    BOOL blendEnabled, BOOL premultiplied
) {
    NSError *err = nil;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"quad_vs"];
    pd.fragmentFunction = [lib newFunctionWithName:fragName];
    pd.colorAttachments[0].pixelFormat = colorFmt;
    if (blendEnabled) {
        pd.colorAttachments[0].blendingEnabled = YES;
        pd.colorAttachments[0].sourceRGBBlendFactor = premultiplied ? MTLBlendFactorOne : MTLBlendFactorSourceAlpha;
        pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
        pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    }
    if (depthFmt != MTLPixelFormatInvalid) pd.depthAttachmentPixelFormat = depthFmt;
    id<MTLRenderPipelineState> rps = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:pd error:&err];
    assert(rps && !err);
    return rps;
}

typedef struct {
    float x0, y0, x1, y1;
    float r, g, b, a;
    float z, pad0, pad1, pad2;
} RectUniforms;

static void draw_rect_in_pass(PMDevice *d, id<MTLRenderPipelineState> rps, void *dss,
                              float x0, float y0, float x1, float y1,
                              float r, float g, float b, float a, float z,
                              BOOL setPipe) {
    if (setPipe) {
        pm_pass_set_pipeline(d, (__bridge void *)rps, dss, 0, 0, 0.0f, 0.0f);
    }
    RectUniforms u = { x0, y0, x1, y1, r, g, b, a, z, 0.0f, 0.0f, 0.0f };
    pm_pass_set_bytes(d, &u, sizeof(u), 0);
    pm_pass_draw(d, 0, 6, 1, 0, 0);
}

static void init_motion_params(float *params, float strength) {
    simd_float4x4 proj = revz_perspective(1.2f, 1.0f, 0.05f, 100.0f);
    simd_float4x4 invProj = simd_inverse(proj);
    memset(params, 0, 38 * sizeof(float));
    memcpy(&params[0], &invProj, sizeof(invProj));
    memcpy(&params[16], &proj, sizeof(proj));
    params[35] = strength;
    params[36] = 1.0f;
    params[37] = 0.0f;
}

static void fill_half_hand_depth(PMDevice *d, id<MTLRenderPipelineState> depthRps, id<MTLDepthStencilState> depthDss,
                                 id<MTLTexture> handTex) {
    NSUInteger w = handTex.width, h = handTex.height;
    id<MTLCommandBuffer> cb = current_cb(d);
    assert(cb);
    MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
    rp.depthAttachment.texture = handTex;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.clearDepth = 0.0;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    rp.stencilAttachment.texture = handTex;
    rp.stencilAttachment.loadAction = MTLLoadActionClear;
    rp.stencilAttachment.clearStencil = 0;
    rp.stencilAttachment.storeAction = MTLStoreActionDontCare;
    id<MTLRenderCommandEncoder> re = new_render_encoder(d, cb, rp, "hand depth reactive test", -1);
    assert(re);
    [re setViewport:(MTLViewport){ 0.0, 0.0, (double)w, (double)h, 0.0, 1.0 }];
    [re setScissorRect:(MTLScissorRect){ 0, 0, w / 2, h }];
    [re setRenderPipelineState:depthRps];
    [re setDepthStencilState:depthDss];
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    PM_IF_M4(d) m4_ts_render_close(d, (id<MTL4RenderCommandEncoder>)re);
    [re endEncoding];
}

static double roi_luma(const uint8_t *rgba, NSUInteger w, NSUInteger x0, NSUInteger y0, NSUInteger x1, NSUInteger y1) {
    double sum = 0.0;
    size_t count = 0;
    for (NSUInteger y = y0; y < y1; y++) {
        for (NSUInteger x = x0; x < x1; x++) {
            size_t idx = (y * w + x) * 4;
            double r = rgba[idx + 0] / 255.0;
            double g = rgba[idx + 1] / 255.0;
            double b = rgba[idx + 2] / 255.0;
            sum += 0.2126 * r + 0.7152 * g + 0.0722 * b;
            count++;
        }
    }
    return count ? sum / (double)count : 0.0;
}

static void run_suites(PMDevice *d, uint64_t *seq) {
    if (!pm_temporal_supported(d)) {
        printf("SKIP reactive mask tests (%s, MetalFX temporal unsupported)\n", d->m4 ? "Metal 4" : "Metal 3");
        return;
    }
    if (!temporal_reactive_supported()) {
        printf("SKIP reactive mask tests (%s, the reactive mask needs macOS 14.4)\n", d->m4 ? "Metal 4" : "Metal 3");
        return;
    }

    NSString *shaderSrc =
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct RectU { float4 bounds; float4 color; float4 extra; };\n"
         "struct VOut { float4 pos [[position]]; };\n"
         "vertex VOut quad_vs(uint vid [[vertex_id]], constant RectU &u [[buffer(0)]]) {\n"
         "  float2 pts[6] = {\n"
         "    {u.bounds.x, u.bounds.y}, {u.bounds.z, u.bounds.y}, {u.bounds.z, u.bounds.w},\n"
         "    {u.bounds.x, u.bounds.y}, {u.bounds.z, u.bounds.w}, {u.bounds.x, u.bounds.w}\n"
         "  };\n"
         "  float2 p = pts[vid];\n"
         "  VOut o; o.pos = float4(p.x, -p.y, u.extra.x, 1.0); return o;\n"
         "}\n"
         "fragment float4 quad_fs(constant RectU &u [[buffer(0)]]) {\n"
         "  return u.color;\n"
         "}\n"
         "fragment float4 checker_fs(VOut in [[stage_in]], constant RectU &u [[buffer(0)]]) {\n"
         "  uint2 p = uint2(in.pos.xy);\n"
         "  float v = ((p.x ^ p.y) & 1u) ? u.color.x : u.color.y;\n"
         "  return float4(v, v, v, 1.0);\n"
         "}\n"
         "vertex float4 hand_vs(uint vid [[vertex_id]]) {\n"
         "  float2 p[3] = { {-1.0, -1.0}, {3.0, -1.0}, {-1.0, 3.0} };\n"
         "  return float4(p[vid], 0.5, 1.0);\n"
         "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = pm_new_library(d, shaderSrc, nil, &err);
    assert(lib && !err);

    id<MTLRenderPipelineState> opaquePipe = make_quad_pipeline(d, lib, @"quad_fs", MTLPixelFormatRGBA8Unorm, MTLPixelFormatDepth32Float, NO, NO);
    id<MTLRenderPipelineState> checkerPipe = make_quad_pipeline(d, lib, @"checker_fs", MTLPixelFormatRGBA8Unorm, MTLPixelFormatDepth32Float, NO, NO);
    id<MTLRenderPipelineState> transPipe = make_quad_pipeline(d, lib, @"quad_fs", MTLPixelFormatRGBA8Unorm, MTLPixelFormatDepth32Float, YES, NO);
    id<MTLRenderPipelineState> oitPipe = make_quad_pipeline(d, lib, @"quad_fs", MTLPixelFormatRGBA8Unorm, MTLPixelFormatDepth32Float, YES, YES);
    void *dssWrite = pm_depth_state_create(d, 1, 5, 1);   // GreaterEqual + depthWrite YES
    void *dssNoWrite = pm_depth_state_create(d, 1, 5, 0); // GreaterEqual + depthWrite NO
    assert(dssWrite && dssNoWrite);

    MTLRenderPipelineDescriptor *hrpd = [MTLRenderPipelineDescriptor new];
    hrpd.vertexFunction = [lib newFunctionWithName:@"hand_vs"];
    hrpd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    hrpd.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    id<MTLRenderPipelineState> handDepthRps = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:hrpd error:&err];
    assert(handDepthRps && !err);
    MTLDepthStencilDescriptor *hdsd = [MTLDepthStencilDescriptor new];
    hdsd.depthCompareFunction = MTLCompareFunctionAlways;
    hdsd.depthWriteEnabled = YES;
    id<MTLDepthStencilState> handDepthDss = [DEV_MTL(d) newDepthStencilStateWithDescriptor:hdsd];
    assert(handDepthDss);

    const NSUInteger outW = 128, outH = 128;
    const NSUInteger sizes[3] = { 109, 90, 77 }; // ~85%, 70%, 60% of 128
    id<MTLTexture> dstTex = make_private_tex(d, MTLPixelFormatRGBA8Unorm, outW, outH,
                                             MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> c90Tex = make_private_tex(d, MTLPixelFormatRGBA8Unorm, sizes[1], sizes[1],
                                             MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLTexture> z90Tex = make_private_tex(d, MTLPixelFormatDepth32Float, sizes[1], sizes[1],
                                             MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLTexture> other90Tex = make_private_tex(d, MTLPixelFormatRGBA8Unorm, sizes[1], sizes[1],
                                                 MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    void *dstH = pm_retain(dstTex);
    void *c90H = pm_retain(c90Tex), *z90H = pm_retain(z90Tex), *other90H = pm_retain(other90Tex);
    void *rbColor = pm_buffer_create(d, outW * outH * 4);
    void *rbMask = pm_buffer_create(d, outW * outH);
    void *rbMotion = pm_buffer_create(d, outW * outH * 4);
    void *rbDepth = pm_buffer_create(d, outW * outH * 4);

    // ---- Suite 1: pm_temporal_mark_opaque in-pass alpha zeroing + state/scissor restoration + guard rails ----
    assert(pm_temporal_mark_opaque(d, c90H) == 0); // outside pass -> 0
    void *colors[1] = { c90H };
    int loads[1] = { 1 }; // clear
    int keepLoads[1] = { 0 }; // load
    float clears[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
    // No reactive scaler yet: the mark is refused (no wasted clear); the scaler's creation builds the mark pipeline.
    assert(pm_pass_begin(d, 1, colors, loads, clears, z90H, 1, 0.0, 90, 90, 0, 0, 90, 90, "Before scaler") == 1);
    assert(pm_temporal_mark_opaque(d, c90H) == 0);
    pm_pass_end(d);
    float params[38];
    init_motion_params(params, 0.85f);
    assert(pm_temporal_prepare(d, z90H, c90H, dstH, params, 2) == 1);
    assert(d->txReactiveEnabled == 1 && d->txReactive != NULL && d->txAlphaClearPipelines[1] != NULL);
    assert(pm_temporal_upscale(d, c90H, NULL, dstH, 0.0f, 0.0f, 1) == 1);
    submit_and_wait(d, seq);

    // Partial render area (left half): the mark stays inside it.
    pm_clear_texture(d, c90H, 0.1f, 0.2f, 0.3f, 1.0f, -1.0);
    assert(pm_pass_begin(d, 1, colors, keepLoads, clears, z90H, 0, 0.0, 90, 90, 0, 0, 45, 90, "Partial") == 1);
    assert(pm_temporal_mark_opaque(d, c90H) == 1);
    pm_pass_end(d);
    pm_copy_texture_to_buffer(d, c90H, 0, 0, 0, 0, 90, 90, rbColor, 0, 90 * 4);
    submit_and_wait(d, seq);
    const uint8_t *s0 = (const uint8_t *)pm_buffer_contents(rbColor);
    assert(s0[(45 * 90 + 20) * 4 + 3] == 0 && s0[(45 * 90 + 68) * 4 + 3] == 255);
    (void)pm_take_stat(d, 0); // encoders
    assert(pm_pass_begin(d, 1, colors, loads, clears, z90H, 1, 0.0, 90, 90, 0, 0, 90, 90, "Main") == 1);
    assert(pm_temporal_mark_opaque(d, other90H) == 0); // mismatched attachment -> 0

    // Draw opaque background (RGB=0.2, 0.4, 0.8, A=1.0), then narrow scissor & test state/pipeline/scissor restoration across mark_opaque.
    draw_rect_in_pass(d, opaquePipe, dssWrite, -1.0f, -1.0f, 1.0f, 1.0f, 0.2f, 0.4f, 0.8f, 1.0f, 0.2f, YES);
    pm_pass_set_scissor(d, 0, 0, 10, 10);
    assert(pm_temporal_mark_opaque(d, c90H) == 1);
    // Draw WITHOUT rebinding pipeline or scissor; if prevPipe + scissor(0,0,10,10) survived, only (0..10, 0..10) changes RGB (with alpha kept 0.0).
    draw_rect_in_pass(d, opaquePipe, dssWrite, -1.0f, -1.0f, 1.0f, 1.0f, 0.8f, 0.2f, 0.2f, 0.0f, 0.3f, NO);
    pm_pass_set_scissor(d, 0, 0, 90, 90);
    // Right half (x=[0..1] in NDC => pixels 45..90): draw translucent alpha=0.6 inside the same pass.
    draw_rect_in_pass(d, transPipe, dssNoWrite, 0.0f, -1.0f, 1.0f, 1.0f, 1.0f, 0.6f, 0.0f, 0.6f, 0.4f, YES);
    pm_pass_end(d);
    assert(pm_take_stat(d, 0) == 1); // same single encoder: no pass split
    pm_copy_texture_to_buffer(d, c90H, 0, 0, 0, 0, 90, 90, rbColor, 0, 90 * 4);
    submit_and_wait(d, seq);

    const uint8_t *s1 = (const uint8_t *)pm_buffer_contents(rbColor);
    size_t pLeft = (45 * 90 + 20) * 4;
    size_t pScissor = (5 * 90 + 5) * 4;
    size_t pRight = (45 * 90 + 68) * 4;
    assert(abs((int)s1[pLeft + 0] - 51) <= 2 && abs((int)s1[pLeft + 2] - 204) <= 2 && s1[pLeft + 3] == 0);
    assert(abs((int)s1[pScissor + 0] - 204) <= 2 && abs((int)s1[pScissor + 2] - 51) <= 2 && s1[pScissor + 3] == 0);
    assert(abs((int)s1[pRight + 3] - (int)lroundf(0.6f * 255.0f)) <= 2);

    // ---- Suite 2: pm_tx_motion_reactive values + unmarked frame zeroes txReactive ----
    assert(pm_temporal_prepare(d, z90H, c90H, dstH, params, 2 | 4) == 1);
    assert(d->txReactiveEnabled == 1 && d->txReactive != NULL);
    pm_copy_texture_to_buffer(d, d->txReactive, 0, 0, 0, 0, 90, 90, rbMask, 0, 90);
    submit_and_wait(d, seq);
    const uint8_t *m2 = (const uint8_t *)pm_buffer_contents(rbMask);
    uint8_t expectedRight = (uint8_t)lroundf(sqrtf(0.6f) * 0.85f * 255.0f);
    assert(m2[45 * 90 + 20] == 0);
    assert(abs((int)m2[45 * 90 + 68] - (int)expectedRight) <= 3);
    assert(pm_temporal_upscale(d, c90H, NULL, dstH, 0.0f, 0.0f, 1) == 1);
    submit_and_wait(d, seq);

    // Unmarked frame (world color alpha=1.0, bit 2 NOT set): txReactive must be all 0.
    pm_clear_texture(d, c90H, 0.3f, 0.5f, 0.7f, 1.0f, -1.0);
    assert(pm_temporal_prepare(d, z90H, c90H, dstH, params, 2) == 1);
    pm_copy_texture_to_buffer(d, d->txReactive, 0, 0, 0, 0, 90, 90, rbMask, 0, 90);
    assert(pm_temporal_upscale(d, c90H, NULL, dstH, 0.0f, 0.0f, 0) == 1);
    submit_and_wait(d, seq);
    const uint8_t *mUnmarked = (const uint8_t *)pm_buffer_contents(rbMask);
    for (int i = 0; i < 90 * 90; i++) assert(mUnmarked[i] == 0);

    // ---- Suite 3: Hand depth clears txReactive in both pm_tx_hand_reactive (cap/static) and pm_tx_hand_copy_reactive (dynamic sub-cap) ----
    id<MTLTexture> c109 = make_private_tex(d, MTLPixelFormatRGBA8Unorm, sizes[0], sizes[0], MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLTexture> z109 = make_private_tex(d, MTLPixelFormatDepth32Float, sizes[0], sizes[0], MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLTexture> h109 = make_private_tex(d, MTLPixelFormatDepth32Float_Stencil8, sizes[0], sizes[0], MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLTexture> c77 = make_private_tex(d, MTLPixelFormatRGBA8Unorm, sizes[2], sizes[2], MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLTexture> z77 = make_private_tex(d, MTLPixelFormatDepth32Float, sizes[2], sizes[2], MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLTexture> h77 = make_private_tex(d, MTLPixelFormatDepth32Float_Stencil8, sizes[2], sizes[2], MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    void *c109H = pm_retain(c109), *z109H = pm_retain(z109), *h109H = pm_retain(h109);
    void *c77H = pm_retain(c77), *z77H = pm_retain(z77), *h77H = pm_retain(h77);

    pm_upscale_reset(d);
    assert(pm_temporal_prewarm(d, dstH, dstH, 1.0f, 1) == 1);
    assert(d->txDynamic == 1 && d->txReactiveEnabled == 1 && d->txCapW == 109 && d->txCapH == 109);

    for (int mode = 0; mode < 2; mode++) {
        NSUInteger w = mode == 0 ? sizes[0] : sizes[2];
        void *wCH = mode == 0 ? c109H : c77H;
        void *wZH = mode == 0 ? z109H : z77H;
        id<MTLTexture> hTex = mode == 0 ? h109 : h77;
        void *hZH = mode == 0 ? h109H : h77H;
        pm_clear_texture(d, wCH, 0.1f, 0.85f, 0.2f, 1.0f, -1.0);
        pm_clear_texture(d, wZH, 0.0f, 0.0f, 0.0f, 0.0f, 0.1);
        fill_half_hand_depth(d, handDepthRps, handDepthDss, hTex);
        assert(pm_temporal_prepare(d, wZH, wCH, dstH, params, 1 | 2 | 4) == 1);
        assert(pm_temporal_upscale(d, wCH, hZH, dstH, 0.1f, -0.1f, mode == 0 ? 1 : 0) == 1);
        pm_copy_texture_to_buffer(d, d->txReactive, 0, 0, 0, 0, (int)w, (int)w, rbMask, 0, (int)w);
        pm_copy_texture_to_buffer(d, d->txDepth, 0, 0, 0, 0, (int)w, (int)w, rbDepth, 0, (int)(w * 4));
        pm_copy_texture_to_buffer(d, d->txMotion, 0, 0, 0, 0, (int)w, (int)w, rbMotion, 0, (int)(w * 4));
        pm_copy_texture_to_buffer(d, dstH, 0, 0, 0, 0, (int)outW, (int)outH, rbColor, 0, (int)(outW * 4));
        submit_and_wait(d, seq);

        const uint8_t *mHand = (const uint8_t *)pm_buffer_contents(rbMask);
        const float *zHand = (const float *)pm_buffer_contents(rbDepth);
        const uint16_t *mvHand = (const uint16_t *)pm_buffer_contents(rbMotion);
        size_t idxL = (w / 2) * w + (w / 4);
        size_t idxR = (w / 2) * w + (3 * w / 4);
        assert(mHand[idxL] == 0);
        assert(fabsf(zHand[idxL] - 0.5f) < 1e-4f);
        assert((mvHand[idxL * 2 + 0] & 0x7FFFu) == 0 && (mvHand[idxL * 2 + 1] & 0x7FFFu) == 0);
        uint8_t expR = (uint8_t)lroundf(0.85f * 255.0f);
        assert(abs((int)mHand[idxR] - (int)expR) <= 3);
        assert(fabsf(zHand[idxR] - 0.1f) < 1e-4f);
        const uint8_t *outPx = (const uint8_t *)pm_buffer_contents(rbColor);
        assert(outPx[((outH / 2) * outW + (outW / 2)) * 4 + 1] > 150);
    }

    // ---- Suite 4: End-to-end MetalFX Temporal anti-ghosting check (OFF vs ON) ----
    // High-contrast 1px checkerboard background (0.12 / 0.82) keeps the blended translucent strip (0.78 @ alpha=0.55)
    // inside the 3x3 neighborhood box so color clamping alone retains dark/stale history when reactive is OFF.
    double leadOff = 0.0, trailOff = 0.0, leadOn = 0.0, trailOn = 0.0;
    for (int reactiveOn = 0; reactiveOn <= 1; reactiveOn++) {
        pm_upscale_reset(d);
        init_motion_params(params, reactiveOn ? 0.90f : 0.0f);
        for (int f = 0; f < 10; f++) {
            float jx = halton_seq((f % 8) + 1, 2) - 0.5f;
            float jy = halton_seq((f % 8) + 1, 3) - 0.5f;
            assert(pm_pass_begin(d, 1, colors, loads, clears, z90H, 1, 0.0, 90, 90, 0, 0, 90, 90, "Main") == 1);
            draw_rect_in_pass(d, checkerPipe, dssWrite, -1.0f, -1.0f, 1.0f, 1.0f, 0.12f, 0.82f, 0.0f, 1.0f, 0.2f, YES);
            // Like the game: the first frame after a reset has no reactive scaler yet, so it is not marked (zero mask).
            int marked = reactiveOn ? pm_temporal_mark_opaque(d, c90H) : 0;
            assert(marked == (reactiveOn && f > 0));
            if (f >= 6 && f <= 8) {
                float x0 = (30.0f / 90.0f) * 2.0f - 1.0f, x1 = (40.0f / 90.0f) * 2.0f - 1.0f;
                draw_rect_in_pass(d, transPipe, dssNoWrite, x0, -1.0f, x1, 1.0f, 0.78f, 0.78f, 0.78f, 0.55f, 0.2f, YES);
            } else if (f == 9) {
                float x0 = (60.0f / 90.0f) * 2.0f - 1.0f, x1 = (70.0f / 90.0f) * 2.0f - 1.0f;
                draw_rect_in_pass(d, transPipe, dssNoWrite, x0, -1.0f, x1, 1.0f, 0.78f, 0.78f, 0.78f, 0.55f, 0.2f, YES);
            }
            pm_pass_end(d);
            int pFlags = reactiveOn ? (2 | (marked ? 4 : 0)) : 0;
            assert(pm_temporal_prepare(d, z90H, c90H, dstH, params, pFlags) == 1);
            assert(d->txReactiveEnabled == reactiveOn);
            assert(pm_temporal_upscale(d, c90H, NULL, dstH, jx, jy, f == 0 ? 1 : 0) == 1);
            if (f == 9) {
                pm_copy_texture_to_buffer(d, dstH, 0, 0, 0, 0, (int)outW, (int)outH, rbColor, 0, (int)(outW * 4));
            }
            submit_and_wait(d, seq);
        }
        const uint8_t *out9 = (const uint8_t *)pm_buffer_contents(rbColor);
        double lead = roi_luma(out9, outW, 88, 16, 97, 112);
        double trail = roi_luma(out9, outW, 45, 16, 54, 112);
        if (reactiveOn) {
            leadOn = lead;
            trailOn = trail;
        } else {
            leadOff = lead;
            trailOff = trail;
        }
    }
    assert(leadOn > leadOff + 0.05 && trailOn < trailOff);

    // ---- Suite 5: Dynamic 85->70->60->85 reactive reuse + border bleed + 1->0->1 toggle + OIT composite ----
    id<MTLTexture> c77b = make_private_tex(d, MTLPixelFormatRGBA8Unorm, sizes[2], sizes[2], MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLTexture> z77b = make_private_tex(d, MTLPixelFormatDepth32Float, sizes[2], sizes[2], MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    void *c77bH = pm_retain(c77b), *z77bH = pm_retain(z77b);

    pm_upscale_reset(d);
    (void)pm_take_stat(d, 12);
    assert(pm_temporal_prewarm(d, dstH, dstH, 1.0f, 1) == 1);
    assert(pm_take_stat(d, 12) == 1);
    init_motion_params(params, 0.85f);
    void *dynC[4] = { c109H, c90H, c77H, c109H };
    void *dynZ[4] = { z109H, z90H, z77H, z109H };
    NSUInteger dynW[4] = { sizes[0], sizes[1], sizes[2], sizes[0] };
    for (int f = 0; f < 4; f++) {
        pm_clear_texture(d, dynC[f], 0.2f, 0.6f, 0.3f, 0.4f, -1.0);
        pm_clear_texture(d, dynZ[f], 0.0f, 0.0f, 0.0f, 0.0f, 0.2);
        assert(pm_temporal_prepare(d, dynZ[f], dynC[f], dstH, params, 1 | 2 | 4) == 1);
        assert(pm_temporal_upscale(d, dynC[f], NULL, dstH, 0.0f, 0.0f, f == 0 ? 1 : 0) == 1);
        submit_and_wait(d, seq);
    }
    assert(pm_take_stat(d, 12) == 0); // zero scaler creations across dynamic scale steps with reactive enabled

    // Border bleed: MetalFX must not read txReactive texels outside the active 77x77 sub-region. Two runs differ only in
    // those texels (a 109x109 frame writes mask 0 or ~0.85 there from identical color/depth); the measured 77x77 frame
    // has identical color/depth and resets history, so the outputs must match.
    uint8_t *bleedOut[2] = { malloc(outW * outH * 4), malloc(outW * outH * 4) };
    void *rbMaskCap = pm_buffer_create(d, sizes[0] * sizes[0]);
    for (int run = 0; run < 2; run++) {
        pm_clear_texture(d, c109H, 1.0f, 0.0f, 1.0f, 1.0f, -1.0);
        pm_clear_texture(d, z109H, 0.0f, 0.0f, 0.0f, 0.0f, 0.0);
        init_motion_params(params, run ? 0.85f : 0.0f);
        assert(pm_temporal_prepare(d, z109H, c109H, dstH, params, 1 | 2 | 4) == 1);
        assert(pm_temporal_upscale(d, c109H, NULL, dstH, 0.0f, 0.0f, 1) == 1);
        submit_and_wait(d, seq);
        init_motion_params(params, 0.85f);
        pm_clear_texture(d, c77bH, 0.3f, 0.5f, 0.7f, 0.0f, -1.0);
        pm_clear_texture(d, z77bH, 0.0f, 0.0f, 0.0f, 0.0f, 0.0);
        assert(pm_temporal_prepare(d, z77bH, c77bH, dstH, params, 1 | 2 | 4) == 1);
        assert(pm_temporal_upscale(d, c77bH, NULL, dstH, 0.0f, 0.0f, 1) == 1);
        pm_copy_texture_to_buffer(d, d->txReactive, 0, 0, 0, 0, (int)sizes[0], (int)sizes[0], rbMaskCap, 0, (int)sizes[0]);
        pm_copy_texture_to_buffer(d, dstH, 0, 0, 0, 0, (int)outW, (int)outH, rbColor, 0, (int)(outW * 4));
        submit_and_wait(d, seq);
        const uint8_t *mCap = (const uint8_t *)pm_buffer_contents(rbMaskCap);
        uint8_t outsideMax = 0;
        for (NSUInteger y = 0; y < sizes[0]; y++) {
            for (NSUInteger x = 0; x < sizes[0]; x++) {
                uint8_t v = mCap[y * sizes[0] + x];
                if (x < dynW[2] && y < dynW[2]) assert(v == 0); // active region: alpha 0, no reactive
                else if (v > outsideMax) outsideMax = v;
            }
        }
        assert(run ? outsideMax >= 200 : outsideMax == 0); // the runs really differ outside the active region
        memcpy(bleedOut[run], pm_buffer_contents(rbColor), outW * outH * 4);
    }
    int maxBleed = 0;
    for (NSUInteger i = 0; i < outW * outH * 4; i++) {
        int diff = abs((int)bleedOut[0][i] - (int)bleedOut[1][i]);
        if (diff > maxBleed) maxBleed = diff;
    }
    assert(maxBleed <= 1);
    free(bleedOut[0]); free(bleedOut[1]);
    pm_release(rbMaskCap);
    assert(pm_take_stat(d, 12) == 0);

    // Reactive toggle 1 -> 0 -> 1 cleanly drops and recreates txReactive.
    pm_clear_texture(d, c77bH, 0.2f, 0.4f, 0.6f, 0.5f, -1.0);
    assert(pm_temporal_prepare(d, z77bH, c77bH, dstH, params, 1 | 2 | 4) == 1);
    assert(d->txReactiveEnabled == 1 && d->txReactive != NULL);
    assert(pm_temporal_upscale(d, c77bH, NULL, dstH, 0.0f, 0.0f, 0) == 1);
    submit_and_wait(d, seq);
    assert(pm_take_stat(d, 12) == 0);

    assert(pm_temporal_prepare(d, z77bH, c77bH, dstH, params, 1) == 1);
    assert(d->txReactiveEnabled == 0 && d->txReactive == NULL);
    assert(pm_temporal_upscale(d, c77bH, NULL, dstH, 0.0f, 0.0f, 1) == 1);
    submit_and_wait(d, seq);
    assert(pm_take_stat(d, 12) == 1);

    assert(pm_temporal_prepare(d, z77bH, c77bH, dstH, params, 1 | 2 | 4) == 1);
    assert(d->txReactiveEnabled == 1 && d->txReactive != NULL);
    assert(pm_temporal_upscale(d, c77bH, NULL, dstH, 0.0f, 0.0f, 1) == 1);
    submit_and_wait(d, seq);
    assert(pm_take_stat(d, 12) == 1);

    // OIT two-pass test: "Solid" + pm_temporal_mark_opaque -> end pass -> "OIT Composite" (Load + premultiplied blend coverage=0.5).
    assert(pm_pass_begin(d, 1, colors, loads, clears, z90H, 1, 0.0, 90, 90, 0, 0, 90, 90, "Solid") == 1);
    draw_rect_in_pass(d, opaquePipe, dssWrite, -1.0f, -1.0f, 1.0f, 1.0f, 0.2f, 0.3f, 0.4f, 1.0f, 0.2f, YES);
    assert(pm_temporal_mark_opaque(d, c90H) == 1);
    pm_pass_end(d);

    int oitLoads[1] = { 0 }; // load existing color/depth
    assert(pm_pass_begin(d, 1, colors, oitLoads, clears, z90H, 0, 0.0, 90, 90, 0, 0, 90, 90, "OIT Composite") == 1);
    draw_rect_in_pass(d, oitPipe, dssWrite, 0.0f, -1.0f, 1.0f, 1.0f, 0.1f * 0.5f, 0.9f * 0.5f, 0.2f * 0.5f, 0.5f, 0.35f, YES);
    pm_pass_end(d);
    assert(pm_temporal_prepare(d, z90H, c90H, dstH, params, 1 | 2 | 4) == 1);
    pm_copy_texture_to_buffer(d, d->txReactive, 0, 0, 0, 0, 90, 90, rbMask, 0, 90);
    assert(pm_temporal_upscale(d, c90H, NULL, dstH, 0.0f, 0.0f, 1) == 1);
    submit_and_wait(d, seq);
    const uint8_t *mOit = (const uint8_t *)pm_buffer_contents(rbMask);
    uint8_t expOit = (uint8_t)lroundf(sqrtf(0.5f) * 0.85f * 255.0f);
    assert(mOit[45 * 90 + 20] == 0);
    assert(abs((int)mOit[45 * 90 + 68] - (int)expOit) <= 3);

    pm_release(c77bH); pm_release(z77bH);
    pm_release(c109H); pm_release(z109H); pm_release(h109H);
    pm_release(c77H); pm_release(z77H); pm_release(h77H);
    pm_release(rbColor); pm_release(rbMask); pm_release(rbMotion); pm_release(rbDepth);
    pm_release(dstH); pm_release(c90H); pm_release(z90H); pm_release(other90H);
    pm_release(dssWrite); pm_release(dssNoWrite);
    printf("PASS temporal reactive mask (%s, anti-ghost lead: off=%.3f -> on=%.3f, trail: off=%.3f -> on=%.3f)\n",
           d->m4 ? "Metal 4" : "Metal 3", leadOff, leadOn, trailOff, trailOn);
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
            run_suites(d, &seq);
            pm_device_destroy(d);
        }
    }
    return 0;
}
