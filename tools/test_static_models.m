// Run from the checkout root. Uses a generated shader and two synthetic quads.
// clang -fobjc-arc -O2 -Wall -Werror -mmacosx-version-min=14.0 -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/test_static_models.m -o /tmp/pm-models
// MTL_DEBUG_LAYER=1 MTL_SHADER_VALIDATION=1 /tmp/pm-models
#include "../src/main/native/puremetal.m"
#include <assert.h>

typedef struct {
    float xyz[3];
    unsigned char rgba[4];
    float uv[2];
    short overlay[2], light[2];
    signed char normal[4];
} Vertex;
_Static_assert(sizeof(Vertex) == PM_MODEL_STRIDE, "entity layout");

static void quad(Vertex *q, float x, int red, int overlay, int light) {
    for (int i = 0; i < 4; i++) {
        q[i] = (Vertex){{x + (i == 0 || i == 3 ? -.25f : .25f), i < 2 ? -1.f : 1.f, .5f},
                        {red, 0, 0, 255}, {1, 0}, {overlay, 0}, {0, light}, {0, 0, 127, 0}};
    }
}

static id<MTLRenderPipelineState> pipeline(PMDevice *d) {
    NSString *src =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
         "struct main0_in {float3 Position [[attribute(0)]]; float4 Color [[attribute(1)]];"
         "float2 UV0 [[attribute(2)]]; int2 UV1 [[attribute(3)]]; int2 UV2 [[attribute(4)]];"
         "float3 Normal [[attribute(5)]];};\n"
         "struct main0_out {float4 position [[position]]; float4 color;};\n"
         "vertex main0_out main0(main0_in in [[stage_in]]) {\n"
         "return {float4(in.Position,1),float4(in.Normal.z*in.Color.r,in.UV0.x,float(in.UV1.x)/255,float(in.UV2.y)/255)};}\n"
         "fragment float4 shade(main0_out in [[stage_in]]) {return in.color;}\n";
    MTLCompileOptions *opts = [MTLCompileOptions new];
    NSError *err = nil;
    id<MTLLibrary> lib = [DEV_MTL(d) newLibraryWithSource:src options:opts error:&err];
    if (!lib) NSLog(@"%@", err);
    assert(lib);
    pm_model_source(d, lib, src.UTF8String, opts);
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = pm_track_function([lib newFunctionWithName:@"main0"], lib, @"main0", nil, nil);
    p.fragmentFunction = [lib newFunctionWithName:@"shade"];
    p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    MTLVertexDescriptor *v = [MTLVertexDescriptor vertexDescriptor];
    MTLVertexFormat formats[] = {MTLVertexFormatFloat3, MTLVertexFormatUChar4Normalized, MTLVertexFormatFloat2,
                                 MTLVertexFormatShort2, MTLVertexFormatShort2, MTLVertexFormatChar4Normalized};
    NSUInteger offsets[] = {0, 12, 16, 24, 28, 32};
    for (int i = 0; i < 6; i++) {
        v.attributes[i].format = formats[i];
        v.attributes[i].bufferIndex = 16;
        v.attributes[i].offset = offsets[i];
    }
    v.layouts[16].stride = sizeof(Vertex);
    p.vertexDescriptor = v;
    p.label = @"unsupported";
    id<MTLRenderPipelineState> orig = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&err];
    if (!orig) NSLog(@"%@", err);
    assert(orig);
    pm_model_variant(d, orig, p);
    assert(!objc_getAssociatedObject(orig, &kModelPipeline));
    p.label = @"minecraft:pipeline/entity_cutout_cull";
    pm_model_variant(d, orig, p);
    assert(objc_getAssociatedObject(orig, &kModelPipeline));
    return orig;
}

static id<MTLTexture> target(PMDevice *d, MTLPixelFormat fmt) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:64 height:8 mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = MTLTextureUsageRenderTarget;
    return [DEV_MTL(d) newTextureWithDescriptor:desc];
}

