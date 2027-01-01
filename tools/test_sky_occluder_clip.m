// Pixels and GPU time of the two skipped fragment loads in vanilla rendering: the sky occluder clipped above the horizon
// (SkyOccluderClip) and the black vignette that is not drawn at all.
//
// clang -fobjc-arc -O2 -Wall -framework Foundation -framework Metal tools/test_sky_occluder_clip.m -o OUT/skyclip
// OUT/skyclip MSL_DIR
// MSL_DIR holds vsh-stock.metal, vsh-clip.metal, fsh-stock.metal: SPIRV-Cross translations of minecraft:core/sky_occluder.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <simd/simd.h>

enum { W = 2940, H = 1846 };

static id<MTLDevice> device;
static id<MTLCommandQueue> queue;

static id<MTLLibrary> library(NSString *source) {
    NSError *error = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:source options:nil error:&error];
    if (!lib) { NSLog(@"%@", error); exit(1); }
    return lib;
}

static id<MTLFunction> function(NSString *dir, NSString *name) {
    NSString *source = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:name] encoding:NSUTF8StringEncoding error:nil];
    if (!source) { NSLog(@"missing %@", name); exit(1); }
    return [library(source) newFunctionWithName:@"main0"];
}

static id<MTLRenderPipelineState> pipeline(id<MTLFunction> v, id<MTLFunction> f, MTLBlendFactor src, MTLBlendFactor dst,
                                           MTLBlendFactor srcA, MTLBlendFactor dstA) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = v;
    d.fragmentFunction = f;
    MTLRenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[0];
    c.pixelFormat = MTLPixelFormatRGBA8Unorm;
    c.blendingEnabled = YES;
    c.sourceRGBBlendFactor = src;
    c.destinationRGBBlendFactor = dst;
    c.sourceAlphaBlendFactor = srcA;
    c.destinationAlphaBlendFactor = dstA;
    NSError *error = nil;
    id<MTLRenderPipelineState> state = [device newRenderPipelineStateWithDescriptor:d error:&error];
    if (!state) { NSLog(@"%@", error); exit(1); }
    return state;
}

/** The argument index SPIRV-Cross gave the block of the given struct type, or -1. */
static int bufferIndex(NSString *dir, NSString *name, NSString *type) {
    NSString *source = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:name] encoding:NSUTF8StringEncoding error:nil];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        [NSString stringWithFormat:@"constant %@& \\w+ \\[\\[buffer\\((\\d+)\\)\\]\\]", type] options:0 error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:source options:0 range:NSMakeRange(0, source.length)];
    return m ? [[source substringWithRange:[m rangeAtIndex:1]] intValue] : -1;
}

typedef struct { float modelView[16], texture[16], color[4], offset[4]; } Transforms;

static simd_float4x4 rotation(float angle, simd_float3 axis) {
    return simd_matrix4x4(simd_quaternion(angle, axis));
}

static double gpuMs(id<MTLTexture> target, void (^draw)(id<MTLRenderCommandEncoder>)) {
    MTLRenderPassDescriptor *p = [MTLRenderPassDescriptor new];
    p.colorAttachments[0].texture = target;
    p.colorAttachments[0].loadAction = MTLLoadActionLoad;
    p.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:p];
    draw(e);
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    return (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
}

static int compareDouble(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : x > y;
}

