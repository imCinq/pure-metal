// Offscreen regression for the Shaders phase 0 pass segment (Metal 3 and Metal 4): a world pass is split with
// pm_pass_end -> pm_shaders_segment_probe (identity compute) -> pm_pass_begin(Load, Load), the state the Java layer replays
// (MetalRenderPass.segment) is sent again, and the second draw, which relies only on that replayed state, must give exactly the
// bytes the same two draws give inside one unsplit pass. The test includes puremetal.m, so it calls the real native entry points; only
// the replay is mirrored by hand here (it lives in Java), in the same order as MetalRenderPass.reopen.
// clang -fobjc-arc -O2 -fsanitize=address -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/test_shaders_segment.m -o /tmp/pm-shaders-segment
// MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog /tmp/pm-shaders-segment
#include "../src/main/native/puremetal.m"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

enum { W = 64, H = 64 };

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
    void *pipeline, *depthState;
    int viewport[4], scissor[4];
    void *vertexBuffer, *indexBuffer;
    uint64_t vertexOffset;
    float push[4];
    void *uniformBuffer, *texture, *sampler;
} State;

// The order of MetalRenderPass.reopen: pipeline, viewport, scissor, vertex buffer, index buffer, push constants.
static void set_state(PMDevice *d, const State *s, BOOL replayScissor) {
    pm_pass_set_pipeline(d, s->pipeline, s->depthState, 0, 0, 0.0f, 0.0f);
    pm_pass_set_viewport(d, s->viewport[0], s->viewport[1], s->viewport[2], s->viewport[3]);
    if (replayScissor) pm_pass_set_scissor(d, s->scissor[0], s->scissor[1], s->scissor[2], s->scissor[3]);
    pm_pass_set_vertex_buffer(d, 0, s->vertexBuffer, s->vertexOffset);
    pm_pass_set_index_buffer(d, s->indexBuffer, 0);
    pm_pass_set_bytes(d, s->push, sizeof(s->push), 15);
}

// What prepareDraw sends while bindingsDirty: every uniform buffer, texture and sampler.
static void bind_all(PMDevice *d, const State *s) {
    int kinds[3] = { 0, 1, 2 };
    int indices[3] = { 0, 0, 0 };
    void *objects[3] = { s->uniformBuffer, s->texture, s->sampler };
    uint64_t offsets[3] = { 0, 0, 0 };
    pm_pass_bind(d, 3, kinds, indices, objects, offsets);
}

typedef struct {
    uint8_t color[W * H * 4];
    float depth[W * H];
    uint16_t scratch[W * H];
    uint64_t encoders;
    int probeResult;
} Result;

