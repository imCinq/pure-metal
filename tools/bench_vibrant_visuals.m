// Offline GPU bench of the Vibrant Visuals passes (the overworld metallib of build/vibrantvisuals) on a synthetic scene: a lake of about a quarter
// of the screen, land around it, a wall behind it (reflected in the lake), sky above with the cloud layer's depth, the sun at 50 degrees with shadows on. Times every pass (median GPU ms over the frames) and can dump the
// final picture to compare two builds (same size and frame count). Prints each pass's fastest frame and its median.
// Build: clang -fobjc-arc -O2 -framework Metal -framework Foundation tools/bench_vibrant_visuals.m -o /tmp/bench_vv
// Run:   /tmp/bench_vv <build/vibrantvisuals> <vibrantvisuals/shaders/pipeline.txt> [W H] [--dump file] [--ref file] [--buffer N file]
//        (--buffer: an RGBA16F buffer of pipeline.txt as it is after the last frame)
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <simd/simd.h>
#include <stdio.h>
#include <stdlib.h>

#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); exit(1); } } while (0)

static NSString *const GEN = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct G { float4x4 pinv; float4x4 vinv; float4 nf; };\n"
"struct GO { float od [[color(0)]]; float fd [[color(1)]]; float4 world [[color(2)]]; float4 water [[color(3)]]; float gl1 [[color(4)]]; float gl0 [[color(5)]]; };\n"
"struct V { float4 pos [[position]]; };\n"
"vertex V gen_vs(uint i [[vertex_id]]) { float2 p = float2((i << 1) & 2, i & 2); V v; v.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return v; }\n"
"static float field(int F) { return ((F & 2048) != 0 ? -1.0 : 1.0) * float((F & 2047) + 1); }\n"
"static float gameDepth(float z, float n, float f) { return (n * f / (f - n)) / -z - n / (f - n); }\n"
"static float glDepth(float z, float n, float f) { return ((f + n) * z + 2.0 * f * n) / ((f - n) * z) * 0.5 + 0.5; }\n"
"static uint hash(int3 c) { uint h = uint(c.x) * 1597334677u ^ uint(c.y) * 3812015801u ^ uint(c.z) * 2654435761u; h ^= h >> 15; h *= 0x2C1B3C6Du; return h ^ (h >> 12); }\n"
"static float4 packed(float3 alb, int face, int cls, int sky, int blk) {\n"
"    int3 a8 = int3(alb * 255.0 + 0.5);\n"
"    int r = a8.x | (face << 8) | ((cls & 1) << 11), g = a8.y | (((cls >> 1) & 7) << 8) | ((sky & 1) << 11);\n"
"    int b = a8.z | (((cls >> 4) & 7) << 8) | (((sky >> 1) & 1) << 11), a = ((cls >> 7) & 1) | (((sky >> 2) & 15) << 1) | (blk << 5);\n"
"    return float4(field(r), field(g), field(b), -float(a + 1));\n"
"}\n"
"fragment GO gen_fs(V in [[stage_in]], constant G &g [[buffer(0)]]) {\n"
"    float2 uv = in.pos.xy / g.nf.zw;\n"
"    float4 v = g.pinv * float4(uv * 2.0 - 1.0, 1.0, 1.0);\n"
"    float3 vd = normalize(v.xyz / v.w);\n"
"    float3 d = (g.vinv * float4(vd, 0.0)).xyz;\n"
"    float n = g.nf.x, f = g.nf.y;\n"
"    GO o; o.od = 0.0; o.fd = 0.0; o.world = float4(0.5, 0.7, 1.0, 1.0); o.water = float4(0.0); o.gl1 = 1.0; o.gl0 = 1.0;\n"
"    float tw = d.y < -1e-4 ? -3.0 / d.y : -1.0;\n"
"    // a wall 12 blocks high behind the lake (the water reflects it)\n"
"    float tz = d.z < -1e-4 ? -85.0 / d.z : -1.0;\n"
"    float3 hz = d * tz;\n"
"    if (tz > 0.0 && hz.y >= -3.0 && hz.y <= 9.0 && abs(hz.x) < 60.0) {\n"
"        uint hh = hash(int3(floor((hz + float3(100.0, 70.0, 200.0)) * 16.0)));\n"
"        o.world = packed(float3(0.5, 0.5, 0.52) * (0.8 + 0.2 * float(hh & 255u) / 255.0), 4, 0, 63, 0);\n"
"        o.od = o.fd = gameDepth(vd.z * tz, n, f);\n"
"        o.gl1 = o.gl0 = glDepth(vd.z * tz, n, f);\n"
"        return o;\n"
"    }\n"
"    if (tw < 0.0 || tw > 180.0) {\n"
"        // sky: the game draws the cloud layer's depth (its bottom, 125 blocks above the camera) where the layer is in reach\n"
"        float tc = d.y > 1e-4 ? 125.33 / d.y : -1.0;\n"
"        if (tc > 0.0 && tc < 700.0) { o.fd = gameDepth(vd.z * tc, n, f); o.gl0 = glDepth(vd.z * tc, n, f); }\n"
"        return o;\n"
"    }\n"
"    float3 hit = d * tw;\n"
"    bool lake = abs(hit.x) < 24.0 && hit.z < -6.0 && hit.z > -80.0;\n"
"    float floorT = lake ? -7.0 / d.y : tw;\n"
"    float3 fl = d * floorT;\n"
"    uint h = hash(int3(floor((fl + float3(100.0, 70.0, 200.0)) * 16.0)));\n"
"    float3 alb = lake ? float3(0.86, 0.80, 0.62) : float3(0.36, 0.62, 0.26);\n"
"    alb *= 0.8 + 0.2 * float(h & 255u) / 255.0;\n"
"    int cls = lake ? 0 : ((h >> 8) & 15u) == 0u ? 1 : 0;\n"
"    o.world = packed(alb, 0, cls, lake ? 59 : 63, 0);\n"
"    o.od = gameDepth(vd.z * floorT, n, f);\n"
"    o.gl1 = glDepth(vd.z * floorT, n, f);\n"
"    o.fd = lake ? gameDepth(vd.z * tw, n, f) : o.od;\n"
"    o.gl0 = lake ? glDepth(vd.z * tw, n, f) : o.gl1;\n"
"    if (lake) {\n"
"        uint w = hash(int3(floor((hit + float3(100.0, 70.0, 200.0)) * 16.0)));\n"
"        int sa = 28 + int(w & 7u), sb = 28 + int((w >> 3) & 7u);\n"
"        o.water = float4(o.fd, 1.0, 0.0, float(20 + 32 * sa + 2048 * sb));\n"
"    }\n"
"    return o;\n"
"}\n"
"fragment float shadow_fs(V in [[stage_in]]) { return in.pos.x < 2048.0 && in.pos.y < 2048.0 ? 5.0 : -1.0e30; }\n";

