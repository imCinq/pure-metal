// Looks for gaps between terrain sections: a closed room of 32x32x32 blocks built from eight sections is drawn from random places inside it, with the real
// terrain vertex shaders and relaxed math. Any pixel of the clear colour is a gap. For Sodium the eight sections lie in eight different regions (each with its
// own offset), which is where its gaps were.
//
//   tools/DumpTerrainMsl.java (Sodium into DIR/s, vanilla into DIR/v), then tools/TestSectionGaps.java DIR
//   clang -O2 -fobjc-arc -framework Metal -framework Foundation tools/test_section_gaps.m -o build/section_gaps && build/section_gaps DIR [frames]
//   PM_GAPS_PERF=1 also compares the GPU time of the vertex stage before and after.
#import <Metal/Metal.h>
#import <simd/simd.h>

typedef struct { float regionOffset[3]; int time; uint32_t region; } SodiumPush;
typedef struct {
    matrix_float4x4 projection, modelView;
    vector_float4 fogColor;
    vector_float3 cameraOffset;
    vector_float2 environmentFog, renderFog, texelSize, texCoordShrink;
    float fadePeriodInv;
    uint32_t rgss;
} SodiumGlobals;
typedef struct { int cameraBlock[3]; float glint; float cameraOffset[3]; float time; float screen[2]; int blur, rgss; } VanillaGlobals;
typedef struct { int chunk[3]; float visibility; int start[2]; } VanillaSection;
typedef struct { const char *name, *file; bool vanilla, strict, gaps; } Case; // gaps: the unpatched shader, which must show them or the test sees nothing

enum { WIDTH = 2048, HEIGHT = 1280, SIDE = 32, QUADS = 6 * SIDE * SIDE, BAKED = QUADS * 2 };

static id<MTLDevice> device;
static id<MTLCommandQueue> queue;
static id<MTLBuffer> sodiumVertices, indices, waveGrid;
static id<MTLTexture> target, lightmap, sectionTimes, vanillaVertices;
static id<MTLSamplerState> sampler;
static id<MTLComputePipelineState> counter;
static int sectionQuads[8];

static void fail(NSString *why) {
    fprintf(stderr, "FAIL %s\n", why.UTF8String);
    exit(1);
}

static id<MTLFunction> function(NSString *source, bool strict) {
    MTLCompileOptions *options = [MTLCompileOptions new]; // as pm_library_create
    options.languageVersion = MTLLanguageVersion3_0;
    options.preserveInvariance = YES;
    options.mathMode = strict ? MTLMathModeSafe : MTLMathModeRelaxed;
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:source options:options error:&error];
    if (!library) fail(error.localizedDescription);
    id<MTLFunction> f = [library newFunctionWithName:@"main0" constantValues:[MTLFunctionConstantValues new] error:&error];
    if (!f) fail(error.localizedDescription);
    return f;
}

// A fragment that reads every varying, so the compiler keeps the whole vertex stage, and writes nearly black.
static NSString *fragmentFor(NSString *vertex) {
    NSUInteger from = [vertex rangeOfString:@"struct main0_out"].location;
    NSUInteger to = NSMaxRange([vertex rangeOfString:@"};" options:0 range:NSMakeRange(from, vertex.length - from)]);
    NSString *outputs = [vertex substringWithRange:NSMakeRange(from, to - from)];
    NSMutableString *sum = [NSMutableString stringWithString:@"0.0"];
    for (NSString *line in [outputs componentsSeparatedByString:@"\n"]) {
        NSRange user = [line rangeOfString:@" [[user("];
        if (user.location == NSNotFound) continue;
        NSArray<NSString *> *words = [[[line substringToIndex:user.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet] componentsSeparatedByString:@" "];
        int width = [words[0] characterAtIndex:words[0].length - 1] - '0';
        if (width < 2 || width > 4) [sum appendFormat:@" + float(i.%@)", words[1]];
        else for (int k = 0; k < width; k++) [sum appendFormat:@" + float(i.%@[%d])", words[1], k];
    }
    return [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n%@\nfragment float4 main0(main0_out i [[stage_in]]) { return float4(min(0.2, abs(%@) * 1e-7)); }", outputs, sum];
}

static id<MTLTexture> bufferTexture(id<MTLBuffer> buffer, MTLPixelFormat format, NSUInteger texel) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:format width:buffer.length / texel resourceOptions:0 usage:MTLTextureUsageShaderRead];
    return [buffer newTextureWithDescriptor:d offset:0 bytesPerRow:buffer.length];
}