// mode 0: no segment. 1: segment with full replay. 2: segment whose probe is skipped (the pass merges back). 3: control, the reopened
// pass clears the depth. 4: control, the scissor is not replayed.
static void run(PMDevice *d, uint64_t *seq, int mode, const State *st, void *colorH, void *depthH, void *otherH, Result *out,
                void *rbColor, void *rbDepth, void *rbScratch) {
    void *colors[1] = { colorH };
    int clearLoad[1] = { 1 }, keepLoad[1] = { 0 };
    float clears[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
    (void)pm_take_stat(d, 0);
    assert(pm_pass_begin(d, 1, colors, clearLoad, clears, depthH, 1, 0.0, W, H, 0, 0, W, H, "Solid") == 1);
    set_state(d, st, YES);
    bind_all(d, st);
    pm_pass_draw_indexed(d, 0, 3, 1, 0, 0, 0); // triangle A (vertices 0..2)
    out->probeResult = -1;
    if (mode != 0) {
        pm_pass_end(d);
        out->probeResult = pm_shaders_segment_probe(d, mode == 2 ? otherH : colorH, depthH);
        // mode 2 passes a color view of another size: the probe refuses before it encodes or ends anything.
        assert(out->probeResult == (mode == 2 ? 0 : 1));
        assert(pm_pass_begin(d, 1, colors, keepLoad, clears, depthH, mode == 3 ? 1 : 0, 0.0, W, H, 0, 0, W, H, "Solid") == 1);
        // The native caches are reset by the new (or merged) logical pass: nothing is assumed to be bound already.
        assert(d->bindings.pipeline == NULL && d->bindings.depth == NULL && d->stateSet == 0 && d->inlineValid == 0);
        assert(d->indexBuffer == NULL && d->bindings.vertexBufferSet == 0 && d->bindings.fragmentBufferSet == 0);
        assert(d->bindings.textureSet == 0 && d->bindings.samplerSet == 0);
        set_state(d, st, mode != 4);
        bind_all(d, st);
    }
    pm_pass_draw_indexed(d, 0, 3, 1, 0, 3, 0); // triangle B (vertices 3..5): everything else comes from the (replayed) state
    pm_pass_end(d);
    out->encoders = pm_take_stat(d, 0);
    pm_copy_texture_to_buffer(d, colorH, 0, 0, 0, 0, W, H, rbColor, 0, W * 4);
    pm_copy_texture_to_buffer(d, depthH, 0, 0, 0, 0, W, H, rbDepth, 0, W * 4);
    BOOL haveScratch = mode == 1 && d->shScratch;
    if (haveScratch) pm_copy_texture_to_buffer(d, d->shScratch, 0, 0, 0, 0, W, H, rbScratch, 0, W * 2);
    submit_and_wait(d, seq);
    memcpy(out->color, pm_buffer_contents(rbColor), sizeof(out->color));
    memcpy(out->depth, pm_buffer_contents(rbDepth), sizeof(out->depth));
    if (haveScratch) memcpy(out->scratch, pm_buffer_contents(rbScratch), sizeof(out->scratch));
}

static int differing(const uint8_t *a, const uint8_t *b, size_t n) {
    int count = 0;
    for (size_t i = 0; i < n; i++) count += a[i] != b[i];
    return count;
}

static void run_suite(PMDevice *d, uint64_t *seq) {
    NSString *src =
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "struct U { float4 xform; };\n"
         "struct VOut { float4 pos [[position]]; float2 uv; float shade; };\n"
         "vertex VOut tri_vs(uint vid [[vertex_id]], constant packed_float3 *verts [[buffer(16)]], constant U &u [[buffer(0)]]) {\n"
         "  float3 v = verts[vid];\n"
         "  VOut o; o.pos = float4(v.xy * u.xform.xy + u.xform.zw, v.z, 1.0); o.uv = v.xy * 0.5 + 0.5; o.shade = 0.3 + v.z * 0.8; return o;\n"
         "}\n"
         "fragment float4 tri_fs(VOut in [[stage_in]], constant float4 &push [[buffer(15)]],\n"
         "                       texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {\n"
         "  return float4(push.rgb * in.shade, 1.0) * tex.sample(s, in.uv);\n"
         "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = pm_new_library(d, src, nil, &err);
    assert(lib && !err);
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"tri_vs"];
    pd.fragmentFunction = [lib newFunctionWithName:@"tri_fs"];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    id<MTLRenderPipelineState> rps = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:pd error:&err];
    assert(rps && !err);
    void *dss = pm_depth_state_create(d, 1, 5, 1); // reverse Z: GreaterEqual, depth write on

    // Triangle A in front (z 0.7), triangle B behind it (z 0.4) and partly outside the scissor, both indexed by 0..2.
    float verts[6][3] = {
        { -0.9f, -0.9f, 0.7f }, { 0.6f, -0.9f, 0.7f }, { -0.9f, 0.6f, 0.7f },
        { -0.5f, -0.5f, 0.4f }, { 0.9f, -0.5f, 0.4f }, { -0.5f, 0.9f, 0.4f },
    };
    uint16_t indices[3] = { 0, 1, 2 };
    void *vb = pm_buffer_create(d, sizeof(verts) + 16);
    memcpy((char *)pm_buffer_contents(vb) + 16, verts, sizeof(verts));
    void *ib = pm_buffer_create(d, sizeof(indices));
    memcpy(pm_buffer_contents(ib), indices, sizeof(indices));
    float xform[4] = { 0.95f, 0.95f, 0.02f, -0.03f };
    void *ub = pm_buffer_create(d, sizeof(xform));
    memcpy(pm_buffer_contents(ub), xform, sizeof(xform));
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:2 height:2 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    id<MTLTexture> checker = [DEV_MTL(d) newTextureWithDescriptor:td];
    uint8_t texels[16] = { 255, 255, 255, 255, 160, 200, 255, 255, 255, 180, 120, 255, 200, 255, 140, 255 };
    [checker replaceRegion:MTLRegionMake2D(0, 0, 2, 2) mipmapLevel:0 withBytes:texels bytesPerRow:8];
    void *checkerH = pm_retain(checker);
    void *sampler = pm_sampler_create(d, 1, 1, 0, 0, 0, 1, 32.0f);

    State st = {
        .pipeline = (__bridge void *)rps, .depthState = dss, .viewport = { 2, 2, W - 4, H - 4 }, .scissor = { 0, 0, W, 40 },
        .vertexBuffer = vb, .indexBuffer = ib, .vertexOffset = 16, .push = { 0.9f, 0.7f, 0.5f, 0.0f },
        .uniformBuffer = ub, .texture = checkerH, .sampler = sampler,
    };

    const MTLTextureUsage targetUsage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    void *colorH = pm_retain(make_private_tex(d, MTLPixelFormatRGBA8Unorm, W, H, targetUsage));
    void *depthH = pm_retain(make_private_tex(d, MTLPixelFormatDepth32Float, W, H, targetUsage));
    void *otherH = pm_retain(make_private_tex(d, MTLPixelFormatRGBA8Unorm, W / 2, H / 2, targetUsage));
    void *rbColor = pm_buffer_create(d, W * H * 4), *rbDepth = pm_buffer_create(d, W * H * 4), *rbScratch = pm_buffer_create(d, W * H * 2);

    static Result base, seg, skipped, depthControl, scissorControl;
    // With the switch off nothing of the probe exists.
    run(d, seq, 0, &st, colorH, depthH, otherH, &base, rbColor, rbDepth, rbScratch);
    assert(d->shScratch == NULL && d->shProbePipeline == NULL && d->shLibrary == NULL);
    assert(base.encoders == 1);

    run(d, seq, 1, &st, colorH, depthH, otherH, &seg, rbColor, rbDepth, rbScratch);
    assert(seg.encoders == 3); // render, compute probe, render
    assert(differing(base.color, seg.color, sizeof(base.color)) == 0);
    assert(memcmp(base.depth, seg.depth, sizeof(base.depth)) == 0);
    assert(d->shScratch && d->shScratchW == W && d->shScratchH == H);
    // The probe never wrote the attachments (the images above are identical), and its scratch holds the depth the first half had
    // stored when it ran, which is triangle A alone (0.7 where A covers, 0 elsewhere; half precision), never more than the final depth.
    int covered = 0;
    for (int i = 0; i < W * H; i++) {
        uint16_t bits = seg.scratch[i];
        _Float16 half;
        memcpy(&half, &bits, sizeof(half));
        float value = (float)half;
        assert(value == 0.0f || fabsf(value - 0.7f) < 2e-3f);
        assert(value <= seg.depth[i] + 2e-3f);
        covered += value > 0.5f;
    }
    assert(covered > 100);

    run(d, seq, 2, &st, colorH, depthH, otherH, &skipped, rbColor, rbDepth, rbScratch);
    assert(skipped.encoders == 1); // a refused probe leaves the encoder open and the reopened pass merges back
    assert(differing(base.color, skipped.color, sizeof(base.color)) == 0);
    assert(memcmp(base.depth, skipped.depth, sizeof(base.depth)) == 0);

    // The test must be able to fail: dropping the depth or the scissor changes the picture.
    run(d, seq, 3, &st, colorH, depthH, otherH, &depthControl, rbColor, rbDepth, rbScratch);
    assert(differing(base.color, depthControl.color, sizeof(base.color)) > 0);
    run(d, seq, 4, &st, colorH, depthH, otherH, &scissorControl, rbColor, rbDepth, rbScratch);
    assert(differing(base.color, scissorControl.color, sizeof(base.color)) > 0);

    // A size change reallocates the scratch; the old one is released (deferred in Metal 4).
    void *colorB = pm_retain(make_private_tex(d, MTLPixelFormatRGBA8Unorm, W / 2, H / 2, targetUsage));
    void *depthB = pm_retain(make_private_tex(d, MTLPixelFormatDepth32Float, W / 2, H / 2, targetUsage));
    void *scratchBefore = d->shScratch;
    void *colorsB[1] = { colorB };
    int clearLoad[1] = { 1 };
    float clears[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
    assert(pm_pass_begin(d, 1, colorsB, clearLoad, clears, depthB, 1, 0.0, W / 2, H / 2, 0, 0, W / 2, H / 2, "Small") == 1);
    pm_pass_end(d);
    assert(pm_shaders_segment_probe(d, colorB, depthB) == 1);
    assert(d->shScratchW == W / 2 && d->shScratchH == H / 2 && d->shScratch != scratchBefore);
    submit_and_wait(d, seq);

    // A depth that cannot be read as a plain depth plane (no ShaderRead) is refused with nothing encoded.
    void *depthNoRead = pm_retain(make_private_tex(d, MTLPixelFormatDepth32Float, W / 2, H / 2, MTLTextureUsageRenderTarget));
    assert(pm_shaders_segment_probe(d, colorB, depthNoRead) == 0);
    pm_release(depthNoRead);

    pm_release(colorB); pm_release(depthB);
    pm_release(colorH); pm_release(depthH); pm_release(otherH);
    pm_release(rbColor); pm_release(rbDepth); pm_release(rbScratch);
    pm_release(vb); pm_release(ib); pm_release(ub); pm_release(checkerH); pm_release(sampler); pm_release(dss);
    printf("PASS shaders segment (%s): identical color and depth, probe wrote depth, controls differ (A/B diff bytes: depth control %d, scissor control %d)\n",
           d->m4 ? "Metal 4" : "Metal 3", differing(base.color, depthControl.color, sizeof(base.color)),
           differing(base.color, scissorControl.color, sizeof(base.color)));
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