/** The same draw through Metal 4 (compiler, argument tables, its own command queue); returns NO where Metal 4 is missing. */
static BOOL drawMetal4(NSString *dir, NSString *vertexName, id<MTLTexture> target, const void *projection, const float *info,
                       const Transforms *t) {
    if (@available(macOS 26.0, *)) {
        if (![device supportsFamily:MTLGPUFamilyMetal4]) return NO;
        NSError *error = nil;
        MTL4LibraryFunctionDescriptor *stage[2];
        NSArray<NSString *> *names = @[ vertexName, @"fsh-stock.metal" ];
        for (int i = 0; i < 2; i++) {
            stage[i] = [MTL4LibraryFunctionDescriptor new];
            stage[i].library = library([NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:names[i]] encoding:NSUTF8StringEncoding error:nil]);
            stage[i].name = @"main0";
        }
        MTL4RenderPipelineDescriptor *d = [MTL4RenderPipelineDescriptor new];
        d.vertexFunctionDescriptor = stage[0];
        d.fragmentFunctionDescriptor = stage[1];
        MTL4RenderPipelineColorAttachmentDescriptor *c = d.colorAttachments[0];
        c.pixelFormat = MTLPixelFormatRGBA8Unorm;
        c.blendingState = MTL4BlendStateEnabled;
        c.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
        c.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        c.sourceAlphaBlendFactor = MTLBlendFactorOne;
        c.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        id<MTL4Compiler> compiler = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
        id<MTLRenderPipelineState> state = [compiler newRenderPipelineStateWithDescriptor:d compilerTaskOptions:nil error:&error];
        if (!state) { NSLog(@"%@", error); exit(1); }

        id<MTLResidencySet> resident = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
        [resident addAllocation:target];
        MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
        ad.maxBufferBindCount = 4;
        id<MTL4ArgumentTable> tables[2];
        NSMutableArray *buffers = [NSMutableArray new];
        const void *data[3] = { projection, info, t };
        size_t sizes[3] = { sizeof(simd_float4x4), 2 * sizeof(float), sizeof(Transforms) };
        NSArray<NSString *> *blocks = @[ @"Projection", @"SkyOccluderInfo", @"DynamicTransforms" ];
        for (int i = 0; i < 2; i++) {
            tables[i] = [device newArgumentTableWithDescriptor:ad error:&error];
            for (int b = 0; b < 3; b++) {
                int index = bufferIndex(dir, names[i], blocks[b]);
                if (index < 0) continue;
                id<MTLBuffer> buffer = [device newBufferWithBytes:data[b] length:sizes[b] options:MTLResourceStorageModeShared];
                [buffers addObject:buffer];
                [resident addAllocation:buffer];
                [tables[i] setAddress:buffer.gpuAddress atIndex:index];
            }
        }
        [resident commit];
        id<MTL4CommandQueue> q = [device newMTL4CommandQueue];
        [q addResidencySet:resident];
        id<MTL4CommandBuffer> cb = [device newCommandBuffer];
        [cb beginCommandBufferWithAllocator:[device newCommandAllocator]];
        MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
        pass.colorAttachments[0].texture = target;
        pass.colorAttachments[0].loadAction = MTLLoadActionLoad;
        pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTL4RenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass];
        [e setRenderPipelineState:state];
        [e setArgumentTable:tables[0] atStages:MTLRenderStageVertex];
        [e setArgumentTable:tables[1] atStages:MTLRenderStageFragment];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [e endEncoding];
        [cb endCommandBuffer];
        [q commit:&cb count:1];
        id<MTLSharedEvent> done = [device newSharedEvent];
        [q signalEvent:done value:1];
        if (![done waitUntilSignaledValue:1 timeoutMS:5000]) { NSLog(@"Metal 4 timeout"); exit(1); }
        return YES;
    }
    return NO;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) return 2;
        NSString *dir = @(argv[1]);
        device = MTLCreateSystemDefaultDevice();
        queue = [device newCommandQueue];
        id<MTLFunction> fsh = function(dir, @"fsh-stock.metal");
        // Vanilla BlendFunction.TRANSLUCENT.
        id<MTLRenderPipelineState> occluder[2];
        NSArray<NSString *> *vertex = @[ @"vsh-stock.metal", @"vsh-clip.metal" ];
        for (int i = 0; i < 2; i++) {
            occluder[i] = pipeline(function(dir, vertex[i]), fsh, MTLBlendFactorSourceAlpha, MTLBlendFactorOneMinusSourceAlpha,
                                   MTLBlendFactorOne, MTLBlendFactorOneMinusSourceAlpha);
        }

        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        td.storageMode = MTLStorageModeShared;
        id<MTLTexture> target = [device newTextureWithDescriptor:td];
        size_t bytes = (size_t)W * H * 4;
        uint8_t *noise = malloc(bytes), *out[2] = { malloc(bytes), malloc(bytes) };
        uint32_t seed = 1;
        for (size_t i = 0; i < bytes; i++) { seed = seed * 1664525u + 1013904223u; noise[i] = seed >> 24; }
        MTLRegion all = MTLRegionMake2D(0, 0, W, H);

        float near = 0.05f, far = 768.0f, f = 1.0f / tanf(70.0f * (float)M_PI / 360.0f);
        // Reverse Z, zero to one, as 26.4 sets it up.
        simd_float4x4 projection = simd_matrix(simd_make_float4(f * H / W, 0, 0, 0), simd_make_float4(0, f, 0, 0),
            simd_make_float4(0, 0, near / (far - near), -1), simd_make_float4(0, 0, far * near / (far - near), 0));

        float pitches[] = { -90, -40, -10, 0, 10, 40, 90 };
        float angles[][2] = { { -1, -8 }, { 15, 10 }, { 40, 20 } };
        double gpu[2] = { 0, 0 };
        int failed = 0, m4Views = 0, m4Worst = 0;
        for (int a = 0; a < 3; a++) {
            for (int p = 0; p < 7; p++) {
                for (int r = 0; r < 3; r++) {
                    float roll = r == 0 ? 0 : r == 1 ? 0.3f : -1.4f;
                    // Camera pitch is positive looking down.
                    simd_float4x4 mv = simd_mul(rotation(roll, simd_make_float3(0, 0, 1)), simd_mul(
                        rotation(pitches[p] * (float)M_PI / 180, simd_make_float3(1, 0, 0)), rotation(0.7f * (p + r), simd_make_float3(0, 1, 0))));
                    Transforms t = { .color = { 0.55f, 0.7f, 0.95f, 1 } };
                    memcpy(t.modelView, &mv, sizeof(mv));
                    float info[2] = { angles[a][0], angles[a][1] };
                    for (int i = 0; i < 2; i++) {
                        [target replaceRegion:all mipmapLevel:0 withBytes:noise bytesPerRow:W * 4];
                        id<MTLRenderPipelineState> pipe = occluder[i];
                        float *angle = info;
                        NSString *name = vertex[i];
                        void (^draw)(id<MTLRenderCommandEncoder>) = ^(id<MTLRenderCommandEncoder> e) {
                            [e setRenderPipelineState:pipe];
                            [e setVertexBytes:&projection length:sizeof(projection) atIndex:bufferIndex(dir, name, @"Projection")];
                            if (i == 1) {
                                [e setVertexBytes:angle length:sizeof(float) * 2 atIndex:bufferIndex(dir, name, @"SkyOccluderInfo")];
                                [e setVertexBytes:&t length:sizeof(t) atIndex:bufferIndex(dir, name, @"DynamicTransforms")];
                            }
                            [e setFragmentBytes:&t length:sizeof(t) atIndex:bufferIndex(dir, @"fsh-stock.metal", @"DynamicTransforms")];
                            [e setFragmentBytes:angle length:sizeof(float) * 2 atIndex:bufferIndex(dir, @"fsh-stock.metal", @"SkyOccluderInfo")];
                            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                        };
                        gpuMs(target, draw);
                        [target getBytes:out[i] bytesPerRow:W * 4 fromRegion:all mipmapLevel:0];
                    }
                    int max = 0;
                    size_t diffs = 0, changed = 0;
                    for (size_t k = 0; k < bytes; k++) {
                        int d = abs(out[0][k] - out[1][k]);
                        if (d) diffs++;
                        if (d > max) max = d;
                        if (out[0][k] != noise[k]) changed++;
                    }
                    if (max > 1) failed++;
                    if (diffs || r == 0) printf("angles %g/%g pitch %g roll %.1f: max diff %d, differing bytes %zu, bytes the stock draw changes %.1f%%\n",
                        info[0], info[1], pitches[p], roll, max, diffs, 100.0 * changed / bytes);
                    if (p % 3 == 0 || p == 4) {
                        int ran = 1;
                        for (int i = 0; i < 2 && ran; i++) {
                            [target replaceRegion:all mipmapLevel:0 withBytes:noise bytesPerRow:W * 4];
                            ran = drawMetal4(dir, vertex[i], target, &projection, info, &t);
                            if (ran) [target getBytes:out[i] bytesPerRow:W * 4 fromRegion:all mipmapLevel:0];
                        }
                        if (ran) {
                            int m4max = 0;
                            for (size_t k = 0; k < bytes; k++) { int d = abs(out[0][k] - out[1][k]); if (d > m4max) m4max = d; }
                            if (m4max > 1) failed++;
                            if (m4max > m4Worst) m4Worst = m4max;
                            m4Views++;
                        }
                    }
                    // Time the default angles at the usual views, stock and clipped interleaved.
                    if (a == 0 && r == 0 && (p == 2 || p == 3 || p == 4 || p == 0)) {
                        double times[2][40];
                        id<MTLRenderPipelineState> stock = occluder[0], clipped = occluder[1];
                        float *angle = info;
                        for (int n = 0; n < 40; n++) {
                            for (int step = 0; step < 2; step++) {
                                int i = (n & 1) ^ step;
                                times[i][n] = gpuMs(target, ^(id<MTLRenderCommandEncoder> e) {
                                    [e setRenderPipelineState:i ? clipped : stock];
                                    [e setVertexBytes:&projection length:sizeof(projection) atIndex:bufferIndex(dir, i ? @"vsh-clip.metal" : @"vsh-stock.metal", @"Projection")];
                                    if (i == 1) {
                                        [e setVertexBytes:angle length:sizeof(float) * 2 atIndex:bufferIndex(dir, i ? @"vsh-clip.metal" : @"vsh-stock.metal", @"SkyOccluderInfo")];
                                        [e setVertexBytes:&t length:sizeof(t) atIndex:bufferIndex(dir, i ? @"vsh-clip.metal" : @"vsh-stock.metal", @"DynamicTransforms")];
                                    }
                                    [e setFragmentBytes:&t length:sizeof(t) atIndex:bufferIndex(dir, @"fsh-stock.metal", @"DynamicTransforms")];
                                    [e setFragmentBytes:angle length:sizeof(float) * 2 atIndex:bufferIndex(dir, @"fsh-stock.metal", @"SkyOccluderInfo")];
                                    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                                });
                            }
                        }
                        for (int i = 0; i < 2; i++) { qsort(times[i], 40, sizeof(double), compareDouble); gpu[i] = times[i][20]; }
                        printf("  sky pass GPU ms, pitch %g: stock %.3f, clipped %.3f\n", pitches[p], gpu[0], gpu[1]);
                    }
                }
            }
        }

        printf("Metal 4: %d views, max diff %d\n", m4Views, m4Worst);

        // Vignette: the pass around it stays (the rest of the GUI draws there), so time the pass with one small draw, with and without it.
        id<MTLLibrary> lib = library(@"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct O { float4 p [[position]]; float2 uv; };\n"
            "vertex O v(uint i [[vertex_id]]) { float2 q = float2((i << 1) & 2, i & 2); return { float4(q * 2 - 1, 0, 1), q }; }\n"
            "fragment half4 f(O in [[stage_in]], texture2d<half> t [[texture(0)]], constant float4 &c [[buffer(0)]]) {\n"
            "  constexpr sampler s(filter::linear); return t.sample(s, in.uv) * half4(c); }\n");
        id<MTLRenderPipelineState> vignette = pipeline([lib newFunctionWithName:@"v"], [lib newFunctionWithName:@"f"],
            MTLBlendFactorZero, MTLBlendFactorOneMinusSourceColor, MTLBlendFactorZero, MTLBlendFactorOne);
        MTLTextureDescriptor *vd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:256 height:256 mipmapped:NO];
        id<MTLTexture> image = [device newTextureWithDescriptor:vd];
        [image replaceRegion:MTLRegionMake2D(0, 0, 256, 256) mipmapLevel:0 withBytes:noise bytesPerRow:1024];
        static const float black[4] = { 0, 0, 0, 1 };
        double times[2][40];
        for (int n = -1; n < 40; n++) {
            if (n == 0) [target replaceRegion:all mipmapLevel:0 withBytes:noise bytesPerRow:W * 4];
            for (int step = 0; step < 2; step++) {
                int i = (n & 1) ^ step;
                double ms = gpuMs(target, ^(id<MTLRenderCommandEncoder> e) {
                    [e setRenderPipelineState:vignette];
                    [e setFragmentTexture:image atIndex:0];
                    [e setFragmentBytes:black length:sizeof(black) atIndex:0];
                    [e setScissorRect:(MTLScissorRect){ 0, 0, 64, 64 }];
                    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    if (i == 0) {
                        [e setScissorRect:(MTLScissorRect){ 0, 0, W, H }];
                        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    }
                });
                if (n >= 0) times[i][n] = ms;
            }
        }
        [target getBytes:out[0] bytesPerRow:W * 4 fromRegion:all mipmapLevel:0];
        int vignetteSame = memcmp(out[0], noise, bytes) == 0;
        for (int i = 0; i < 2; i++) { qsort(times[i], 40, sizeof(double), compareDouble); gpu[i] = times[i][20]; }
        printf("black vignette leaves the target %s; pass GPU ms with %.3f, without %.3f\n", vignetteSame ? "unchanged" : "CHANGED", gpu[0], gpu[1]);
        if (failed || !vignetteSame) { printf("FAIL (%d views)\n", failed); return 1; }
        printf("PASS\n");
    }
    return 0;
}