// The inside of the room in both vertex formats, section by section.
static void buildRoom(void) {
    sodiumVertices = [device newBufferWithLength:QUADS * 4 * 20 options:0];
    indices = [device newBufferWithLength:QUADS * 6 * 4 options:0];
    id<MTLBuffer> pulled = [device newBufferWithLength:1 << 20 options:0];
    uint32_t *sodium = sodiumVertices.contents, *index = indices.contents, *vanilla = pulled.contents;
    static const int corner[6] = {0, 1, 2, 2, 3, 0};
    int quad = 0;
    for (int section = 0; section < 8; section++) for (int d = 0; d < 6; d++) for (int a = 0; a < SIDE; a++) for (int b = 0; b < SIDE; b++) {
        int axis = d / 2, block[3];
        block[axis] = (d & 1) ? SIDE - 1 : 0;
        block[(axis + 1) % 3] = a;
        block[(axis + 2) % 3] = b;
        if (((block[0] >> 4) | (block[1] >> 4) << 1 | (block[2] >> 4) << 2) != section) continue;
        // Sodium: the low half of the room is the last section of one region, the high half the first section of the next.
        uint32_t local = ((section & 1) ? 0 : 7) << 5 | ((section & 2) ? 0 : 3) | ((section & 4) ? 0 : 7) << 2;
        for (int k = 0; k < 4; k++) {
            int offset[3];
            offset[axis] = d & 1;
            offset[(axis + 1) % 3] = k == 1 || k == 2;
            offset[(axis + 2) % 3] = k >> 1;
            uint32_t p[3], *v = sodium + (quad * 4 + k) * 5;
            for (int j = 0; j < 3; j++) p[j] = ((block[j] & 15) + offset[j] + 8) * 32768;
            v[0] = p[0] >> 10 | (p[1] >> 10) << 10 | (p[2] >> 10) << 20;
            v[1] = (p[0] & 1023) | (p[1] & 1023) << 10 | (p[2] & 1023) << 20;
            v[2] = ~0u;
            v[3] = 0;
            v[4] = local << 24;
            float *baked = (float *)(vanilla + (BAKED + d * 8 + k * 2) * 4);
            for (int j = 0; j < 3; j++) baked[j] = offset[j];
        }
        vanilla[quad * 8] = ((block[0] & 15) * 15 + 7) | ((block[1] & 15) * 15 + 7) << 8 | ((block[2] & 15) * 15 + 7) << 16;
        vanilla[quad * 8 + 5] = d;
        for (int k = 0; k < 6; k++) index[quad * 6 + k] = quad * 4 + corner[k];
        quad++;
        sectionQuads[section]++;
    }
    vanillaVertices = bufferTexture(pulled, MTLPixelFormatRGBA32Uint, 16);
}

static id<MTLRenderPipelineState> pipeline(NSString *source, Case c) {
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = function(source, c.strict);
    d.fragmentFunction = function(fragmentFor(source), c.strict);
    d.colorAttachments[0].pixelFormat = MTLPixelFormatR8Unorm;
    MTLVertexDescriptor *v = [MTLVertexDescriptor new];
    const MTLVertexFormat formats[2][4] = {{MTLVertexFormatUInt2, MTLVertexFormatUChar4Normalized, MTLVertexFormatUShort2, MTLVertexFormatUChar4},
                                           {MTLVertexFormatInt3, MTLVertexFormatFloat, MTLVertexFormatInt2}};
    const int offsets[2][4] = {{0, 8, 12, 16}, {0, 12, 16}};
    for (int i = 0; i < (c.vanilla ? 3 : 4); i++) {
        v.attributes[i].format = formats[c.vanilla][i];
        v.attributes[i].offset = offsets[c.vanilla][i];
        v.attributes[i].bufferIndex = 16;
    }
    v.layouts[16].stride = c.vanilla ? 24 : 20;
    v.layouts[16].stepFunction = c.vanilla ? MTLVertexStepFunctionPerInstance : MTLVertexStepFunctionPerVertex;
    d.vertexDescriptor = v;
    NSError *error = nil;
    id<MTLRenderPipelineState> state = [device newRenderPipelineStateWithDescriptor:d error:&error];
    if (!state) fail(error.localizedDescription);
    return state;
}

static float unit(void) { return (float)drand48(); }

