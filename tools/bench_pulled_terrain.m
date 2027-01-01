// Headless GPU benchmark for the 26.4 vertex pulled core/terrain shader, as translated by tools/DumpTerrainMsl.java (vanilla).
// Sections of 16^3 with per section draws, solid then cutout in one pass. Measures vertex stage rewrites and cutout draw order,
// and compares colour and depth of every variant with the first.
//
//   clang -fobjc-arc -O2 -framework Metal -framework Foundation tools/bench_pulled_terrain.m -o build/bench_pulled_terrain
//   build/bench_pulled_terrain VMSL_DIR [vertex|order] [fly|ground] [frames]
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include "terrain_bench.h"

enum { SOLID = 0, CUTOUT = 1 };
typedef struct { int32_t cameraBlockPos[3]; float glintAlpha; float cameraOffset[3]; float gameTime; float screenSize[2]; int32_t menuBlur; int32_t useRgss; } Globals;
typedef struct { float proj[16]; } Projection;
typedef struct { float mv[16]; int32_t texSize[2]; int32_t pad[2]; } TerrainUniform;
typedef struct { float color[4]; float envStart, envEnd, rdStart, rdEnd, skyEnd, cloudsEnd; float pad[2]; } Fog;
typedef struct { int32_t chunk[3]; float visibility; int32_t offsets[2]; } Section;
typedef struct { uint32_t a[4], b[4]; } Face;
typedef struct { float t[4][8]; } Baked; // 8 texels: per corner xyzu, then v

static id<MTLTexture> makeAtlas(id<MTLDevice> dev, id<MTLCommandQueue> q, int kind) {
    const int size = 1024, levels = 5;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:size height:size mipmapped:NO];
    td.mipmapLevelCount = levels; td.storageMode = MTLStorageModeShared; td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> staging = [dev newTextureWithDescriptor:td];
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> atlas = [dev newTextureWithDescriptor:td];
    uint8_t *prev = NULL; int prevSize = 0;
    for (int level = 0; level < levels; level++) {
        int s = size >> level; uint8_t *px = malloc((size_t)s * s * 4);
        if (level == 0) {
            for (int ty = 0; ty < 64; ty++) for (int tx = 0; tx < 64; tx++) {
                float br = 0.25f + 0.6f * frand(), bg = 0.25f + 0.6f * frand(), bb = 0.2f + 0.6f * frand();
                BOOL holes = kind == CUTOUT && ty >= 1;
                uint8_t tileAlpha = 255;
                for (int y = 0; y < 16; y++) for (int x = 0; x < 16; x++) {
                    float n = 0.75f + 0.25f * frand(); uint8_t *p = px + (((size_t)(ty * 16 + y)) * s + tx * 16 + x) * 4;
                    p[0] = (uint8_t)(255.0f * fminf(1.0f, br * n)); p[1] = (uint8_t)(255.0f * fminf(1.0f, bg * n));
                    p[2] = (uint8_t)(255.0f * fminf(1.0f, bb * n)); p[3] = (holes && frand() < 0.35f) ? 0 : tileAlpha;
                }
            }
        } else {
            for (int y = 0; y < s; y++) for (int x = 0; x < s; x++) for (int c = 0; c < 4; c++) {
                int sum = prev[((2 * y) * prevSize + 2 * x) * 4 + c] + prev[((2 * y) * prevSize + 2 * x + 1) * 4 + c]
                        + prev[((2 * y + 1) * prevSize + 2 * x) * 4 + c] + prev[((2 * y + 1) * prevSize + 2 * x + 1) * 4 + c];
                px[(y * s + x) * 4 + c] = (uint8_t)((sum + 2) / 4);
            }
        }
        [staging replaceRegion:MTLRegionMake2D(0, 0, s, s) mipmapLevel:level withBytes:px bytesPerRow:(NSUInteger)s * 4];
        free(prev); prev = px; prevSize = s;
    }
    free(prev);
    id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:staging toTexture:atlas]; [blit endEncoding]; [cb commit]; [cb waitUntilCompleted];
    return atlas;
}