int main(void) {
    @autoreleasepool {
        PMDevice *d = pm_device_create(1, 0);
        if (!d) return 77;
        NSString *text = [NSString stringWithContentsOfFile:@"src/main/resources/assets/puremetal/shaders/static_models.metal"
                                                 encoding:NSUTF8StringEncoding error:NULL];
        assert(text && pm_models_init(d, text.UTF8String, 0) && !pm_models_init(d, text.UTF8String, 0));
        PMModels *s = PM_OBJ(PMModels *, d->models);
        void *ps = pm_retain(pipeline(d));
        void *color = pm_retain(target(d, MTLPixelFormatRGBA8Unorm));
        void *depth = pm_retain(target(d, MTLPixelFormatDepth32Float));
        void *readback = pm_buffer_create(d, 256 * 8);
        void *vb = pm_buffer_create(d, sizeof(Vertex) * 10);
        Vertex *original = (Vertex *)pm_buffer_contents(vb);
        quad(original + 2, -.75f, 1, 10, 11);
        quad(original + 6, .75f, 4, 40, 41);
        uint16_t pattern[] = {0,1,2,2,3,0,4,5,6,6,7,4};
        void *ib = pm_buffer_create(d, sizeof(pattern));
        memcpy(pm_buffer_contents(ib), pattern, sizeof(pattern));
        Vertex baked[8];
        quad(baked, 0, 2, 0, 0);
        quad(baked + 4, 0, 3, 0, 0);
        assert(pm_model_store(d, baked, 3) < 0 && pm_model_store(d, baked, 132) < 0);
        assert(pm_model_store(d, baked, 4) == 0 && pm_model_store(d, baked + 4, 4) == PM_MODEL_VERTICES);
        PMModelRecord records[] = {{{-.25f,0,0}, 0, 21 << 16, 20, 4, 4},
                                   {{.25f,0,0}, PM_MODEL_VERTICES, 31 << 16, 30, 4, 4}};
        const int load = 1;
        const float clear[4] = {0};
        for (int step = 0; step < 5; step++) {
            assert(pm_pass_begin(d, 1, &color, &load, clear, depth, 1, 1.0, 64, 8, 0, 0, 64, 8, "instances"));
            pm_pass_set_pipeline(d, ps, NULL, 0, 0, 0, 0);
            pm_pass_set_index_buffer(d, ib, 0);
            pm_pass_set_vertex_buffer(d, 0, vb, sizeof(Vertex));
            assert(pm_model_ready(d));
            assert(pm_model_render(d, records, 2, 18, 1) < 0 && pm_model_render(d, records, 2, 12, 2) < 0);
            records[1].first++;
            assert(pm_model_render(d, records, 2, 12, 1) < 0);
            records[1].first--;
            records[1].drawVertex = 0;
            assert(pm_model_render(d, records, 2, 12, 1) < 0);
            records[1].drawVertex = 4;
            if (step == 2) records[0].overlay = 25;
            s->cpu = step == 3;
            int64_t result = pm_model_render(d, records, 2, 12, 1);
            assert(result >= 0);
            if (step == 3) assert((result >> 62) == 1);
            else {
                assert((result >> 32) == 1);
                if (step == 0 || step == 2) assert((uint32_t)result == sizeof(records));
            }
            if (step == 4) {
                // With no submission yet, all pages remain busy. Draw 25 must use CPU expansion.
                for (int n = 1; n < 25; n++) result = pm_model_render(d, records, 2, 12, 1);
                assert(s->pages.count == 24 && (result >> 62) == 1);
            }
            pm_pass_end(d);
            if (step == 1) {
                // Switch generations before submission. Old pixels must still use the old buffer.
                assert(pm_model_reset(d) && !s->slots);
                Vertex other[4];
                quad(other, 0, 123, 0, 0);
                assert(pm_model_store(d, other, 4) == 0);
                assert(pm_model_reset(d));
                assert(pm_model_store(d, baked, 4) == 0);
                assert(pm_model_store(d, baked + 4, 4) == PM_MODEL_VERTICES);
            }
            pm_copy_texture_to_buffer(d, color, 0, 0, 0, 0, 64, 8, readback, 0, 256);
            pm_submit(d, step + 1);
            assert(pm_wait(d, step + 1, 5000000000LL) && !pm_device_failed(d));
            const unsigned char *pixels = pm_buffer_contents(readback);
            for (int i = 0; i < 64 * 8; i++) {
                int stripe = i % 64 / 16 + 1;
                int ov = stripe == 2 ? records[0].overlay : stripe * 10;
                assert(pixels[4*i] == stripe && pixels[4*i+1] == 255);
                assert(pixels[4*i+2] == ov && pixels[4*i+3] == stripe * 10 + 1);
            }
        }
        pm_release(ps); pm_release(color); pm_release(depth);
        pm_release(readback); pm_release(vb); pm_release(ib);
        pm_device_destroy(d);
        puts("PASS instance and fallback pixels, anchor offsets, light, overlay, reload isolation, range checks and page saturation");
    }
    return 0;
}