typedef struct { int index; MTLPixelFormat format; float scale; int fixedW, fixedH; id<MTLTexture> tex[2]; int cur; } Buffer;
typedef struct { NSString *name; NSArray<NSString *> *targets; NSMutableArray<NSString *> *slots; id<MTLRenderPipelineState> pso; } Pass;

static MTLPixelFormat formatOf(NSString *s) {
    if ([s isEqualToString:@"RGBA16F"]) return MTLPixelFormatRGBA16Float;
    if ([s isEqualToString:@"RGBA32F"]) return MTLPixelFormatRGBA32Float;
    if ([s isEqualToString:@"RGBA8"]) return MTLPixelFormatRGBA8Unorm;
    if ([s isEqualToString:@"R11F_G11F_B10F"]) return MTLPixelFormatRG11B10Float;
    CHECK(0, "unknown format %s", s.UTF8String);
    return MTLPixelFormatInvalid;
}

static id<MTLTexture> makeTex(id<MTLDevice> dev, MTLPixelFormat f, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    return [dev newTextureWithDescriptor:td];
}

static NSData *readBack(id<MTLDevice> dev, id<MTLCommandQueue> q, id<MTLTexture> t, NSUInteger bpp) {
    id<MTLBuffer> b = [dev newBufferWithLength:t.width * t.height * bpp options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1) toBuffer:b
     destinationOffset:0 destinationBytesPerRow:t.width * bpp destinationBytesPerImage:t.width * t.height * bpp];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    return [NSData dataWithBytes:b.contents length:b.length];
}