#define N 448
#define SEC 16
#define COLS (N / SEC)
#define YS 4
typedef struct { NSMutableData *faces; uint32_t count, first; } Bucket;
static Bucket bucket[2][COLS][YS][COLS];
static Baked baked[512];
static int bakedCount;

static int bakedQuad(const float c[4][3], int tile) {
    for (int i = 0; i < bakedCount; i++) {
        BOOL same = YES;
        for (int j = 0; j < 4; j++) if (baked[i].t[j][0] != c[j][0] || baked[i].t[j][1] != c[j][1] || baked[i].t[j][2] != c[j][2]) { same = NO; break; }
        if (same && baked[i].t[0][3] == (tile % 64) * 16.0f / 1024.0f && baked[i].t[2][4] == (tile / 64) * 16.0f / 1024.0f) return i;
    }
    if (bakedCount >= 512) { fprintf(stderr, "too many templates\n"); exit(2); }
    Baked *q = &baked[bakedCount]; memset(q, 0, sizeof *q);
    int tx = tile % 64, ty = tile / 64;
    float us[4] = {tx * 16.0f, (tx + 1) * 16.0f, (tx + 1) * 16.0f, tx * 16.0f}, vs[4] = {(ty + 1) * 16.0f, (ty + 1) * 16.0f, ty * 16.0f, ty * 16.0f};
    for (int j = 0; j < 4; j++) { memcpy(q->t[j], c[j], 12); q->t[j][3] = us[j] / 1024.0f; q->t[j][4] = vs[j] / 1024.0f; }
    return bakedCount++;
}

static void addFace(int layer, int x, int y, int z, const float c[4][3], int tile, float shade) {
    Bucket *b = &bucket[layer][x / SEC][y / SEC][z / SEC];
    if (!b->faces) b->faces = [NSMutableData new];
    Face f; memset(&f, 0, sizeof f);
    int lx = x % SEC, ly = y % SEC, lz = z % SEC;
    f.a[0] = (uint32_t)(lx * 15 + 7) | (uint32_t)(ly * 15 + 7) << 8 | (uint32_t)(lz * 15 + 7) << 16;
    uint32_t s = (uint32_t)(255 * shade); f.a[1] = 0xFFu | s << 8 | s << 16 | s << 24;
    f.a[2] = 0xFFFFFFFFu;
    uint32_t light = (rnd() & 0xF0) | 0x0F, sky = (rnd() & 0xF0) | 0x0F, l = light | sky << 8;
    f.a[3] = l | l << 16; f.b[0] = l | l << 16; f.b[1] = (uint32_t)bakedQuad(c, tile);
    [b->faces appendBytes:&f length:sizeof f]; b->count++;
}

static void cube(int layer, int x, int y, int z, int dir, int tile) {
    float cc[5][4][3] = {{{0,1,0},{1,1,0},{1,1,1},{0,1,1}}, {{1,0,0},{1,0,1},{1,1,1},{1,1,0}}, {{0,0,1},{0,0,0},{0,1,0},{0,1,1}},
                         {{1,0,1},{0,0,1},{0,1,1},{1,1,1}}, {{0,0,0},{1,0,0},{1,1,0},{0,1,0}}};
    addFace(layer, x, y, z, cc[dir], tile, dir == 0 ? 1.0f : (dir < 3 ? 0.8f : 0.65f));
}

