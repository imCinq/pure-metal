// Small textures share array textures on drivers with a fixed number of GPU allocations (texture_pack_slice).
// clang -fobjc-arc -O1 -Wall -Werror -arch arm64 -mmacosx-version-min=14.0 -framework Metal -framework MetalFX
//   -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/test_texture_packing.m -o /tmp/pm-pack && /tmp/pm-pack
#include "../src/main/native/puremetal.m"
#include <assert.h>
#include "test_submit.h"

#define COUNT 17500 // sprites of a large modpack, all alive at once while Minecraft fills its atlases
#define RGBA8 6     // MetalConst.FORMAT_NAMES
#define SAMPLED 5   // copy dst, sampled

static uint32_t texel(int i, int mip, int k) {
    return 0xff000000u | (((uint32_t)i * 2654435761u + (uint32_t)mip * 40503u + (uint32_t)k * 97u) & 0xffffffu);
}

static id<MTLTexture> root_of(void *t) {
    id<MTLTexture> x = PM_OBJ(id<MTLTexture>, t);
    return x.parentTexture ? x.parentTexture : x;
}

int main(void) {
    setenv("PUREMETAL_PACK_TEXTURES", "1", 1);
    PMDevice *d = pm_device_create(0, 0);
    assert(d && d->packTextures);
    uint64_t seqValue = 0, *seq = &seqValue;

    // What must not be packed, however many there are: render targets, large textures, cube maps, array textures.
    for (int i = 0; i < 12; i++) {
        void *t[4] = { pm_texture_create(d, RGBA8, 16, 16, 1, 1, SAMPLED | 8), pm_texture_create(d, RGBA8, 65, 16, 1, 1, SAMPLED),
                       pm_texture_create(d, RGBA8, 16, 16, 6, 1, SAMPLED | 16), pm_texture_create(d, RGBA8, 16, 16, 3, 1, SAMPLED) };
        for (int k = 0; k < 4; k++) {
            assert(t[k] && !PM_OBJ(id<MTLTexture>, t[k]).parentTexture);
            pm_release(t[k]);
        }
    }

    // Every texture keeps its own pixels, in both mip levels, uploaded the way MetalCommandEncoder.writeToTexture does it.
    static void *tex[COUNT];
    const uint64_t each = (16 * 16 + 8 * 8) * 4;
    void *staging = pm_buffer_create(d, each * COUNT);
    uint32_t *in = pm_buffer_contents(staging);
    __weak id<MTLTexture> watched = nil;
    @autoreleasepool {
        NSMutableSet *roots = [NSMutableSet new];
        for (int i = 0; i < COUNT; i++) {
            tex[i] = pm_texture_create(d, RGBA8, 16, 16, 1, 2, SAMPLED);
            assert(tex[i]);
            [roots addObject:[NSValue valueWithPointer:(__bridge void *)root_of(tex[i])]];
            for (int k = 0; k < 256; k++) in[i * 320 + k] = texel(i, 0, k);
            for (int k = 0; k < 64; k++) in[i * 320 + 256 + k] = texel(i, 1, k);
            pm_copy_buffer_to_texture(d, staging, each * i, 64, 16, tex[i], 0, 0, 0, 0, 16, 16);
            pm_copy_buffer_to_texture(d, staging, each * i + 1024, 32, 8, tex[i], 1, 0, 0, 0, 8, 8);
        }
        printf("%d textures in %lu allocations\n", COUNT, (unsigned long)roots.count);
        assert(roots.count < 100);
        watched = root_of(tex[COUNT / 2]);
    }
    submit_and_wait(d, seq);

    void *back = pm_buffer_create(d, each * COUNT);
    for (int i = 0; i < COUNT; i++) {
        pm_copy_texture_to_buffer(d, tex[i], 0, 0, 0, 0, 16, 16, back, each * i, 64);
        pm_copy_texture_to_buffer(d, tex[i], 1, 0, 0, 0, 8, 8, back, each * i + 1024, 32);
    }
    submit_and_wait(d, seq);
    assert(memcmp(pm_buffer_contents(back), in, each * COUNT) == 0);
    puts("PASS every texture keeps its own pixels in both mip levels");

    // Sampled through a single-mip view, as the atlas pass binds them.
    @autoreleasepool {
        NSError *error = nil;
        id<MTLLibrary> lib = [DEV_MTL(d) newLibraryWithSource:
            @"#include <metal_stdlib>\nusing namespace metal;\n"
             "struct V { float4 pos [[position]]; };\n"
             "vertex V v(uint i [[vertex_id]]) { V o; o.pos = float4(float2((i << 1) & 2, i & 2) * 2.0 - 1.0, 0.0, 1.0); return o; }\n"
             "fragment float4 f(V in [[stage_in]], texture2d<float> t [[texture(0)]]) {\n"
             "  constexpr sampler s(filter::nearest); return t.sample(s, in.pos.xy / float2(t.get_width(), t.get_height())); }\n" options:nil error:&error];
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"v"];
        pd.fragmentFunction = [lib newFunctionWithName:@"f"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        id<MTLRenderPipelineState> state = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:pd error:&error];
        assert(state);
        void *target = pm_texture_create(d, RGBA8, 16, 16, 1, 1, SAMPLED | 2 | 8), *out = pm_buffer_create(d, 1024);
        for (int i = 0; i < COUNT; i += 701) {
            for (int mip = 0; mip < 2; mip++) {
                int side = 16 >> mip;
                void *view = pm_texture_view(tex[i], mip, 1, 0);
                id<MTLCommandBuffer> cb = [PM_OBJ(id<MTLCommandQueue>, d->queue) commandBuffer];
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = PM_OBJ(id<MTLTexture>, target);
                rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
                [e setRenderPipelineState:state];
                [e setViewport:(MTLViewport){ 0, 0, 16, 16, 0, 1 }];
                [e setScissorRect:(MTLScissorRect){ 0, 0, (NSUInteger)side, (NSUInteger)side }];
                [e setFragmentTexture:PM_OBJ(id<MTLTexture>, view) atIndex:0];
                [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [e endEncoding];
                [cb commit];
                [cb waitUntilCompleted];
                assert(!cb.error);
                pm_copy_texture_to_buffer(d, target, 0, 0, 0, 0, side, side, out, 0, side * 4);
                submit_and_wait(d, seq);
                assert(memcmp(pm_buffer_contents(out), in + i * 320 + (mip ? 256 : 0), (size_t)(side * side * 4)) == 0);
                pm_release(view);
            }
        }
        pm_release(target);
        pm_release(out);
    }
    puts("PASS sampled pixels match in both mip levels");

    // An array goes away with its last texture; one that is still in use keeps its pixels.
    void *kept = tex[1000];
    for (int i = 0; i < COUNT; i++) if (i != 1000) pm_release(tex[i]);
    submit_and_wait(d, seq);
    @autoreleasepool { assert(watched == nil); }
    pm_copy_texture_to_buffer(d, kept, 0, 0, 0, 0, 16, 16, back, 0, 64);
    submit_and_wait(d, seq);
    assert(memcmp(pm_buffer_contents(back), in + 1000 * 320, 1024) == 0);
    pm_release(kept);
    pm_release(staging);
    pm_release(back);
    puts("PASS arrays are released with their last texture");

    // More sizes than there are pack entries.
    for (int round = 0; round < 6; round++) {
        for (int w = 1; w <= 64; w++) for (int h = 1; h <= 2; h++) {
            void *t = pm_texture_create(d, RGBA8, w, h, 1, 1, SAMPLED);
            assert(t && PM_OBJ(id<MTLTexture>, t).width == (NSUInteger)w && PM_OBJ(id<MTLTexture>, t).height == (NSUInteger)h);
            pm_release(t);
        }
    }
    submit_and_wait(d, seq);
    pm_device_destroy(d);
    puts("PASS many sizes");
    return 0;
}