static void drawRoom(id<MTLRenderCommandEncoder> e, bool vanilla, int repeats) {
    int origin[3] = {((int)(unit() * 4000) - 2000) & ~127, ((int)(unit() * 8) * 16 - 64) & ~63, ((int)(unit() * 4000) - 2000) & ~127}, block[3];
    float fraction[3], spread = unit() < 0.5f ? 14.5f : 5.0f;
    for (int j = 0; j < 3; j++) {
        double at = origin[j] + 16 + (unit() * 2 - 1) * spread;
        block[j] = (int)at;
        fraction[j] = (float)(at - block[j]);
    }
    float yaw = unit() * 2 * (float)M_PI, pitch = (unit() - 0.5f) * 3, cy = cosf(yaw), sy = sinf(yaw), cx = cosf(pitch), sx = sinf(pitch), f = 1 / tanf(50 * (float)M_PI / 180);
    matrix_float4x4 view = {{{cy, sx * sy, -cx * sy, 0}, {0, cx, sx, 0}, {sy, -sx * cy, cx * cy, 0}, {0, 0, 0, 1}}};
    matrix_float4x4 projection = {{{f * HEIGHT / WIDTH, 0, 0, 0}, {0, f, 0, 0}, {0, 0, 0, -1}, {0, 0, 0.05f, 0}}};
    float wave[16] = {1, 2, 3, 4, 1, 1, 16, 16};
    [e setVertexBuffer:waveGrid offset:0 atIndex:30];
    [e setVertexBytes:wave length:sizeof wave atIndex:27];
    [e setVertexTexture:lightmap atIndex:1];
    if (vanilla) {
        VanillaGlobals g = {.cameraBlock = {block[0], block[1], block[2]}, .cameraOffset = {-fraction[0], -fraction[1], -fraction[2]}};
        matrix_float4x4 uniform[2] = {view};
        [e setVertexBytes:&projection length:sizeof projection atIndex:1];
        [e setVertexBytes:uniform length:sizeof uniform atIndex:2];
        [e setVertexBytes:&g length:sizeof g atIndex:3];
        [e setVertexTexture:vanillaVertices atIndex:3];
        [e setVertexSamplerState:sampler atIndex:1];
    } else {
        SodiumGlobals g = {.projection = projection, .modelView = view, .cameraOffset = {fraction[0], fraction[1], fraction[2]}};
        [e setVertexBytes:&g length:sizeof g atIndex:0];
        [e setVertexBuffer:sodiumVertices offset:0 atIndex:16];
        [e setVertexTexture:sectionTimes atIndex:0];
        [e setVertexSamplerState:sampler atIndex:0];
    }
    for (int r = 0; r < repeats; r++) for (int s = 0, first = 0; s < 8; first += sectionQuads[s++]) {
        int high[3] = {s & 1, s >> 1 & 1, s >> 2};
        NSUInteger start = 0;
        if (vanilla) {
            VanillaSection v = {{origin[0] + high[0] * 16, origin[1] + high[1] * 16, origin[2] + high[2] * 16}, 1, {first * 2, BAKED}};
            [e setVertexBytes:&v length:sizeof v atIndex:16];
        } else {
            SodiumPush p = {{origin[0] - block[0] + (high[0] ? 16 : -112), origin[1] - block[1] + (high[1] ? 16 : -48), origin[2] - block[2] + (high[2] ? 16 : -112)}, 0, 0};
            [e setVertexBytes:&p length:sizeof p atIndex:15];
            start = first * 24;
        }
        [e drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:sectionQuads[s] * 6 indexType:MTLIndexTypeUInt32 indexBuffer:indices indexBufferOffset:start];
    }
}

static id<MTLRenderCommandEncoder> begin(id<MTLCommandBuffer> commands, id<MTLRenderPipelineState> state) {
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor new];
    pass.colorAttachments[0].texture = target;
    pass.colorAttachments[0].loadAction = MTLLoadActionClear;
    pass.colorAttachments[0].clearColor = MTLClearColorMake(1, 1, 1, 1);
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> e = [commands renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:state];
    return e;
}