static void buildScene(void) {
    // Solid: heightfield tops and exposed sides. Cutout: plants on the ground and leaf clusters above it.
    for (int z = 0; z < N; z++) for (int x = 0; x < N; x++) {
        int h = (int)terrainHeight(x, z);
        int n[4] = {x + 1 < N ? (int)terrainHeight(x + 1, z) : h, x > 0 ? (int)terrainHeight(x - 1, z) : h,
                    z + 1 < N ? (int)terrainHeight(x, z + 1) : h, z > 0 ? (int)terrainHeight(x, z - 1) : h};
        cube(SOLID, x, h - 1, z, 0, (int)(rnd() % 32));
        for (int dir = 1; dir < 5; dir++) for (int y = n[dir - 1] > h - 6 ? n[dir - 1] : h - 6; y < h; y++) if (y >= 0) cube(SOLID, x, y, z, dir, (int)(rnd() % 32));
        if (rnd() % 7 == 0) {
            float p[2][4][3] = {{{0.15f,0,0.15f},{0.85f,0,0.85f},{0.85f,1,0.85f},{0.15f,1,0.15f}}, {{0.85f,0,0.15f},{0.15f,0,0.85f},{0.15f,1,0.85f},{0.85f,1,0.15f}}};
            int tile = 64 + (int)(rnd() % 8);
            for (int k = 0; k < 2; k++) addFace(CUTOUT, x, h, z, p[k], tile, 1.0f);
        }
    }
    for (int tz = 6; tz < N - 6; tz += 17) for (int tx = 6; tx < N - 6; tx += 17) {
        int cx = tx + (int)(rnd() % 3) - 1, cz = tz + (int)(rnd() % 3) - 1, base = (int)terrainHeight(cx, cz) + 3;
        for (int dy = 0; dy < 4; dy++) for (int dz = -2; dz <= 2; dz++) for (int dx = -2; dx <= 2; dx++) {
            int y = base + dy; if (y >= YS * SEC) continue;
            for (int dir = 0; dir < 5; dir++) cube(CUTOUT, cx + dx, y, cz + dz, dir, 72 + (int)(rnd() % 8));
        }
    }
}

typedef struct { float key; int section; uint32_t count; } Draw;
static int cmpDraw(const void *a, const void *b) { float x = ((const Draw *)a)->key, y = ((const Draw *)b)->key; return (x > y) - (x < y); }
static int cmpDouble(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return (x > y) - (x < y); }

static id<MTLRenderPipelineState> terrainPipe(id<MTLDevice> dev, NSString *vs, NSString *fs, NSString *label) {
    id<MTLLibrary> lv = library(dev, vs, NO, label), lf = library(dev, fs, NO, label);
    MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new]; BOOL one = YES; [cv setConstantValue:&one type:MTLDataTypeBool atIndex:77];
    NSError *e = nil;
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lv newFunctionWithName:@"main0"]; pd.fragmentFunction = [lf newFunctionWithName:@"main0" constantValues:cv error:&e];
    if (!pd.fragmentFunction) { fprintf(stderr, "fs %s\n", e.localizedDescription.UTF8String); exit(2); }
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm; pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
    vd.layouts[16].stride = sizeof(Section); vd.layouts[16].stepFunction = MTLVertexStepFunctionPerInstance;
    vd.attributes[0].format = MTLVertexFormatInt3; vd.attributes[1].format = MTLVertexFormatFloat; vd.attributes[1].offset = 12;
    vd.attributes[2].format = MTLVertexFormatInt2; vd.attributes[2].offset = 16;
    for (int i = 0; i < 3; i++) vd.attributes[i].bufferIndex = 16;
    pd.vertexDescriptor = vd;
    id<MTLRenderPipelineState> s = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
    if (!s) { fprintf(stderr, "pipeline %s: %s\n", label.UTF8String, e.localizedDescription.UTF8String); exit(2); }
    return s;
}

static NSString *swap(NSString *s, NSString *a, NSString *b) {
    if (![s containsString:a]) { fprintf(stderr, "rewrite target missing: %s\n", a.UTF8String); exit(2); }
    return [s stringByReplacingOccurrencesOfString:a withString:b];
}

typedef struct { const char *name; int vertex; int order[2]; } Variant; // order: 0 near first, 1 far first, 2 random, 3 section rings