static void render(id<MTLCommandBuffer> cb, id<MTLRenderPipelineState> pso, NSArray<id<MTLTexture>> *targets, NSArray<id<MTLTexture>> *textures,
                   id<MTLSamplerState> smp, const void *ubo, NSUInteger uboBytes) {
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    for (NSUInteger i = 0; i < targets.count; i++) {
        rp.colorAttachments[i].texture = targets[i];
        rp.colorAttachments[i].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[i].storeAction = MTLStoreActionStore;
    }
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:pso];
    if (ubo) {
        [e setVertexBytes:ubo length:uboBytes atIndex:0];
        [e setFragmentBytes:ubo length:uboBytes atIndex:0];
    }
    for (NSUInteger i = 0; i < textures.count; i++) {
        [e setFragmentTexture:textures[i] atIndex:i];
        [e setFragmentSamplerState:smp atIndex:i];
    }
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
}

static simd_float4x4 inverse(simd_float4x4 m) { return simd_inverse(m); }

int main(int argc, const char **argv) {
    @autoreleasepool {
        CHECK(argc >= 3, "usage: bench_vv <build/vibrantvisuals> <pipeline.txt> [W H] [--dump file] [--ref file]");
        NSString *dir = @(argv[1]);
        int W = 2560, H = 1440, arg = 3;
        if (argc >= 5 && argv[3][0] != '-') { W = atoi(argv[3]); H = atoi(argv[4]); arg = 5; }
        const char *dump = NULL, *ref = NULL, *dumpBuf = NULL;
        int dumpIndex = -1;
        for (; arg + 1 < argc; arg += 2) {
            if (!strcmp(argv[arg], "--dump")) dump = argv[arg + 1];
            else if (!strcmp(argv[arg], "--buffer") && arg + 2 < argc) { dumpIndex = atoi(argv[arg + 1]); dumpBuf = argv[arg + 2]; arg++; }
            else if (!strcmp(argv[arg], "--ref")) ref = argv[arg + 1];
        }
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> q = [dev newCommandQueue];
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithURL:[NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"overworld.metallib"]] error:&err];
        CHECK(lib, "metallib: %s", err.localizedDescription.UTF8String);
        id<MTLLibrary> gen = [dev newLibraryWithSource:GEN options:nil error:&err];
        CHECK(gen, "gen: %s", err.localizedDescription.UTF8String);

        // ---- the pass table and the uniform block layout
        NSString *table = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:@"passes.txt"] encoding:NSUTF8StringEncoding error:&err];
        CHECK(table, "passes.txt");
        NSMutableDictionary<NSString *, NSNumber *> *offsets = [NSMutableDictionary dictionary];
        int uboBytes = 0;
        NSMutableArray<NSValue *> *passes = [NSMutableArray array];
        Pass *passList = calloc(64, sizeof(Pass));
        int passCount = 0;
        bool inOverworld = false;
        for (NSString *line in [table componentsSeparatedByString:@"\n"]) {
            NSArray<NSString *> *w = [line componentsSeparatedByString:@" "];
            if (w.count >= 2 && [w[0] isEqualToString:@"ubo"]) uboBytes = w[1].intValue;
            else if (w.count >= 4 && [w[0] isEqualToString:@"u"]) offsets[w[1]] = @(w[3].intValue);
            else if (w.count >= 5 && [w[0] isEqualToString:@"pass"]) {
                inOverworld = [w[1] isEqualToString:@"overworld"];
                if (inOverworld) {
                    passList[passCount].name = w[2];
                    passList[passCount].targets = [w[4] componentsSeparatedByString:@","];
                    passList[passCount].slots = [NSMutableArray array];
                    passCount++;
                }
            } else if (inOverworld && w.count >= 1 && [w[0] isEqualToString:@"fs"]) {
                for (NSUInteger i = 1; i < w.count; i++) {
                    NSArray<NSString *> *kv = [w[i] componentsSeparatedByString:@":"];
                    if (kv.count == 2) [passList[passCount - 1].slots addObject:kv[1]];
                }
            }
        }
        (void)passes;
        CHECK(uboBytes > 0 && passCount > 0, "empty pass table");

        // ---- the buffers of pipeline.txt
        NSString *pipe = [NSString stringWithContentsOfFile:@(argv[2]) encoding:NSUTF8StringEncoding error:&err];
        CHECK(pipe, "pipeline.txt");
        Buffer buffers[32] = {0};
        bool have[32] = {false};
        for (NSString *raw in [pipe componentsSeparatedByString:@"\n"]) {
            NSString *line = [[raw componentsSeparatedByString:@"#"][0] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            NSArray<NSString *> *w = [[line componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet] filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]];
            if (w.count < 5 || ![w[0] isEqualToString:@"buffer"]) continue;
            int i = w[1].intValue;
            Buffer *b = &buffers[i];
            b->index = i;
            b->format = formatOf(w[2]);
            NSArray<NSString *> *xy = [w[4] componentsSeparatedByString:@"x"];
            NSUInteger bw, bh;
            if (xy.count == 2) { bw = xy[0].intValue; bh = xy[1].intValue; }
            else { float s = w[4].floatValue; bw = MAX(1, (NSUInteger)(W * s)); bh = MAX(1, (NSUInteger)(H * s)); }
            b->tex[0] = makeTex(dev, b->format, bw, bh);
            b->tex[1] = makeTex(dev, b->format, bw, bh);
            have[i] = true;
        }

        // ---- camera and uniforms
        float n = 0.05f, f = 768.0f, fov = 70.0f * (float)M_PI / 180.0f, aspect = (float)W / H, t = tanf(fov * 0.5f);
        simd_float4x4 proj = simd_matrix((simd_float4){ 1.0f / (t * aspect), 0, 0, 0 }, (simd_float4){ 0, 1.0f / t, 0, 0 },
                                         (simd_float4){ 0, 0, -(f + n) / (f - n), -1 }, (simd_float4){ 0, 0, -2.0f * f * n / (f - n), 0 });
        float pitch = -12.0f * (float)M_PI / 180.0f;
        simd_float3 fwd = simd_normalize((simd_float3){ 0, sinf(pitch), -cosf(pitch) });
        simd_float3 right = simd_normalize(simd_cross(fwd, (simd_float3){ 0, 1, 0 })), up = simd_cross(right, fwd);
        simd_float4x4 view = simd_matrix((simd_float4){ right.x, up.x, -fwd.x, 0 }, (simd_float4){ right.y, up.y, -fwd.y, 0 },
                                         (simd_float4){ right.z, up.z, -fwd.z, 0 }, (simd_float4){ 0, 0, 0, 1 });
        simd_float4x4 viewInv = inverse(view), projInv = inverse(proj);
        float sunA = 50.0f * (float)M_PI / 180.0f;
        simd_float3 sun = { cosf(sunA) * 0.3f, sinf(sunA), -cosf(sunA) * 0.95f };
        sun = simd_normalize(sun);
        simd_float3 sunView = simd_mul(view, (simd_float4){ sun.x, sun.y, sun.z, 0 }).xyz * 100.0f;
        simd_float3 r2 = sun, r0 = { 0, 0, 1 };
        r0 = simd_normalize(r0 - r2 * simd_dot(r0, r2));
        simd_float3 r1 = simd_cross(r2, r0);

        uint8_t *ubo = calloc(1, uboBytes);
        #define SET(name, ptr, bytes) do { NSNumber *o = offsets[@name]; if (o) memcpy(ubo + o.intValue, ptr, bytes); } while (0)
        #define SET4(name, a, b, c, d) do { float v4[4] = { a, b, c, d }; SET(name, v4, 16); } while (0)
        #define SETF(name, v) do { float v1 = (v); SET(name, &v1, 4); } while (0)
        #define SETI(name, v) do { int v1 = (v); SET(name, &v1, 4); } while (0)
        SET("gbufferModelView", &view, 64);
        SET("gbufferModelViewInverse", &viewInv, 64);
        SET("gbufferProjection", &proj, 64);
        SET("gbufferProjectionInverse", &projInv, 64);
        SET4("cameraPosition", 100.5f, 67.0f, 200.5f, 0);
        SET4("sunPosition", sunView.x, sunView.y, sunView.z, 0);
        SET4("moonPosition", -sunView.x, -sunView.y, -sunView.z, 0);
        SET4("shadowLightPosition", sunView.x, sunView.y, sunView.z, 0);
        SET4("pmDepthParams", n / (f - n), n * f / (f - n), n, f);
        SET4("pmDhDepthParams", 0, 0, 0, 0);
        SET4("pmFaceShade", 0.5f, 1.0f, 0.8f, 0.6f);
        SET4("pmSkyClear", 0.5f, 0.7f, 1.0f, 1.0f);
        SET4("vvSun", 1.0f, 0.95f, 0.9f, 1.0f);
        SET4("vvMoon", 0.6f, 0.7f, 1.0f, 0.01f);
        SET4("vvKey", 3.0f, 2.85f, 2.6f, 1.0f);
        SET4("vvZenith", 0.25f, 0.45f, 1.0f, 1.0f);
        SET4("vvHorizon", 0.7f, 0.8f, 1.0f, 0.3f);
        SET4("vvHalo", 0.5f, 8.0f, 0.3f, 0);
        SET4("vvAmbient", 0.5f, 0.6f, 0.8f, 0.01f);
        SET4("vvFog", 150.0f, 1.0f / 42.0f, 0, 0);
        SET4("vvWeather", 0, 0, 1, 0);
        SET4("vvShadowX", r0.x, r0.y, r0.z, 0);
        SET4("vvShadowY", r1.x, r1.y, r1.z, 0);
        SET4("vvShadowZ", r2.x, r2.y, r2.z, 0);
        SET4("vvShadowOrigin", 0.0f, -3.0f, 0.0f, 1.0f);
        SET4("vvShadowParams", 96.0f, 192.0f / 4096.0f, 4096.0f, 0);
        int eye[2] = { 240, 240 };
        SET("eyeBrightnessSmooth", eye, 8);
        SETF("cloudHeight", 192.33f);
        SETF("cloudTime", 37.0f);
        SETF("far", 192.0f);
        SETF("near", n);
        SETF("frameTime", 1.0f / 60.0f);
        SETF("viewWidth", (float)W);
        SETF("viewHeight", (float)H);
        SETI("isEyeInWater", 0);

        // ---- the synthetic inputs
        id<MTLTexture> pmDepthOpaque = makeTex(dev, MTLPixelFormatR32Float, W, H), pmDepth = makeTex(dev, MTLPixelFormatR32Float, W, H);
        id<MTLTexture> pmWorld = makeTex(dev, MTLPixelFormatRGBA16Float, W, H), pmWater = makeTex(dev, MTLPixelFormatRGBA32Float, W, H);
        id<MTLTexture> depth1 = makeTex(dev, MTLPixelFormatR32Float, W, H), depth0 = makeTex(dev, MTLPixelFormatR32Float, W, H);
        id<MTLTexture> depthCopy = makeTex(dev, MTLPixelFormatR32Float, W, H), dh = makeTex(dev, MTLPixelFormatR32Float, 1, 1);
        id<MTLTexture> shadow = makeTex(dev, MTLPixelFormatR32Float, 4096, 4096), out = makeTex(dev, MTLPixelFormatRGBA16Float, W, H);
        MTLTextureDescriptor *ctd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
        id<MTLTexture> cloud = [dev newTextureWithDescriptor:ctd];
        uint8_t cpx[64 * 64 * 4];
        srand(7);
        for (int i = 0; i < 64 * 64; i++) { cpx[i * 4] = cpx[i * 4 + 1] = cpx[i * 4 + 2] = 255; cpx[i * 4 + 3] = (rand() & 1) ? 255 : 0; }
        [cloud replaceRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0 withBytes:cpx bytesPerRow:256];
        {
            MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [gen newFunctionWithName:@"gen_vs"];
            pd.fragmentFunction = [gen newFunctionWithName:@"gen_fs"];
            MTLPixelFormat gf[6] = { MTLPixelFormatR32Float, MTLPixelFormatR32Float, MTLPixelFormatRGBA16Float, MTLPixelFormatRGBA32Float, MTLPixelFormatR32Float, MTLPixelFormatR32Float };
            for (int i = 0; i < 6; i++) pd.colorAttachments[i].pixelFormat = gf[i];
            id<MTLRenderPipelineState> gp = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
            CHECK(gp, "gen pso: %s", err.localizedDescription.UTF8String);
            pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [gen newFunctionWithName:@"gen_vs"];
            pd.fragmentFunction = [gen newFunctionWithName:@"shadow_fs"];
            pd.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
            id<MTLRenderPipelineState> sp = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
            struct { simd_float4x4 pinv, vinv; simd_float4 nf; } g = { projInv, viewInv, { n, f, (float)W, (float)H } };
            id<MTLCommandBuffer> cb = [q commandBuffer];
            render(cb, gp, @[ pmDepthOpaque, pmDepth, pmWorld, pmWater, depth1, depth0 ], @[], nil, &g, sizeof(g));
            render(cb, sp, @[ shadow ], @[], nil, NULL, 0);
            [cb commit];
            [cb waitUntilCompleted];
            NSData *wd = readBack(dev, q, pmWater, 16), *dd = readBack(dev, q, depth1, 4);
            const float *wp = wd.bytes, *dp = dd.bytes;
            long water = 0, sky = 0;
            for (long i = 0; i < (long)W * H; i++) { water += wp[i * 4] > 0.0f; sky += dp[i] >= 1.0f; }
            printf("scene %dx%d: water %.0f%%, sky %.0f%%\n", W, H, 100.0 * water / ((double)W * H), 100.0 * sky / ((double)W * H));
        }

        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:sd];

        // ---- pipelines
        for (int p = 0; p < passCount; p++) {
            Pass *ps = &passList[p];
            MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [lib newFunctionWithName:[NSString stringWithFormat:@"vv_%@_vs", ps->name]];
            pd.fragmentFunction = [lib newFunctionWithName:[NSString stringWithFormat:@"vv_%@_fs", ps->name]];
            CHECK(pd.vertexFunction && pd.fragmentFunction, "functions of %s", ps->name.UTF8String);
            for (NSUInteger i = 0; i < ps->targets.count; i++) {
                NSString *tg = ps->targets[i];
                pd.colorAttachments[i].pixelFormat = [ps->name isEqualToString:@"pm_depth"] ? MTLPixelFormatR32Float
                    : [tg isEqualToString:@"out"] ? MTLPixelFormatRGBA16Float : buffers[tg.intValue].format;
            }
            ps->pso = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
            CHECK(ps->pso, "pso %s: %s", ps->name.UTF8String, err.localizedDescription.UTF8String);
        }

        // ---- frames: every pass in its own command buffer, timed
        const int FRAMES = 40, WARM = 6, REPS = 4;
        double *times = calloc((size_t)passCount * FRAMES, sizeof(double));
        for (int frame = 0; frame < FRAMES; frame++) {
            SETI("frameCounter", frame);
            SETF("frameTimeCounter", 10.0f + frame / 60.0f);
            id<MTLCommandBuffer> cbs[64];
            for (int p = 0; p < passCount; p++) {
                Pass *ps = &passList[p];
                NSMutableArray<id<MTLTexture>> *tex = [NSMutableArray array];
                for (NSString *s in ps->slots) {
                    id<MTLTexture> x = nil;
                    if ([s hasPrefix:@"colortex"]) { int i = [s substringFromIndex:8].intValue; CHECK(have[i], "buffer %d", i); x = buffers[i].tex[buffers[i].cur]; }
                    else if ([s isEqualToString:@"depthtex0"]) x = depth0;
                    else if ([s isEqualToString:@"depthtex1"]) x = depth1;
                    else if ([s isEqualToString:@"pmDepth"]) x = [ps->name isEqualToString:@"pm_depth"] ? pmDepthOpaque : pmDepth;
                    else if ([s isEqualToString:@"pmDhDepth"]) x = dh;
                    else if ([s isEqualToString:@"pmWorld"]) x = pmWorld;
                    else if ([s isEqualToString:@"pmWater"]) x = pmWater;
                    else if ([s isEqualToString:@"shadowtex0"]) x = shadow;
                    else if ([s isEqualToString:@"cloudTex"]) x = cloud;
                    CHECK(x, "texture %s of %s", s.UTF8String, ps->name.UTF8String);
                    [tex addObject:x];
                }
                NSMutableArray<id<MTLTexture>> *targets = [NSMutableArray array];
                int flips[8], flipCount = 0;
                for (NSString *tg in ps->targets) {
                    if ([ps->name isEqualToString:@"pm_depth"]) { [targets addObject:depthCopy]; continue; }
                    if ([tg isEqualToString:@"out"]) { [targets addObject:out]; continue; }
                    int i = tg.intValue;
                    bool reads = [ps->slots containsObject:[NSString stringWithFormat:@"colortex%d", i]];
                    [targets addObject:buffers[i].tex[reads ? 1 - buffers[i].cur : buffers[i].cur]];
                    if (reads) flips[flipCount++] = i;
                }
                // REPS draws of the same pass (same inputs, same targets) in one command buffer, alone on the GPU
                cbs[p] = [q commandBuffer];
                for (int r = 0; r < REPS; r++) render(cbs[p], ps->pso, targets, tex, smp, ubo, uboBytes);
                [cbs[p] commit];
                [cbs[p] waitUntilCompleted];
                for (int k = 0; k < flipCount; k++) buffers[flips[k]].cur ^= 1;
            }
            for (int p = 0; p < passCount; p++) {
                CHECK(cbs[p].status == MTLCommandBufferStatusCompleted, "pass %s failed: %s", passList[p].name.UTF8String, cbs[p].error.localizedDescription.UTF8String);
                times[p * FRAMES + frame] = (cbs[p].GPUEndTime - cbs[p].GPUStartTime) * 1000.0 / REPS;
            }
        }
        double total = 0.0, totalMed = 0.0;
        for (int p = 0; p < passCount; p++) {
            double *s = times + p * FRAMES + WARM;
            int m = FRAMES - WARM;
            for (int i = 1; i < m; i++) for (int j = i; j > 0 && s[j - 1] > s[j]; j--) { double x = s[j]; s[j] = s[j - 1]; s[j - 1] = x; }
            // the fastest frame: the GPU is shared with whatever else runs (a game in the background), the minimum is the pass's own cost
            total += s[0];
            totalMed += s[m / 2];
            printf("%-12s %7.3f ms (median %.3f)\n", passList[p].name.UTF8String, s[0], s[m / 2]);
        }
        printf("%-12s %7.3f ms (median %.3f)\n", "total", total, totalMed);

        NSData *pic = readBack(dev, q, out, 8);
        if (dump) [pic writeToFile:@(dump) atomically:YES];
        if (dumpBuf && dumpIndex >= 0 && have[dumpIndex] && buffers[dumpIndex].format == MTLPixelFormatRGBA16Float)
            [readBack(dev, q, buffers[dumpIndex].tex[buffers[dumpIndex].cur], 8) writeToFile:@(dumpBuf) atomically:YES];
        if (ref) {
            NSData *r = [NSData dataWithContentsOfFile:@(ref)];
            CHECK(r && r.length == pic.length, "reference size differs");
            const __fp16 *a = pic.bytes, *b = r.bytes;
            double sum = 0.0, worst = 0.0;
            long over = 0, count = (long)W * H;
            for (long i = 0; i < count; i++) {
                double d = 0.0;
                for (int c = 0; c < 3; c++) d = fmax(d, fabs((double)a[i * 4 + c] - (double)b[i * 4 + c]) * 255.0);
                sum += d;
                worst = fmax(worst, d);
                over += d > 2.0;
            }
            printf("vs reference: mean %.3f, max %.1f levels of 255, %.3f%% of pixels more than 2 levels off\n", sum / count, worst, 100.0 * over / count);
        }
    }
    return 0;
}
