// Offscreen regression for MetalFX Temporal 1:1 Native Anti-Aliasing (static, dynamic 100%<->60%, and fallback isolation; Metal 3 & Metal 4).
// clang -fobjc-arc -O2 -fsanitize=address -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/test_native_aa.m -o /tmp/pm-native-aa
// MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog /tmp/pm-native-aa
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

typedef struct {
    float jitterNdcX, jitterNdcY, pad0, pad1;
} AaUniforms;

static void draw_angled_quad(
    PMDevice *d, id<MTLRenderPipelineState> rps, id<MTLDepthStencilState> dss,
    id<MTLTexture> color, id<MTLTexture> depth, NSUInteger w, NSUInteger h,
    float jx, float jy
) {
    AaUniforms u = { 2.0f * jx / (float)w, 2.0f * jy / (float)h, 0.0f, 0.0f };
    id<MTLCommandBuffer> cb = current_cb(d);
    assert(cb);
    MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
    rp.colorAttachments[0].texture = color;
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(0.05, 0.05, 0.05, 1.0);
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.depthAttachment.texture = depth;
    rp.depthAttachment.loadAction = MTLLoadActionClear;
    rp.depthAttachment.clearDepth = 0.0;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> re = new_render_encoder(d, cb, rp, "native aa scene", -1);
    assert(re);
    [re setViewport:(MTLViewport){ 0.0, 0.0, (double)w, (double)h, 0.0, 1.0 }];
    [re setRenderPipelineState:rps];
    [re setDepthStencilState:dss];
    bind_bytes(d, re, PM_STAGE_VERTEX, &u, sizeof(u), 0);
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:6];
    PM_IF_M4(d) m4_ts_render_close(d, (id<MTL4RenderCommandEncoder>)re);
    [re endEncoding];
}