int main(int argc, char **argv) { @autoreleasepool {
    if (argc < 2) { fprintf(stderr, "usage: bench_pulled_terrain VMSL_DIR [vertex|order] [fly|ground] [frames]\n"); return 1; }
    NSString *dir = [NSString stringWithUTF8String:argv[1]];
    BOOL orderMode = argc > 2 && !strcmp(argv[2], "order"), fly = argc < 4 || strcmp(argv[3], "ground");
    int frames = argc > 4 ? atoi(argv[4]) : 40, width = getenv("PM_SMALL") ? 294 : 2940, height = getenv("PM_SMALL") ? 184 : 1846;
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice(); id<MTLCommandQueue> queue = [dev newCommandQueue];
    buildScene();

    // One texel buffer: baked quad table first, then every section's faces.
    NSMutableData *texels = [NSMutableData new];
    for (int i = 0; i < bakedCount; i++) [texels appendBytes:&baked[i] length:sizeof(Baked)];
    Section *sections = calloc(COLS * YS * COLS, sizeof(Section));
    uint32_t totals[2] = {0, 0}, maxFaces = 0;
    static Section inst[2][COLS * YS * COLS];
    for (int l = 0; l < 2; l++) for (int x = 0; x < COLS; x++) for (int y = 0; y < YS; y++) for (int z = 0; z < COLS; z++) {
        Bucket *b = &bucket[l][x][y][z]; int s = (x * YS + y) * COLS + z;
        inst[l][s] = (Section){{x * SEC, y * SEC, z * SEC}, 1.0f, {(int32_t)(texels.length / 16), 0}};
        if (!b->count) continue;
        [texels appendData:b->faces]; totals[l] += b->count; if (b->count > maxFaces) maxFaces = b->count;
    }
    printf("device %s, %dx%d, %s: %u solid quads, %u cutout quads\n", dev.name.UTF8String, width, height, fly ? "fly" : "ground", totals[0], totals[1]);
    id<MTLBuffer> tbuf = [dev newBufferWithBytes:texels.bytes length:texels.length options:MTLResourceStorageModeShared];
    MTLTextureDescriptor *tbd = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatRGBA32Uint width:texels.length / 16
        resourceOptions:MTLResourceStorageModeShared usage:MTLTextureUsageShaderRead];
    id<MTLTexture> ttex = [tbuf newTextureWithDescriptor:tbd offset:0 bytesPerRow:texels.length];
    id<MTLBuffer> instBuf = [dev newBufferWithBytes:inst length:sizeof inst options:MTLResourceStorageModeShared];
    uint32_t *indices = malloc((size_t)maxFaces * 24);
    for (uint32_t q = 0; q < maxFaces; q++) { uint32_t b = q * 4, *p = indices + q * 6; p[0] = b; p[1] = b + 1; p[2] = b + 2; p[3] = b; p[4] = b + 2; p[5] = b + 3; }
    id<MTLBuffer> ibuf = [dev newBufferWithBytes:indices length:(size_t)maxFaces * 24 options:MTLResourceStorageModeShared]; free(indices);

    float cam[3] = {N * 0.5f + 0.3f, fly ? 80.0f : (float)terrainHeight(N / 2, N / 2) + 2.6f, N * 0.5f + 0.7f}, yaw = 0.45f, pitch = (fly ? 35.0f : 6.0f) * (float)M_PI / 180.0f;
    float f = 1.0f / tanf(35.0f * (float)M_PI / 180.0f), nearZ = 0.05f, farZ = 1024.0f;
    float fwd[3] = {sinf(yaw) * cosf(pitch), -sinf(pitch), -cosf(yaw) * cosf(pitch)};
    float right[3] = {-fwd[2], 0, fwd[0]}; float rl = sqrtf(right[0] * right[0] + right[2] * right[2]); right[0] /= rl; right[2] /= rl;
    float up[3] = {right[1] * fwd[2] - right[2] * fwd[1], right[2] * fwd[0] - right[0] * fwd[2], right[0] * fwd[1] - right[1] * fwd[0]};
    Projection proj; memset(&proj, 0, sizeof proj);
    proj.proj[0] = f * height / width; proj.proj[5] = f; proj.proj[10] = farZ / (nearZ - farZ); proj.proj[11] = -1; proj.proj[14] = nearZ * farZ / (nearZ - farZ);
    TerrainUniform tu; memset(&tu, 0, sizeof tu);
    float rot[3][3] = {{right[0], right[1], right[2]}, {up[0], up[1], up[2]}, {-fwd[0], -fwd[1], -fwd[2]}};
    for (int r = 0; r < 3; r++) for (int c = 0; c < 3; c++) tu.mv[c * 4 + r] = rot[r][c];
    tu.mv[15] = 1; tu.texSize[0] = tu.texSize[1] = 1024;
    Globals g; memset(&g, 0, sizeof g);
    for (int i = 0; i < 3; i++) { g.cameraBlockPos[i] = (int32_t)floorf(cam[i]); g.cameraOffset[i] = -(cam[i] - floorf(cam[i])); }
    g.screenSize[0] = width; g.screenSize[1] = height; g.useRgss = 1;
    Fog fog; memset(&fog, 0, sizeof fog);
    fog.color[0] = 0.70f; fog.color[1] = 0.80f; fog.color[2] = 1.0f; fog.color[3] = 1.0f;
    fog.envStart = 1.0e6f; fog.envEnd = 1.0e6f + 1.0f; fog.rdStart = 179.0f; fog.rdEnd = 224.0f; fog.skyEnd = 224.0f; fog.cloudsEnd = 400.0f;

    // Draw lists for each order. Sections are culled like the game would (bounding sphere against the view).
    static Draw draws[4][2][COLS * YS * COLS]; static int drawCount[2];
    uint32_t seed = 7;
    for (int l = 0; l < 2; l++) for (int x = 0; x < COLS; x++) for (int y = 0; y < YS; y++) for (int z = 0; z < COLS; z++) {
        Bucket *b = &bucket[l][x][y][z]; if (!b->count) continue;
        float d[3] = {x * SEC + 8 - cam[0], y * SEC + 8 - cam[1], z * SEC + 8 - cam[2]};
        float zc = d[0] * fwd[0] + d[1] * fwd[1] + d[2] * fwd[2], xc = d[0] * right[0] + d[2] * right[2], yc = d[0] * up[0] + d[1] * up[1] + d[2] * up[2];
        float ty = 1.0f / f, tx = ty * width / height, r = 13.9f;
        if (zc < -r || fabsf(xc) > zc * tx + r * sqrtf(1 + tx * tx) || fabsf(yc) > zc * ty + r * sqrtf(1 + ty * ty)) continue;
        int s = (x * YS + y) * COLS + z, n = drawCount[l]++;
        float dist = d[0] * d[0] + d[1] * d[1] + d[2] * d[2];
        seed = seed * 1664525u + 1013904223u;
        float ring = fabsf(floorf(d[0] / 16 + 0.5f)) + fabsf(floorf(d[1] / 16 + 0.5f)) + fabsf(floorf(d[2] / 16 + 0.5f));
        float keys[4] = {dist, -dist, (float)(seed >> 8), ring};
        for (int o = 0; o < 4; o++) draws[o][l][n] = (Draw){keys[o], s, b->count};
    }
    for (int o = 0; o < 4; o++) for (int l = 0; l < 2; l++) qsort(draws[o][l], drawCount[l], sizeof(Draw), cmpDraw);
    printf("draws: %d solid, %d cutout\n", drawCount[0], drawCount[1]);

    id<MTLTexture> atlas = makeAtlas(dev, queue, CUTOUT), light = makeLightmap(dev);
    // Solid tiles (rows below the cutout tiles) must be opaque: the solid pipeline never discards, so holes there only affect colour alpha.
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear; sd.mipFilter = MTLSamplerMipFilterLinear; sd.lodMaxClamp = 4;
    id<MTLSamplerState> blockSampler = [dev newSamplerStateWithDescriptor:sd];
    sd.mipFilter = MTLSamplerMipFilterNotMipmapped;
    id<MTLSamplerState> lightSampler = [dev newSamplerStateWithDescriptor:sd];
    MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:width height:height mipmapped:NO];
    cd.storageMode = MTLStorageModePrivate; cd.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> color = [dev newTextureWithDescriptor:cd];
    cd.pixelFormat = MTLPixelFormatDepth32Float; id<MTLTexture> depth = [dev newTextureWithDescriptor:cd];
    MTLDepthStencilDescriptor *dsd = [MTLDepthStencilDescriptor new]; dsd.depthCompareFunction = MTLCompareFunctionLess; dsd.depthWriteEnabled = YES;
    id<MTLDepthStencilState> depthState = [dev newDepthStencilStateWithDescriptor:dsd];
    NSUInteger pixels = (NSUInteger)width * height;
    id<MTLBuffer> colorOut = [dev newBufferWithLength:pixels * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> depthOut = [dev newBufferWithLength:pixels * 4 options:MTLResourceStorageModeShared];

    NSString *vsS = readFile([dir stringByAppendingPathComponent:@"vsolid-eo-vertex.metal"]), *fsS = readFile([dir stringByAppendingPathComponent:@"vsolid-eo-fragment.metal"]);
    NSString *vsC = readFile([dir stringByAppendingPathComponent:@"vcutout-eo-vertex.metal"]), *fsC = readFile([dir stringByAppendingPathComponent:@"vcutout-eo-fragment.metal"]);
    NSString *(^rewrite)(NSString *, int) = ^NSString *(NSString *s, int v) {
        if (v != 2) { // shipped: MetalShaderTranslator.promoteDirectTexelBuffers turns texel reads into plain buffer loads
            s = swap(s, @"texture_buffer<uint> vertexBuffer", @"const device uint4* vertexBuffer");
            s = swap(s, @"texture_buffer<uint> TerrainVertexBuffer [[texture(3)]]", @"const device uint4* TerrainVertexBuffer [[buffer(4)]]");
            NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"vertexBuffer\\.read\\(uint\\(((?:\\([^()]*\\)|[^()])*)\\)\\)" options:0 error:nil];
            s = [re stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@"vertexBuffer[uint($1)]"];
        }
        if (v == 3) s = swap(s, @"vertexData.color * sample_lightmap(Sampler2, Sampler2Smplr, param_4)", @"vertexData.color * float4(param_4, 1.0, 1.0)"); // upper bound only
        if (v == 4) { // upper bound only: no fog distances or fade
            s = swap(s, @"fog_spherical_distance(param_2)", @"param_2.x"); s = swap(s, @"fog_cylindrical_distance(param_3)", @"param_3.z");
            s = swap(s, @"float dist = length(pos);", @"float dist = pos.x;");
        }
        return s;
    };
    Variant vertexVariants[] = {{"shipped (buffer loads)", 0, {0, 0}}, {"texel buffer reads (before 1.3.0)", 2, {0, 0}}, {"A/A shipped", 0, {0, 0}},
        {"no lightmap sample (bound, wrong)", 3, {0, 0}}, {"no fog distance math (bound, wrong)", 4, {0, 0}}};
    Variant orderVariants[] = {{"near first (both)", 0, {0, 0}}, {"section rings, like the occlusion BFS", 0, {3, 3}}, {"cutout far first", 0, {0, 1}},
        {"cutout random", 0, {0, 2}}, {"solid far first", 0, {1, 0}}};
    Variant *variants = orderMode ? orderVariants : vertexVariants; int count = 5;
    static id<MTLRenderPipelineState> states[5][2];
    for (int v = 0; v < count; v++) {
        states[v][0] = terrainPipe(dev, rewrite(vsS, variants[v].vertex), fsS, @"solid");
        states[v][1] = terrainPipe(dev, rewrite(vsC, variants[v].vertex), fsC, @"cutout");
    }
    void (^render)(int, BOOL, double *) = ^(int v, BOOL readback, double *ms) {
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = color; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0.55, 0.7, 1.0, 1.0);
        rp.depthAttachment.texture = depth; rp.depthAttachment.loadAction = MTLLoadActionClear; rp.depthAttachment.clearDepth = 1.0; rp.depthAttachment.storeAction = MTLStoreActionStore;
        for (int rep = 0, reps = readback ? 1 : 8; rep < reps; rep++) { // several passes per command buffer keep the GPU clock steady
        id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
        [enc setDepthStencilState:depthState];
        [enc setVertexBytes:&proj length:sizeof proj atIndex:1]; [enc setVertexBytes:&tu length:sizeof tu atIndex:2]; [enc setVertexBytes:&g length:sizeof g atIndex:3];
        [enc setVertexBuffer:tbuf offset:0 atIndex:4];
        [enc setVertexTexture:light atIndex:1]; [enc setVertexSamplerState:lightSampler atIndex:1]; [enc setVertexTexture:ttex atIndex:3];
        [enc setFragmentBytes:&g length:sizeof g atIndex:0]; [enc setFragmentBytes:&tu length:sizeof tu atIndex:2]; [enc setFragmentBytes:&fog length:sizeof fog atIndex:3];
        [enc setFragmentTexture:atlas atIndex:0]; [enc setFragmentSamplerState:blockSampler atIndex:0];
        [enc setVertexBuffer:instBuf offset:0 atIndex:16];
        for (int l = 0; l < 2; l++) {
            [enc setRenderPipelineState:states[v][l]];
            const Draw *list = draws[variants[v].order[l]][l];
            for (int i = 0; i < drawCount[l]; i++) {
                [enc drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexCount:list[i].count * 6 indexType:MTLIndexTypeUInt32 indexBuffer:ibuf
                    indexBufferOffset:0 instanceCount:1 baseVertex:0 baseInstance:(NSUInteger)(l * COLS * YS * COLS + list[i].section)];
            }
        }
        [enc endEncoding];
        }
        if (readback) {
            id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
            [blit copyFromTexture:color sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(width, height, 1)
                toBuffer:colorOut destinationOffset:0 destinationBytesPerRow:width * 4 destinationBytesPerImage:pixels * 4];
            [blit copyFromTexture:depth sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(width, height, 1)
                toBuffer:depthOut destinationOffset:0 destinationBytesPerRow:width * 4 destinationBytesPerImage:pixels * 4 options:MTLBlitOptionDepthFromDepthStencil];
            [blit endEncoding];
        }
        [cb commit]; [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) { fprintf(stderr, "failed: %s\n", cb.error.description.UTF8String); exit(3); }
        if (ms) *ms = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0 / 8.0;
    };
    uint8_t *ref = malloc(pixels * 4); uint32_t *refD = malloc(pixels * 4);
    for (int v = 0; v < count; v++) {
        render(v, YES, NULL);
        const uint8_t *c = colorOut.contents; const uint32_t *d = depthOut.contents;
        if (!v) { memcpy(ref, c, pixels * 4); memcpy(refD, d, pixels * 4); NSUInteger covered = 0; for (NSUInteger i = 0; i < pixels; i++) { float z; memcpy(&z, &d[i], 4); covered += z < 1.0f; } printf("covered %.0f%%\n", 100.0 * covered / pixels); }
        int maxDiff = 0; NSUInteger differ = 0, depthDiffer = 0;
        for (NSUInteger i = 0; i < pixels; i++) {
            int m = 0; for (int k = 0; k < 4; k++) { int x = abs((int)c[i * 4 + k] - (int)ref[i * 4 + k]); if (x > m) m = x; }
            if (m > maxDiff) maxDiff = m; differ += m > 0; depthDiffer += d[i] != refD[i];
        }
        printf("  diff %-40s max %3d, pixels %lu, depth %lu\n", variants[v].name, maxDiff, (unsigned long)differ, (unsigned long)depthDiffer);
    }
    double *samples = calloc((size_t)5 * frames, sizeof(double));
    for (int round = -3; round < frames; round++) for (int k = 0; k < count; k++) {
        int v = (round & 1) ? count - 1 - k : k; double ms = 0;
        @autoreleasepool { render(v, NO, &ms); }
        if (round >= 0) samples[v * frames + round] = ms;
    }
    double base = 0;
    for (int v = 0; v < count; v++) {
        double *a = samples + v * frames; qsort(a, frames, sizeof(double), cmpDouble);
        double m = a[frames / 2]; if (!v) base = m;
        printf("  %-40s median %7.3f ms [p10 %.3f p90 %.3f] %+6.1f%%\n", variants[v].name, m, a[frames / 10], a[frames * 9 / 10], 100.0 * (m - base) / base);
    }
    return 0;
} }
