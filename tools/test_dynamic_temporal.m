// Offscreen regression for dynamic-resolution MetalFX temporal upscaling across scale steps (Metal 3 & Metal 4).
// clang -fobjc-arc -O2 -fsanitize=address -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/test_dynamic_temporal.m -o /tmp/pm-dynamic-temporal
// MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog /tmp/pm-dynamic-temporal
#define PM_TEST_FAIL_INJECT 1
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

static float halton_seq(int index, int base) {
    float f = 1.0f, r = 0.0f;
    while (index > 0) {
        f /= (float)base;
        r += f * (float)(index % base);
        index /= base;
    }
    return r;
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

static simd_float4x4 translate_local(simd_float4x4 m, float tx, float ty) {
    simd_float4x4 t = matrix_identity_float4x4;
    t.columns[3].x = tx;
    t.columns[3].y = ty;
    return simd_mul(t, m);
}

typedef struct {
    simd_float4x4 mvp;
    float camX;
    float pad[3];
} QuadUniforms;

static void draw_quad(PMDevice *d, id<MTLRenderPipelineState> rps, id<MTLDepthStencilState> dss,
                      id<MTLTexture> color, id<MTLTexture> depth, NSUInteger w, NSUInteger h,
                      simd_float4x4 proj, float jx, float jy, float camX, MTLClearColor clearCol) {
    simd_float4x4 jp = (jx == 0.0f && jy == 0.0f) ? proj : translate_local(proj, 2.0f * jx / (float)w, 2.0f * jy / (float)h);
    QuadUniforms u = { .mvp = jp, .camX = camX };
    id<MTLCommandBuffer> cb = current_cb(d);
    assert(cb);
    MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
    rp.colorAttachments[0].texture = color;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = clearCol;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.depthAttachment.texture = depth;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.clearDepth = 0.0;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> re = new_render_encoder(d, cb, rp, "dynamic temporal scene", -1);
    assert(re);
    [re setViewport:(MTLViewport){ 0.0, 0.0, (double)w, (double)h, 0.0, 1.0 }];
    [re setRenderPipelineState:rps];
    [re setDepthStencilState:dss];
    bind_bytes(d, re, PM_STAGE_VERTEX, &u, sizeof(u), 0);
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    PM_IF_M4(d) m4_ts_render_close(d, (id<MTL4RenderCommandEncoder>)re);
    [re endEncoding];
}

static id<MTLTexture> make_private_tex(PMDevice *d, MTLPixelFormat fmt, NSUInteger w, NSUInteger h, MTLTextureUsage usage) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = usage;
    return [DEV_MTL(d) newTextureWithDescriptor:td];
}

static double compare_rgba_roi(const uint8_t *a, const uint8_t *b, NSUInteger w, NSUInteger x0, NSUInteger y0, NSUInteger x1, NSUInteger y1) {
    double sq = 0.0;
    size_t n = 0;
    for (NSUInteger y = y0; y < y1; y++) {
        for (NSUInteger x = x0; x < x1; x++) {
            size_t idx = (y * w + x) * 4;
            for (int c = 0; c < 3; c++) {
                double diff = ((double)a[idx + c] - (double)b[idx + c]) / 255.0;
                sq += diff * diff;
                n++;
            }
        }
    }
    return sqrt(sq / (double)n);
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
    id<MTLRenderCommandEncoder> re = new_render_encoder(d, cb, rp, "hand depth half patch", -1);
    assert(re);
    [re setViewport:(MTLViewport){ 0.0, 0.0, (double)w, (double)h, 0.0, 1.0 }];
    [re setScissorRect:(MTLScissorRect){ 0, 0, w / 2, h }];
    [re setRenderPipelineState:depthRps];
    [re setDepthStencilState:depthDss];
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    PM_IF_M4(d) m4_ts_render_close(d, (id<MTL4RenderCommandEncoder>)re);
    [re endEncoding];
}