static size_t count_intermediate_pixels(const uint8_t *rgba, NSUInteger w, NSUInteger h) {
    size_t n = 0;
    for (NSUInteger i = 0; i < w * h; i++) {
        uint8_t r = rgba[i * 4];
        if (r > 30 && r < 225) n++;
    }
    return n;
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

static void test_native_aa(PMDevice *d, uint64_t *seq) {
    if (!pm_temporal_supported(d)) {
        printf("SKIP native AA tests (%s, MetalFX temporal unsupported)\n", d->m4 ? "Metal 4" : "Metal 3");
        return;
    }
    if (!pm_temporal_native_aa_supported(d)) {
        printf("SKIP native AA tests (%s, 1:1 temporal unsupported)\n", d->m4 ? "Metal 4" : "Metal 3");
        return;
    }

    static NSString *const SHADER =
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct U { float2 j; float2 pad; };\n"
         "struct VOut { float4 pos [[position]]; };\n"
         "vertex VOut vs(uint vid [[vertex_id]], constant U &u [[buffer(0)]]) {\n"
         "  float2 pts[6] = {\n"
         "    {-0.65, -0.45}, {0.55, -0.60}, {0.65, 0.45},\n"
         "    {-0.65, -0.45}, {0.65, 0.45}, {-0.55, 0.60}\n"
         "  };\n"
         "  float2 p = pts[vid] + u.j;\n"
         "  VOut o; o.pos = float4(p.x, -p.y, 0.4, 1.0); return o;\n"
         "}\n"
         "fragment float4 fs() {\n"
         "  return float4(0.95, 0.95, 0.95, 1.0);\n"
         "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = pm_new_library(d, SHADER, nil, &err);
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
    void *pmDss = pm_depth_state_create(d, 1, 5, 1);
    assert(dss && pmDss);

    const NSUInteger outSize = 128;
    const NSUInteger sizes[4] = { 128, 109, 90, 77 }; // 100%, 85%, 70%, 60%
    id<MTLTexture> colors[4], depths[4];
    void *colorH[4], *depthH[4];
    MTLTextureUsage worldUsage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    for (int i = 0; i < 4; i++) {
        colors[i] = make_private_tex(d, MTLPixelFormatRGBA8Unorm, sizes[i], sizes[i], worldUsage);
        depths[i] = make_private_tex(d, MTLPixelFormatDepth32Float, sizes[i], sizes[i], worldUsage);
        colorH[i] = pm_retain(colors[i]);
        depthH[i] = pm_retain(depths[i]);
    }
    id<MTLTexture> dst = make_private_tex(d, MTLPixelFormatRGBA8Unorm, outSize, outSize,
                                          worldUsage | MTLTextureUsageShaderWrite);
    void *dstH = pm_retain(dst);
    void *rbSingle = pm_buffer_create(d, outSize * outSize * 4);
    void *rbAa = pm_buffer_create(d, outSize * outSize * 4);
    void *rbAaReact = pm_buffer_create(d, outSize * outSize * 4);

    // Unjittered baseline (1 frame, aliased stair-steps -> 0 intermediate edge pixels).
    draw_angled_quad(d, rps, dss, colors[0], depths[0], outSize, outSize, 0.0f, 0.0f);
    pm_copy_texture_to_buffer(d, colorH[0], 0, 0, 0, 0, (int)outSize, (int)outSize, rbSingle, 0, (int)(outSize * 4));
    submit_and_wait(d, seq);
    size_t singleEdge = count_intermediate_pixels((const uint8_t *)pm_buffer_contents(rbSingle), outSize, outSize);
    assert(singleEdge == 0);

    // Suite 1: Static 1:1 Native AA (128x128 -> 128x128, allowDynamic = 0).
    pm_upscale_reset(d);
    float params[38];
    init_motion_params(params, 0.0f);
    for (int f = 0; f < 16; f++) {
        float jx = halton_seq((f % 8) + 1, 2) - 0.5f;
        float jy = halton_seq((f % 8) + 1, 3) - 0.5f;
        draw_angled_quad(d, rps, dss, colors[0], depths[0], outSize, outSize, jx, jy);
        assert(pm_temporal_prepare(d, depthH[0], colorH[0], dstH, params, 0) == 1);
        assert(d->txDynamic == 0 && d->txDirect == 1 && d->txInW == outSize && d->txOutW == outSize && d->txOut == NULL);
        assert(pm_temporal_upscale(d, colorH[0], NULL, dstH, jx, jy, f == 0 ? 1 : 0) == 1);
        if (f == 15) {
            pm_copy_texture_to_buffer(d, dstH, 0, 0, 0, 0, (int)outSize, (int)outSize, rbAa, 0, (int)(outSize * 4));
        }
        submit_and_wait(d, seq);
    }
    size_t aaEdge = count_intermediate_pixels((const uint8_t *)pm_buffer_contents(rbAa), outSize, outSize);
    assert(aaEdge > singleEdge + 30);

    // Also verify 1:1 with reactive mask when available (macOS 14.4+): zero opaque edge softening loss.
    if (temporal_reactive_supported()) {
        pm_upscale_reset(d);
        init_motion_params(params, 0.85f);
        for (int f = 0; f < 16; f++) {
            float jx = halton_seq((f % 8) + 1, 2) - 0.5f;
            float jy = halton_seq((f % 8) + 1, 3) - 0.5f;
            // Draw into world target via pass API so pm_temporal_mark_opaque clears alpha = 0 (opaque scene).
            assert(pm_pass_begin(d, 1, &colorH[0], (int[]){ 1 }, (float[]){ 0.05f, 0.05f, 0.05f, 1.0f },
                                 depthH[0], 1, 0.0, (int)outSize, (int)outSize, 0, 0, (int)outSize, (int)outSize, "aa react") == 1);
            pm_pass_set_viewport(d, 0, 0, (int)outSize, (int)outSize);
            pm_pass_set_pipeline(d, (__bridge void *)rps, pmDss, 0, 0, 0.0f, 0.0f);
            AaUniforms u = { 2.0f * jx / (float)outSize, 2.0f * jy / (float)outSize, 0.0f, 0.0f };
            pm_pass_set_bytes(d, &u, sizeof(u), 0);
            pm_pass_draw(d, 0, 6, 1, 0, 0);
            // Frame 0 skips mark (scaler created during first prepare); frames 1..15 mark opaque in-pass.
            int marked = pm_temporal_mark_opaque(d, colorH[0]);
            if (f > 0) assert(marked == 1);
            pm_pass_end(d);

            int pFlags = marked ? (2 | 4) : 2;
            assert(pm_temporal_prepare(d, depthH[0], colorH[0], dstH, params, pFlags) == 1);
            assert(d->txReactiveEnabled == 1 && d->txReactive != NULL);
            assert(pm_temporal_upscale(d, colorH[0], NULL, dstH, jx, jy, f == 0 ? 1 : 0) == 1);
            if (f == 15) {
                pm_copy_texture_to_buffer(d, dstH, 0, 0, 0, 0, (int)outSize, (int)outSize, rbAaReact, 0, (int)(outSize * 4));
            }
            submit_and_wait(d, seq);
        }
        size_t aaReactEdge = count_intermediate_pixels((const uint8_t *)pm_buffer_contents(rbAaReact), outSize, outSize);
        assert(aaReactEdge > singleEdge + 30);
    }

    // Suite 2: Dynamic 100% <-> 85% <-> 70% <-> 60% <-> 100% with 0 creations/resets after frame 0.
    pm_upscale_reset(d);
    init_motion_params(params, 0.0f);
    (void)pm_take_stat(d, 12);
    (void)pm_take_stat(d, 13);
    const int dynSched[10] = { 0, 0, 1, 1, 2, 2, 3, 3, 0, 0 }; // 100, 100, 85, 85, 70, 70, 60, 60, 100, 100
    for (int f = 0; f < 10; f++) {
        int idx = dynSched[f];
        NSUInteger sz = sizes[idx];
        float jx = halton_seq((f % 8) + 1, 2) - 0.5f;
        float jy = halton_seq((f % 8) + 1, 3) - 0.5f;
        draw_angled_quad(d, rps, dss, colors[idx], depths[idx], sz, sz, jx, jy);
        int pFlags = 1 | (temporal_reactive_supported() ? 2 : 0);
        assert(pm_temporal_prepare(d, depthH[idx], colorH[idx], dstH, params, pFlags) == 1);
        if (f == 0) {
            assert(d->txDynamic == 1 && d->txCapW == outSize && d->txCapH == outSize);
            assert(d->txOutW == outSize && d->txOutH == outSize && d->txMinScale <= 1.0001f);
            assert(pm_take_stat(d, 12) == 1);
        }
        assert(pm_temporal_upscale(d, colorH[idx], NULL, dstH, jx, jy, f == 0 ? 1 : 0) == 1);
        if (f == 0) (void)pm_take_stat(d, 13); // ignore initial reset flag on frame 0
        submit_and_wait(d, seq);
    }
    assert(pm_take_stat(d, 12) == 0);
    assert(pm_take_stat(d, 13) == 0);

    // Suite 3: 1:1 unsupported isolation (txNativeAaUnsupported leaves <100% Temporal completely intact).
    pm_upscale_reset(d);
    assert(pm_temporal_prewarm(d, dstH, dstH, 1.0f, 0) == 1);
    uint64_t warmGen = d->txScalerGen;
    d->txNativeAaUnsupported = 1;
    assert(pm_temporal_native_aa_supported(d) == 0);
    assert(pm_temporal_supported(d) == 1);
    draw_angled_quad(d, rps, dss, colors[0], depths[0], outSize, outSize, 0.0f, 0.0f);
    assert(pm_temporal_prepare(d, depthH[0], colorH[0], dstH, params, 1) == 0);
    assert(d->txScalerGen == warmGen && d->txUnsupported == 0); // 85% scaler was not destroyed
    draw_angled_quad(d, rps, dss, colors[1], depths[1], sizes[1], sizes[1], 0.0f, 0.0f);
    assert(pm_temporal_prepare(d, depthH[1], colorH[1], dstH, params, 1) == 1);
    assert(pm_temporal_upscale(d, colorH[1], NULL, dstH, 0.0f, 0.0f, 0) == 1);
    submit_and_wait(d, seq);
    pm_upscale_reset(d);
    assert(pm_temporal_prepare(d, depthH[0], colorH[0], dstH, params, 0) == 0);
    assert(d->txUnsupported == 0);
    draw_angled_quad(d, rps, dss, colors[2], depths[2], sizes[2], sizes[2], 0.0f, 0.0f);
    assert(pm_temporal_prepare(d, depthH[2], colorH[2], dstH, params, 0) == 1);
    assert(pm_temporal_upscale(d, colorH[2], NULL, dstH, 0.0f, 0.0f, 1) == 1);
    submit_and_wait(d, seq);
    d->txNativeAaUnsupported = 0;
    assert(pm_temporal_native_aa_supported(d) == 1);

    // Suite 4: Downscale rejection returns 0 without setting txUnsupported.
    id<MTLTexture> bigSrc = make_private_tex(d, MTLPixelFormatRGBA8Unorm, 160, 160, worldUsage);
    id<MTLTexture> bigDepth = make_private_tex(d, MTLPixelFormatDepth32Float, 160, 160, worldUsage);
    void *bigSrcH = pm_retain(bigSrc);
    void *bigDepthH = pm_retain(bigDepth);
    draw_angled_quad(d, rps, dss, bigSrc, bigDepth, 160, 160, 0.0f, 0.0f);
    assert(pm_temporal_prepare(d, bigDepthH, bigSrcH, dstH, params, 1) == 0);
    assert(d->txUnsupported == 0);
    submit_and_wait(d, seq);

    pm_release(bigDepthH);
    pm_release(bigSrcH);
    for (int i = 0; i < 4; i++) {
        pm_release(colorH[i]);
        pm_release(depthH[i]);
    }
    pm_release(dstH);
    pm_release(pmDss);
    pm_release(rbSingle);
    pm_release(rbAa);
    pm_release(rbAaReact);
    printf("PASS native AA (%s, singleEdge=%zu -> aaEdge=%zu)\n",
           d->m4 ? "Metal 4" : "Metal 3", singleEdge, aaEdge);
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
            test_native_aa(d, &seq);
            pm_device_destroy(d);
        }
    }
    return 0;
}