static int countGaps(id<MTLRenderPipelineState> state, bool vanilla) {
    id<MTLCommandBuffer> commands = [queue commandBuffer];
    id<MTLRenderCommandEncoder> e = begin(commands, state);
    drawRoom(e, vanilla, 1);
    [e endEncoding];
    id<MTLBuffer> count = [device newBufferWithLength:4 options:0];
    id<MTLComputeCommandEncoder> c = [commands computeCommandEncoder];
    [c setComputePipelineState:counter];
    [c setTexture:target atIndex:0];
    [c setBuffer:count offset:0 atIndex:0];
    [c dispatchThreads:MTLSizeMake(WIDTH, HEIGHT, 1) threadsPerThreadgroup:MTLSizeMake(32, 32, 1)];
    [c endEncoding];
    [commands commit];
    [commands waitUntilCompleted];
    if (commands.error) fail(commands.error.localizedDescription);
    return *(int *)count.contents;
}

// The best of some runs with a one pixel viewport: nearly all vertex work.
static double vertexTime(id<MTLRenderPipelineState> state, bool vanilla) {
    srand48(3);
    double best = 1e9;
    for (int i = 0; i < 40; i++) @autoreleasepool {
        id<MTLCommandBuffer> commands = [queue commandBuffer];
        id<MTLRenderCommandEncoder> e = begin(commands, state);
        [e setViewport:(MTLViewport){0, 0, 1, 1, 0, 1}];
        drawRoom(e, vanilla, 200);
        [e endEncoding];
        [commands commit];
        [commands waitUntilCompleted];
        best = MIN(best, commands.GPUEndTime - commands.GPUStartTime);
    }
    return best * 1000;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) fail(@"usage: section_gaps DIR [frames]");
        int frames = argc > 2 ? atoi(argv[2]) : 2000, failures = 0;
        device = MTLCreateSystemDefaultDevice();
        queue = [device newCommandQueue];
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:WIDTH height:HEIGHT mipmapped:NO];
        t.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        t.storageMode = MTLStorageModePrivate;
        target = [device newTextureWithDescriptor:t];
        lightmap = [device newTextureWithDescriptor:[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO]];
        sampler = [device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
        sectionTimes = bufferTexture([device newBufferWithLength:4096 options:0], MTLPixelFormatR32Sint, 4);
        waveGrid = [device newBufferWithLength:256 options:0];
        NSError *error = nil;
        id<MTLLibrary> library = [device newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\nkernel void count(texture2d<float> t [[texture(0)]], device atomic_uint *n [[buffer(0)]], "
            "uint2 p [[thread_position_in_grid]]) { if (t.read(p).x > 0.5) atomic_fetch_add_explicit(n, 1u, memory_order_relaxed); }" options:nil error:&error];
        counter = [device newComputePipelineStateWithFunction:[library newFunctionWithName:@"count"] error:&error];
        if (!counter) fail(error.localizedDescription);
        buildRoom();
        const Case cases[] = {
            {"Sodium before", "s/solid-fog-vertex.metal", false, false, true},
            {"Sodium solid", "s/solid-fog-vertex-closed.metal"},
            {"Sodium cutout", "s/cutout-fog-vertex-closed.metal"},
            {"Sodium waving", "s/solid-fog-vertex-wave-closed.metal"},
            {"Sodium strict", "s/solid-fog-vertex-closed.metal", false, true},
            {"vanilla before", "v/vsolid-vertex.metal", true, false, true},
            {"vanilla solid", "v/vsolid-vertex-closed.metal", true},
            {"vanilla cutout", "v/vcutout-vertex-closed.metal", true},
            {"vanilla waving", "v/vsolid-vertex-wave-closed.metal", true},
            {"vanilla strict", "v/vsolid-vertex-closed.metal", true, true},
        };
        for (size_t i = 0; i < sizeof cases / sizeof *cases; i++) {
            Case c = cases[i];
            NSString *source = [NSString stringWithContentsOfFile:[@(argv[1]) stringByAppendingPathComponent:@(c.file)] encoding:NSUTF8StringEncoding error:&error];
            if (!source) fail(error.localizedDescription);
            id<MTLRenderPipelineState> state = pipeline(source, c);
            srand48(7);
            int bad = 0, pixels = 0;
            for (int f = 0; f < frames; f++) @autoreleasepool {
                int n = countGaps(state, c.vanilla);
                bad += n > 0;
                pixels += n;
            }
            bool ok = c.gaps == (bad > 0);
            failures += !ok;
            printf("%s %-15s gaps in %d of %d frames, %d pixels", ok ? "ok  " : "FAIL", c.name, bad, frames, pixels);
            if (getenv("PM_GAPS_PERF")) printf(", vertex stage %.3f ms", vertexTime(state, c.vanilla));
            printf("\n");
        }
        return failures != 0;
    }
}