static void test_dynamic_steps(PMDevice *d, uint64_t *seq) {
    if (!pm_temporal_supported(d)) {
        printf("SKIP dynamic temporal test (MetalFX temporal unsupported here)\n");
        return;
    }
    // World-anchored striped quad at z = -2.0; camera translates by camX in world X.
    static NSString *const SCENE_SHADER =
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct U { float4x4 mvp; float camX; float pad0; float pad1; float pad2; };\n"
         "struct VOut { float4 pos [[position]]; float2 worldXY; };\n"
         "vertex VOut vs(uint vid [[vertex_id]], constant U &u [[buffer(0)]]) {\n"
         "  float2 pts[6] = { {-1.5,-1.5}, {1.5,-1.5}, {1.5,1.5}, {-1.5,-1.5}, {1.5,1.5}, {-1.5,1.5} };\n"
         "  float2 w = pts[vid];\n"
         "  float4 p = u.mvp * float4(w.x - u.camX, w.y, -2.0, 1.0);\n"
         "  p.y = -p.y;\n"
         "  VOut o; o.pos = p; o.worldXY = w; return o;\n"
         "}\n"
         "fragment float4 fs(VOut in [[stage_in]]) {\n"
         "  float sx = sin(in.worldXY.x * 14.0 * 3.14159265) * 0.4 + 0.5;\n"
         "  float sy = sin(in.worldXY.y * 14.0 * 3.14159265) * 0.4 + 0.5;\n"
         "  return float4(sx, sy, 0.45, 1.0);\n"
         "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = pm_new_library(d, SCENE_SHADER, nil, &err);
    assert(lib && !err);
    MTLRenderPipelineDescriptor *rpd = [MTLRenderPipelineDescriptor new];
    rpd.vertexFunction = [lib newFunctionWithName:@"vs"];
    rpd.fragmentFunction = [lib newFunctionWithName:@"fs"];
    rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    rpd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    id<MTLRenderPipelineState> rps = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:rpd error:&err];
    assert(rps && !err);
    MTLDepthStencilDescriptor *dsd = [MTLDepthStencilDescriptor new];
    dsd.depthCompareFunction = MTLCompareFunctionGreaterEqual;
    dsd.depthWriteEnabled = YES;
    id<MTLDepthStencilState> dss = [DEV_MTL(d) newDepthStencilStateWithDescriptor:dsd];
    assert(dss);
    static NSString *const HAND_DEPTH_SHADER =
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "vertex float4 hand_vs(uint vid [[vertex_id]]) {\n"
         "  float2 p[3] = { {-1.0, -1.0}, {3.0, -1.0}, {-1.0, 3.0} };\n"
         "  return float4(p[vid], 0.5, 1.0);\n"
         "}\n";
    id<MTLLibrary> handLib = pm_new_library(d, HAND_DEPTH_SHADER, nil, &err);
    assert(handLib && !err);
    MTLRenderPipelineDescriptor *hrpd = [MTLRenderPipelineDescriptor new];
    hrpd.vertexFunction = [handLib newFunctionWithName:@"hand_vs"];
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
    const NSUInteger sizes[3] = { 109, 90, 77 }; // ~85%, 70%, 60% of 128x128
    void *worldColors[3] = { NULL, NULL, NULL };
    void *worldDepths[3] = { NULL, NULL, NULL };
    for (int i = 0; i < 3; i++) {
        id<MTLTexture> c = make_private_tex(d, MTLPixelFormatRGBA8Unorm, sizes[i], sizes[i],
                                            MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        id<MTLTexture> z = make_private_tex(d, MTLPixelFormatDepth32Float, sizes[i], sizes[i],
                                            MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        worldColors[i] = pm_retain(c);
        worldDepths[i] = pm_retain(z);
    }

    id<MTLTexture> dstTex = make_private_tex(d, MTLPixelFormatRGBA8Unorm, outW, outH,
                                             MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> gtDepthTex = make_private_tex(d, MTLPixelFormatDepth32Float, outW, outH,
                                                 MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLTexture> gtColorTex = make_private_tex(d, MTLPixelFormatRGBA8Unorm, outW, outH,
                                                 MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    void *dstH = pm_retain(dstTex);
    void *gtDepthH = pm_retain(gtDepthTex);
    void *gtColorH = pm_retain(gtColorTex);
    void *rbOut = pm_buffer_create(d, outW * outH * 4);
    void *rbGt = pm_buffer_create(d, outW * outH * 4);

    // Prewarm at 100% full target (dstH) before any scaled frame arrives: builds pipelines + 85% dynamic scaler (non-reactive; reactive is in test_temporal_reactive.m).
    assert(pm_temporal_prewarm(d, dstH, dstH, 1.0f, 0) == 1);
    assert(d->txDynamic == 1 && d->txReactiveEnabled == 0 && d->txReactive == NULL && d->txCapW == 109 && d->txCapH == 109);
    assert(pm_take_stat(d, 12) == 1); // prewarm created the scaler before the first scaled frame
    void *pMotion = d->txMotionPipeline;
    void *pHand = d->txHandPipeline;
    void *pHandCopy = d->txHandCopyPipeline;
    void *pCopy = d->txCopyPipeline;
    assert(pMotion && pHand && pHandCopy && pCopy
           && d->txMotionReactivePipeline && d->txHandReactivePipeline && d->txHandCopyReactivePipeline);

    // Clear diag stats.
    (void)pm_take_stat(d, 13);

    simd_float4x4 proj = revz_perspective(1.2f, 1.0f, 0.05f, 100.0f);
    simd_float4x4 invProj = simd_inverse(proj);
    float params[38];
    memset(params, 0, sizeof(params));
    memcpy(&params[0], &invProj, sizeof(invProj));
    memcpy(&params[16], &proj, sizeof(proj));
    params[36] = 1.0f;
    params[37] = d->m4 ? 0.0f : 1.0f;

    // Schedule: 8 frames @ 109 (85%), 6 frames @ 90 (70%), 6 frames @ 77 (60%), 4 frames @ 109 (85%) with steady pan.
    const int schedule[24] = {
        0,0,0,0,0,0,0,0,
        1,1,1,1,1,1,
        2,2,2,2,2,2,
        0,0,0,0
    };
    float prevCamX = 0.0f;
    double step60Rmse = 0.0;
    for (int f = 0; f < 24; f++) {
        int s = schedule[f];
        NSUInteger w = sizes[s], h = sizes[s];
        float camX = (float)f * 0.015f;
        float jx = halton_seq((f % 16) + 1, 2) - 0.5f;
        float jy = halton_seq((f % 16) + 1, 3) - 0.5f;
        params[32] = f == 0 ? 0.0f : (camX - prevCamX);
        prevCamX = camX;

        draw_quad(d, rps, dss, PM_OBJ(id<MTLTexture>, worldColors[s]), PM_OBJ(id<MTLTexture>, worldDepths[s]),
                  w, h, proj, jx, jy, camX, MTLClearColorMake(0, 0, 0, 1));
        assert(pm_temporal_prepare(d, worldDepths[s], worldColors[s], dstH, params, 1) == 1);
        assert(d->txDynamic == 1);
        assert(pm_temporal_upscale(d, worldColors[s], NULL, dstH, jx, jy, f == 0 ? 1 : 0) == 1);
        if (f == 14) { // exact 70% -> 60% transition frame
            draw_quad(d, rps, dss, gtColorTex, gtDepthTex, outW, outH, proj, 0.0f, 0.0f, camX, MTLClearColorMake(0, 0, 0, 1));
            pm_copy_texture_to_buffer(d, dstH, 0, 0, 0, 0, (int)outW, (int)outH, rbOut, 0, (int)(outW * 4));
            pm_copy_texture_to_buffer(d, gtColorH, 0, 0, 0, 0, (int)outW, (int)outH, rbGt, 0, (int)(outW * 4));
        }
        submit_and_wait(d, seq);
        if (f == 14) {
            step60Rmse = compare_rgba_roi((const uint8_t *)pm_buffer_contents(rbOut),
                                         (const uint8_t *)pm_buffer_contents(rbGt),
                                         outW, 24, 24, 104, 104);
        }
    }

    uint64_t creations = pm_take_stat(d, 12);
    uint64_t resets = pm_take_stat(d, 13);
    assert(creations == 0); // zero creations across 100% -> 85% -> 70% -> 60% -> 85% thanks to prewarm
    assert(resets == 1);    // both Metal 3 and Metal 4 reset history once on the first scaled frame
    assert(d->txMotionPipeline == pMotion && d->txHandPipeline == pHand
           && d->txHandCopyPipeline == pHandCopy && d->txCopyPipeline == pCopy);

    // Above-85% scale steps (85 -> 86 -> 95%): succeeds cleanly without failure and restores clean state afterwards.
    const NSUInteger aboveSizes[2] = { 110, 122 }; // ~86% and ~95% of 128
    for (int i = 0; i < 2; i++) {
        id<MTLTexture> c = make_private_tex(d, MTLPixelFormatRGBA8Unorm, aboveSizes[i], aboveSizes[i],
                                            MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        id<MTLTexture> z = make_private_tex(d, MTLPixelFormatDepth32Float, aboveSizes[i], aboveSizes[i],
                                            MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        void *cH = pm_retain(c), *zH = pm_retain(z);
        draw_quad(d, rps, dss, c, z, aboveSizes[i], aboveSizes[i], proj, 0.0f, 0.0f, 0.0f, MTLClearColorMake(0, 0, 0, 1));
        assert(pm_temporal_prepare(d, zH, cH, dstH, params, 1) == 1);
        assert(pm_temporal_upscale(d, cH, NULL, dstH, 0.0f, 0.0f, 0) == 1);
        submit_and_wait(d, seq);
        pm_release(cH);
        pm_release(zH);
    }
    assert(pm_take_stat(d, 12) == 1); // 110 -> 122 built once at 128 cap
    // Reset like returning from >85% to 100%, then re-prewarm at 85% tight cap (109x109).
    pm_upscale_reset(d);
    assert(pm_temporal_prewarm(d, dstH, dstH, 1.0f, 0) == 1);
    assert(d->txCapW == 109 && d->txCapH == 109);
    assert(pm_take_stat(d, 12) == 1);

    // Border bleed check: overwrite [0..90, 0..90] of txColor (109x109 cap) with bright magenta, then switch to 77x77 black.
    id<MTLTexture> brightC = make_private_tex(d, MTLPixelFormatRGBA8Unorm, sizes[1], sizes[1], MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLTexture> brightZ = make_private_tex(d, MTLPixelFormatDepth32Float, sizes[1], sizes[1], MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLTexture> darkC = make_private_tex(d, MTLPixelFormatRGBA8Unorm, sizes[2], sizes[2], MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLTexture> darkZ = make_private_tex(d, MTLPixelFormatDepth32Float, sizes[2], sizes[2], MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    void *brightCH = pm_retain(brightC), *brightZH = pm_retain(brightZ);
    void *darkCH = pm_retain(darkC), *darkZH = pm_retain(darkZ);
    pm_clear_texture(d, brightCH, 1.0f, 0.0f, 1.0f, 1.0f, -1.0);
    pm_clear_texture(d, brightZH, 0.0f, 0.0f, 0.0f, 0.0f, 0.0);
    params[32] = 0.0f;
    assert(pm_temporal_prepare(d, brightZH, brightCH, dstH, params, 1) == 1);
    assert(pm_temporal_upscale(d, brightCH, NULL, dstH, 0.0f, 0.0f, 1) == 1);
    submit_and_wait(d, seq);
    pm_clear_texture(d, darkCH, 0.0f, 0.0f, 0.0f, 1.0f, -1.0);
    pm_clear_texture(d, darkZH, 0.0f, 0.0f, 0.0f, 0.0f, 0.0);
    assert(pm_temporal_prepare(d, darkZH, darkCH, dstH, params, 1) == 1);
    assert(pm_temporal_upscale(d, darkCH, NULL, dstH, 0.0f, 0.0f, 0) == 1);
    pm_copy_texture_to_buffer(d, dstH, 0, 0, 0, 0, (int)outW, (int)outH, rbOut, 0, (int)(outW * 4));
    submit_and_wait(d, seq);
    const uint8_t *edgePx = (const uint8_t *)pm_buffer_contents(rbOut);
    uint8_t maxEdge = 0;
    for (NSUInteger y = 0; y < outH; y++) {
        for (NSUInteger x = 0; x < outW; x++) {
            if (x < outW - 4 && y < outH - 4) continue;
            size_t idx = (y * outW + x) * 4;
            if (edgePx[idx + 0] > maxEdge) maxEdge = edgePx[idx + 0];
            if (edgePx[idx + 2] > maxEdge) maxEdge = edgePx[idx + 2];
        }
    }
    assert(maxEdge <= 1);
    assert(pm_take_stat(d, 12) == 0); // reused without recreation

    // Reset=1 baseline at 77x77 with the same frame-14 jitter for apples-to-apples transition comparison.
    float jx14 = halton_seq((14 % 16) + 1, 2) - 0.5f;
    float jy14 = halton_seq((14 % 16) + 1, 3) - 0.5f;
    draw_quad(d, rps, dss, PM_OBJ(id<MTLTexture>, worldColors[2]), PM_OBJ(id<MTLTexture>, worldDepths[2]),
              sizes[2], sizes[2], proj, jx14, jy14, 14.0f * 0.015f, MTLClearColorMake(0, 0, 0, 1));
    assert(pm_temporal_prepare(d, worldDepths[2], worldColors[2], dstH, params, 1) == 1);
    assert(pm_temporal_upscale(d, worldColors[2], NULL, dstH, jx14, jy14, 1) == 1);
    pm_copy_texture_to_buffer(d, dstH, 0, 0, 0, 0, (int)outW, (int)outH, rbOut, 0, (int)(outW * 4));
    submit_and_wait(d, seq);
    double reset60Rmse = compare_rgba_roi((const uint8_t *)pm_buffer_contents(rbOut),
                                          (const uint8_t *)pm_buffer_contents(rbGt),
                                          outW, 24, 24, 104, 104);
    assert(step60Rmse < 0.12 && step60Rmse <= reset60Rmse);

    // Test hand depth patch (Depth32Float_Stencil8): half-screen 0.5 patch vs unpatched 0.1 control in both fused (77x77) and cap-size (109x109).
    id<MTLTexture> handD32S8 = make_private_tex(d, MTLPixelFormatDepth32Float_Stencil8, sizes[2], sizes[2],
                                                MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    void *handH = pm_retain(handD32S8);
    pm_clear_texture(d, worldColors[2], 0.1f, 0.85f, 0.2f, 1.0f, -1.0);
    pm_clear_texture(d, worldDepths[2], 0.0f, 0.0f, 0.0f, 0.0f, 0.1);
    fill_half_hand_depth(d, handDepthRps, handDepthDss, handD32S8);
    assert(pm_temporal_prepare(d, worldDepths[2], worldColors[2], dstH, params, 1) == 1);
    assert(d->txCapW == 109 && d->txCapH == 109);
    assert(pm_temporal_upscale(d, worldColors[2], handH, dstH, 0.1f, -0.1f, 0) == 1);
    pm_copy_texture_to_buffer(d, dstH, 0, 0, 0, 0, (int)outW, (int)outH, rbOut, 0, (int)(outW * 4));
    pm_copy_texture_to_buffer(d, d->txDepth, 0, 0, 0, 0, (int)sizes[2], (int)sizes[2], rbGt, 0, (int)(sizes[2] * 4));
    submit_and_wait(d, seq);
    const uint8_t *handPx = (const uint8_t *)pm_buffer_contents(rbOut);
    size_t midIdx = ((outH / 2) * outW + (outW / 2)) * 4;
    assert(handPx[midIdx + 1] > 150);
    const float *handDepthPx = (const float *)pm_buffer_contents(rbGt);
    assert(fabsf(handDepthPx[(sizes[2] / 2) * sizes[2] + (sizes[2] / 4)] - 0.5f) < 1e-4f);
    assert(fabsf(handDepthPx[(sizes[2] / 2) * sizes[2] + (3 * sizes[2] / 4)] - 0.1f) < 1e-4f);

    id<MTLTexture> handCapD32S8 = make_private_tex(d, MTLPixelFormatDepth32Float_Stencil8, sizes[0], sizes[0],
                                                   MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    void *handCapH = pm_retain(handCapD32S8);
    pm_clear_texture(d, worldDepths[0], 0.0f, 0.0f, 0.0f, 0.0f, 0.1);
    fill_half_hand_depth(d, handDepthRps, handDepthDss, handCapD32S8);
    assert(pm_temporal_prepare(d, worldDepths[0], worldColors[0], dstH, params, 1) == 1);
    assert(pm_temporal_upscale(d, worldColors[0], handCapH, dstH, 0.1f, -0.1f, 0) == 1);
    pm_copy_texture_to_buffer(d, d->txDepth, 0, 0, 0, 0, (int)sizes[0], (int)sizes[0], rbGt, 0, (int)(sizes[0] * 4));
    submit_and_wait(d, seq);
    const float *capDepthPx = (const float *)pm_buffer_contents(rbGt);
    assert(fabsf(capDepthPx[(sizes[0] / 2) * sizes[0] + (sizes[0] / 4)] - 0.5f) < 1e-4f);
    assert(fabsf(capDepthPx[(sizes[0] / 2) * sizes[0] + (3 * sizes[0] / 4)] - 0.1f) < 1e-4f);
    pm_release(handCapH);

    // Odd target 1074x605 @ outScale=0.6 (Java 85% = 548x309 vs naive out*0.85 = 547x309): prewarm then run 70% -> 85% with 0 rebuilds.
    id<MTLTexture> oddDst = make_private_tex(d, MTLPixelFormatRGBA8Unorm, 1074, 605,
                                             MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> odd70C = make_private_tex(d, MTLPixelFormatRGBA8Unorm, 451, 254, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLTexture> odd70Z = make_private_tex(d, MTLPixelFormatDepth32Float, 451, 254, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLTexture> odd85C = make_private_tex(d, MTLPixelFormatRGBA8Unorm, 548, 309, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLTexture> odd85Z = make_private_tex(d, MTLPixelFormatDepth32Float, 548, 309, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    void *oddDstH = pm_retain(oddDst);
    void *odd70CH = pm_retain(odd70C), *odd70ZH = pm_retain(odd70Z);
    void *odd85CH = pm_retain(odd85C), *odd85ZH = pm_retain(odd85Z);
    params[36] = 0.6f;
    pm_upscale_reset(d);
    (void)pm_take_stat(d, 12);
    assert(pm_temporal_prewarm(d, oddDstH, oddDstH, 0.6f, 0) == 1);
    assert(d->txDynamic == 1 && d->txOutW == 644 && d->txOutH == 363 && d->txCapW == 548 && d->txCapH == 309);
    assert(pm_take_stat(d, 12) == 1);
    pm_clear_texture(d, odd70CH, 0.2f, 0.5f, 0.8f, 1.0f, -1.0);
    pm_clear_texture(d, odd70ZH, 0.0f, 0.0f, 0.0f, 0.0f, 0.2);
    assert(pm_temporal_prepare(d, odd70ZH, odd70CH, oddDstH, params, 1) == 1);
    assert(pm_temporal_upscale(d, odd70CH, NULL, oddDstH, 0.0f, 0.0f, 1) == 1);
    submit_and_wait(d, seq);
    pm_clear_texture(d, odd85CH, 0.2f, 0.5f, 0.8f, 1.0f, -1.0);
    pm_clear_texture(d, odd85ZH, 0.0f, 0.0f, 0.0f, 0.0f, 0.2);
    assert(pm_temporal_prepare(d, odd85ZH, odd85CH, oddDstH, params, 1) == 1);
    assert(pm_temporal_upscale(d, odd85CH, NULL, oddDstH, 0.0f, 0.0f, 0) == 1);
    assert(pm_take_stat(d, 12) == 0); // prewarmed 85% odd target handles 70% -> 85% with zero rebuilds
    pm_clear_texture(d, oddDstH, 0.0f, 0.0f, 0.0f, 1.0f, -1.0);
    submit_and_wait(d, seq);
    pm_release(oddDstH); pm_release(odd70CH); pm_release(odd70ZH); pm_release(odd85CH); pm_release(odd85ZH);

    // Format coverage: RGBA16Float (compute write) and RGBA8Unorm_sRGB (blit copy fallback with and without hand pass).
    params[36] = 1.0f;
    MTLPixelFormat extraFmts[2] = { MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA8Unorm_sRGB };
    for (int fi = 0; fi < 2; fi++) {
        MTLPixelFormat fmt = extraFmts[fi];
        id<MTLTexture> fDst = make_private_tex(d, fmt, outW, outH,
                                               MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
        id<MTLTexture> fSrcC = make_private_tex(d, fmt, sizes[2], sizes[2], MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        id<MTLTexture> fSrcZ = make_private_tex(d, MTLPixelFormatDepth32Float, sizes[2], sizes[2], MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        void *fDstH = pm_retain(fDst), *fSrcCH = pm_retain(fSrcC), *fSrcZH = pm_retain(fSrcZ);
        pm_clear_texture(d, fSrcCH, 0.3f, 0.6f, 0.4f, 1.0f, -1.0);
        pm_clear_texture(d, fSrcZH, 0.0f, 0.0f, 0.0f, 0.0f, 0.3);
        assert(pm_temporal_prepare(d, fSrcZH, fSrcCH, fDstH, params, 1) == 1);
        assert(d->txDynamic == 1);
        assert(d->txColorWrite == (fmt == MTLPixelFormatRGBA16Float ? 1 : 0));
        assert(pm_temporal_upscale(d, fSrcCH, NULL, fDstH, 0.0f, 0.0f, 1) == 1);
        submit_and_wait(d, seq);
        if (fmt == MTLPixelFormatRGBA8Unorm_sRGB) {
            pm_clear_texture(d, fSrcCH, 0.2f, 0.85f, 0.2f, 1.0f, -1.0);
            pm_clear_texture(d, fSrcZH, 0.0f, 0.0f, 0.0f, 0.0f, 0.3);
            fill_half_hand_depth(d, handDepthRps, handDepthDss, handD32S8);
            assert(pm_temporal_prepare(d, fSrcZH, fSrcCH, fDstH, params, 1) == 1);
            assert(pm_temporal_upscale(d, fSrcCH, handH, fDstH, 0.0f, 0.0f, 0) == 1);
            pm_copy_texture_to_buffer(d, fDstH, 0, 0, 0, 0, (int)outW, (int)outH, rbOut, 0, (int)(outW * 4));
            pm_copy_texture_to_buffer(d, d->txDepth, 0, 0, 0, 0, (int)sizes[2], (int)sizes[2], rbGt, 0, (int)(sizes[2] * 4));
            submit_and_wait(d, seq);
            const uint8_t *srgbPx = (const uint8_t *)pm_buffer_contents(rbOut);
            assert(srgbPx[midIdx + 1] > 150);
            const float *srgbDepthPx = (const float *)pm_buffer_contents(rbGt);
            assert(fabsf(srgbDepthPx[(sizes[2] / 2) * sizes[2] + (sizes[2] / 4)] - 0.5f) < 1e-4f);
            assert(fabsf(srgbDepthPx[(sizes[2] / 2) * sizes[2] + (3 * sizes[2] / 4)] - 0.3f) < 1e-4f);
        }
        pm_release(fDstH); pm_release(fSrcCH); pm_release(fSrcZH);
    }

    // Test indirect outScale = 0.5: prewarm builds both stretch pipelines, and subsequent dynamic steps do zero rebuilds.
    id<MTLTexture> bigDst = make_private_tex(d, MTLPixelFormatRGBA8Unorm, 256, 256,
                                             MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    void *bigDstH = pm_retain(bigDst);
    params[36] = 0.5f;
    pm_upscale_reset(d);
    assert(d->upscalePipeline == NULL && d->upscaleDepthPipeline == NULL);
    (void)pm_take_stat(d, 12);
    assert(pm_temporal_prewarm(d, bigDstH, bigDstH, 0.5f, 0) == 1);
    void *upPipe = d->upscalePipeline;
    void *upDepthPipe = d->upscaleDepthPipeline;
    assert(!d->txDirect && upPipe != NULL && upDepthPipe != NULL);
    assert(pm_take_stat(d, 12) == 1);
    draw_quad(d, rps, dss, PM_OBJ(id<MTLTexture>, worldColors[0]), PM_OBJ(id<MTLTexture>, worldDepths[0]),
              sizes[0], sizes[0], proj, 0.0f, 0.0f, 0.0f, MTLClearColorMake(0, 0, 0, 1));
    assert(pm_temporal_prepare(d, worldDepths[0], worldColors[0], bigDstH, params, 1) == 1);
    assert(d->txDynamic == 1 && !d->txDirect && d->txOutW == 128 && d->txOutH == 128 && d->txOut != NULL);
    assert(pm_temporal_upscale(d, worldColors[0], NULL, bigDstH, 0.0f, 0.0f, 1) == 1);
    draw_quad(d, rps, dss, PM_OBJ(id<MTLTexture>, worldColors[2]), PM_OBJ(id<MTLTexture>, worldDepths[2]),
              sizes[2], sizes[2], proj, 0.25f, 0.25f, 0.0f, MTLClearColorMake(0, 0, 0, 1));
    assert(pm_temporal_prepare(d, worldDepths[2], worldColors[2], bigDstH, params, 1) == 1);
    assert(pm_temporal_upscale(d, worldColors[2], NULL, bigDstH, 0.25f, 0.25f, 0) == 1);
    assert(pm_take_stat(d, 12) == 0); // prewarmed 256x256 @ 0.5 configuration reused without rebuilds
    assert(d->upscalePipeline == upPipe && d->upscaleDepthPipeline == upDepthPipe);
    pm_copy_texture_to_buffer(d, d->txOut, 0, 0, 0, 0, 128, 128, rbOut, 0, (int)(outW * 4));
    pm_clear_texture(d, bigDstH, 0.0f, 0.0f, 0.0f, 1.0f, -1.0); // consume/drop bgDst cleanly
    submit_and_wait(d, seq);
    const uint8_t *txOutPx = (const uint8_t *)pm_buffer_contents(rbOut);
    uint8_t maxTxOut = 0;
    for (size_t i = 0; i < 128 * 128 * 4; i += 4) {
        for (int c = 0; c < 3; c++) {
            if (txOutPx[i + c] > maxTxOut) maxTxOut = txOutPx[i + c];
        }
    }
    assert(maxTxOut > 40);

    // Manual static mode (dynamic=0): zero per-frame color copy allocation, cache hit on repeat, and clean 0 <-> 1 switching.
    params[36] = 1.0f;
    pm_upscale_reset(d);
    (void)pm_take_stat(d, 12);
    assert(pm_temporal_prepare(d, worldDepths[2], worldColors[2], dstH, params, 0) == 1);
    assert(d->txDynamic == 0 && d->txDynamicAttempted == 0 && d->txColor == NULL
           && d->txCapW == sizes[2] && d->txCapH == sizes[2]);
    assert(pm_temporal_upscale(d, worldColors[2], NULL, dstH, 0.0f, 0.0f, 1) == 1);
    submit_and_wait(d, seq);
    assert(pm_temporal_prepare(d, worldDepths[2], worldColors[2], dstH, params, 0) == 1);
    assert(pm_temporal_upscale(d, worldColors[2], NULL, dstH, 0.0f, 0.0f, 0) == 1);
    submit_and_wait(d, seq);
    assert(pm_take_stat(d, 12) == 1); // repeat static frame hit cache
    assert(pm_temporal_prepare(d, worldDepths[2], worldColors[2], dstH, params, 1) == 1);
    assert(d->txDynamic == 1 && d->txDynamicAttempted == 1 && d->txColor != NULL);
    assert(pm_temporal_upscale(d, worldColors[2], NULL, dstH, 0.0f, 0.0f, 1) == 1);
    submit_and_wait(d, seq);
    assert(pm_take_stat(d, 12) == 1); // upgrading 0 -> 1 builds dynamic scaler
    assert(pm_temporal_prepare(d, worldDepths[2], worldColors[2], dstH, params, 0) == 1);
    assert(d->txDynamic == 0 && d->txDynamicAttempted == 0 && d->txColor == NULL);
    assert(pm_temporal_upscale(d, worldColors[2], NULL, dstH, 0.0f, 0.0f, 1) == 1);
    submit_and_wait(d, seq);
    assert(pm_take_stat(d, 12) == 1); // downgrading 1 -> 0 drops copy texture

    // Transient bilinear fallback (keepTemporal=1) preserves warm dynamic scaler and forces history reset on next temporal frame.
    pm_upscale_reset(d);
    assert(pm_temporal_prewarm(d, dstH, dstH, 1.0f, 0) == 1);
    (void)pm_take_stat(d, 12);
    uint64_t genBefore = d->txScalerGen;
    void *scalerBefore = d->txScaler;
    assert(pm_upscale(d, worldColors[1], dstH, 0, 0.0f, 1) == 0);
    assert(d->txScaler == scalerBefore && d->txScalerGen == genBefore && d->txDynamic == 1 && d->txFresh == 1);
    pm_clear_texture(d, dstH, 0.0f, 0.0f, 0.0f, 1.0f, -1.0); // drop folded backdrop stretch
    submit_and_wait(d, seq);
    (void)pm_take_stat(d, 13);
    assert(pm_temporal_prepare(d, worldDepths[1], worldColors[1], dstH, params, 1) == 1);
    assert(pm_temporal_upscale(d, worldColors[1], NULL, dstH, 0.0f, 0.0f, 0) == 1);
    submit_and_wait(d, seq);
    assert(pm_take_stat(d, 12) == 0 && pm_take_stat(d, 13) == 1 && d->txFresh == 0);
    assert(pm_upscale(d, worldColors[1], dstH, 0, 0.0f, 0) == 0);
    assert(d->txScaler == NULL && d->txDynamic == 0);
    pm_clear_texture(d, dstH, 0.0f, 0.0f, 0.0f, 1.0f, -1.0);
    submit_and_wait(d, seq);

    // OOM caching: speculative prewarm OOM does not block retry, while non-speculative dynamic OOM suppresses 85/70/60 retries without blocking manual static.
    pm_upscale_reset(d);
    (void)pm_take_stat(d, 12);
    pm_test_fail_temporal_alloc = 1;
    assert(pm_temporal_prewarm(d, dstH, dstH, 1.0f, 0) == 0);
    assert(d->txAllocFailed == 0);
    pm_test_fail_temporal_alloc = 0;
    assert(pm_temporal_prepare(d, worldDepths[0], worldColors[0], dstH, params, 1) == 1);
    assert(pm_temporal_upscale(d, worldColors[0], NULL, dstH, 0.0f, 0.0f, 1) == 1);
    submit_and_wait(d, seq);
    pm_upscale_reset(d);
    pm_test_fail_temporal_alloc = 1;
    assert(pm_temporal_prepare(d, worldDepths[0], worldColors[0], dstH, params, 1) == 0);
    assert(d->txAllocFailed == 1 && d->txFailDynamic == 1 && d->txFailReactive == 0 && d->txFailCapW == 109 && d->txFailCapH == 109);
    pm_test_fail_temporal_alloc = 0;
    (void)pm_take_stat(d, 12);
    assert(pm_temporal_prepare(d, worldDepths[1], worldColors[1], dstH, params, 1) == 0);
    assert(pm_temporal_prepare(d, worldDepths[2], worldColors[2], dstH, params, 1) == 0);
    assert(pm_take_stat(d, 12) == 0); // cached dynamic OOM suppressed 70% and 60% retries
    assert(pm_temporal_prepare(d, worldDepths[2], worldColors[2], dstH, params, 0) == 1);
    assert(d->txAllocFailed == 0 && d->txDynamic == 0);
    assert(pm_temporal_upscale(d, worldColors[2], NULL, dstH, 0.0f, 0.0f, 1) == 1);
    submit_and_wait(d, seq);

    // Mask-only allocation failure: plain Temporal for that spec (not bilinear, no cached OOM), kept while reactive is requested.
    if (temporal_reactive_supported()) {
        pm_upscale_reset(d);
        (void)pm_take_stat(d, 12);
        pm_test_fail_temporal_reactive_alloc = 1;
        assert(pm_temporal_prepare(d, worldDepths[0], worldColors[0], dstH, params, 1 | 2) == 1);
        pm_test_fail_temporal_reactive_alloc = 0;
        assert(d->txScaler && d->txReactiveEnabled == 0 && d->txReactive == NULL && d->txReactiveAttempted == 1);
        assert(d->txAllocFailed == 0 && d->txDynamic == 1);
        assert(pm_temporal_upscale(d, worldColors[0], NULL, dstH, 0.0f, 0.0f, 1) == 1);
        submit_and_wait(d, seq);
        assert(pm_temporal_prepare(d, worldDepths[1], worldColors[1], dstH, params, 1 | 2) == 1);
        assert(d->txReactiveEnabled == 0 && pm_take_stat(d, 12) == 1); // one plain scaler built, then reused
        assert(pm_temporal_upscale(d, worldColors[1], NULL, dstH, 0.0f, 0.0f, 0) == 1);
        submit_and_wait(d, seq);
        assert(!pm_device_failed(d));
    } else {
        printf("SKIP mask-only allocation failure (reactive mask needs macOS 14.4)\n");
    }

    // 3 overlapping in-flight submits immediately followed by pm_upscale_reset before GPU wait (Metal 3/4 retention + ASan).
    params[36] = 1.0f;
    for (int f = 0; f < 3; f++) {
        int sIdx = f % 3;
        draw_quad(d, rps, dss, PM_OBJ(id<MTLTexture>, worldColors[sIdx]), PM_OBJ(id<MTLTexture>, worldDepths[sIdx]),
                  sizes[sIdx], sizes[sIdx], proj, 0.0f, 0.0f, 0.02f * f, MTLClearColorMake(0, 0, 0, 1));
        assert(pm_temporal_prepare(d, worldDepths[sIdx], worldColors[sIdx], dstH, params, 1) == 1);
        assert(pm_temporal_upscale(d, worldColors[sIdx], NULL, dstH, 0.0f, 0.0f, f == 0 ? 1 : 0) == 1);
        pm_submit(d, ++(*seq));
    }
    pm_upscale_reset(d);
    assert(d->txScaler == NULL && d->txColor == NULL && d->txDepth == NULL && d->txMotion == NULL);
    assert(pm_wait(d, *seq, 5000000000LL) && !pm_device_failed(d));

    pm_release(bigDstH);
    pm_release(handH);
    pm_release(darkCH); pm_release(darkZH);
    pm_release(brightCH); pm_release(brightZH);
    pm_release(rbOut); pm_release(rbGt);
    pm_release(gtColorH); pm_release(gtDepthH); pm_release(dstH);
    for (int i = 0; i < 3; i++) {
        pm_release(worldColors[i]);
        pm_release(worldDepths[i]);
    }
    printf("PASS dynamic temporal upscaling (%s, post-prewarm creations=%llu, resets=%llu, step60Rmse=%.4f <= reset=%.4f, maxEdge=%u, txOutMax=%u)\n",
           d->m4 ? "Metal 4" : "Metal 3", (unsigned long long)creations, (unsigned long long)resets,
           step60Rmse, reset60Rmse, (unsigned)maxEdge, (unsigned)maxTxOut);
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
            test_dynamic_steps(d, &seq);
            pm_device_destroy(d);
        }
    }
    return 0;
}
