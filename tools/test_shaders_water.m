// Offscreen regression for the Shaders phase 8 water, on the real entry points (the file includes puremetal.m), Metal 3 and Metal 4; run it with the debug layer.
// Inputs: PM_WATER_DIR (tools/TestCloudModel.java and tools/TestWaterModel.java both write their scene blocks there: sky, grading and clouds per scene, and
// water-<scene>.bin), PM_WATER_MSL (the SPIRV-Cross dumps of the vanilla and Sodium terrain shaders with the water patch applied by tools/TestWaterMarkPatch.java:
// v/ and s/ with *-fragment-water.metal and *-fragment-water-discard.metal; tools/DumpTerrainMsl.java writes them with the game's device macros, the
// classic translucent shape and all three OIT stages included, so every variant the game builds is compiled here). The world is an analytic scene (a seabed sloping away from a shore, a pillar standing
// in the water, an optional floating box and glass pane) drawn like the game: opaque, the light pass with the sky, the cloud shadow, the water prep, the clouds,
// then the translucent water draw (the vanilla look, marking through the same helper the patch inserts), then P1.5 (pm_shaders_water). Checks:
//   1. T: every patched vanilla and Sodium fragment compiles, marks the water sprite (depth key, tint, light, face) and never the glass sprite; the discard variant
//      discards exactly the water;
//   2. something in front of the water (glass, the pillar, the floating box) and every non-water pixel are untouched, bit for bit;
//   3. the OIT path (marks with discard, P1.5 with the depth attachment) gives the classic path's water;
//   4. waves: sub-pixel camera moves and one frame of time change the water little, and no more far away than near (no shimmer);
//   5. SSR (High): nothing in front of the water leaks into its reflection, and the reflection is never brighter than what it reflects;
//      the Hi-Z gate: a frame without water skips the next frame's pyramid, the first frame with water again reflects the sky only, the second is the steady frame;
//   6. Fresnel: the reflected fraction follows the tuned water curve at steep and grazing angles;
//   7. glint: zero under a cloud shadow, zero at new moon night, present at noon and under a full moon;
//   8. absorption: transmittance decreases monotonically as the water gets deeper;
//   9. NaN and infinity are never written (garbage blocks refused, extreme cameras finite);
//  10. GPU cost per pass at 2940 x 1846 with mostly water, Medium and High, interleaved medians (PM_WATER_BENCH=0 skips);
//  11. look images (PM_WATER_OUT): noon ocean, sunset lake, night, rain, shallow river, along the shore; the current look beside the new one, and an overview.
// clang -fobjc-arc -O2 -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface -framework CoreGraphics -framework ImageIO tools/test_shaders_water.m -o /tmp/pm-shaders-water
// MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog PM_WATER_DIR=/path/to/blocks PM_WATER_MSL=/path/to/msl PM_WATER_OUT=/path/to/images /tmp/pm-shaders-water
#include "../src/main/native/puremetal.m"
#include <ImageIO/ImageIO.h>
#include <assert.h>
#include <math.h>
#include <simd/simd.h>
#include <stdio.h>
#include <string.h>

#define CHECK(cond, ...) do { if (!(cond)) { fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); exit(1); } } while (0)

enum { NOON, GOLDEN, SUNSET, NIGHT, RAIN, NEWMOON, NSC };
static const char *NAMES[NSC] = { "noon", "golden", "sunset", "night", "rain", "newmoon" };
typedef struct { PMSkyParams sky; float grade[12]; PMCloudParams cloud[2]; } SceneBlock;
static SceneBlock sb[NSC];
static PMWaterParams wb[NSC];
static PMWaterParams wbUnder; // TestWaterModel's noon block with the camera under water
static NSString *helper;
static int checks;

static void load_blocks(const char *dir) {
    for (int i = 0; i < NSC; i++) {
        char path[1024];
        snprintf(path, sizeof(path), "%s/%s.bin", dir, NAMES[i]);
        FILE *f = fopen(path, "rb");
        CHECK(f && fread(&sb[i], 1, sizeof(SceneBlock), f) == sizeof(SceneBlock), "scene block %s (run TestCloudModel with this directory)", path);
        fclose(f);
        snprintf(path, sizeof(path), "%s/water-%s.bin", dir, NAMES[i]);
        f = fopen(path, "rb");
        CHECK(f && fread(&wb[i], 1, sizeof(PMWaterParams), f) == sizeof(PMWaterParams), "water block %s (run TestWaterModel with this directory)", path);
        fclose(f);
    }
    char path[1024];
    snprintf(path, sizeof(path), "%s/water-under.bin", dir);
    FILE *f = fopen(path, "rb");
    CHECK(f && fread(&wbUnder, 1, sizeof(PMWaterParams), f) == sizeof(PMWaterParams), "water block %s (run TestWaterModel with this directory)", path);
    fclose(f);
}

static NSString *read_text(NSString *path) {
    NSString *s = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    CHECK(s, "missing %s", path.UTF8String);
    return s;
}

// The helper the patch inserts (struct PmWaterInfo .. pm_wm_mark), taken from a patched dump so the scene marks exactly as the game does.
static NSString *extract_helper(NSString *msl) {
    NSRange a = [msl rangeOfString:@"struct PmWaterInfo"];
    NSRange m = [msl rangeOfString:@"pm_wm_mark("];
    CHECK(a.location != NSNotFound && m.location != NSNotFound, "patched dump without the helper");
    NSRange e = [msl rangeOfString:@"\n}\n" options:0 range:NSMakeRange(m.location, msl.length - m.location)];
    return [msl substringWithRange:NSMakeRange(a.location, e.location + 3 - a.location)];
}

static void submit_and_wait(PMDevice *d, uint64_t *seq) {
    pm_submit(d, ++(*seq));
    assert(pm_wait(d, *seq, 10000000000LL) && !pm_device_failed(d));
}

#include "shader_scene.h"
static float luma3(const float *c) { return 0.2126f * c[0] + 0.7152f * c[1] + 0.0722f * c[2]; }
static int cmpd(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }

// ---- 1: T, the patched terrain fragments ------------------------------------------------------------------------------------------------------------------
// A vertex function whose output matches the fragment's main0_in (members copied by location), the left half of the screen with a UV in the still water sprite,
// the right half in the glass sprite (atlas cells of 1/16: still 0, flowing 1, overlay 2, glass 3), on a horizontal plane below the camera.
static NSString *vertex_for(NSString *frag) {
    NSRange a = [frag rangeOfString:@"struct main0_in\n{\n"];
    NSRange b = [frag rangeOfString:@"};" options:0 range:NSMakeRange(a.location, frag.length - a.location)];
    NSString *body = [frag substringWithRange:NSMakeRange(a.location + a.length, b.location - a.location - a.length)];
    NSMutableString *s = [NSMutableString stringWithString:@"#include <metal_stdlib>\nusing namespace metal;\nstruct TV {\n    float4 pos [[position]];\n"];
    [s appendString:body];
    [s appendString:@"};\nvertex TV t_vs(uint vid [[vertex_id]], constant float4 &q [[buffer(0)]]) {\n"
        "  const float2 c[6] = { float2(-1,-1), float2(1,-1), float2(-1,1), float2(-1,1), float2(1,-1), float2(1,1) };\n"
        "  uint h = vid / 6u; float2 p = c[vid % 6u];\n"
        "  float x0 = h == 0u ? -1.0 : 0.0; float2 ndc = float2(x0 + (p.x * 0.5 + 0.5), p.y);\n"
        "  TV o = {};\n  o.pos = float4(ndc, q.x, 1.0);\n"
        "  float2 uv = float2((h == 0u ? 0.5 : 3.5) / 16.0, 0.5 / 16.0);\n"];
    if ([body containsString:@" texCoord0 "]) [s appendString:@"  o.texCoord0 = uv;\n"];
    if ([body containsString:@" v_TexCoord "]) [s appendString:@"  o.v_TexCoord = uv;\n"];
    if ([body containsString:@" vertexColor "]) [s appendString:@"  o.vertexColor = float4(1.0);\n"];
    if ([body containsString:@" v_Color "]) [s appendString:@"  o.v_Color = float4(1.0);\n"];
    if ([body containsString:@" chunkVisibility "]) [s appendString:@"  o.chunkVisibility = 1.0;\n"];
    if ([body containsString:@" v_fadeFactor "]) [s appendString:@"  o.v_fadeFactor = 1.0;\n"];
    [s appendString:@"  o.pmWaterTint = float4(0.25, 0.46, 0.89, 1.0);\n  o.pmWaterLight = float2(3.0 / 16.0, 15.0 / 16.0);\n"
        "  o.pmWaterPos = float3(ndc.x * 8.0, -2.0, -4.0 - ndc.y * 3.0);\n  return o;\n}\n"];
    return s;
}

// Distinct binding indices (the dump tool gives unknown bindings defaults that may collide): every texture, sampler and buffer below 28 of main0 renumbered.
static NSString *renumber(NSString *frag) {
    NSRange f = [frag rangeOfString:@"fragment main0_out main0("];
    NSRange e = [frag rangeOfString:@")\n{\n" options:0 range:NSMakeRange(f.location, frag.length - f.location)];
    NSMutableString *sig = [[frag substringWithRange:NSMakeRange(f.location, e.location - f.location)] mutableCopy];
    for (NSString *kind in @[ @"texture", @"sampler", @"buffer" ]) {
        int next = 0;
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:[NSString stringWithFormat:@"\\[\\[%@\\(([0-9]+)\\)\\]\\]", kind] options:0 error:nil];
        NSArray<NSTextCheckingResult *> *ms = [re matchesInString:sig options:0 range:NSMakeRange(0, sig.length)];
        for (NSTextCheckingResult *m in ms.reverseObjectEnumerator) {
            int v = [[sig substringWithRange:[m rangeAtIndex:1]] intValue];
            if ([kind isEqualToString:@"buffer"] && v >= 28) continue;
            (void)v;
            [sig replaceCharactersInRange:[m rangeAtIndex:1] withString:[NSString stringWithFormat:@"%d", next++]];
        }
    }
    return [[frag substringToIndex:f.location] stringByAppendingString:[sig stringByAppendingString:[frag substringFromIndex:e.location]]];
}

static void test_mark_patch(PMDevice *d, const char *mslDir) {
    id<MTLDevice> dev = DEV_MTL(d);
    id<MTLCommandQueue> q = [dev newCommandQueue];
    const int W = 64, H = 32;
    int files = 0;
    for (NSString *sub in @[ @"v", @"s" ]) {
        NSString *dir = [[NSString stringWithUTF8String:mslDir] stringByAppendingPathComponent:sub];
        for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil]) {
            bool discard = [name hasSuffix:@"-fragment-water-discard.metal"];
            if (!discard && ![name hasSuffix:@"-fragment-water.metal"]) continue;
            NSString *frag = renumber(read_text([dir stringByAppendingPathComponent:name]));
            NSError *err = nil;
            MTLCompileOptions *opt = [MTLCompileOptions new];
            id<MTLLibrary> fl = [dev newLibraryWithSource:frag options:opt error:&err];
            CHECK(fl, "%s: %s", name.UTF8String, err.localizedDescription.UTF8String);
            id<MTLLibrary> vl = [dev newLibraryWithSource:vertex_for(frag) options:opt error:&err];
            CHECK(vl, "%s vertex: %s", name.UTF8String, err.localizedDescription.UTF8String);
            MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [vl newFunctionWithName:@"t_vs"];
            pd.fragmentFunction = [fl newFunctionWithName:@"main0" constantValues:[MTLFunctionConstantValues new] error:&err];
            CHECK(pd.fragmentFunction, "%s main0: %s", name.UTF8String, err.localizedDescription.UTF8String);
            // Color outputs: as many as main0_out has, float formats.
            NSRange o = [frag rangeOfString:@"struct main0_out\n{\n"];
            NSRange oe = [frag rangeOfString:@"};" options:0 range:NSMakeRange(o.location, frag.length - o.location)];
            NSString *outs = [frag substringWithRange:NSMakeRange(o.location, oe.location - o.location)];
            int ncol = 0;
            while ([outs containsString:[NSString stringWithFormat:@"[[color(%d)]]", ncol]]) ncol++;
            CHECK(ncol >= 1, "%s: no color output", name.UTF8String);
            for (int i = 0; i < ncol; i++) pd.colorAttachments[i].pixelFormat = MTLPixelFormatRGBA16Float;
            pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
            id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
            CHECK(ps, "%s pipeline: %s", name.UTF8String, err.localizedDescription.UTF8String);
            id<MTLBuffer> mark = [dev newBufferWithLength:(NSUInteger)W * H * 20 options:MTLResourceStorageModeShared];
            memset(mark.contents, 0, mark.length);
            id<MTLBuffer> zeros = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
            memset(zeros.contents, 0, zeros.length);
            MTLTextureDescriptor *wd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO];
            id<MTLTexture> white = [dev newTextureWithDescriptor:wd];
            uint8_t px[16 * 16 * 4];
            memset(px, 255, sizeof(px));
            [white replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:px bytesPerRow:64];
            id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
            id<MTLTexture> cols[8];
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            for (int i = 0; i < ncol; i++) {
                cols[i] = make_tex(d, MTLPixelFormatRGBA16Float, W, H);
                rp.colorAttachments[i].texture = cols[i];
                rp.colorAttachments[i].loadAction = MTLLoadActionClear;
                rp.colorAttachments[i].clearColor = MTLClearColorMake(0.125, 0.25, 0.5, 1.0);
                rp.colorAttachments[i].storeAction = MTLStoreActionStore;
            }
            rp.depthAttachment.texture = make_tex(d, MTLPixelFormatDepth32Float, W, H);
            rp.depthAttachment.loadAction = MTLLoadActionClear;
            rp.depthAttachment.clearDepth = 0.0;
            rp.depthAttachment.storeAction = MTLStoreActionDontCare;
            struct { float still[4], flow[4], over[4]; uint32_t size[4]; } info = {
                { 0, 0, 1.0f / 16, 1.0f / 16 }, { 1.0f / 16, 0, 2.0f / 16, 1.0f / 16 }, { 2.0f / 16, 0, 3.0f / 16, 1.0f / 16 }, { W, H, 0, 0 } };
            float depthZ = 0.375f;
            float qv[4] = { depthZ, 0, 0, 0 };
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
            [e setRenderPipelineState:ps];
            [e setVertexBytes:qv length:sizeof(qv) atIndex:0];
            for (int i = 0; i < 16; i++) { [e setFragmentBuffer:zeros offset:0 atIndex:(NSUInteger)i]; [e setFragmentTexture:white atIndex:(NSUInteger)i];
                [e setFragmentSamplerState:smp atIndex:(NSUInteger)i]; }
            [e setFragmentBuffer:mark offset:0 atIndex:28];
            [e setFragmentBytes:&info length:sizeof(info) atIndex:29];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:12];
            [e endEncoding];
            id<MTLBuffer> rb = [dev newBufferWithLength:(NSUInteger)W * H * 8 options:MTLResourceStorageModeShared];
            id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
            [bl copyFromTexture:cols[0] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1) toBuffer:rb
                destinationOffset:0 destinationBytesPerRow:W * 8 destinationBytesPerImage:W * H * 8];
            [bl endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            CHECK(cb.status == MTLCommandBufferStatusCompleted, "%s: command buffer failed", name.UTF8String);
            const uint32_t *m = mark.contents;
            const uint16_t *c = rb.contents;
            int water = 0, glass = 0;
            for (int y = 1; y < H - 1; y++) for (int x = 1; x < W - 1; x++) {
                if (x == W / 2 - 1 || x == W / 2) continue;
                uint32_t key = m[(y * W + x) * 3], inf = m[(y * W + x) * 3 + 1];
                if ([name containsString:@"-mask"]) { // the mask is white and 16 x 16: a boat covers that corner
                    CHECK(x >= 16 || y >= 16 || (key == 0u && inf == 0u), "%s: a pixel inside a boat is marked as water", name.UTF8String);
                    water++; glass++;
                    continue;
                }
                float cr = half_to_float(c[(y * W + x) * 4]);
                if (x < W / 2) {
                    float z; memcpy(&z, &key, 4);
                    CHECK(fabsf(z - depthZ) < 1e-6f, "%s: water pixel %d,%d not marked (key %08x)", name.UTF8String, x, y, key);
                    CHECK((inf >> 31) == 1u && ((inf >> 27) & 7u) == 0u && ((inf >> 19) & 15u) == 15u && ((inf >> 23) & 15u) == 3u
                          && (inf & 63u) == 16u && ((inf >> 13) & 63u) == 56u && !(inf & (1u << 30)),
                          "%s: water info %08x (tint, light, face up, still)", name.UTF8String, inf);
                    if (discard) CHECK(cr == 0.125f, "%s: the discard variant drew water (%f)", name.UTF8String, cr);
                    water++;
                } else {
                    CHECK(key == 0u && inf == 0u, "%s: glass pixel %d,%d marked", name.UTF8String, x, y);
                    glass++;
                }
            }
            CHECK(water > 100 && glass > 100, "%s: coverage", name.UTF8String);
            checks += 3;
            files++;
        }
    }
    CHECK(files >= 8, "expected the vanilla and Sodium patched fragments, found %d", files);
    printf("  %s T: %d patched vanilla and Sodium fragments mark water, never glass\n", d->m4 ? "Metal 4" : "Metal 3", files);
}

// ---- the scene ----------------------------------------------------------------------------------------------------------------------------------------------
// Scn: vp; a (water plane y relative to the camera, seabed slope per block along +x, shore x, maximum depth); b (pillar x, z, half width, top y; w > 0 on);
// c (floating box center xyz, half size; w > 0 on); d (glass plane z, half width, flowing water, render distance); e (water tint rgb, vanilla light);
// f (x uniform seabed, y seconds, z debug ground, w unused).
static NSString *scene_source(void) {
    return [[@"#include <metal_stdlib>\nusing namespace metal;\n" PM_SKY_FN stringByAppendingString:helper] stringByAppendingString:@
     "struct V { float4 pos [[position]]; };\n"
     "vertex V scene_vs(uint vid [[vertex_id]]) { float2 p = float2((vid << 1) & 2, vid & 2); V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o; }\n"
     "struct Scn { float4x4 vp; float4 a; float4 b; float4 c; float4 d; float4 e; float4 f; float4 g; };\n"
     "struct SO { float4 color [[color(0)]]; float depth [[depth(any)]]; };\n"
     "float hash2(float2 b);\n"
     "float ground_y(constant Scn &s, float3 p) { float dep = clamp((p.x - s.a.z) * s.a.y, -4.0, s.a.w) - 0.4 * sin(p.z * 0.11) * step(0.5, s.a.y); if (s.f.w > 0.5) dep = floor(dep + 0.5);\n"
     "  float up = 0.0;\n"
     // the forest look (s.g.x > 0): rolling hills and tree columns on the land side of the shore, so the SSR rays meet game-like geometry
     "  if (s.g.x > 0.0) { float ld = -(p.x - s.a.z) * s.a.y; if (ld > 0.0) { float ramp = smoothstep(0.0, 6.0, ld); float2 q = p.xz; up = s.g.x * ramp * (0.5 + 0.5 * sin(q.y * 0.017 + sin(q.x * 0.011) * 2.0)) * (0.4 + 0.6 * smoothstep(0.0, 120.0, ld * 6.0)); float2 c = floor(q / 5.0); float2 fq = fract(q / 5.0) - 0.5; if (hash2(c) > 0.55 && dot(fq, fq) < 0.03) up += 9.0 * ramp; } }\n"
     "  if (s.g.w > 0.5 && p.x > s.g.y) { float k = min(floor(p.x - s.g.y) + 1.0, 20.0); up = max(up, k * s.g.z); }\n"
     "  return s.a.x - dep + up; }\n"
     "float2 box_hit(float3 dir, float3 lo, float3 hi) {\n"
     "  float3 inv = 1.0 / select(dir, float3(1e-9), abs(dir) < 1e-9);\n"
     "  float3 t0 = lo * inv, t1 = hi * inv; float3 a = min(t0, t1), b = max(t0, t1);\n"
     "  float tn = max(max(a.x, a.y), a.z), tf = min(min(b.x, b.y), b.z);\n"
     "  return float2(tn, tf);\n"
     "}\n"
     "float hash2(float2 b) { return fract(sin(dot(b, float2(12.9898, 78.233))) * 43758.5453); }\n"
     // s.g.w == 9: a lake in a world of whole blocks (s.c.xyz: the camera in it), the water a ninth of a block under y = 63: banks one block and one sixteenth
     // lower, a cliff with a waterfall one block in front of it, an island, a sunken block and a boat.
     "float blk_top(float2 c) {\n"
     "  if (c.x < 0.0 || c.x > 23.0 || c.y > 23.0 || c.y < 0.0) return c.y > 23.0 ? 68.0 : c.x < 0.0 && c.y > 12.0 ? 62.9375 : 63.0;\n"
     "  if (c.x < 3.0 && c.y < 6.0 - c.x * 2.0) return 63.0;\n"
     "  if (c.x + c.y >= 37.0) return min(63.0 + (c.x + c.y - 37.0), 66.0);\n" // terraces in a diagonal staircase
     "  if (all(c == float2(9.0, 9.0)) || all(c == float2(10.0, 10.0))) return 63.0;\n"
     "  if (all(c == float2(14.0, 8.0)) || (c.x < 5.0 && c.y < 3.0)) return 62.0;\n" // a sunken block, a sand ledge a block down
     "  return 59.0; }\n"
     "bool blk_fall(float2 c) { return c.y == 23.0 && c.x >= 11.0 && c.x < 13.0; }\n"
     "float4 blk_trace(float3 o, float3 dir, float rd) {\n" // t, then the color
     "  float3 inv = 1.0 / select(dir, float3(1e-6), abs(dir) < 1e-6); float2 c = floor(o.xz); float t = 0.0;\n"
     "  for (int i = 0; i < 400 && t < rd; i++) {\n"
     "    float2 n = (c + step(0.0, dir.xz) - o.xz) * inv.xz; float t1 = min(n.x, n.y), top = blk_top(c), y0 = o.y + dir.y * t;\n"
     "    bool wall = y0 <= top; float th = wall ? t : (top - o.y) * inv.y;\n"
     "    if (wall || (th >= t && th < t1)) { float3 q = floor((o + dir * th - float3(0.0, 0.001, 0.0)) * 16.0); float k = 0.75 + 0.35 * fract(sin(dot(q, float3(12.99, 78.23, 37.7))) * 43758.5);\n"
     "      return float4(th, (top < 62.5 ? float3(0.40, 0.37, 0.27) : wall && y0 < top - 0.19 ? float3(0.24, 0.16, 0.10) : float3(0.17, 0.27, 0.08)) * k * (wall ? 0.6 : 1.0)); }\n"
     "    if (n.x < n.y) c.x += sign(dir.x); else c.y += sign(dir.z);\n"
     "    t = t1;\n"
     "  }\n"
     "  return float4(1e9, 0.0, 0.0, 0.0); }\n"
     "fragment SO opaque_fs(V in [[stage_in]], constant PMSky &k [[buffer(0)]], constant Scn &s [[buffer(1)]]) {\n"
     "  float3 dir = pm_sky_view_dir(in.pos.xy, k);\n"
     "  float rd = s.d.w;\n"
     "  float t = 0.05, tg = 1e9;\n"
     "  float prev = 0.0;\n"
     "  for (int i = 0; i < 600 && t < rd; i++) {\n"
     "    float3 p = dir * t;\n"
     "    if (p.y < ground_y(s, p)) {\n"
     "      float lo = prev, hi = t;\n"
     "      for (int j = 0; j < 12; j++) { float m = 0.5 * (lo + hi); float3 q = dir * m; if (q.y < ground_y(s, q)) hi = m; else lo = m; }\n"
     "      tg = hi; break;\n"
     "    }\n"
     "    prev = t; t += max(0.02 * t, 0.05);\n"
     "  }\n"
     "  float3 col = float3(0.0); float tt = tg;\n"
     "  float3 p = dir * tg;\n"
     "  if (tg < 1e8) {\n"
     "    float2 b = floor(p.xz);\n"
     "    float chk = s.f.x > 0.5 ? 0.5 : hash2(b);\n"
     "    bool under = p.y < s.a.x;\n"
     "    col = (under ? float3(0.72, 0.66, 0.47) : float3(0.36, 0.55, 0.22)) * (0.80 + 0.30 * chk);\n"
     "  }\n"
     "  if (s.b.w > 0.0) {\n"
     "    float2 h = box_hit(dir, float3(s.b.x - s.b.z, s.a.x - 30.0, s.b.y - s.b.z), float3(s.b.x + s.b.z, s.b.w, s.b.y + s.b.z));\n"
     "    if (h.x > 0.0 && h.x < h.y && h.x < tt) { tt = h.x; float3 q = dir * tt; col = float3(0.55, 0.53, 0.50) * (0.85 + 0.15 * step(0.5, fract(q.y * 0.5))); }\n"
     "  }\n"
     "  if (s.g.w == 9.0) {\n"
     "    float4 h = blk_trace(s.c.xyz, dir, rd); tt = h.x; col = h.yzw; float3 q = s.c.xyz + dir * tt;\n"
     "    if ((q.x < 3.5 && q.z < 6.5) || (q.x < 5.01 && q.z < 3.01)) col = float3(0.62, 0.55, 0.36) * (q.y > 62.99 || abs(q.y - 62.0) < 0.001 || abs(q.x - round(q.x)) < 0.001 ? 1.0 : 0.4) * (0.9 + 0.1 * fract(dot(floor(q * 16.0 + 0.01), float3(0.37, 0.71, 0.53)))); else if (fract(q.x * 0.25) < 0.5) col *= 0.22;\n"
     // seagrass up to the surface: two crossed planes in the cell (4, 4)
     "    for (int i = 0; i < 2; i++) { float2 n = float2(1.0, i == 0 ? -1.0 : 1.0); float g = dot(float2(4.5) - s.c.xz, n) / dot(dir.xz, n); float3 h = s.c.xyz + dir * g;\n"
     "      if (g > 0.0 && g < tt && abs(h.x - 4.5) < 0.45 && h.y < 62.88 && h.y > 59.0 && fract(floor(h.x * 16.0) * 0.5) < 0.25) { tt = g; col = float3(0.12, 0.30, 0.05); } }\n"
     "    float2 b = box_hit(dir, float3(5.6, 62.7, 13.7) - s.c.xyz, float3(7.1, 63.3, 14.8) - s.c.xyz);\n"
     "    if (s.f.y < 0.0 && b.x > 0.0 && b.x < b.y && b.x < tt) { tt = b.x; col = float3(0.30, 0.20, 0.10); }\n"
     // a boat under the water line: its floor crosses block edges
     "    float fl = (62.6 - s.c.y) / dir.y; float2 fq = s.c.xz + dir.xz * fl; if (s.f.y < -1.5 && fl > 0.0 && fl < tt && all(fq > float2(6.3, 5.3)) && all(fq < float2(8.7, 7.7))) { tt = fl; col = float3(0.5, 0.4, 0.2); }\n"
     "  }\n"
     "  if (s.c.w > 0.0) {\n"
     "    float2 h = box_hit(dir, s.c.xyz - s.c.w, s.c.xyz + s.c.w);\n"
     "    if (h.x > 0.0 && h.x < h.y && h.x < tt) { tt = h.x; col = float3(0.85, 0.05, 0.80); }\n"
     "  }\n"
     // s.g.w < 0: under water, a wall at z = s.f.z with an opening (|x| < s.g.y, |y| < s.g.z) into a dry tunnel three times as deep; -2: little daylight
     "  if (s.g.w < 0.0) {\n"
     "    float tz = s.f.z / (abs(dir.z) > 1e-4 ? dir.z : 1e-4); float3 q = dir * tz;\n"
     "    if (tz > 0.0 && abs(q.x) < s.g.y && abs(q.y) < s.g.z) tt = min(4.0 * tz, min(s.g.y / max(abs(dir.x), 1e-5), s.g.z / max(abs(dir.y), 1e-5)));\n"
     "    else if (tz > 0.0) tt = tz * 0.995;\n"
     "    col = float3(0.30, 0.25, 0.20);\n"
     "  }\n"
     "  SO o;\n"
     "  if (tt < rd) {\n"
     "    float3 q = dir * tt;\n"
     "    float4 clip = s.vp * float4(q, 1.0);\n"
     "    o.depth = clip.z / clip.w;\n"
     "    float fogv = clamp((max(length(q.xz), abs(q.y)) - rd * 0.9) / (rd * 0.1), 0.0, 1.0);\n"
     "    o.color = float4(mix(col * s.e.w, k.fog.rgb, fogv), float(15u << 3u) / 255.0);\n"
     "  } else { o.depth = 0.0; o.color = float4(k.fog.rgb, 0.0); }\n"
     "  return o;\n"
     "}\n"
     // The translucent water draw: vanilla's look (the tinted, lit water texture at its alpha), the glass pane in front of it, and with mark the water marks
     // exactly as the patched terrain shader would (the same helper), the glass draw too (it never marks). mode 0 classic: draw both; 1 OIT: mark, discard
     // both (the glass is drawn by glass_fs after P1.5); 2 vanilla: draw without marking.
     "struct WO { float4 color [[color(0)]]; float depth [[depth(any)]]; };\n"
     "WO water_any(float2 fpos, float4 dst, constant PMSky &k, constant Scn &s, device atomic_uint *mark, constant PmWaterInfo *info, int mode) {\n"
     "  float3 dir = pm_sky_view_dir(fpos, k);\n"
     "  WO o; o.color = dst; o.depth = 0.0;\n"
     "  bool up = s.a.x > 0.0;\n" // phase 9: the camera under the surface (the surface above, seen from below)
     "  bool stepW = s.g.w > 0.5, blockW = s.g.w == 9.0;\n"
     "  float tw = 1e9; float3 pw = float3(0.0);\n"
     "  if (!stepW) {\n"
     "    tw = up ? (dir.y > 1e-6 ? s.a.x / dir.y : 1e9) : (dir.y < -1e-6 && s.a.x < 0.0 ? s.a.x / dir.y : 1e9);\n"
     "    pw = dir * tw;\n"
     "  } else if (blockW) {\n"
     "    float3 o3 = s.c.xyz; float t = (62.0 + 8.0 / 9.0 - o3.y) / dir.y; float2 q = floor(o3.xz + dir.xz * t);\n"
     "    if (dir.y < -1e-6 && blk_top(q) < 62.5 && !blk_fall(q)) tw = t;\n"
     "    float2 b = box_hit(dir, float3(11.0, 62.0 + 8.0 / 9.0, 23.0) - o3, float3(13.0, 68.0, 24.0) - o3); if (b.x > 0.0 && b.x < b.y && b.x < tw) tw = b.x;\n"
     "    pw = dir * tw;\n"
     "  } else {\n"
     // A terraced waterfall: each step has a horizontal water top and a vertical falling water face at its wall.
     "    float wall = s.g.y, lower = s.a.x, hstep = s.g.z;\n"
     "    for (int k = 0; k < 20; k++) {\n"
     "      float P = lower + float(k) * hstep;\n"
     "      if (dir.y < -1e-6) {\n"
     "        float t = P / dir.y; float3 q = dir * t;\n"
     "        float x0 = k == 0 ? -1e9 : wall + float(k - 1);\n"
     "        float x1 = k == 19 ? 1e9 : wall + float(k);\n"
     "        if (t > 0.0 && q.x >= x0 && q.x < x1 && abs(q.z) < 14.0 && t < tw) { tw = t; pw = q; }\n"
     "      }\n"
     "      if (k >= 1 && dir.x > 1e-6) {\n"
     "        float W = wall + float(k - 1);\n"
     "        float t = W / dir.x; float3 q = dir * t;\n"
     "        float P0 = lower + float(k - 1) * hstep;\n"
     "        if (t > 0.0 && q.y > P0 && q.y < P && abs(q.z) < 14.0 && t < tw) { tw = t; pw = q; }\n"
     "      }\n"
     "    }\n"
     "  }\n"
     // the plane position of every lane (as a rasterized triangle interpolates it, helper lanes included), its derivatives in uniform control flow
     "  float3 pp = dir * (s.a.x / (up ? max(dir.y, 1e-4) : min(dir.y, -1e-4))); float3 ppx = stepW ? dfdx(pw) : dfdx(pp), ppy = stepW ? dfdy(pw) : dfdy(pp);\n"
     "  float3 gp = dir * (s.d.x / (abs(dir.z) > 1e-4 ? dir.z : 1e-4)); float3 gpx = dfdx(gp), gpy = dfdy(gp);\n"
     "  bool water = stepW ? (tw < s.d.w) : (tw < s.d.w && (up || ground_y(s, pw) < s.a.x));\n"
     // phase 9: with s.f.w > 0 under water a water side face (the wall z = s.f.z, |x| < s.f.w, from the surface 6 blocks down), not the underside
     "  float3 sp = dir * (s.f.z / (abs(dir.z) > 1e-4 ? dir.z : 1e-4)); float3 spx = dfdx(sp), spy = dfdy(sp);\n"
     "  if (!stepW && up && s.f.w > 0.0 && dir.z * s.f.z > 0.0 && abs(sp.x) < s.f.w && sp.y < s.a.x && sp.y > s.a.x - 6.0 && s.f.z / dir.z < tw) {\n"
     "    tw = s.f.z / dir.z; pw = sp; ppx = spx; ppy = spy; water = true; }\n"
     // Negative width models the vertical strip rising from a lake, viewed through the water below it.
     "  if (up && s.f.w < 0.0 && dir.z * s.f.z > 0.0 && abs(sp.x) < -s.f.w && sp.y >= s.a.x && sp.y < s.a.x + 0.18) {\n"
     "    tw = s.f.z / dir.z; pw = sp; ppx = spx; ppy = spy; water = true; }\n"
     "  float tg = 1e9;\n"
     "  if (s.d.y > 0.0 && dir.z * s.d.x > 0.0) { float t = s.d.x / dir.z; float3 q = dir * t; if (abs(q.x) < s.d.y && q.y > s.a.x - 1.0 && q.y < s.a.x + 4.0) tg = t; }\n"
     "  float zw = 0.0, zg = 0.0;\n"
     "  if (water) { float4 c = s.vp * float4(pw, 1.0); zw = c.z / c.w; }\n"
     "  if (tg < 1e8) { float4 c = s.vp * float4(dir * tg, 1.0); zg = c.z / c.w; }\n"
     "  float2 cell = s.d.z > 0.5 ? float2(1.5, 0.5) : float2(0.5, 0.5);\n"
     "  if (mode != 2 && water) pm_wm_mark(mark, *info, float4(fpos, zw, 1.0), cell / 16.0, float4(s.e.rgb, 1.0), float2(0.0, s.g.w < -1.5 ? 0.4 : 1.0), pw, ppx, ppy);\n"
     "  if (mode != 2 && tg < 1e8) pm_wm_mark(mark, *info, float4(fpos, zg, 1.0), float2(3.5, 0.5) / 16.0, float4(1.0), float2(0.0, 1.0), dir * tg, gpx, gpy);\n"
     "  if (mode == 1 || (!water && tg >= 1e8)) { o.depth = -1.0; return o; }\n"
     "  if (water) {\n"
     "    float2 b = floor(pw.xz * 16.0);\n"
     "    float n = hash2(b + floor(s.f.y * 4.0));\n"
     "    float3 c = s.e.rgb * (0.70 + 0.25 * n) * s.e.w;\n"
     "    o.color = float4(mix(dst.rgb, c, 0.73), dst.a); o.depth = zw;\n"
     "  }\n"
     "  if (tg < 1e8 && zg >= zw) { o.color = float4(mix(water ? o.color.rgb : dst.rgb, float3(0.80, 0.90, 0.95), 0.30), dst.a); o.depth = zg; }\n"
     "  return o;\n"
     "}\n"
     "fragment WO water_fs(V in [[stage_in]], float4 dst [[color(0)]], constant PMSky &k [[buffer(0)]], constant Scn &s [[buffer(1)]],\n"
     "                     device atomic_uint *mark [[buffer(28), raster_order_group(0)]], constant PmWaterInfo *info [[buffer(29)]]) {\n"
     "  WO o = water_any(in.pos.xy, dst, k, s, mark, info, 0); if (o.depth < 0.0) discard_fragment(); return o;\n"
     "}\n"
     "fragment WO water_oit_fs(V in [[stage_in]], float4 dst [[color(0)]], constant PMSky &k [[buffer(0)]], constant Scn &s [[buffer(1)]],\n"
     "                     device atomic_uint *mark [[buffer(28), raster_order_group(0)]], constant PmWaterInfo *info [[buffer(29)]]) {\n"
     "  WO o = water_any(in.pos.xy, dst, k, s, mark, info, 1); if (o.depth < 0.0) discard_fragment(); return o;\n"
     "}\n"
     "fragment WO water_vanilla_fs(V in [[stage_in]], float4 dst [[color(0)]], constant PMSky &k [[buffer(0)]], constant Scn &s [[buffer(1)]]) {\n"
     "  WO o = water_any(in.pos.xy, dst, k, s, nullptr, nullptr, 2); if (o.depth < 0.0) discard_fragment(); return o;\n"
     "}\n"
     "fragment WO glass_fs(V in [[stage_in]], float4 dst [[color(0)]], constant PMSky &k [[buffer(0)]], constant Scn &s [[buffer(1)]]) {\n"
     "  float3 dir = pm_sky_view_dir(in.pos.xy, k);\n"
     "  WO o; o.color = dst; o.depth = 0.0;\n"
     "  if (!(s.d.y > 0.0 && dir.z * s.d.x > 0.0)) discard_fragment();\n"
     "  float t = s.d.x / dir.z; float3 q = dir * t;\n"
     "  if (!(abs(q.x) < s.d.y && q.y > s.a.x - 1.0 && q.y < s.a.x + 4.0)) discard_fragment();\n"
     "  float4 c = s.vp * float4(q, 1.0); o.depth = c.z / c.w;\n"
     "  o.color = float4(mix(dst.rgb, float3(0.80, 0.90, 0.95), 0.30), dst.a);\n"
     "  return o;\n"
     "}\n"];
}

typedef struct { simd_float4x4 vp; float a[4], b[4], c[4], d[4], e[4], f[4], g[4]; } Scn;

#define PHASE_BLOCK_MAX 0.06
#define FLIP_BLOCK_MAX 0.04
typedef struct {
    const char *name;
    int scene;
    float yaw, pitch;     // radians; yaw relative to the light's azimuth
    float height;         // camera height over the water
    float tint[3];
    int flowing, pillar, floater, glass, high, clouds, uniform;
    float slope, shore, maxDepth;
} Look;

typedef struct {
    id<MTLLibrary> lib;
    id<MTLRenderPipelineState> opaque, water, waterOit, waterVanilla, glass;
    void *dsAlways, *dsGe;
} Ctx;

static id<MTLRenderPipelineState> pipeline(PMDevice *d, id<MTLLibrary> lib, NSString *fs, bool depth) {
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"scene_vs"];
    pd.fragmentFunction = [lib newFunctionWithName:fs];
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
    if (depth) pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    NSError *err = nil;
    id<MTLRenderPipelineState> p = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:pd error:&err];
    CHECK(p, "pipeline %s: %s", fs.UTF8String, err.localizedDescription.UTF8String);
    return p;
}

static const float FOV = 70.0f * (float)M_PI / 180.0f;

static simd_float4x4 camera_vp(simd_float3 fwd, float aspect) {
    fwd = simd_normalize(fwd);
    simd_float3 right = simd_normalize(simd_cross(fwd, (simd_float3){ 0, 1, 0 }));
    simd_float3 up = simd_cross(right, fwd);
    simd_float4x4 view = simd_matrix((simd_float4){ right.x, up.x, -fwd.x, 0 }, (simd_float4){ right.y, up.y, -fwd.y, 0 },
                                     (simd_float4){ right.z, up.z, -fwd.z, 0 }, (simd_float4){ 0, 0, 0, 1 });
    float n = 0.05f, fa = 2000.0f, t = tanf(FOV * 0.5f);
    simd_float4x4 proj = simd_matrix((simd_float4){ 1.0f / (t * aspect), 0, 0, 0 }, (simd_float4){ 0, -1.0f / t, 0, 0 },
                                     (simd_float4){ 0, 0, n / (fa - n), -1 }, (simd_float4){ 0, 0, n * fa / (fa - n), 0 });
    return simd_mul(proj, view);
}

typedef struct {
    Scn s;
    PMSkyParams k;
    PMCloudParams c;
    PMWaterParams w;
    float clear[4];
    simd_float3 dir;
} Frame;

// The C copy of WaterModel's layer clock (time steps in the tests).
static void wave_offsets(double seconds, float *offs) {
    static const double SPEED[6] = { 0.010, 0.022, 0.040, 0.075, 0.16, 0.30 }, ANGLE[6] = { 0.3, 2.1, 4.0, 5.6, 1.2, 3.3 };
    for (int i = 0; i < 6; i++) {
        double s = SPEED[i] * seconds, x = s * cos(ANGLE[i]), y = s * sin(ANGLE[i]);
        offs[2 * i] = (float)(x - floor(x));
        offs[2 * i + 1] = (float)(y - floor(y));
    }
}

static float g_flipYaw, g_flipPitch; // tests: added to the lake look's yaw and pitch
static int g_flipTint; // tests: emulate vanilla's view dependent sunrise tint on the fog color
static float g_flipShift; // tests: the clouds drift (or the camera moves) this many blocks along x: the weather map seen from the camera shifts
static bool g_stepFloor; // the scene's seabed in whole block steps, like the game's
static float g_forest; // PM_WATER_FOREST: hill height in blocks (0: the plain shore)
static void setup(const Look *L, int w, int h, float dx, float dz, double seconds, Frame *f) {
    memset(f, 0, sizeof(*f));
    f->k = sb[L->scene].sky;
    f->c = sb[L->scene].cloud[L->high ? 1 : 0];
    f->w = wb[L->scene];
    simd_float3 body = L->scene == NIGHT || L->scene == NEWMOON ? (simd_float3){ f->k.moon[0], f->k.moon[1], f->k.moon[2] }
                                                               : (simd_float3){ f->k.sun[0], f->k.sun[1], f->k.sun[2] };
    float az = atan2f(body.z, body.x) + L->yaw;
    simd_float3 fwd = simd_normalize((simd_float3){ cosf(az) * cosf(L->pitch), sinf(L->pitch), sinf(az) * cosf(L->pitch) });
    f->dir = fwd;
    simd_float4x4 vp = camera_vp(fwd, (float)w / h);
    // A camera move of (dx, dz) blocks: everything is camera relative, so the world moves the other way (the scene's x z and the wave position).
    simd_float4x4 tr = matrix_identity_float4x4;
    tr.columns[3] = (simd_float4){ 0, 0, 0, 1 };
    (void)tr;
    simd_float4x4 inv = simd_inverse(vp);
    f->s.vp = vp;
    float rd = 512.0f;
    f->s.a[0] = -L->height; f->s.a[1] = L->slope; f->s.a[2] = L->shore - dx; f->s.a[3] = L->maxDepth;
    if (L->pillar) { f->s.b[0] = 14.0f - dx; f->s.b[1] = 6.0f - dz; f->s.b[2] = 1.0f; f->s.b[3] = 7.0f - L->height; }
    if (L->floater) { f->s.c[0] = fwd.x * 3.0f - dx; f->s.c[1] = -0.6f; f->s.c[2] = fwd.z * 3.0f - dz; f->s.c[3] = 0.35f; }
    if (L->glass) { f->s.d[0] = fwd.z > 0 ? 5.0f : -5.0f; f->s.d[1] = 1.2f; }
    f->s.d[2] = L->flowing ? 1.0f : 0.0f;
    f->s.d[3] = rd;
    f->s.e[0] = L->tint[0]; f->s.e[1] = L->tint[1]; f->s.e[2] = L->tint[2];
    f->s.e[3] = L->scene == NIGHT || L->scene == NEWMOON ? 0.22f : L->scene == RAIN ? 0.6f : 1.0f;
    f->s.f[0] = L->uniform ? 1.0f : 0.0f;
    f->s.f[1] = (float)seconds;
    f->s.f[3] = g_stepFloor ? 1.0f : 0.0f;
    f->s.g[0] = g_forest;
    if (g_flipTint) { // AtmosphericFogEnvironment.getBaseColor: the fog color leans toward the sunrise color by dot(forward, X) (here 0.5 of it at most after the sky mix)
        static const float sr[3] = { 1.0f, 0.45f, 0.2f };
        float g = fmaxf(fwd.x, 0.0f) * 0.5f;
        for (int c = 0; c < 3; c++) f->k.fog[c] += g * (sr[c] - f->k.fog[c]);
    }
    memcpy(f->k.invViewProj, &inv, 64);
    f->k.size[0] = w; f->k.size[1] = h;
    // clouds (the cloud test's setup)
    memcpy(f->c.invViewProj, &inv, 64);
    memcpy(f->c.viewProj, &vp, 64);
    memcpy(f->c.prevViewProj, &vp, 64);
    f->c.cam[1] = 63.0f + L->height;
    f->c.cam[0] += g_flipShift;
    f->c.size[0] = (float)(L->high ? fmax(ceil(w / 2.0), fmin(w, 480)) : fmax(ceil(w / 4.0), fmin(w, 480)));
    f->c.size[1] = (float)(L->high ? fmax(ceil(h / 2.0), fmin(h, 270)) : fmax(ceil(h / 4.0), fmin(h, 270)));
    f->c.size[2] = w; f->c.size[3] = h;
    f->c.haze[0] = rd;
    f->c.delta[0] = f->c.delta[1] = f->c.delta[2] = 0.0f;
    float ly = fmaxf(f->c.shadowL[1], 0.03f), refY = fminf(f->c.cam[1], f->c.slab[0] - 64.0f), t = (f->c.slab[0] - refY) / ly;
    f->c.shadow[0] = floorf((f->c.cam[0] + f->c.shadowL[0] * t) / 4.0f) * 4.0f - 512.0f - f->c.cam[0];
    f->c.shadow[1] = floorf((f->c.cam[2] + f->c.shadowL[2] * t) / 4.0f) * 4.0f - 512.0f - f->c.cam[2];
    // water
    memcpy(f->w.invViewProj, &inv, 64);
    memcpy(f->w.viewProj, &vp, 64);
    f->w.size[0] = w; f->w.size[1] = h; f->w.size[2] = 1.0f / w; f->w.size[3] = 1.0f / h;
    f->w.cam[0] = fmodf(1000.5f + dx, 1024.0f); f->w.cam[1] = 63.0f + L->height; f->w.cam[2] = fmodf(723.75f + dz, 1024.0f);
    f->w.cam[3] = 2.0f * tanf(FOV * 0.5f) / h;
    wave_offsets(seconds, f->w.offs);
    f->w.misc[3] = L->high == 2 ? -96.0f : L->high ? 96.0f : 0.0f; // 2: the half resolution march (High)
    f->w.fog[0] = 1e5f; f->w.fog[1] = 1e5f + 1.0f; f->w.fog[2] = rd * 0.9f; f->w.fog[3] = rd;
    f->w.fogCol[0] = f->k.fog[0]; f->w.fogCol[1] = f->k.fog[1]; f->w.fogCol[2] = f->k.fog[2]; f->w.fogCol[3] = 1.0f;
    f->clear[0] = f->k.fog[0]; f->clear[1] = f->k.fog[1]; f->clear[2] = f->k.fog[2]; f->clear[3] = 0.0f;
}

static int inpassResult;
// One pass with one draw of `pipe` (nil: none); `inpass` 1 runs P1.5 after the draw (classic), 2 before it (the OIT composite pass: P1.5 first, then the glass
// the composite would bring; flag 4 as in the game).
static void draw(PMDevice *d, id<MTLRenderPipelineState> pipe, void *ds, void *color, void *depth, int w, int h, const float *clear, Frame *f, bool load,
                 bool bindWater, const char *label, int inpass) {
    void *colors[1] = { color };
    int ld[1] = { load ? 0 : 1 };
    CHECK(pm_pass_begin(d, 1, colors, ld, clear, depth, load ? 0 : 1, 0.0, w, h, 0, 0, w, h, label) == 1, "pass");
    if (inpass == 2) inpassResult = pm_shaders_water_inpass(d, 4); // the production flags of the OIT path (MetalShaders.waterInPass with oit)
    if (pipe) {
        pm_pass_set_pipeline(d, (__bridge void *)pipe, ds, 0, 0, 0.0f, 0.0f);
        pm_pass_set_viewport(d, 0, 0, w, h);
        pm_pass_set_bytes(d, &f->k, (int)sizeof(f->k), 0);
        pm_pass_set_bytes(d, &f->s, (int)sizeof(f->s), 1);
        if (bindWater) CHECK(pm_pass_bind_water(d) == 1, "water binding (prep open)");
        pm_pass_draw(d, 0, 3, 1, 0, 0);
    }
    if (inpass == 1) inpassResult = pm_shaders_water_inpass(d, 0);
    pm_pass_end(d);
}

enum { MODE_VANILLA = -1, MODE_CLASSIC = 0, MODE_OIT = 1, MODE_MARKONLY = 2 };

// One game frame. Returns pm_shaders_water's result (or -1 for the vanilla look). `glintOff`: the sun and moon glint strengths 0. `fakeShadow`: a full cloud
// shadow map of transmittance 0 instead of the traced one.
static void *zeroShadow;
static float g_playerZ; // test_player
static void *g_playerPipe;
static int g_playerFix;
static int frame(PMDevice *d, uint64_t *seq, Ctx *x, const Look *L, Frame *f, void *color, void *depth, int w, int h, int mode, int frames, int debug,
                 const float *waveOverride, const float *absorbOverride, bool glintOff, bool fakeShadow) {
    int ok = -1;
    for (int i = 0; i < frames; i++) {
        draw(d, x->opaque, x->dsAlways, color, depth, w, h, f->clear, f, false, false, "scene opaque", 0);
        CHECK(pm_shaders_sky_params(d, &f->k, (int)sizeof(f->k)) == 1, "sky params");
        CHECK(pm_shaders_light_pass(d, color, depth, 2) == 1, "light pass");
        bool clouds = L->clouds && !fakeShadow;
        if (clouds) {
            PMCloudParams c = f->c;
            c.march[3] = fmodf((float)i * 0.6180339887f, 1.0f);
            c.delta[3] = i == 0 ? 1.0f : 0.0f;
            CHECK(pm_shaders_cloud_params(d, &c, (int)sizeof(c), &f->k, (int)sizeof(f->k)) == 1, "cloud params");
            pm_shaders_cloud_shadow(d);
        }
        if (fakeShadow) {
            d->shCloud = f->c;
            d->shCloud.shadow[0] = -512.0f; d->shCloud.shadow[1] = -512.0f; d->shCloud.shadow[2] = 1.0f / 1024.0f; d->shCloud.shadow[3] = 0.8f;
            if (d->shCloudShadowMap != zeroShadow) { pm_release(d->shCloudShadowMap); d->shCloudShadowMap = pm_retain(PM_OBJ(id<MTLTexture>, zeroShadow)); }
            d->shCloudShadowReady = 1;
        }
        if (mode != MODE_VANILLA) {
            PMWaterParams p = f->w;
            p.misc[0] = (float)debug;
            if (waveOverride) memcpy(p.wave, waveOverride, 16);
            if (absorbOverride) memcpy(p.absorb, absorbOverride, 16);
            if (glintOff) { p.sun[3] = 0.0f; p.moon[3] = 0.0f; }
            CHECK(pm_shaders_water_params(d, &p, (int)sizeof(p), &f->k, (int)sizeof(f->k)) == 1, "water params");
            CHECK(pm_shaders_water_prep(d, color, depth) == 1, "water prep");
        }
        if (fakeShadow) d->shCloudShadowReady = 0;
        if (clouds) CHECK(pm_shaders_clouds(d, color, depth) == 1, "clouds");
        if (mode != MODE_VANILLA) CHECK(pm_shaders_water_sky(d) == 1, "water sky");
        if (g_playerZ > 0.0f) {
            // a player: drawn by the translucent features, between the snapshot and the water
            void *colors[1] = { color };
            int ld[1] = { 0 };
            CHECK(pm_pass_begin(d, 1, colors, ld, f->clear, depth, 0, 0.0, w, h, 0, 0, w, h, "player") == 1, "player pass");
            pm_pass_set_pipeline(d, g_playerPipe, x->dsAlways, 0, 0, 0, 0);
            pm_pass_draw(d, 0, 3, 1, 0, 0);
            pm_pass_end(d);
            if (g_playerFix) CHECK(pm_shaders_water_features(d, color, depth) == 1, "water features");
        }
        inpassResult = -1;
        if (mode == MODE_VANILLA) draw(d, x->waterVanilla, x->dsGe, color, depth, w, h, f->clear, f, true, false, "water draw vanilla", 0);
        else if (mode == MODE_CLASSIC) draw(d, x->water, x->dsGe, color, depth, w, h, f->clear, f, true, true, "water draw marked", 1);
        else if (mode == MODE_MARKONLY) draw(d, x->water, x->dsGe, color, depth, w, h, f->clear, f, true, true, "water draw markonly", 0);
        else {
            // the OIT arming check: every shading pipeline and the depth state exist before any water is discarded (the prep stays open)
            CHECK(pm_shaders_water_inpass(d, 2) == 1 && d->shWaterPrepared, "OIT shading ready before discard");
            draw(d, x->waterOit, x->dsGe, color, depth, w, h, f->clear, f, true, true, "water draw marked", 0);
            draw(d, L->glass ? x->glass : nil, x->dsGe, color, depth, w, h, f->clear, f, true, false, "composite", 2);
        }
        ok = inpassResult;
        submit_and_wait(d, seq);
    }
    return ok;
}

static void readback_depth(PMDevice *d, uint64_t *seq, void *tex, int w, int h, float *out) {
    void *rb = pm_buffer_create(d, (size_t)w * h * 4);
    pm_copy_texture_to_buffer(d, tex, 0, 0, 0, 0, w, h, rb, 0, w * 4);
    submit_and_wait(d, seq);
    memcpy(out, pm_buffer_contents(rb), (size_t)w * h * 4);
    pm_release(rb);
}

static void check_finite(const float *px, size_t n, const char *what) {
    for (size_t i = 0; i < n * 4; i++) CHECK(isfinite(px[i]) && px[i] >= 0.0f, "%s: non-finite or negative value at %zu (%f)", what, i / 4, px[i]);
    checks++;
}

typedef struct { void *color, *depth; float *px, *z; int w, h; } Img;
static void img_init(PMDevice *d, Img *m, int w, int h) {
    m->w = w; m->h = h;
    m->color = pm_retain(make_tex(d, MTLPixelFormatRGBA16Float, w, h));
    m->depth = pm_retain(make_tex(d, MTLPixelFormatDepth32Float, w, h));
    m->px = malloc((size_t)w * h * 16);
    m->z = malloc((size_t)w * h * 4);
}
static void img_free(Img *m) { pm_release(m->color); pm_release(m->depth); free(m->px); free(m->z); }
static void img_read(PMDevice *d, uint64_t *seq, Img *m) { readback_rgba16(d, seq, m->color, m->w, m->h, m->px); readback_depth(d, seq, m->depth, m->w, m->h, m->z); }

// The water mask of a frame: the pixels where the water is the nearest surface (from the analytic scene, on the CPU: the ray hits the plane in front of
// everything the scene draws), from the depth of a classic frame (the water wrote its depth) against the depth of the same frame without water.
static const Look BASE = { "base", NOON, 0.9f, -0.30f, 3.0f, { 0.25f, 0.46f, 0.89f }, 0, 1, 0, 1, 0, 0, 0, 0.12f, -40.0f, 18.0f };
// A player in the water (the classic path draws the player model after the water's snapshot): seen through the water once pm_shaders_water_features ran, gone
// without it, and nothing beside the player changes.
static void test_player(PMDevice *d, uint64_t *seq, Ctx *x) {
    enum { W = 480, H = 270 };
    const size_t n = (size_t)W * H;
    Look L = BASE;
    L.high = 1; L.pitch = -0.9f;
    Frame f;
    setup(&L, W, H, 0, 0, 1234.5, &f);
    Img a[3];
    for (int i = 0; i < 3; i++) {
        img_init(d, &a[i], W, H);
        if (i == 1) {
            g_playerZ = 0.93f * a[0].z[(H / 2) * W + W / 2]; // a little farther than the water, nearer than the seabed
            NSError *err = nil;
            id<MTLLibrary> lib = pm_new_library(d, [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
                "vertex float4 scene_vs(uint i [[vertex_id]]) { float2 p = float2((i << 1) & 2, i & 2); return float4(p * 2.0 - 1.0, %.9f, 1.0); }\n"
                "fragment float4 player_fs(float4 p [[position]]) { if (abs(p.x - 240.0) > 40.0 || abs(p.y - 135.0) > 40.0) discard_fragment(); return float4(1.0, 0.1, 0.1, 1.0); }\n",
                g_playerZ], nil, &err);
            CHECK(lib, "player library: %s", err.localizedDescription.UTF8String);
            g_playerPipe = pm_retain(pipeline(d, lib, @"player_fs", true));
        }
        g_playerFix = i == 2;
        CHECK(frame(d, seq, x, &L, &f, a[i].color, a[i].depth, W, H, MODE_CLASSIC, 1, 0, NULL, NULL, false, false) == 1, "player frame");
        img_read(d, seq, &a[i]);
        check_finite(a[i].px, n, "player");
    }
    g_playerZ = 0.0f;
    size_t c = ((size_t)(H / 2) * W + W / 2) * 4;
    double beside = 0;
    for (int y = 0; y < H; y++) for (int k = 0; k < 100 * 4; k++) beside = fmax(beside, fabs(a[2].px[(size_t)y * W * 4 + k] - a[0].px[(size_t)y * W * 4 + k]));
    printf("  %s player in the water, red minus green at the center: no player %.3f, before %.3f, with the fix %.3f; largest change far beside it %.4f\n",
           d->m4 ? "Metal 4" : "Metal 3", a[0].px[c] - a[0].px[c + 1], a[1].px[c] - a[1].px[c + 1], a[2].px[c] - a[2].px[c + 1], beside);
    CHECK(a[1].px[c] - a[1].px[c + 1] < 0.02 && a[2].px[c] - a[2].px[c + 1] > 0.15, "a player is seen through the water");
    CHECK(beside < 0.02, "the features step changes nothing beside the player (%.4f)", beside);
    for (int i = 0; i < 3; i++) img_free(&a[i]);
    pm_release(g_playerPipe);
}

// ---- 2, 3: untouched pixels and OIT ------------------------------------------------------------------------------------------------------------------------
// A GPU may round the depth a fragment sees a little differently from the depth buffer's (#47). With the marks a few steps off, the water has to stay whole.
static void test_rounding(PMDevice *d, uint64_t *seq, Ctx *x) {
    const int W = 480, H = 270;
    NSString *keep = helper, *from = @"float z = clamp(fc.z, 1e-30, 1.0);";
    CHECK([helper containsString:from], "the mark's depth line");
    helper = [helper stringByReplacingOccurrencesOfString:from withString:
        @"float z = clamp(fc.z, 1e-30, 1.0); z = as_type<float>(as_type<uint>(z) + uint(fract(sin(dot(floor(fc.xy), float2(12.9898, 78.233))) * 43758.5) * 96.0) - 48u);"];
    NSError *err = nil;
    Ctx r = *x;
    r.lib = pm_new_library(d, scene_source(), shaders_sun_options(), &err);
    helper = keep;
    CHECK(r.lib, "rounding scene: %s", err.localizedDescription.UTF8String);
    r.water = pipeline(d, r.lib, @"water_fs", true);
    Img a, b;
    img_init(d, &a, W, H); img_init(d, &b, W, H);
    Look L = BASE;
    Frame f;
    setup(&L, W, H, 0, 0, 1234.5, &f);
    CHECK(frame(d, seq, x, &L, &f, a.color, a.depth, W, H, MODE_CLASSIC, 1, 0, NULL, NULL, true, false) == 1, "exact water");
    CHECK(frame(d, seq, &r, &L, &f, b.color, b.depth, W, H, MODE_CLASSIC, 1, 0, NULL, NULL, true, false) == 1, "rounded water");
    img_read(d, seq, &a); img_read(d, seq, &b);
    int lost = 0;
    for (int i = 0; i < W * H; i++) lost += fabsf(a.px[i * 4] - b.px[i * 4]) + fabsf(a.px[i * 4 + 2] - b.px[i * 4 + 2]) > 0.02f;
    printf("  %s rounding: %d of %d pixels differ\n", d->m4 ? "Metal 4" : "Metal 3", lost, W * H);
    CHECK(lost == 0, "water lost to depth rounding (%d pixels)", lost);
    checks++;
    img_free(&a); img_free(&b);
}

static void test_front(PMDevice *d, uint64_t *seq, Ctx *x) {
    const int W = 480, H = 270;
    Img van, cls, oit, bare;
    img_init(d, &van, W, H); img_init(d, &cls, W, H); img_init(d, &oit, W, H); img_init(d, &bare, W, H);
    for (int high = 0; high <= 1; high++) {
        Look L = BASE;
        L.high = high; L.floater = 1;
        Frame f;
        setup(&L, W, H, 0, 0, 1234.5, &f);
        // glint off: the glint's peak is sharp enough that the two separately compiled (fast math) shade functions differ on single pixels of it
        frame(d, seq, x, &L, &f, van.color, van.depth, W, H, MODE_VANILLA, 1, 0, NULL, NULL, true, false);
        int dv = getenv("PM_WATER_DBG") ? atoi(getenv("PM_WATER_DBG")) : 0;
        CHECK(frame(d, seq, x, &L, &f, cls.color, cls.depth, W, H, MODE_CLASSIC, 1, dv, NULL, NULL, true, false) == 1, "classic water pass");
        CHECK(frame(d, seq, x, &L, &f, oit.color, oit.depth, W, H, MODE_OIT, 1, dv, NULL, NULL, true, false) == 1, "OIT water pass");
        // the OIT foreground reference: the same frame without the glass pane (classic), the pane then composited over it as the OIT composite does
        Look Lb = L;
        Lb.glass = 0;
        Frame fb;
        setup(&Lb, W, H, 0, 0, 1234.5, &fb);
        CHECK(frame(d, seq, x, &Lb, &fb, bare.color, bare.depth, W, H, MODE_CLASSIC, 1, dv, NULL, NULL, true, false) == 1, "classic water pass, no glass");
        img_read(d, seq, &van); img_read(d, seq, &cls); img_read(d, seq, &oit); img_read(d, seq, &bare);
        check_finite(cls.px, (size_t)W * H, "classic"); check_finite(oit.px, (size_t)W * H, "OIT");
        int water = 0, same = 0, glassFront = 0, oitGlass = 0, oitOther = 0;
        double oitDiff = 0.0, oitGlassDiff = 0.0, oitOtherDiff = 0.0;
        for (int i = 0; i < W * H; i++) {
            // The analytic classification: water nearest (the pixel's depth is the water plane's), or not.
            float *a = van.px + i * 4, *b = cls.px + i * 4, *c = oit.px + i * 4;
            int px = i % W, py = i / W;
            float ndcx = (px + 0.5f) / W * 2 - 1, ndcy = (py + 0.5f) / H * 2 - 1;
            simd_float4 h0 = simd_mul(simd_inverse(f.s.vp), (simd_float4){ ndcx, ndcy, 1.0f, 1.0f });
            simd_float4 h1 = simd_mul(simd_inverse(f.s.vp), (simd_float4){ ndcx, ndcy, 0.5f, 1.0f });
            simd_float3 dir = simd_normalize(h1.xyz / h1.w - h0.xyz / h0.w);
            float tw = dir.y < 0 ? f.s.a[0] / dir.y : 1e9f;
            simd_float4 cw = simd_mul(f.s.vp, (simd_float4){ dir.x * tw, dir.y * tw, dir.z * tw, 1.0f });
            float zw = cw.z / cw.w;
            bool waterNearest = tw < 500.0f && fabsf(van.z[i] - zw) < 1e-6f * fmaxf(zw, 1e-6f) + 1e-9f;
            if (!waterNearest) {
                CHECK(memcmp(a, b, 16) == 0, "High %d: non-water pixel %d,%d changed (%f %f %f %f -> %f %f %f %f)", high, px, py, a[0], a[1], a[2], a[3], b[0], b[1], b[2], b[3]);
                same++;
                if (van.z[i] > zw * 1.00001f && tw < 500.0f) glassFront++;
                // OIT foreground: the glass pane nearest (glass_fs's analytic hit) over shaded water (the no-glass frame's water there) is the pane composited
                // over that water; every other foreground pixel is vanilla's
                float zg = -1.0f;
                if (f.s.d[1] > 0.0f && dir.z * f.s.d[0] > 0.0f) {
                    float t = f.s.d[0] / dir.z;
                    simd_float3 q = dir * t;
                    if (fabsf(q.x) < f.s.d[1] && q.y > f.s.a[0] - 1.0f && q.y < f.s.a[0] + 4.0f) {
                        simd_float4 cg = simd_mul(f.s.vp, (simd_float4){ q.x, q.y, q.z, 1.0f });
                        zg = cg.z / cg.w;
                    }
                }
                bool glassNearest = zg > 0.0f && fabsf(van.z[i] - zg) < 1e-6f * zg + 1e-9f;
                bool waterBehind = tw < 500.0f && fabsf(bare.z[i] - zw) < 1e-5f * fmaxf(zw, 1e-6f) + 1e-9f;
                for (int k = 0; k < 3; k++) {
                    if (glassNearest && waterBehind) {
                        float gc = k == 0 ? 0.80f : k == 1 ? 0.90f : 0.95f;
                        float ref = bare.px[i * 4 + k] + (gc - bare.px[i * 4 + k]) * 0.30f;
                        oitGlassDiff = fmax(oitGlassDiff, fabs(c[k] - ref) / fmax(1.0, ref));
                    } else {
                        oitOtherDiff = fmax(oitOtherDiff, fabs(c[k] - a[k]) / fmax(1.0, a[k]));
                    }
                }
                if (glassNearest && waterBehind) oitGlass++; else oitOther++;
            } else {
                water++;
                // OIT against classic: the same water (the alpha differs: no reactive mask on either here)
                for (int k = 0; k < 3; k++) {
                    double dd = fabs(b[k] - c[k]) / fmax(1.0, b[k]);
                    if (dd > 0.01 && k == 0 && getenv("PM_WATER_VERBOSE")) printf("    oit diff %d,%d k%d %f vs %f (vanilla %f) z %g zw %g oitz %g\n", px, py, k, b[k], c[k], a[k], van.z[i], zw, oit.z[i]);
                    oitDiff = fmax(oitDiff, dd);
                }
                CHECK(fabsf(oit.z[i] - zw) <= 1e-6f * zw + 1e-9f, "OIT water depth %d,%d: %g vs %g", px, py, oit.z[i], zw);
            }
        }
        CHECK(water > W * H / 4 && glassFront > 500, "coverage (water %d, in front of water %d)", water, glassFront);
        CHECK(oitDiff < 2e-3, "OIT water differs from classic by %f", oitDiff);
        CHECK(oitGlass > 500, "OIT glass over water coverage %d", oitGlass);
        CHECK(oitGlassDiff < 2e-3, "OIT glass over water differs from the reference by %f", oitGlassDiff);
        CHECK(oitOtherDiff < 1e-3, "OIT foreground (not glass over water) differs from vanilla by %f", oitOtherDiff);
        checks += 7;
        printf("  %s %s: %d water pixels shaded, %d other pixels bit-identical (%d of them in front of water), OIT matches classic (max %.5f); OIT foreground: %d glass over water (max %.5f), %d other (max %.5f)\n",
               d->m4 ? "Metal 4" : "Metal 3", high ? "High" : "Medium", water, same, glassFront, oitDiff, oitGlass, oitGlassDiff, oitOther, oitOtherDiff);
    }
    img_free(&van); img_free(&cls); img_free(&oit); img_free(&bare);
}

// ---- 4: wave stability ----------------------------------------------------------------------------------------------------------------------------------
static void test_stability(PMDevice *d, uint64_t *seq, Ctx *x) {
    const int W = 640, H = 360;
    Img a, b;
    img_init(d, &a, W, H); img_init(d, &b, W, H);
    Look L = BASE;
    L.pillar = 0; L.glass = 0; L.pitch = -0.12f; L.height = 4.0f;
    float rows[2][2] = { { 0 } };
    for (int kind = 0; kind < 2; kind++) {
        // kind 0: a sub-pixel camera move (0.02 blocks); kind 1: one frame of time (1/60 s)
        Frame f0, f1;
        setup(&L, W, H, 0, 0, 1234.5, &f0);
        setup(&L, W, H, kind == 0 ? 0.02f : 0.0f, 0.0f, 1234.5 + (kind == 1 ? 1.0 / 60.0 : 0.0), &f1);
        frame(d, seq, x, &L, &f0, a.color, a.depth, W, H, MODE_CLASSIC, 1, 0, NULL, NULL, false, false);
        img_read(d, seq, &a);
        frame(d, seq, x, &L, &f1, b.color, b.depth, W, H, MODE_CLASSIC, 1, 0, NULL, NULL, false, false);
        img_read(d, seq, &b);
        // near: the bottom quarter of the water, far: the band just below the horizon (the water's farthest third of rows)
        double sum[2] = { 0 }, lum[2] = { 0 };
        int n[2] = { 0 };
        int horizon = -1;
        for (int y = 0; y < H && horizon < 0; y++) if (a.z[y * W + W / 2] > 0.0f) horizon = y;
        CHECK(horizon >= 0 && horizon < H / 2, "horizon row %d", horizon);
        int waterRows = H - horizon;
        for (int y = horizon + 2; y < H; y++) for (int px = 0; px < W; px++) {
            int band = y >= H - waterRows / 4 ? 0 : y < horizon + waterRows / 3 ? 1 : -1;
            if (band < 0) continue;
            float la = luma3(a.px + (y * W + px) * 4), lb = luma3(b.px + (y * W + px) * 4);
            sum[band] += fabs(la - lb);
            lum[band] += la;
            n[band]++;
        }
        for (int k = 0; k < 2; k++) rows[kind][k] = (float)(sum[k] / fmax(lum[k], 1e-9));
        printf("  %s waves, %s: relative frame change near %.4f far %.4f\n", d->m4 ? "Metal 4" : "Metal 3",
               kind == 0 ? "camera moved 0.02 blocks" : "1/60 s later", rows[kind][0], rows[kind][1]);
        CHECK(rows[kind][0] < 0.03f && rows[kind][1] < 0.03f, "waves change too much frame to frame (near %f far %f)", rows[kind][0], rows[kind][1]);
        CHECK(rows[kind][1] <= rows[kind][0] * 1.5f + 0.002f, "distance shimmer: far %f against near %f", rows[kind][1], rows[kind][0]);
        checks += 3;
    }
    img_free(&a); img_free(&b);
}

// ---- 5: SSR -------------------------------------------------------------------------------------------------------------------------------------------------
// The water Hi-Z gate (the countdown full, the indirect block at 3 vertices: the next frame builds the pyramid), for benches whose frames do not shade every prep.
static void gate_open(PMDevice *d) {
    if (!d->shWaterGate) return;
    uint32_t *g = (uint32_t *)[PM_OBJ(id<MTLBuffer>, d->shWaterGate) contents];
    g[0] = 3u;
    g[9] = PM_WATER_GATE_HOLD;
}

static void take_ms(PMDevice *d, char *buf, double out[5]);
static long img_diff(const Img *a, const Img *b) {
    long n = 0;
    for (size_t i = 0; i < (size_t)a->w * a->h * 4; i++) n += a->px[i] != b->px[i];
    return n;
}

// The Hi-Z gate (High): water flickering at the screen edge (every other frame without water) keeps the pyramid, every frame with water is the steady water frame;
// fewer than PM_WATER_GATE_HOLD frames without water keep it too; after more the pyramid is skipped, the first frame with water again reflects the sky only (no
// SSR hits, no stale pyramid) and the frame after it is bit for bit the steady water frame.
static void test_gate(PMDevice *d, uint64_t *seq, Ctx *x) {
    const int W = 640, H = 360;
    Img a, b;
    img_init(d, &a, W, H); img_init(d, &b, W, H);
    Look L = BASE;
    L.glass = 0; L.floater = 1; L.pitch = -0.22f; L.yaw = 0.6f; L.high = 2;
    Look U = L;
    U.pitch = 1.0f; // looking up: no water on screen
    Frame f, fu;
    setup(&L, W, H, 0, 0, 1234.5, &f);
    setup(&U, W, H, 0, 0, 1234.5, &fu);
    frame(d, seq, x, &L, &f, a.color, a.depth, W, H, MODE_CLASSIC, 2, 0, NULL, NULL, false, false);
    img_read(d, seq, &a);
    CHECK(d->shWaterGate != NULL, "no gate");
    const uint32_t *g = (const uint32_t *)[PM_OBJ(id<MTLBuffer>, d->shWaterGate) contents];
    CHECK(g[8] == 1u, "a frame with water did not report it");
    long flick = 0;
    for (int i = 0; i < 12; i++) {
        frame(d, seq, x, &U, &fu, b.color, b.depth, W, H, MODE_CLASSIC, 1, 0, NULL, NULL, false, false);
        CHECK(g[8] == 0u, "a frame without water reported water");
        frame(d, seq, x, &L, &f, b.color, b.depth, W, H, MODE_CLASSIC, 1, 0, NULL, NULL, false, false);
        img_read(d, seq, &b);
        flick += img_diff(&a, &b);
    }
    CHECK(flick == 0, "water flickering at the edge lost its reflections: %ld channels differ from the steady frame", flick);
    frame(d, seq, x, &U, &fu, b.color, b.depth, W, H, MODE_CLASSIC, PM_WATER_GATE_HOLD - 5, 0, NULL, NULL, false, false);
    CHECK(g[0] == 3u && g[9] > 0u, "the gate closed before %d frames without water", PM_WATER_GATE_HOLD);
    frame(d, seq, x, &L, &f, b.color, b.depth, W, H, MODE_CLASSIC, 1, 0, NULL, NULL, false, false);
    img_read(d, seq, &b);
    long held = img_diff(&a, &b);
    CHECK(held == 0, "water back within the hold is not the steady frame (%ld channels)", held);
    frame(d, seq, x, &U, &fu, b.color, b.depth, W, H, MODE_CLASSIC, PM_WATER_GATE_HOLD + 10, 0, NULL, NULL, false, false);
    CHECK(g[0] == 0u && g[9] == 0u, "the gate is still open after %d frames without water", PM_WATER_GATE_HOLD + 10);
    frame(d, seq, x, &L, &f, b.color, b.depth, W, H, MODE_CLASSIC, 1, 0, NULL, NULL, false, false);
    img_read(d, seq, &b);
    long first = img_diff(&a, &b);
    // That first frame is the sky-only reflection: the same frame on Medium (no SSR), up to float rounding of the other pipeline.
    Img m;
    img_init(d, &m, W, H);
    Look M = L; M.high = 0;
    Frame fm;
    setup(&M, W, H, 0, 0, 1234.5, &fm);
    frame(d, seq, x, &M, &fm, m.color, m.depth, W, H, MODE_CLASSIC, 1, 0, NULL, NULL, false, false);
    img_read(d, seq, &m);
    float skyErr = 0.0f;
    for (size_t i = 0; i < (size_t)W * H * 4; i++) skyErr = fmaxf(skyErr, fabsf(m.px[i] - b.px[i]));
    img_free(&m);
    gate_open(d); // the Medium frame shaded water but built no pyramid: start the last check from a steady High state
    frame(d, seq, x, &L, &f, b.color, b.depth, W, H, MODE_CLASSIC, 1, 0, NULL, NULL, false, false);
    frame(d, seq, x, &L, &f, b.color, b.depth, W, H, MODE_CLASSIC, 1, 0, NULL, NULL, false, false);
    img_read(d, seq, &b);
    long second = img_diff(&a, &b);
    printf("  %s Hi-Z gate: water at the edge every other frame keeps SSR (12 frames identical), %d frames without water keep it, after %d the pyramid is skipped; the "
           "first frame with water again differs in %ld channels (sky only, max %.6f from the Medium frame), the second in %ld\n", d->m4 ? "Metal 4" : "Metal 3",
           PM_WATER_GATE_HOLD - 5, PM_WATER_GATE_HOLD + 10, first, skyErr, second);
    // Cost of the Hi-Z per frame at 2940 x 1846 without water on screen (gate closed: empty passes) and with water (built).
    if (pm_pass_timing_enable(d)) {
        enum { BW = 2940, BH = 1846, FR = 30 };
        Img big;
        img_init(d, &big, BW, BH);
        char *buf = malloc(1 << 16);
        double ms[2][5];
        for (int k = 0; k < 2; k++) {
            Look Lk = k == 0 ? U : L;
            Frame fk;
            setup(&Lk, BW, BH, 0, 0, 1234.5, &fk);
            frame(d, seq, x, &Lk, &fk, big.color, big.depth, BW, BH, MODE_CLASSIC, PM_WATER_GATE_HOLD + 2, 0, NULL, NULL, false, false);
            pm_pass_timing_reset(d);
            frame(d, seq, x, &Lk, &fk, big.color, big.depth, BW, BH, MODE_CLASSIC, FR, 0, NULL, NULL, false, false);
            take_ms(d, buf, ms[k]);
        }
        printf("  %s Hi-Z gate cost at %dx%d: water ssr (Hi-Z) %.3f ms per frame without water on screen, %.3f ms with water\n", d->m4 ? "Metal 4" : "Metal 3",
               BW, BH, ms[0][2] / FR, ms[1][2] / FR);
        free(buf);
        img_free(&big);
    }
    CHECK(first > 0, "the first frame after the gate closed still had SSR hits (stale pyramid?)");
    CHECK(skyErr < 1e-3f, "the first frame after the gate closed is not the sky-only reflection (max %.6f from Medium)", skyErr);
    CHECK(second == 0, "the second frame with water is not the steady water frame");
    img_free(&a); img_free(&b);
}

static void test_contact(PMDevice *d, uint64_t *seq, Ctx *x) {
    enum { W = 640, H = 360 };
    Img m, s;
    img_init(d, &m, W, H); img_init(d, &s, W, H);
    Look L = BASE;
    L.glass = 0; L.height = 1.3f; L.pitch = -0.4f; L.maxDepth = 1.0f;
    L.yaw = -atan2f(sb[L.scene].sky.sun[2], sb[L.scene].sky.sun[0]);
    int misses = 0, jumps = 0, rough = 0, bleed = 0;
    int prev[H] = {0};
    for (int step = 0; step < 9; step++) {
        float dz = (step - 4) * 0.004f;
        Frame f;
        L.high = 1;
        setup(&L, W, H, 0, dz, 1234.5, &f);
        // Two adjoining blocks with a one-block step in depth. Both span the waterline.
        f.s.b[0] = 5; f.s.b[1] = -1 - dz;
        f.s.c[0] = 4; f.s.c[1] = -1; f.s.c[2] = 1 - dz; f.s.c[3] = 1;
        frame(d, seq, x, &L, &f, s.color, s.depth, W, H, MODE_CLASSIC, 1, 3, NULL, NULL, true, false);
        img_read(d, seq, &s);
        f.w.misc[3] = 0;
        frame(d, seq, x, &L, &f, m.color, m.depth, W, H, MODE_CLASSIC, 1, 3, NULL, NULL, true, false);
        img_read(d, seq, &m);
        // Reflection only, no glint. The central strip must reflect grey or magenta
        // all the way across. The projected camera step is under half a pixel.
        int last = 0;
        for (int y = 185; y < 235; y++) {
            int edge = 0;
            for (int i = 290; i < 350; i++) {
                int j = (y * W + i) * 4;
                float *a = m.px + j, *b = s.px + j;
                if (!memcmp(a, b, 3 * sizeof(float))) misses++;
                if (b[0] > b[1] * 2) edge++;
            }
            CHECK(edge >= 26 && edge <= 34, "wall reflection displaced: %d at row %d", edge, y);
            if (step && abs(edge - prev[y]) > 1) jumps++;
            if (last && abs(edge - last) > 1) rough++;
            prev[y] = last = edge;
        }
        // Isolate refraction at the crease. A displaced sample can borrow the other
        // block's color even if its nearest depth tap passes the foreground test.
        f.w.misc[3] = 96.0f;
        frame(d, seq, x, &L, &f, s.color, s.depth, W, H, MODE_CLASSIC, 1, 4, NULL, NULL, true, false);
        img_read(d, seq, &s);
        f.w.absorb[3] = 0;
        frame(d, seq, x, &L, &f, m.color, m.depth, W, H, MODE_CLASSIC, 1, 4, NULL, NULL, true, false);
        img_read(d, seq, &m);
        for (int y = 185; y < 210; y++) for (int i = 318; i < 322; i++) {
            int j = (y * W + i) * 4;
            if (memcmp(m.px + j, s.px + j, 3 * sizeof(float))) bleed++;
        }
    }
    printf("  Metal %d wall contact: %d sky samples, %d jumps, %d kinks, %d displaced body samples\n", d->m4 ? 4 : 3, misses, jumps, rough, bleed);
    CHECK(!misses && !jumps && !rough, "unstable wall reflection");
    CHECK(!bleed, "refraction crossed wall contact");
    checks += 2;
    img_free(&m); img_free(&s);
}

static void test_ssr(PMDevice *d, uint64_t *seq, Ctx *x) {
    const int W = 640, H = 360;
    Img m, s;
    img_init(d, &m, W, H); img_init(d, &s, W, H);
    Look L = BASE;
    L.glass = 0; L.floater = 1; L.pitch = -0.22f; L.yaw = 0.6f;
    Frame f;
    L.high = 0;
    setup(&L, W, H, 0, 0, 1234.5, &f);
    frame(d, seq, x, &L, &f, m.color, m.depth, W, H, MODE_CLASSIC, 1, 3, NULL, NULL, false, false);
    img_read(d, seq, &m);
    int fullHits = 0;
    for (int mode = 1; mode <= 2; mode++) { // 1: full resolution (Ultra), 2: half resolution (High)
    L.high = mode;
    setup(&L, W, H, 0, 0, 1234.5, &f);
    frame(d, seq, x, &L, &f, s.color, s.depth, W, H, MODE_CLASSIC, 1, 3, NULL, NULL, false, false);
    img_read(d, seq, &s);
    check_finite(s.px, (size_t)W * H, "SSR");
    // The brightest opaque color in the frame (what any reflection may show at most): from the same frame without water.
    float maxScene = 0.0f;
    {
        Img v; img_init(d, &v, W, H);
        Look Lv = L; Lv.high = 0;
        setup(&Lv, W, H, 0, 0, 1234.5, &f);
        frame(d, seq, x, &Lv, &f, v.color, v.depth, W, H, MODE_VANILLA, 1, 0, NULL, NULL, false, false);
        img_read(d, seq, &v);
        for (int i = 0; i < W * H; i++) maxScene = fmaxf(maxScene, fmaxf(v.px[i * 4], fmaxf(v.px[i * 4 + 1], v.px[i * 4 + 2])));
        img_free(&v);
    }
    int hits = 0, leaks = 0, bright = 0;
    float floaterDist = 3.0f;
    for (int i = 0; i < W * H; i++) {
        float *a = m.px + i * 4, *b = s.px + i * 4;
        if (memcmp(a, b, 16) == 0) continue;
        hits++;
        if (fmaxf(b[0], fmaxf(b[1], b[2])) > fmaxf(maxScene, fmaxf(a[0], fmaxf(a[1], a[2]))) + 1e-3f) bright++;
        // Leak: the magenta floating box in the reflection of water farther than twice its distance (its true reflection is near it).
        int px = i % W, py = i / W;
        float ndcx = (px + 0.5f) / W * 2 - 1, ndcy = (py + 0.5f) / H * 2 - 1;
        simd_float4 h0 = simd_mul(simd_inverse(f.s.vp), (simd_float4){ ndcx, ndcy, s.z[i], 1.0f });
        float dist = simd_length(h0.xyz / h0.w);
        float mag = (b[0] + b[2]) * 0.5f - b[1], magM = (a[0] + a[2]) * 0.5f - a[1];
        if (dist > 2.5f * floaterDist && mag - magM > 0.05f) leaks++;
    }
    printf("  %s SSR %s: %d water pixels reflect the scene, %d leaks from in front, %d brighter than the scene\n", d->m4 ? "Metal 4" : "Metal 3", mode == 1 ? "full resolution" : "half resolution", hits, leaks, bright);
    CHECK(hits > 500, "SSR found nothing to reflect");
    CHECK(leaks == 0 && bright == 0, "SSR leaks %d bright %d", leaks, bright);
    checks += 3;
    if (mode == 1) fullHits = hits;
    else CHECK(hits > fullHits * 0.6 && hits < fullHits * 1.4, "half resolution SSR reflects %d pixels against %d at full resolution", hits, fullHits);
    }
    img_free(&m); img_free(&s);
}

// ---- 6: Fresnel ---------------------------------------------------------------------------------------------------------------------------------------------
static void test_fresnel(PMDevice *d, uint64_t *seq, Ctx *x) {
    const int W = 320, H = 360;
    Img full, refl, body;
    img_init(d, &full, W, H); img_init(d, &refl, W, H); img_init(d, &body, W, H);
    Look L = BASE;
    L.pillar = 0; L.glass = 0; L.pitch = -0.75f; L.height = 6.0f;
    Frame f;
    setup(&L, W, H, 0, 0, 1234.5, &f);
    float calm[4] = { 0, 0, 0, 0 }, black[4] = { 0.22f, 80.0f, 0.0f, 0.0f };
    frame(d, seq, x, &L, &f, full.color, full.depth, W, H, MODE_CLASSIC, 1, 0, calm, black, true, false);
    img_read(d, seq, &full);
    frame(d, seq, x, &L, &f, refl.color, refl.depth, W, H, MODE_CLASSIC, 1, 3, calm, black, true, false);
    img_read(d, seq, &refl);
    // The vanilla brightness floor survives zero scattering. Measure the actual body term.
    frame(d, seq, x, &L, &f, body.color, body.depth, W, H, MODE_CLASSIC, 1, 4, calm, black, true, false);
    img_read(d, seq, &body);
    double worst = 0.0, cosMin = 1.0, cosMax = 0.0;
    int n = 0;
    simd_float4x4 inv = simd_inverse(f.s.vp);
    for (int py = 0; py < H; py += 7) for (int px = W / 4; px < 3 * W / 4; px += 5) {
        int i = py * W + px;
        float r = luma3(refl.px + i * 4);
        double b = luma3(body.px + i * 4);
        if (full.z[i] <= 0.0f || fabs(r - b) < 0.02) continue;
        float ndcx = (px + 0.5f) / W * 2 - 1, ndcy = (py + 0.5f) / H * 2 - 1;
        simd_float4 h0 = simd_mul(inv, (simd_float4){ ndcx, ndcy, 1.0f, 1.0f }), h1 = simd_mul(inv, (simd_float4){ ndcx, ndcy, 0.5f, 1.0f });
        simd_float3 dir = simd_normalize(h1.xyz / h1.w - h0.xyz / h0.w);
        if (dir.y >= -0.02f) continue;
        double c = -dir.y, F = 0.05 + 0.95 * pow(1.0 - c, 3.3);
        double got = (luma3(full.px + i * 4) - b) / (r - b);
        worst = fmax(worst, fabs(got - F));
        cosMin = fmin(cosMin, c); cosMax = fmax(cosMax, c);
        n++;
    }
    printf("  %s Fresnel: %d samples, view cosines %.3f..%.3f, max curve error %.4f\n", d->m4 ? "Metal 4" : "Metal 3", n, cosMin, cosMax, worst);
    CHECK(n > 100 && cosMin < 0.15 && cosMax > 0.6, "Fresnel coverage");
    CHECK(worst < 0.01, "Fresnel off by %f", worst);
    checks += 2;
    img_free(&full); img_free(&refl); img_free(&body);
}

// ---- 7: glint ----------------------------------------------------------------------------------------------------------------------------------------------
static double glint_diff(PMDevice *d, uint64_t *seq, Ctx *x, const Look *L, bool fakeShadow) {
    const int W = 480, H = 270;
    Img a, b;
    img_init(d, &a, W, H); img_init(d, &b, W, H);
    Frame f;
    setup(L, W, H, 0, 0, 1234.5, &f);
    // Disabling the sun also disables seabed caustics. Compare the glint channel alone.
    frame(d, seq, x, L, &f, a.color, a.depth, W, H, MODE_CLASSIC, 1, 5, NULL, NULL, false, fakeShadow);
    img_read(d, seq, &a);
    frame(d, seq, x, L, &f, b.color, b.depth, W, H, MODE_CLASSIC, 1, 5, NULL, NULL, true, fakeShadow);
    img_read(d, seq, &b);
    double m = 0.0;
    for (int i = 0; i < W * H * 4; i++) m = fmax(m, fabs(a.px[i] - b.px[i]));
    img_free(&a); img_free(&b);
    return m;
}

static void test_glint(PMDevice *d, uint64_t *seq, Ctx *x) {
    Look L = BASE;
    L.pillar = 0; L.glass = 0; L.yaw = 0.0f; L.pitch = -0.2f; L.scene = GOLDEN;
    double sun = glint_diff(d, seq, x, &L, false);
    // under the cloud shadow map (it covers 1024 blocks around the camera; farther water falls back to the hemisphere's cloud toward the sun): the sun high
    // and the view down onto the near water, where the sun's reflection is
    Look C = L;
    C.scene = NOON; C.pitch = -0.75f; C.height = 6.0f;
    double noonSun = glint_diff(d, seq, x, &C, false);
    double cloud = glint_diff(d, seq, x, &C, true);
    L.scene = NIGHT;
    double moon = glint_diff(d, seq, x, &L, false);
    L.scene = NEWMOON;
    double newMoon = glint_diff(d, seq, x, &L, false);
    printf("  %s glint (max change from the glint): golden hour %.3f, noon %.3f, noon under a cloud shadow %.6f, full moon %.4f, new moon %.6f\n",
           d->m4 ? "Metal 4" : "Metal 3", sun, noonSun, cloud, moon, newMoon);
    CHECK(sun > 0.5 && noonSun > 0.05 && moon > 0.005, "glint missing (sun %f noon %f moon %f)", sun, noonSun, moon);
    CHECK(cloud == 0.0 && newMoon == 0.0, "glint where there must be none (cloud %f new moon %f)", cloud, newMoon);
    CHECK(wb[NEWMOON].sun[3] == 0.0f && wb[NEWMOON].moon[3] == 0.0f && wb[RAIN].sun[3] == 0.0f, "glint strengths of the model blocks");
    checks += 3;
}

// ---- 8: absorption ----------------------------------------------------------------------------------------------------------------------------------------
static void test_absorption(PMDevice *d, uint64_t *seq, Ctx *x) {
    const int W = 320, H = 360;
    Img a;
    img_init(d, &a, W, H);
    Look L = BASE;
    L.pillar = 0; L.glass = 0; L.uniform = 1; L.yaw = 0.0f; L.pitch = -0.5f; L.height = 2.0f; L.slope = 0.25f; L.shore = 1.0f; L.maxDepth = 12.0f;
    Frame f;
    setup(&L, W, H, 0, 0, 1234.5, &f);
    // looking along +x (the deepening direction): the yaw relative to the sun azimuth that points the camera at +x
    float calm[4] = { 0, 0, 0, 0 };
    simd_float3 body = (simd_float3){ f.k.sun[0], f.k.sun[1], f.k.sun[2] };
    L.yaw = -atan2f(body.z, body.x);
    setup(&L, W, H, 0, 0, 1234.5, &f);
    // Measure transmittance directly. Caustics and the vanilla brightness floor also affect body luminance.
    frame(d, seq, x, &L, &f, a.color, a.depth, W, H, MODE_CLASSIC, 1, 7, calm, NULL, true, false);
    img_read(d, seq, &a);
    // the center column from the bottom (shallow, near) upward (deeper, farther): transmittance never rises
    double prev = 1e9, first = -1, last = -1;
    int n = 0, rises = 0;
    // from a few rows above the shore line up to 300 blocks (the scene's own distance fog starts at 460)
    simd_float4x4 inv = simd_inverse(f.s.vp);
    for (int py = H - 4; py >= 0; py--) {
        int i = py * W + W / 2;
        if (a.z[i] <= 0.0f) break;
        simd_float4 hp = simd_mul(inv, (simd_float4){ 0.0f, (py + 0.5f) / H * 2 - 1, a.z[i], 1.0f });
        if (simd_length(hp.xyz / hp.w) > 300.0f) break;
        double l = luma3(a.px + i * 4);
        if (first < 0) first = l;
        if (l > prev + 4e-3) { rises++; if (getenv("PM_WATER_VERBOSE")) printf("    rise at row %d: %f -> %f\n", py, prev, l); }
        prev = l; last = l; n++;
    }
    printf("  %s absorption: %d samples from %.4f (shallow) to %.4f (deep), %d rises\n", d->m4 ? "Metal 4" : "Metal 3", n, first, last, rises);
    CHECK(n > 80 && rises == 0 && last < first * 0.5, "absorption not monotonic (rises %d, %f -> %f)", rises, first, last);
    checks += 1;
    img_free(&a);
}

// ---- 9: NaN and infinity -----------------------------------------------------------------------------------------------------------------------------------
static void test_finite(PMDevice *d, uint64_t *seq, Ctx *x) {
    PMWaterParams p = wb[NOON];
    p.size[0] = 64; p.size[1] = 64; p.cam[3] = 0.01f;
    float nan = NAN;
    PMWaterParams bad = p;
    bad.absorb[0] = nan;
    CHECK(pm_shaders_water_params(d, &bad, (int)sizeof(bad), &sb[NOON].sky, (int)sizeof(PMSkyParams)) == 0, "NaN block refused");
    bad = p; bad.invViewProj[5] = INFINITY;
    CHECK(pm_shaders_water_params(d, &bad, (int)sizeof(bad), &sb[NOON].sky, (int)sizeof(PMSkyParams)) == 0, "infinite block refused");
    CHECK(pm_shaders_water_params(d, &p, (int)sizeof(p) - 4, &sb[NOON].sky, (int)sizeof(PMSkyParams)) == 0, "short block refused");
    const int W = 320, H = 180;
    Img a;
    img_init(d, &a, W, H);
    struct { float pitch, height; int high; } cams[] = { { -1.55f, 0.01f, 1 }, { -0.002f, 0.02f, 1 }, { -0.4f, 200.0f, 1 }, { -1.2f, 0.5f, 0 } };
    for (int c = 0; c < 4; c++) for (int sc = 0; sc < NSC; sc++) {
        Look L = BASE;
        L.scene = sc; L.pitch = cams[c].pitch; L.height = cams[c].height; L.high = cams[c].high; L.floater = 1;
        Frame f;
        setup(&L, W, H, 0, 0, 86400.0 * 40.0, &f);
        CHECK(frame(d, seq, x, &L, &f, a.color, a.depth, W, H, MODE_CLASSIC, 1, 0, NULL, NULL, false, false) == 1, "water pass");
        img_read(d, seq, &a);
        check_finite(a.px, (size_t)W * H, "extreme camera");
    }
    printf("  %s finite: garbage blocks refused, 24 extreme views finite\n", d->m4 ? "Metal 4" : "Metal 3");
    img_free(&a);
}

// ---- 10: cost -----------------------------------------------------------------------------------------------------------------------------------------------
static void take_ms(PMDevice *d, char *buf, double out[5]) {
    usleep(3000);
    memset(buf, 0, 1 << 16);
    pm_take_pass_timing(d, buf, 1 << 16);
    for (int k = 0; k < 5; k++) out[k] = 0.0;
    char *save = NULL;
    for (char *line = strtok_r(buf, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        char nm[96]; unsigned long long cnt, vns, fns, sns;
        if (sscanf(line, "%95[^\t]\t%llu\t%llu\t%llu\t%llu", nm, &cnt, &vns, &fns, &sns) != 5 || cnt == 0) continue;
        double ms = (double)sns / 1e6 / cnt;
        if (getenv("PM_WATER_RAW")) printf("    raw %s %llu %.3f\n", nm, cnt, ms);
        if (!strcmp(nm, "Pure Metal water mark")) out[0] += ms;
        else if (!strcmp(nm, "Pure Metal water sky")) out[1] += ms;
        else if (!strcmp(nm, "Pure Metal water ssr")) out[2] += ms * (double)cnt; // several level passes per frame: the sum per frame
        // P1.5 runs inside the marked draw's pass: its cost is that pass minus the same pass without it; the marking is the mark-only pass minus vanilla's
        else if (!strncmp(nm, "water draw marked", 17)) out[3] += ms;
        else if (!strncmp(nm, "water draw markonly", 19)) { out[3] -= ms; out[4] += ms; }
        else if (!strncmp(nm, "water draw vanilla", 18)) out[4] -= ms;
    }
}

static uint16_t *ripple_rings(int n);
static void bench(PMDevice *d, uint64_t *seq, Ctx *x) {
    if (getenv("PM_WATER_BENCH_RIPPLES")) { // ripples all around the camera (1 High, 2 Ultra)
        int q = atoi(getenv("PM_WATER_BENCH_RIPPLES")), n = q == 2 ? 512 : 256;
        uint16_t *px = ripple_rings(n);
        CHECK(pm_shaders_water_ripples(d, px, n, -32.0f, -32.0f, 1.0f / 64.0f, q) == 1, "bench ripples");
        free(px);
    }
    if (!pm_pass_timing_enable(d)) { printf("  %s GPU pass counters unavailable\n", d->m4 ? "Metal 4" : "Metal 3"); return; }
    enum { BW = 2940, BH = 1846, ROUNDS = 7, FR = 6 };
    Img m;
    img_init(d, &m, BW, BH);
    free(m.px); free(m.z); m.px = NULL; m.z = NULL;
    char *buf = malloc(1 << 16);
    double r[3][5][ROUNDS]; // the High index: 0 Medium (no SSR), 1 Ultra (full resolution SSR), 2 High (half resolution SSR)
    int levels = 0;
    int hiMin = getenv("PM_WATER_HIGH") ? atoi(getenv("PM_WATER_HIGH")) : 0, hiMax = getenv("PM_WATER_HIGH") ? hiMin : 2;
    for (int round = 0; round < ROUNDS; round++) for (int high = hiMin; high <= hiMax; high++) {
        Look L = BASE;
        L.high = high; L.clouds = 1; L.glass = 0; L.yaw = 0.5f; L.pitch = -0.18f; L.height = 6.0f;
        if (getenv("PM_WATER_YAW")) L.yaw = (float)atof(getenv("PM_WATER_YAW"));
        if (getenv("PM_WATER_PITCH")) L.pitch = (float)atof(getenv("PM_WATER_PITCH"));
        Frame f;
        setup(&L, BW, BH, 0, 0, 1234.5, &f);
        frame(d, seq, x, &L, &f, m.color, m.depth, BW, BH, MODE_CLASSIC, 2, 0, NULL, NULL, false, false);
        pm_pass_timing_reset(d);
        for (int i = 0; i < FR; i++) {
            frame(d, seq, x, &L, &f, m.color, m.depth, BW, BH, MODE_CLASSIC, 1, 0, NULL, NULL, false, false);
            frame(d, seq, x, &L, &f, m.color, m.depth, BW, BH, MODE_VANILLA, 1, 0, NULL, NULL, false, false);
            frame(d, seq, x, &L, &f, m.color, m.depth, BW, BH, MODE_MARKONLY, 1, 0, NULL, NULL, false, false);
            d->shWaterPrepared = 0; // the mark-only frame leaves its marks: the bench does not want the next prep's clear in its numbers
            d->shWaterDirty = 0;
            gate_open(d); // nor its unshaded frame closing the next frame's Hi-Z gate (the game shades every frame it prepares)
        }
        double ms[5];
        take_ms(d, buf, ms);
        ms[2] /= FR;
        for (int k = 0; k < 5; k++) r[high][k][round] = ms[k];
        levels = d->shWaterHizLevels;
    }
    const char *nm[5] = { "water mark (P1 snapshot)", "water sky", "water ssr (Hi-Z)", "water (P1.5, in the pass)", "T marking (vs the vanilla draw)" };
    for (int high = hiMin; high <= hiMax; high++) {
        double tot = 0.0;
        printf("  %s cost %s at %dx%d (%d Hi-Z levels):", d->m4 ? "Metal 4" : "Metal 3", high == 2 ? "High" : high ? "Ultra" : "Medium", BW, BH, levels);
        for (int k = 0; k < 5; k++) {
            qsort(r[high][k], ROUNDS, sizeof(double), cmpd);
            printf(" %s %.3f ms (%.3f..%.3f);", nm[k], r[high][k][ROUNDS / 2], r[high][k][0], r[high][k][ROUNDS - 1]);
            tot += r[high][k][ROUNDS / 2];
        }
        printf(" total %.3f ms\n", tot);
    }
    free(buf);
    img_free(&m);
}

// ---- 10b: under water (phase 9 slim pass) -----------------------------------------------------------------------------------------------------------
// The camera 3 blocks under a still surface, looking up: the underside (face 1) gets Snell's window, the sky refracted inside the critical angle
// (asin(1 / 1.333) = 48.6 degrees from the vertical), total internal reflection outside it (the reflected water color varies with angle).
// Checks: the window closed (exactly the mirror) from half a degree past the critical angle and open below 47 degrees (flat surface), finite on the classic and OIT paths with waves, stable under a half pixel camera move (per pixel
// and per 8x8 block), the cost of the slim pass and the marking at 2940x1846; with PM_WATER_UNDER_PNG a before (vanilla) / after image looking up.
static void graded8(PMDevice *d, uint64_t *seq, void *tex, void *out8, int w, int h, int scene, uint8_t *out);
static const Look UNDER = { "underwater-up", NOON, 0.3f, 0.9f, -3.0f, { 0.25f, 0.46f, 0.89f }, 0, 0, 0, 0, 0, 0, 0, 1.0f, -400.0f, 12.0f };
static const float UNDER_FOG[3] = { 0.05f, 0.15f, 0.35f };
static void under_setup(const Look *L, int w, int h, float dx, Frame *f) {
    setup(L, w, h, dx, 0, 1234.5, f);
    // the model's under water values: the flag (blk.w) and the floor (offs[3], the look of the discarded faces that are not the underside)
    f->w.blk[3] = wbUnder.blk[3];
    f->w.moon[3] = wbUnder.moon[3];
    memcpy(&f->w.offs[12], &wbUnder.offs[12], 16);
    for (int i = 0; i < 3; i++) f->w.fogCol[i] = UNDER_FOG[i];
}
static void test_under(PMDevice *d, uint64_t *seq, Ctx *x) {
    const int W = 960, H = 540;
    size_t n = (size_t)W * H;
    Img a;
    img_init(d, &a, W, H);
    Frame f;
    under_setup(&UNDER, W, H, 0, &f);
    // Isolate flat-surface optics from ripples and the time-dependent haze tint.
    f.w.moon[3] = 0.0f;
    const float flat[4] = { 0, 0, 0, 0 };
    d->shWaterDirty = 1; // the slim pass's clear (a blit fill of the mark buffer, no snapshot) runs first
    int r = frame(d, seq, x, &UNDER, &f, a.color, a.depth, W, H, MODE_CLASSIC, 1, 0, flat, NULL, false, false);
    CHECK(d->shWaterDirty == 0, "the slim clear ran");
    CHECK(r == 1, "under water shading ran (%d)", r);
    img_read(d, seq, &a);
    check_finite(a.px, n, "under water");
    simd_float4x4 inv = simd_inverse(f.s.vp);
    // With haze off the daytime multiplier is one. Reflection darkens toward the bottom.
    const float aqua[] = { UNDER_FOG[0], 0.15f * UNDER_FOG[1] + 0.85f * 0.52f * UNDER_FOG[2], 0.83f * UNDER_FOG[2] };
    int nIn = 0, nOut = 0, badIn = 0, badOut = 0;
    double minAngIn = 90, maxAngOut = 0;
    for (int y = 0; y < H; y++) for (int xx = 0; xx < W; xx++) {
        size_t i = (size_t)y * W + xx;
        simd_float2 ndc = { (xx + 0.5f) / W * 2.0f - 1.0f, (y + 0.5f) / H * 2.0f - 1.0f };
        simd_float4 pa = simd_mul(inv, (simd_float4){ ndc.x, ndc.y, 1.0f, 1.0f }), pb = simd_mul(inv, (simd_float4){ ndc.x, ndc.y, 0.5f, 1.0f });
        simd_float3 dir = simd_normalize(pb.xyz / pb.w - pa.xyz / pa.w);
        if (dir.y <= 0.05f || !(a.z[i] > 0.0f)) continue;
        double ang = acos(dir.y) * 180.0 / M_PI;
        float t = fmaxf(0, 0.95f - dir.y);
        t = t * t * (3 - 2 * t);
        float tir[] = { aqua[0] * (0.48f + 0.87f * t), aqua[1] * (0.62f + 0.73f * t), aqua[2] * (0.74f + 0.61f * t) };
        float dd = fmaxf(fmaxf(fabsf(a.px[i * 4] - tir[0]), fabsf(a.px[i * 4 + 1] - tir[1])), fabsf(a.px[i * 4 + 2] - tir[2]));
        if (ang > 49.1) { nOut++; if (dd > 2e-3f) { if (getenv("PM_WATER_VERBOSE") && badOut < 4) printf("    out %d,%d ang %.1f: %f %f %f z %g\n", xx, y, ang, a.px[i * 4], a.px[i * 4 + 1], a.px[i * 4 + 2], a.z[i]); badOut++; } maxAngOut = fmax(maxAngOut, ang); }
        else if (ang < 47.0) { nIn++; if (dd < 1e-2f) badIn++; minAngIn = fmin(minAngIn, ang); }
    }
    printf("  %s under water: window (< 47 deg) %d px, %d look like the mirror; total reflection (> 49.1 deg) %d px, %d differ from the fog mirror\n",
           d->m4 ? "Metal 4" : "Metal 3", nIn, badIn, nOut, badOut);
    CHECK(nIn > 1000 && nOut > 1000 && badIn == 0 && badOut == 0, "Snell's window edge (in %d bad %d, out %d bad %d)", nIn, badIn, nOut, badOut);
    f.w.moon[3] = wbUnder.moon[3];
    // 1a. full fog: the surface fades to what the terrain fades to, vanilla's fog without the haze (moon.w = 0), one even body color with it.
    // Water below the surface (haze 2: this ceiling is 5 blocks under it) gets vanilla's fog, the haze exchanges it like the terrain's.
    for (int haze = 0; haze < 3; haze++) {
        Frame ff = f;
        ff.w.moon[3] = haze == 0 ? 0.0f : haze == 1 ? 3.0f : 8.0f;
        for (int i = 0; i < 4; i++) ff.w.fog[i] = i & 1 ? 0.5f : 0.0f;
        ff.w.fogCol[3] = 1.0f;
        r = frame(d, seq, x, &UNDER, &ff, a.color, a.depth, W, H, MODE_CLASSIC, 1, 0, flat, NULL, false, false);
        CHECK(r == 1, "under water full fog shading ran");
        img_read(d, seq, &a);
        const float *ref = NULL;
        int nFog = 0, badFog = 0;
        for (size_t i = 0; i < n; i++) {
            if (!(a.z[i] > 0.0f)) continue;
            if (!ref) ref = haze == 1 ? a.px + i * 4 : UNDER_FOG;
            nFog++;
            for (int c = 0; c < 3; c++) if (fabsf(a.px[i * 4 + c] - ref[c]) > 2e-3f) { badFog++; break; }
        }
        printf("  %s under water full fog, haze %s: %d px, %d off, color %.3f %.3f %.3f\n", d->m4 ? "Metal 4" : "Metal 3", haze == 2 ? "on, below the surface" : haze ? "on" : "off", nFog, badFog,
               ref ? ref[0] : 0.0f, ref ? ref[1] : 0.0f, ref ? ref[2] : 0.0f);
        CHECK(nFog > 1000 && badFog == 0, "the surface fades to another color than the fog around it (haze %d, %d of %d px)", haze, badFog, nFog);
    }
    // A clipped surface has no rasterized water fragment. Compare the same
    // sightline just beyond the near plane and inside it, with flat waves.
    for (int night = 0; night < 2; night++) {
        Look near = UNDER;
        near.scene = night ? NIGHT : NOON;
        near.pitch = 1.35f;
        near.height = -0.06f;
        Frame g;
        under_setup(&near, W, H, 0, &g);
        g.w.moon[3] = 0.06f;
        frame(d, seq, x, &near, &g, a.color, a.depth, W, H, MODE_OIT, 1, 0, flat, NULL, false, false);
        img_read(d, seq, &a);
        float ref = luma3(a.px + 4*(H/2*W+W/2));
        // No mesh mark in the central area, as with fixed-function clipping.
        g.s.d[3] = 0;
        g.w.blk[0] = g.w.blk[2] = 0;
        g.w.blk[1] = 0.01f;
        g.w.misc[2] = -16;
        for (int mode = MODE_CLASSIC; mode <= MODE_OIT; mode++) {
            frame(d, seq, x, &near, &g, a.color, a.depth, W, H, mode, 1, 0, flat, NULL, false, false);
            img_read(d, seq, &a);
            int i = H/2*W+W/2;
            printf("  Clipped exit night=%d mode=%d depth %.4f delta %.6f\n", night, mode, a.z[i], fabsf(luma3(a.px+4*i)-ref));
            CHECK(a.z[i] > 0.99f && fabsf(luma3(a.px+4*i)-ref) < 0.01f, "near water exit lost");
        }
    }
    // The base of a water wall should continue the optical surface of the lake.
    {
        Frame g;
        under_setup(&UNDER, W, H, 0, &g);
        g.w.moon[3] = g.s.a[0];
        g.w.amb[3] = -1.0f;
        Img lake;
        img_init(d, &lake, W, H);
        frame(d, seq, x, &UNDER, &g, lake.color, lake.depth, W, H, MODE_OIT, 1, 0, flat, NULL, false, false);
        img_read(d, seq, &lake);
        g.s.f[2] = g.dir.z > 0 ? 2.0f : -2.0f;
        g.s.f[3] = -3.0f;
        frame(d, seq, x, &UNDER, &g, a.color, a.depth, W, H, MODE_OIT, 1, 0, flat, NULL, false, false);
        img_read(d, seq, &a);
        int strip = 0, seam = 0;
        for (size_t i = 0; i < n; ++i) {
            if (!(a.z[i] > 0 && lake.z[i] - a.z[i] > 1e-5f)) continue;
            strip++;
            if (fabs(luma3(a.px + 4*i) - luma3(lake.px + 4*i)) > 0.04) seam++;
        }
        printf("  Water wall join: %d of %d pixels differ from the lake\n", seam, strip);
        CHECK(strip > 500 && seam * 100 < strip, "water wall seam %d of %d", seam, strip);
        img_free(&lake);
    }
    // Inside a tall sheet the same strip is a vertical exit even when
    // the basin happens to line up with the visible row of blocks.
    for (int night = 0; night < 2; night++) {
        Look sheet = UNDER;
        sheet.scene = night ? NIGHT : NOON;
        Frame g;
        under_setup(&sheet, W, H, 0, &g);
        g.w.moon[3] = g.s.a[0];
        g.w.amb[3] = -2.0f;
        g.s.f[2] = g.dir.z > 0 ? 2.0f : -2.0f;
        g.s.f[3] = -3.0f;
        frame(d, seq, x, &sheet, &g, a.color, a.depth, W, H, MODE_OIT, 1, 2, flat, NULL, false, false);
        img_read(d, seq, &a);
        int vertical = 0;
        for (size_t i = 0; i < n; ++i)
            if (a.z[i] > 0 && fabsf(a.px[4*i+1]-0.5f) < 0.01f && fabsf(a.px[4*i+2]-0.5f) > 0.48f) vertical++;
        printf("  Inside sheet night=%d: %d vertical pixels\n", night, vertical);
        CHECK(vertical > 500, "sheet incorrectly bent into a lake");
    }
    // Look through a hanging water block at grazing incidence. A vertical
    // side and its bottom meet along the same sightline to the bank.
    for (int night = 0; night < 2; night++) for (int bank = 0; bank < 2; bank++) {
        Look ledge = UNDER;
        ledge.scene = night ? NIGHT : NOON;
        ledge.pitch = 0.39f;
        ledge.height = -1.0f;
        Frame g;
        under_setup(&ledge, W, H, 0, &g);
        ledge.yaw += M_PI_2 - atan2f(g.dir.z, g.dir.x);
        under_setup(&ledge, W, H, 0, &g);
        g.w.moon[3] = 0.05f;
        g.w.amb[3] = -2.0f;
        for (int axis = 0; axis < 3; axis++) g.s.c[axis] = 6.0f * g.dir[axis];
        g.s.c[3] = bank ? 0.45f : 0.0f;
        float ref[32*32*3];
        for (int bottom = 0; bottom < 2; bottom++) {
            g.s.f[2] = 2.0f;
            g.s.f[3] = bottom ? 0 : 4;
            g.s.a[0] = 1.001f;
            frame(d, seq, x, &ledge, &g, a.color, a.depth, W, H, MODE_OIT, 1, 0, flat, NULL, false, false);
            img_read(d, seq, &a);
            double diff = 0;
            int k = 0;
            for (int y = H/2-16; y < H/2+16; y++) for (int xx = W/2-16; xx < W/2+16; xx++) {
                int i = y*W+xx;
                CHECK(a.z[i] > 0, "missing water ledge");
                for (int ch = 0; ch < 3; ch++, k++) {
                    if (!bottom) ref[k] = a.px[4*i+ch];
                    else diff += fabsf(ref[k]-a.px[4*i+ch]);
                }
            }
            if (bottom) {
                printf("  Hanging water night=%d bank=%d side/bottom difference %.6f\n", night, bank, diff/k);
                CHECK(diff/k < 0.02, "discontinuity under hanging water");
            }
        }
    }
    // A water top below an underwater eye, as at a submerged sign.
    {
        Look pocket = UNDER;
        pocket.pitch = -0.9f;
        pocket.height = 3.0f;
        Img ref;
        img_init(d, &ref, W, H);
        Frame g;
        under_setup(&pocket, W, H, 0, &g);
        frame(d, seq, x, &pocket, &g, ref.color, ref.depth, W, H, MODE_VANILLA, 1, 0, flat, NULL, false, false);
        img_read(d, seq, &ref);
        for (int mode = MODE_CLASSIC; mode <= MODE_OIT; mode++) {
            frame(d, seq, x, &pocket, &g, a.color, a.depth, W, H, mode, 1, 0, flat, NULL, false, false);
            img_read(d, seq, &a);
            int changed = 0;
            for (size_t i = 0; i < n; i++) {
                if (a.z[i] > 0 && fabsf(ref.px[4*i+2] - a.px[4*i+2]) > 0.01f) changed++;
            }
            CHECK(changed > n/4, "submerged top retained vanilla water in mode %d (%d)", mode, changed);
        }
        img_free(&ref);
    }
    // Looking out through a wall at lake level, the surface distance
    // clamps to 0.05. Its side still faces the camera, even just above the horizon.
    {
        Look side = UNDER;
        side.pitch = 0.28f;
        side.yaw = M_PI_2 - atan2f(sb[NOON].sky.sun[2], sb[NOON].sky.sun[0]);
        Frame g;
        under_setup(&side, W, H, 0, &g);
        g.w.moon[3] = 0.05f;
        g.w.amb[3] = -1.0f;
        g.s.f[2] = 0.5f;
        g.s.f[3] = 8.0f;
        frame(d, seq, x, &side, &g, a.color, a.depth, W, H, MODE_OIT, 1, 2, flat, NULL, false, false);
        img_read(d, seq, &a);
        int tilted = 0;
        for (int y = H/2 - 12; y < H/2 + 12; y++) for (int xx = W/2 - 24; xx < W/2 + 24; xx++) {
            const float *normal = a.px + 4*(y*W+xx);
            if (fabsf(normal[1] - 0.5f) > 0.02f || normal[2] > 0.02f) tilted++;
        }
        CHECK(tilted == 0, "wall turned into lake across %d pixels", tilted);
    }
    // A horizontal view across a stepped wall reaches alternating side
    // faces. Neither the lake height nor the face axis should close the view.
    for (int oblique = 0; oblique < 2; oblique++) {
        Look side = UNDER;
        side.pitch = 0.28f;
        side.yaw = (oblique ? 0.45f : M_PI_2) - atan2f(sb[NOON].sky.sun[2], sb[NOON].sky.sun[0]);
        Frame g;
        under_setup(&side, W, H, 0, &g);
        g.w.moon[3] = 0.65f;
        g.w.amb[3] = -1.0f;
        g.s.f[2] = oblique ? 0.5f : 2.5f;
        g.s.f[3] = 8.0f;
        // The magenta target behind the wall must remain visible in the final color.
        for (int axis = 0; axis < 3; axis++) g.s.c[axis] = 6.0f * g.dir[axis];
        g.s.c[3] = 0.8f;
        frame(d, seq, x, &side, &g, a.color, a.depth, W, H, MODE_OIT, 1, 0, flat, NULL, false, false);
        img_read(d, seq, &a);
        int bad = 0;
        for (int y = H/2 - 8; y < H/2 + 8; y++) for (int xx = W/2 - 16; xx < W/2 + 16; xx++) {
            size_t i = y * W + xx;
            const float *pixel = a.px + 4*i;
            if (!(a.z[i] > 0 && pixel[0] > pixel[1] + 0.18f && pixel[2] > pixel[1] + 0.18f)) bad++;
        }
        CHECK(!bad, "wall %s across %d pixels", oblique ? "lost transmission" : "horizontal band", bad);

        // The same exposed side at night, crossing the basin search boundary.
        side.scene = NIGHT;
        side.pitch = -0.15f;
        side.yaw = (oblique ? 0.45f : M_PI_2) - atan2f(sb[NIGHT].sky.moon[2], sb[NIGHT].sky.moon[0]);
        under_setup(&side, W, H, 0, &g);
        g.s.f[2] = oblique ? 0.8f : 2.0f;
        g.s.f[3] = 8.0f;
        for (int axis = 0; axis < 3; axis++) g.s.c[axis] = 6.0f * g.dir[axis];
        g.s.c[3] = 1.0f;
        float reference[32*32];
        double jump = 0, motion = 0;
        for (int pass = 0; pass < 3; pass++) {
            g.w.amb[3] = pass == 1 ? 1.0f : -1.0f;
            g.w.moon[3] = pass == 1 ? 48.0f : 0.05f;
            if (pass == 2) wave_offsets(1235.0, g.w.offs);
            frame(d, seq, x, &side, &g, a.color, a.depth, W, H, MODE_OIT, 1, 0, NULL, NULL, false, false);
            img_read(d, seq, &a);
            int k = 0;
            for (int y = H/2-16; y < H/2+16; y++) for (int xx = W/2-16; xx < W/2+16; xx++, k++) {
                float red = a.px[4*(y*W+xx)];
                if (!pass) reference[k] = red;
                else if (pass == 1) jump += fabs(red - reference[k]);
                else motion += fabs(red - reference[k]);
            }
        }
        printf("  Night wall oblique=%d: basin change %.6f, ripple change %.6f\n", oblique, jump/1024, motion/1024);
        CHECK(jump/1024 < 0.002 && motion/1024 > 0.002, "wall changed with basin or lost its texture");
    }
    // 1a2. the same with a water side face in front (an air pocket): the side below the surface gets vanilla's fog, the surface the body color.
    {
        Frame ff;
        under_setup(&UNDER, W, H, 0, &ff);
        ff.s.f[2] = ff.dir.z > 0 ? 2.0f : -2.0f; ff.s.f[3] = 8.0f;
        ff.w.moon[3] = 3.0f;
        for (int i = 0; i < 4; i++) ff.w.fog[i] = i & 1 ? 0.5f : 0.0f;
        ff.w.fogCol[3] = 1.0f;
        r = frame(d, seq, x, &UNDER, &ff, a.color, a.depth, W, H, MODE_OIT, 1, 0, flat, NULL, false, false);
        CHECK(r == 1, "under water side fog shading ran");
        img_read(d, seq, &a);
        simd_float4x4 fi = simd_inverse(ff.s.vp);
        int nSide = 0, badSide = 0, nTop = 0, badTop = 0;
        for (int y = 0; y < H; y++) for (int xx = 0; xx < W; xx++) {
            size_t i = (size_t)y * W + xx;
            if (!(a.z[i] > 0.0f)) continue;
            simd_float4 q = simd_mul(fi, (simd_float4){ (xx + 0.5f) / W * 2.0f - 1.0f, (y + 0.5f) / H * 2.0f - 1.0f, a.z[i], 1.0f });
            float py = q.y / q.w;
            bool side = py < 2.7f, top = fabsf(py - 3.0f) < 0.01f && fabsf(q.z / q.w - ff.s.f[2]) > 0.1f, same = true;
            for (int c = 0; c < 3; c++) same = same && fabsf(a.px[i * 4 + c] - UNDER_FOG[c]) <= 2e-3f;
            if (side) { nSide++; badSide += !same; }
            if (top) { nTop++; badTop += same; }
        }
        printf("  %s under water full fog, side face: %d px, %d off; surface %d px, %d off\n", d->m4 ? "Metal 4" : "Metal 3", nSide, badSide, nTop, badTop);
        CHECK(nSide > 1000 && badSide == 0 && nTop > 1000 && badTop == 0, "another color than the fog around it (side %d of %d, surface %d of %d)", badSide, nSide, badTop, nTop);
    }
    // 1a3. a dry tunnel seen through its water side in full daylight (a waterfall): the tunnel up to the edges of the opening, no strips of sky or water color.
    // With as little daylight as water has at that depth (an air pocket): the water's look all over, nothing of the tunnel; also with the haze off.
    // Cases 3 and 4 are waterfalls again: the surface found just above the camera (it jumps in stepped water), and little daylight with the camera in flowing water.
    for (int kind = 0; kind < 5; kind++) {
        int pocket = kind < 3 ? kind : 0;
        Look tl = UNDER;
        Frame ff;
        tl.pitch = 0.0f;
        under_setup(&tl, W, H, 0, &ff);
        tl.yaw += 1.45f - atan2f(ff.dir.z, ff.dir.x);
        under_setup(&tl, W, H, 0, &ff);
        ff.s.f[2] = 2.0f; ff.s.f[3] = 8.0f;
        ff.s.g[1] = 0.8f; ff.s.g[2] = 0.7f; ff.s.g[3] = pocket || kind == 4 ? -2.0f : -1.0f;
        ff.w.moon[3] = pocket == 2 ? -3.0f : kind == 3 ? 1.2f : 3.0f;
        if (kind == 4) ff.w.blk[3] = 1.25f;
        r = frame(d, seq, x, &tl, &ff, a.color, a.depth, W, H, MODE_OIT, 1, 0, flat, NULL, false, false);
        CHECK(r == 1, "under water tunnel shading ran");
        img_read(d, seq, &a);
        simd_float4x4 fi = simd_inverse(ff.s.vp);
        int nIn = 0, badIn = 0;
        for (int y = 0; y < H; y++) for (int xx = 0; xx < W; xx++) {
            size_t i = (size_t)y * W + xx;
            simd_float4 q = simd_mul(fi, (simd_float4){ (xx + 0.5f) / W * 2.0f - 1.0f, (y + 0.5f) / H * 2.0f - 1.0f, 0.001f, 1.0f });
            simd_float3 v = q.xyz / q.w;
            if (v.z <= 0.0f) continue;
            v *= 2.0f / v.z;
            if (fabsf(v.x) > 0.79f || fabsf(v.y) > 0.69f) continue;
            nIn++;
            double l = luma3(a.px + i * 4), want = 0.2126 * 0.30 + 0.7152 * 0.25 + 0.0722 * 0.20;
            // blue over red tells the water's color from the tunnel's (0.67)
            if (pocket ? a.px[i * 4 + 2] < 3.0f * a.px[i * 4] : l < 0.6 * want || l > 1.6 * want || a.px[i * 4 + 2] > 1.4f * a.px[i * 4]) badIn++;
        }
        printf("  %s under water tunnel entrance, %s: %d px, %d of another color\n", d->m4 ? "Metal 4" : "Metal 3",
               pocket == 2 ? "air pocket, haze off" : pocket ? "air pocket" : kind == 4 ? "waterfall, camera in flowing water" : kind ? "waterfall, low surface" : "waterfall", nIn, badIn);
        CHECK(nIn > 5000 && badIn == 0, "a tunnel's entrance has another color (case %d, %d of %d px)", kind, badIn, nIn);
    }
    // 1b. the window's edge itself, independent of the softened rim: the sign of Snell's discriminant (debug view 3, red) flips within 0.5 degrees of
    // asin(1 / 1.333); no pixel inside is outside the window and none outside is inside.
    r = frame(d, seq, x, &UNDER, &f, a.color, a.depth, W, H, MODE_CLASSIC, 1, 3, flat, NULL, false, false);
    CHECK(r == 1, "under water debug view ran");
    img_read(d, seq, &a);
    const double crit = asin(1.0 / 1.333) * 180.0 / M_PI;
    double maxIn = 0, minOut = 90;
    int nUnder = 0, wrong = 0;
    for (int y = 0; y < H; y++) for (int xx = 0; xx < W; xx++) {
        size_t i = (size_t)y * W + xx;
        if (!(a.px[i * 4 + 1] > 0.5f)) continue; // the underside only
        simd_float2 ndc = { (xx + 0.5f) / W * 2.0f - 1.0f, (y + 0.5f) / H * 2.0f - 1.0f };
        simd_float4 pa = simd_mul(inv, (simd_float4){ ndc.x, ndc.y, 1.0f, 1.0f }), pb = simd_mul(inv, (simd_float4){ ndc.x, ndc.y, 0.5f, 1.0f });
        simd_float3 dir = simd_normalize(pb.xyz / pb.w - pa.xyz / pa.w);
        double ang = acos(fmin(fmax(dir.y, -1.0), 1.0)) * 180.0 / M_PI;
        nUnder++;
        if (a.px[i * 4] > 0.5f) maxIn = fmax(maxIn, ang); else minOut = fmin(minOut, ang);
        if ((a.px[i * 4] > 0.5f) != (ang < crit)) wrong++;
    }
    printf("  %s under water: Snell's discriminant crosses zero between %.2f and %.2f deg (critical %.2f), %d of %d underside px on the wrong side\n",
           d->m4 ? "Metal 4" : "Metal 3", maxIn, minOut, crit, wrong, nUnder);
    CHECK(nUnder > 10000 && fabs(maxIn - crit) < 0.5 && fabs(minOut - crit) < 0.5 && wrong <= nUnder / 2000,
          "Snell's window edge at %.2f..%.2f deg, not %.2f (%d wrong)", maxIn, minOut, crit, wrong);
    // 2. finite with waves, classic and OIT
    r = frame(d, seq, x, &UNDER, &f, a.color, a.depth, W, H, MODE_OIT, 2, 0, NULL, NULL, false, false);
    CHECK(r == 1, "under water OIT shading ran");
    img_read(d, seq, &a);
    check_finite(a.px, n, "under water OIT");
    // Side faces use the same refracted scene and reflection in classic and OIT.
    for (int vanilla = 0; vanilla <= 1; vanilla++) {
        Frame g;
        under_setup(&UNDER, W, H, 0, &g);
        g.s.f[2] = g.dir.z > 0 ? 2.0f : -2.0f; g.s.f[3] = 8.0f;
        Img v;
        img_init(d, &v, W, H);
        frame(d, seq, x, &UNDER, &g, v.color, v.depth, W, H, vanilla ? MODE_VANILLA : MODE_CLASSIC, 1, 0, NULL, NULL, false, false);
        img_read(d, seq, &v);
        r = frame(d, seq, x, &UNDER, &g, a.color, a.depth, W, H, MODE_OIT, 1, 0, NULL, NULL, false, false);
        CHECK(r == 1, "under water OIT side face shading ran");
        img_read(d, seq, &a);
        simd_float4x4 gi = simd_inverse(g.s.vp);
        int nWall = 0, dark = 0, off = 0, badZ = 0;
        double sumV = 0, sumO = 0, sumL = 0, sumL2 = 0;
        for (int y = 1; y < H - 1; y++) for (int xx = 1; xx < W - 1; xx++) {
            bool all = true;
            for (int k = 0; k < 9 && all; k++) {
                int px = xx + k % 3 - 1, py = y + k / 3 - 1;
                simd_float2 ndc = { (px + 0.5f) / W * 2.0f - 1.0f, (py + 0.5f) / H * 2.0f - 1.0f };
                simd_float4 pa = simd_mul(gi, (simd_float4){ ndc.x, ndc.y, 1.0f, 1.0f }), pb = simd_mul(gi, (simd_float4){ ndc.x, ndc.y, 0.5f, 1.0f });
                simd_float3 dir = simd_normalize(pb.xyz / pb.w - pa.xyz / pa.w);
                float sa = g.s.a[0], tw = dir.y > 1e-6f ? sa / dir.y : 1e9f, ts = dir.z * g.s.f[2] > 0 ? g.s.f[2] / dir.z : 1e9f;
                simd_float3 q = dir * ts;
                all = ts < tw && fabsf(q.x) < g.s.f[3] && q.y < sa && q.y > sa - 6.0f;
            }
            if (!all) continue;
            size_t i = (size_t)y * W + xx;
            nWall++;
            double lv = luma3(v.px + i * 4), lo = luma3(a.px + i * 4);
            sumV += lv; sumO += lo;
            // A few HDR glints must not let an otherwise flat waterfall pass.
            double l = fmin(lo, 1.0);
            sumL += l;
            sumL2 += l * l;
            if (lo < 0.02) dark++;
            if (vanilla ? (lo < 0.6 * lv || lo > 1.5 * lv) : fabs(lo - lv) > 0.002) off++;
            if (fabsf(a.z[i] - v.z[i]) > 1e-5f * fmaxf(fabsf(v.z[i]), 1e-3f) + 1e-7f) badZ++;
        }
        printf("  %s under water OIT side face by day: %d px, luminance %.3f (%s %.3f), %d black, %d off, %d at the wrong depth\n",
               d->m4 ? "Metal 4" : "Metal 3", nWall, nWall ? sumO / nWall : 0.0, vanilla ? "vanilla" : "classic", nWall ? sumV / nWall : 0.0, dark, off, badZ);
        CHECK(nWall > 2000 && dark == 0 && badZ == 0 &&
              (vanilla ? (off <= nWall / 200 && sumO > 0.85 * sumV && sumO < 1.2 * sumV) : off == 0),
              "under water OIT side face (%d px, %d black, %d off, %d depth)", nWall, dark, off, badZ);
        if (vanilla) {
            double mean = sumL / nWall;
            double spread = sqrt(fmax(0.0, sumL2 / nWall - mean * mean));
            printf("  Waterfall side luminance standard deviation %.4f\n", spread);
            CHECK(spread > 0.05, "waterfall side lost its shading (standard deviation %.4f)", spread);
        }
        img_free(&v);
    }
    // 3. stability: a half pixel camera move (at the surface 3 blocks up, straight above: 3 x blocks per pixel / 2)
    float *p0 = malloc(n * 16);
    frame(d, seq, x, &UNDER, &f, a.color, a.depth, W, H, MODE_CLASSIC, 1, 0, NULL, NULL, false, false);
    readback_rgba16(d, seq, a.color, W, H, p0);
    Frame g;
    under_setup(&UNDER, W, H, 0.5f * 3.0f * f.w.cam[3], &g);
    frame(d, seq, x, &UNDER, &g, a.color, a.depth, W, H, MODE_CLASSIC, 1, 0, NULL, NULL, false, false);
    readback_rgba16(d, seq, a.color, W, H, a.px);
    double worst = 0, blockWorst = 0, mean = 0;
    enum { B = 8 };
    for (int by = 0; by < H / B; by++) for (int bx = 0; bx < W / B; bx++) {
        double bs = 0;
        for (int y = by * B; y < by * B + B; y++) for (int xx = bx * B; xx < bx * B + B; xx++) {
            size_t i = (size_t)y * W + xx;
            double l0 = luma3(p0 + i * 4), l1 = luma3(a.px + i * 4);
            double dl = fabs(l1 - l0) / fmax(l0, 0.05);
            worst = fmax(worst, dl); bs += dl; mean += dl;
        }
        if (bs / (B * B) > blockWorst && getenv("PM_WATER_VERBOSE")) printf("    block %d,%d: %.3f\n", bx * B, by * B, bs / (B * B));
        blockWorst = fmax(blockWorst, bs / (B * B));
    }
    mean /= (double)(H / B * B) * (W / B * B);
    printf("  %s under water: half pixel camera move changes the luminance by %.3f max, %.3f worst 8x8 block, %.4f mean (relative)\n",
           d->m4 ? "Metal 4" : "Metal 3", worst, blockWorst, mean);
    const float rl = 1.0f;
    CHECK(worst < 0.05 * rl && blockWorst < 0.03 * rl && mean < 0.005 * rl, "the underside shimmers under a half pixel move (%.3f block, %.4f mean)", blockWorst, mean);
    free(p0);
    // 3b. wave phases with the sun in the window: successive frames (1/60 s apart, 12 phases) looking straight at the sun's refracted image. The luminance of
    // an 8x8 block may change by at most PHASE_BLOCK_MAX (relative) from one frame to the next, so the lobe (widened by the pixel footprint) does not flicker.
    {
        Look L = UNDER;
        setup(&L, W, H, 0, 0, 1234.5, &f);
        L.yaw = 0.0f;
        L.pitch = asinf(f.k.sun[1]);
        float *prev = malloc(n * 16);
        double wblk = 0, peak = 0;
        for (int ph = 0; ph < 12; ph++) {
            Frame g2;
            setup(&L, W, H, 0, 0, 1234.5 + ph / 60.0, &g2);
            g2.w.blk[3] = wbUnder.blk[3];
            g2.w.moon[3] = wbUnder.moon[3];
            memcpy(&g2.w.offs[12], &wbUnder.offs[12], 16);
            for (int i = 0; i < 3; i++) g2.w.fogCol[i] = UNDER_FOG[i];
            frame(d, seq, x, &L, &g2, a.color, a.depth, W, H, MODE_CLASSIC, 1, 0, NULL, NULL, false, false);
            readback_rgba16(d, seq, a.color, W, H, a.px);
            for (size_t i = 0; i < n; i++) peak = fmax(peak, luma3(a.px + i * 4));
            if (ph > 0) {
                for (int by = 0; by < H / B; by++) for (int bx = 0; bx < W / B; bx++) {
                    double l0 = 0, l1 = 0;
                    for (int y = by * B; y < by * B + B; y++) for (int xx = bx * B; xx < bx * B + B; xx++) {
                        size_t i = (size_t)y * W + xx;
                        l0 += luma3(prev + i * 4); l1 += luma3(a.px + i * 4);
                    }
                    wblk = fmax(wblk, fabs(l1 - l0) / fmax(l0, 0.05 * B * B));
                }
            }
            memcpy(prev, a.px, n * 16);
        }
        printf("  %s under water, sun in the window, 12 wave phases: peak luminance %.2f, worst 8x8 block change %.3f between frames\n", d->m4 ? "Metal 4" : "Metal 3", peak, wblk);
        CHECK(peak > 1.0 && wblk < PHASE_BLOCK_MAX, "the sun's image flickers over the wave phases (peak %.2f, block change %.3f)", peak, wblk);
        free(prev);
    }
    // 3b. a tree trunk above the water seen from below, with a post under water in front of a part of it: the post must not show up a second time in the
    // surface, and the trunk behind it must not be cut out. PM_WATER_PLANT_PNG: without | with the post.
    {
        Look pl = UNDER;
        Frame fp;
        pl.pitch = 0.75f;
        under_setup(&pl, W, H, 0, &fp);
        simd_float3 az = simd_normalize((simd_float3){ fp.dir.x, 0, fp.dir.z });
        float *none = malloc(n * 16);
        void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, W, H));
        uint8_t *row = malloc(n * 4), *pair = malloc(n * 8);
        // the magenta box over the surface, the grey post (b: x, z, half width, top) ending 0.3 under it
        fp.s.c[0] = az.x * 5.0f; fp.s.c[1] = 8.0f; fp.s.c[2] = az.z * 5.0f; fp.s.c[3] = 1.5f;
        long shown[2] = { 0 }, ghost = 0, lost = 0;
        for (int k = 0; k < 2; k++) {
            if (k) { fp.s.b[0] = az.x * 2.2f; fp.s.b[1] = az.z * 2.2f; fp.s.b[2] = 0.10f; fp.s.b[3] = 2.7f; }
            CHECK(frame(d, seq, x, &pl, &fp, a.color, a.depth, W, H, MODE_CLASSIC, 1, 0, flat, NULL, false, false) == 1, "under water scenery ran");
            img_read(d, seq, &a);
            graded8(d, seq, a.color, out8, W, H, pl.scene, row);
            for (int y = 0; y < H; y++) memcpy(pair + ((size_t)y * W * 2 + (size_t)k * W) * 4, row + (size_t)y * W * 4, (size_t)W * 4);
            simd_float4x4 iv = simd_inverse(fp.s.vp);
            for (int y = 0; y < H; y++) for (int xx = 0; xx < W; xx++) {
                size_t i = (size_t)y * W + xx;
                simd_float4 q = simd_mul(iv, (simd_float4){ (xx + 0.5f) / W * 2.0f - 1.0f, (y + 0.5f) / H * 2.0f - 1.0f, a.z[i], 1.0f });
                if (!(a.z[i] > 0.0f) || fabsf(q.y / q.w - 3.0f) > 0.01f) continue; // surface pixels only
                const float *c = a.px + i * 4;
                bool box = c[0] > 1.6f * c[1];
                shown[k] += box;
                if (k) lost += !box && none[i * 4] > 1.6f * none[i * 4 + 1];
                if (k) ghost += !box && !(none[i * 4] > 1.6f * none[i * 4 + 1]) && fmaxf(fabsf(c[0] - none[i * 4]), fabsf(c[2] - none[i * 4 + 2])) > 0.03f;
            }
            if (!k) memcpy(none, a.px, n * 16);
        }
        printf("  %s under water, a post in front of scenery: %ld px of it seen without, %ld with the post, %ld px of the post mirrored into the surface, %ld px of the scenery cut out\n",
               d->m4 ? "Metal 4" : "Metal 3", shown[0], shown[1], ghost, lost);
        if (getenv("PM_WATER_PLANT_PNG") && !d->m4) write_png(getenv("PM_WATER_PLANT_PNG"), pair, W * 2, H);
        CHECK(shown[0] > 2000 && ghost < 40, "things under water show up in the surface (%ld px)", ghost);
        CHECK(lost < 40, "things under water cut holes into the scenery above it (%ld px)", lost);
        free(none); free(row); free(pair); pm_release(out8);
    }
    // A block projects 1/9 above still water. Its lip must not reappear
    // across a strip of sky when viewed from below.
    for (int mode = MODE_CLASSIC; mode <= MODE_OIT; mode++) {
        Look lip = UNDER;
        lip.pitch = 1.15f;
        lip.yaw = 0;
        Frame g;
        under_setup(&lip, W, H, 0, &g);
        float *sky = malloc(n * 16);
        for (int k = 0; k < 2; k++) {
            if (k) {
                simd_float2 offset = simd_normalize(g.dir.xz) * 1.65f;
                g.s.b[0] = offset.x; g.s.b[1] = offset.y;
                g.s.b[2] = 0.5f; g.s.b[3] = 3.0f + 1.0f / 9.0f;
            }
            CHECK(frame(d, seq, x, &lip, &g, a.color, a.depth, W, H, mode, 1, 0, mode == MODE_CLASSIC ? flat : NULL, NULL, false, false) == 1, "waterline block");
            img_read(d, seq, &a);
            if (!k) memcpy(sky, a.px, n * 16);
        }
        long split = 0, seen = 0;
        for (int xx = W/2-40; xx < W/2+40; xx++) {
            int gap = 0, hits = 0;
            for (int y = 0; y < H; y++) {
                size_t i = ((size_t)y * W + xx) * 4;
                if (fmaxf(fabsf(a.px[i] - sky[i]), fabsf(a.px[i+2] - sky[i+2])) > 0.04f) {
                    if (gap >= 3) split++;
                    gap = 0;
                    hits++;
                } else if (hits) gap++;
            }
            seen += hits;
        }
        printf("  Waterline block mode %d: %ld visible pixels, %ld detached edges\n", mode, seen, split);
        CHECK(seen > 1000 && split == 0, "detached waterline edge");
        free(sky);
    }
    // 4. look image (Metal 3): vanilla | slim pass, looking up
    const char *png = getenv("PM_WATER_UNDER_PNG");
    if (png && !d->m4) {
        void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, W, H));
        uint8_t *row = malloc(n * 4), *pair = malloc(n * 8);
        for (int side = 0; side < 2; side++) {
            frame(d, seq, x, &UNDER, &f, a.color, a.depth, W, H, side ? MODE_CLASSIC : MODE_VANILLA, 1, 0, NULL, NULL, false, false);
            graded8(d, seq, a.color, out8, W, H, UNDER.scene, row);
            for (int y = 0; y < H; y++) memcpy(pair + ((size_t)y * W * 2 + (size_t)side * W) * 4, row + (size_t)y * W * 4, (size_t)W * 4);
        }
        write_png(png, pair, W * 2, H);
        free(row); free(pair); pm_release(out8);
    }
    // PM_WATER_FALL_PNG: from inside a waterfall, its side in full daylight and the scenery outside; level and looking down.
    png = getenv("PM_WATER_FALL_PNG");
    if (png && !d->m4) {
        void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, W, H));
        uint8_t *row = malloc(n * 4), *pair = malloc(n * 8);
        for (int down = 0; down < 2; down++) {
            Look fl = UNDER;
            Frame ff;
            fl.pitch = down ? -0.45f : 0.05f;
            under_setup(&fl, W, H, 0, &ff);
            fl.yaw += 1.1f - atan2f(ff.dir.z, ff.dir.x);
            under_setup(&fl, W, H, 0, &ff);
            ff.s.f[2] = 0.7f; ff.s.f[3] = 8.0f;
            ff.w.moon[3] = 12.0f;
            ff.s.b[0] = 7.0f; ff.s.b[1] = 14.0f; ff.s.b[2] = 2.0f; ff.s.b[3] = 1.0f;
            frame(d, seq, x, &fl, &ff, a.color, a.depth, W, H, MODE_OIT, 1, 0, NULL, NULL, false, false);
            graded8(d, seq, a.color, out8, W, H, fl.scene, row);
            for (int y = 0; y < H; y++) memcpy(pair + ((size_t)y * W * 2 + (size_t)down * W) * 4, row + (size_t)y * W * 4, (size_t)W * 4);
        }
        write_png(png, pair, W * 2, H);
        free(row); free(pair); pm_release(out8);
    }
    img_free(&a);
}

// ---- 10c: under water, looking up, a moving sequence at full resolution, graded 8 bit ---------------------------------------------------------------
// Three sequences of 8 frames at 2940 x 1846 (still water by day, rain, flowing water): the camera turns, rises into the window edge and slides, the waves advance.
// The graded 8 bit frames are appended to PM_WATER_UNDER_SEQ_OUT.<seq>.m3 / .m4; with PM_WATER_UNDER_SEQ_REF (the same prefix of another build, e.g. the
// commit before an optimization) every frame is compared and no pixel may differ by 2 or more codes.
static void test_under_seq(PMDevice *d, uint64_t *seq, Ctx *x) {
    enum { W = 2940, H = 1846, FRAMES = 8 };
    const char *outp = getenv("PM_WATER_UNDER_SEQ_OUT"), *refp = getenv("PM_WATER_UNDER_SEQ_REF");
    struct { const char *name; int scene, flowing; } seqs[3] = { { "noon", NOON, 0 }, { "rain", RAIN, 0 }, { "flow", NOON, 1 } };
    Img a;
    img_init(d, &a, W, H);
    void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, W, H));
    size_t fb = (size_t)W * H * 4;
    uint8_t *row = malloc(fb), *refRow = malloc(fb);
    for (int si = 0; si < 3; si++) {
        char path[1024], rpath[1024];
        FILE *fo = NULL, *fr = NULL;
        if (outp) {
            snprintf(path, sizeof(path), "%s.%s.%s", outp, seqs[si].name, d->m4 ? "m4" : "m3");
            fo = fopen(path, "wb");
            CHECK(fo, "open %s", path);
        }
        if (refp) {
            snprintf(rpath, sizeof(rpath), "%s.%s.%s", refp, seqs[si].name, d->m4 ? "m4" : "m3");
            fr = fopen(rpath, "rb");
            CHECK(fr, "open %s", rpath);
        }
        long n1 = 0, n2 = 0;
        int maxDiff = 0;
        for (int fi = 0; fi < FRAMES; fi++) {
            Look L = UNDER;
            L.scene = seqs[si].scene;
            L.flowing = seqs[si].flowing;
            L.yaw = 0.30f + 0.11f * fi;
            L.pitch = 0.45f + 0.12f * fi;
            Frame f;
            setup(&L, W, H, 0, 0, 1234.5, &f);
            float pxw = f.w.cam[3];
            setup(&L, W, H, 0.37f * fi * 3.0f * pxw, 0, 1234.5 + fi / 30.0, &f);
            f.w.blk[3] = wbUnder.blk[3];
            f.w.moon[3] = wbUnder.moon[3];
            memcpy(&f.w.offs[12], &wbUnder.offs[12], 16);
            for (int i = 0; i < 3; i++) f.w.fogCol[i] = UNDER_FOG[i];
            int r = frame(d, seq, x, &L, &f, a.color, a.depth, W, H, MODE_CLASSIC, 1, 0, NULL, NULL, false, false);
            CHECK(r == 1, "under water sequence frame ran");
            graded8(d, seq, a.color, out8, W, H, L.scene, row);
            if (fo) fwrite(row, 1, fb, fo);
            if (fr) {
                CHECK(fread(refRow, 1, fb, fr) == fb, "reference sequence too short");
                for (size_t i = 0; i < fb; i++) {
                    if ((i & 3) == 3) continue;
                    int dv = abs((int)row[i] - (int)refRow[i]);
                    if (dv >= 1) n1++;
                    if (dv >= 2) n2++;
                    if (dv > maxDiff) maxDiff = dv;
                }
            }
        }
        if (fo) fclose(fo);
        if (fr) fclose(fr);
        if (refp) {
            printf("  %s under water sequence %s (%d frames, %dx%d, graded 8 bit vs reference): %ld channel values differ by 1 code, %ld by 2 or more, max %d\n",
                   d->m4 ? "Metal 4" : "Metal 3", seqs[si].name, FRAMES, W, H, n1 - n2, n2, maxDiff);
            CHECK(n2 == 0, "under water sequence %s differs by 2 or more codes in %ld values", seqs[si].name, n2);
        }
    }
    free(row); free(refRow);
    pm_release(out8);
    img_free(&a);
}

static void bench_under(PMDevice *d, uint64_t *seq, Ctx *x) {
    if (!pm_pass_timing_enable(d)) return;
    enum { BW = 2940, BH = 1846, ROUNDS = 7, FR = 6 };
    Img m;
    img_init(d, &m, BW, BH);
    free(m.px); free(m.z); m.px = NULL; m.z = NULL;
    char *buf = malloc(1 << 16);
    double r[5][ROUNDS];
    Frame f;
    under_setup(&UNDER, BW, BH, 0, &f);
    for (int round = 0; round < ROUNDS; round++) {
        frame(d, seq, x, &UNDER, &f, m.color, m.depth, BW, BH, MODE_CLASSIC, 2, 0, NULL, NULL, false, false);
        pm_pass_timing_reset(d);
        for (int i = 0; i < FR; i++) {
            frame(d, seq, x, &UNDER, &f, m.color, m.depth, BW, BH, MODE_CLASSIC, 1, 0, NULL, NULL, false, false);
            frame(d, seq, x, &UNDER, &f, m.color, m.depth, BW, BH, MODE_VANILLA, 1, 0, NULL, NULL, false, false);
            frame(d, seq, x, &UNDER, &f, m.color, m.depth, BW, BH, MODE_MARKONLY, 1, 0, NULL, NULL, false, false);
            d->shWaterPrepared = 0;
            d->shWaterDirty = 0;
        }
        double ms[5];
        take_ms(d, buf, ms);
        for (int k = 0; k < 5; k++) r[k][round] = ms[k];
    }
    const char *nm[5] = { "water mark (clear only)", "water sky", "-", "underside (P1.5, in the pass)", "T marking (vs the vanilla draw)" };
    double tot = 0.0;
    printf("  %s under water cost at %dx%d (looking up, the surface over 60 %% of the view):", d->m4 ? "Metal 4" : "Metal 3", BW, BH);
    for (int k = 0; k < 5; k++) {
        if (k == 2) continue;
        qsort(r[k], ROUNDS, sizeof(double), cmpd);
        printf(" %s %.3f ms (%.3f..%.3f);", nm[k], r[k][ROUNDS / 2], r[k][0], r[k][ROUNDS - 1]);
        tot += r[k][ROUNDS / 2];
    }
    printf(" total %.3f ms\n", tot);
    free(buf);
    img_free(&m);
}

// ---- 10b: waterfall step, wall contact ray miss ----
// A terraced waterfall: vertical falling water faces beside terrain steps, seen diagonally like a flowing hillside. The exact mirror ray of the wall
// contact misses at step edges and used to hand those pixels to the bright sky fallback; count the sky-blue pixels on the hill face.
static void test_step(PMDevice *d, uint64_t *seq, Ctx *x) {
    const int W = 640, H = 360;
    Img a;
    img_init(d, &a, W, H);
    Look L = BASE;
    L.glass = 0; L.floater = 0; L.pillar = 0; L.clouds = 1; L.high = 1;
    L.height = 2.5f; L.pitch = 0.05f; L.maxDepth = 0.5f; L.slope = 0.3f; L.shore = -6.0f;
    L.yaw = -atan2f(sb[L.scene].sky.sun[2], sb[L.scene].sky.sun[0]) + 0.6f;
    Frame f;
    setup(&L, W, H, 0, 0, 1234.5, &f);
    f.s.g[1] = 3.0f; f.s.g[2] = 1.0f; f.s.g[3] = 2.0f;
    frame(d, seq, x, &L, &f, a.color, a.depth, W, H, MODE_CLASSIC, 2, 0, NULL, NULL, true, false);
    img_read(d, seq, &a);
    check_finite(a.px, (size_t)W * H, "waterfall step");
    int bright = 0;
    for (int y = 70; y < 140; y++) for (int px = 350; px < 450; px++) {
        const float *c = a.px + (y * W + px) * 4;
        if (c[2] > 0.9f && c[2] > 1.8f * c[0] && c[2] > 1.3f * c[1]) bright++;
    }
    printf("  %s waterfall step: %d bright sky-blue pixels on the step faces\n", d->m4 ? "Metal 4" : "Metal 3", bright);
    CHECK(bright < 580, "waterfall step has bright sky fallback edges (%d pixels)", bright);
    checks++;
    img_free(&a);
}

// ---- 10b: the shoreline in a world of blocks ---------------------------------------------------------------------------------------------------------------------
// The line has to be there at every kind of bank, from both sides, and nowhere else: not in open water, over a sunken block, at a waterfall or around a boat, and a
// camera move must not change where it is. The block map gives
// every water pixel its distance to the next bank. PM_WATER_OUT writes shoreline-<n>.png.
static float shore_top(int x, int z) {
    if (x < 0 || x > 23 || z > 23 || z < 0) return z > 23 ? 68.0f : x < 0 && z > 12 ? 62.9375f : 63.0f;
    if (x < 3 && z < 6 - x * 2) return 63.0f;
    if (x + z >= 37) return fminf(63.0f + (float)(x + z - 37), 66.0f);
    if ((x == 9 && z == 9) || (x == 10 && z == 10)) return 63.0f;
    return (x == 14 && z == 8) || (x < 5 && z < 3) ? 62.0f : 59.0f;
}
static bool shore_fall(int x, int z) { return z == 23 && (x == 11 || x == 12); }
static void raw_dump(PMDevice *d, const float *px, size_t n);
static void graded8(PMDevice *d, uint64_t *seq, void *tex, void *out8, int w, int h, int scene, uint8_t *out);
static void test_shoreline(PMDevice *d, uint64_t *seq, Ctx *x, const char *out) {
    const int W = 960, H = 540;
    static const struct { float eye[3], at[3]; } VIEW[] = {
        { { 6.3f, 65.6f, 4.2f }, { 10.0f, 62.5f, 11.0f } }, { { -2.4f, 64.7f, 17.3f }, { 4.0f, 62.4f, 14.0f } },
        { { 12.2f, 65.2f, 15.4f }, { 12.0f, 63.2f, 23.5f } }, { { 11.6f, 69.7f, 26.2f }, { 11.0f, 62.0f, 20.0f } },
        { { 20.2f, 64.6f, -1.7f }, { 9.0f, 62.7f, 12.0f } }, { { 1.7f, 64.3f, 2.9f }, { 1.9f, 62.9f, 4.6f } }, { { 10.3f, 64.6f, -0.9f }, { 10.6f, 62.9f, 0.9f } }, { { 4.1f, 63.75f, 4.4f }, { 2.0f, 62.75f, 2.0f } },
    };
    Img a, b;
    img_init(d, &a, W, H); img_init(d, &b, W, H);
    void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, W, H));
    uint8_t *row = malloc((size_t)W * H * 4);
    long banks = 0, drawn = 0, wrong = 0, open = 0;
    for (int n = 0; n < 24; n++) { // every view also with the camera turned by a third and two thirds of a pixel
        int v = n % 8;
        Look L = BASE;
        L.scene = NOON; L.glass = 0; L.floater = 0; L.pillar = 0; L.clouds = 1; L.high = 1; L.flowing = 0;
        simd_float3 e = { VIEW[v].eye[0], VIEW[v].eye[1], VIEW[v].eye[2] }, t = { VIEW[v].at[0], VIEW[v].at[1], VIEW[v].at[2] }, f3 = simd_normalize(t - e);
        L.height = e.y - 62.0f - 8.0f / 9.0f;
        L.pitch = asinf(f3.y);
        L.yaw = atan2f(f3.z, f3.x) - atan2f(sb[L.scene].sky.sun[2], sb[L.scene].sky.sun[0]);
        L.yaw += (float)(n / 8) / 3.0f * FOV / H;
        L.pitch += (float)(n / 8) / 3.0f * FOV / H;
        Frame f;
        setup(&L, W, H, 0, 0, 1234.5, &f);
        f.s.g[3] = 9.0f; f.s.f[1] = -1.0f;
        for (int k = 0; k < 3; k++) { f.s.c[k] = e[k]; f.w.cam[k] = e[k]; }
        f.w.cam[0] += 1.0f; f.w.cam[2] += 1024.0f - 32.0f; // the wrapped camera keeps the block grid
        simd_float4x4 inv; memcpy(&inv, f.w.invViewProj, 64);
        frame(d, seq, x, &L, &f, a.color, a.depth, W, H, MODE_CLASSIC, 2, 0, NULL, NULL, false, false);
        img_read(d, seq, &a);
        check_finite(a.px, (size_t)W * H, "shoreline");
        if (out && n < 8) {
            graded8(d, seq, a.color, out8, W, H, L.scene, row);
            char path[1024];
            snprintf(path, sizeof(path), "%s/shoreline-%d.png", out, v);
            write_png(path, row, W, H);
            frame(d, seq, x, &L, &f, b.color, b.depth, W, H, MODE_CLASSIC, 2, 15, NULL, NULL, false, false);
            graded8(d, seq, b.color, out8, W, H, L.scene, row);
            snprintf(path, sizeof(path), "%s/shoreline-%d-line.png", out, v);
            write_png(path, row, W, H);
        }
        // 15: tests only, the line alone
        frame(d, seq, x, &L, &f, b.color, b.depth, W, H, MODE_CLASSIC, 2, 15, NULL, NULL, false, false);
        img_read(d, seq, &b);
        for (int y = 0; y < H; y++) for (int px = 0; px < W; px++) {
            const float *c = b.px + ((size_t)y * W + px) * 4;
            if (!(c[2] == 0.5f && c[1] == 0.25f)) continue; // the flat water
            simd_float4 h = simd_mul(inv, (simd_float4){ (px + 0.5f) / W * 2 - 1, (y + 0.5f) / H * 2 - 1, 0.5f, 1 });
            simd_float3 dir = simd_normalize(h.xyz / h.w);
            float tt = (62.0f + 8.0f / 9.0f - e.y) / dir.y;
            if (tt > 20.0f || -dir.y < 0.15f) continue;
            float wx = e.x + dir.x * tt, wz = e.z + dir.z * tt, best = 9.0f;
            int cx = (int)floorf(wx), cz = (int)floorf(wz);
            for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) if (shore_top(cx + i, cz + j) > 62.9f && !shore_fall(cx + i, cz + j)) {
                float ddx = fmaxf(fmaxf(cx + i - wx, wx - cx - i - 1), 0), ddz = fmaxf(fmaxf(cz + j - wz, wz - cz - j - 1), 0);
                best = fminf(best, hypotf(ddx, ddz));
                // a bank on the camera's side is seen by its top edge
                float up = 1.0f / 9.0f / -dir.y, tx = wx - dir.x * up, tz = wz - dir.z * up;
                ddx = fmaxf(fmaxf(cx + i - tx, tx - cx - i - 1), 0); ddz = fmaxf(fmaxf(cz + j - tz, tz - cz - j - 1), 0);
                if (up < 0.4f && shore_top(cx + i, cz + j) == 63.0f) best = fminf(best, hypotf(ddx, ddz));
            }
            bool rim = px < 40 || y < 40 || px >= W - 40 || y >= H - 40;
            bool seen = tt * f.w.cam[3] / -dir.y < 0.06f; // under a pixel wide the line fades out
            if (best < 0.03f && !rim && seen) { banks++; drawn += c[0] > 0.3f; }
            if (best > 0.40f) { open++; wrong += c[0] > 0.02f; }
        }
    }
    printf("  %s shoreline: drawn on %.2f %% of %ld bank pixels, %ld of %ld open water pixels wrong\n", d->m4 ? "Metal 4" : "Metal 3", 100.0 * drawn / banks, banks, wrong, open);
    CHECK(banks > 500 && drawn > 0.97 * banks, "the shoreline has gaps (%ld of %ld)", banks - drawn, banks);
    CHECK(open > 100000 && wrong * 5000 < open, "a shoreline in open water (%ld px)", wrong);
    checks += 2;
    free(row);
    pm_release(out8);
    img_free(&a); img_free(&b);
}

// ---- 10b2: the water's color in front of a bank ------------------------------------------------------------------------------------------------------------------
// It belongs on the wall of the bank only. On plants and shallow beds it washed them out. The same block map tells what is behind every water pixel.
// PM_WATER_OUT writes strip-<n>.png.
static void test_strip(PMDevice *d, uint64_t *seq, Ctx *x, const char *out) {
    const int W = 960, H = 540;
    static const float VIEW[5][6] = { { 7.4f, 64.6f, 3.4f, 2.0f, 62.6f, 2.6f }, { 1.7f, 64.4f, 4.4f, 4.6f, 62.7f, 4.4f }, { 5.6f, 64.9f, 6.6f, 2.6f, 62.7f, 1.2f }, { 6.3f, 65.6f, 4.2f, 10.0f, 62.5f, 11.0f }, { 7.2f, 64.4f, 4.6f, 7.5f, 62.6f, 6.4f } };
    Img a;
    img_init(d, &a, W, H);
    void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, W, H));
    uint8_t *row = malloc((size_t)W * H * 4);
    long n[4] = { 0 }, on[4] = { 0 }; // the bank's wall, a bed, a plant, the floor of a boat
    float most = 0.0f;
    for (int v = 0; v < 5; v++) {
        Look L = BASE;
        L.scene = NOON; L.glass = 0; L.floater = 0; L.pillar = 0; L.clouds = 1; L.high = 1; L.flowing = 0;
        const float *V = VIEW[v];
        simd_float3 e = { V[0], V[1], V[2] }, f3 = simd_normalize((simd_float3){ V[3], V[4], V[5] } - e);
        L.height = e.y - 62.0f - 8.0f / 9.0f;
        L.pitch = asinf(f3.y);
        L.yaw = atan2f(f3.z, f3.x) - atan2f(sb[L.scene].sky.sun[2], sb[L.scene].sky.sun[0]);
        Frame f;
        setup(&L, W, H, 0, 0, 1234.5, &f);
        f.s.g[3] = 9.0f; f.s.f[1] = v == 4 ? -2.0f : 0.0f;
        for (int k = 0; k < 3; k++) { f.s.c[k] = e[k]; f.w.cam[k] = e[k]; }
        f.w.cam[0] += 1.0f; f.w.cam[2] += 1024.0f - 32.0f;
        simd_float4x4 inv; memcpy(&inv, f.w.invViewProj, 64);
        if (out) {
            frame(d, seq, x, &L, &f, a.color, a.depth, W, H, MODE_CLASSIC, 2, 0, NULL, NULL, false, false);
            graded8(d, seq, a.color, out8, W, H, L.scene, row);
            char path[1024];
            snprintf(path, sizeof(path), "%s/strip-%d.png", out, v);
            write_png(path, row, W, H);
        }
        frame(d, seq, x, &L, &f, a.color, a.depth, W, H, MODE_CLASSIC, 2, 16, NULL, NULL, false, false);
        img_read(d, seq, &a);
        check_finite(a.px, (size_t)W * H, "strip");
        for (int y = 0; y < H; y++) for (int px = 0; px < W; px++) {
            const float *c = a.px + ((size_t)y * W + px) * 4;
            if (c[2] != 0.5f) continue; // the flat water
            simd_float4 h = simd_mul(inv, (simd_float4){ (px + 0.5f) / W * 2 - 1, (y + 0.5f) / H * 2 - 1, 0.5f, 1 });
            simd_float3 dir = simd_normalize(h.xyz / h.w), q = e + dir * ((62.0f + 8.0f / 9.0f - e.y) / dir.y);
            int kind = -1;
            for (float t = 0.0f; t < 1.5f && kind < 0; t += 0.004f) {
                simd_float3 p = q + dir * t;
                float top = shore_top((int)floorf(p.x), (int)floorf(p.z));
                if (fabsf(p.x - 4.5f) < 0.44f && (fabsf(p.x - p.z) < 0.004f || fabsf(p.x + p.z - 9.0f) < 0.004f) && ((int)floorf(p.x * 16.0f) & 1) == 0) kind = 2;
                else if (top > 62.9f) kind = t < 0.5f ? 0 : 3;
                else if (p.y < top) kind = 1;
            }
            if (v == 4) {
                simd_float3 p = e + dir * ((62.6f - e.y) / dir.y);
                kind = p.x > 6.35f && p.x < 8.65f && p.z > 5.35f && p.z < 7.65f ? 4 : -1;
            }
            if (kind == 3 || kind < 0) continue;
            if (kind == 4) kind = 3;
            n[kind]++; on[kind] += c[0] > 0.02f;
            if (kind == 0) most = fmaxf(most, c[1]);
        }
    }
    printf("  %s water color at a bank: on %.2f %% of %ld wall pixels, %.2f %% of %ld bed, %.2f %% of %ld plant; wall brightness up to %.2f of the light\n", d->m4 ? "Metal 4" : "Metal 3",
           100.0 * on[0] / n[0], n[0], 100.0 * on[1] / n[1], n[1], 100.0 * on[2] / n[2], n[2], most);
    CHECK(n[0] > 1000 && on[0] > 0.97 * n[0], "a bank without the water's color (%ld of %ld)", n[0] - on[0], n[0]);
    CHECK(n[1] > 1000 && on[1] < 0.02 * n[1], "the bank's water color on a shallow bed (%ld of %ld)", on[1], n[1]);
    CHECK(n[2] > 200 && on[2] < 0.05 * n[2], "the bank's water color on a plant (%ld of %ld)", on[2], n[2]);
    printf("    on %ld of %ld pixels of a boat's floor\n", on[3], n[3]);
    CHECK(n[3] > 1000 && on[3] == 0, "the bank's water color on the floor of a boat (%ld of %ld)", on[3], n[3]);
    checks += 4;
    free(row);
    pm_release(out8);
    img_free(&a);
}

static const Look LAKE_RIPPLES = { "ripples", GOLDEN, 1.9f, -0.42f, 5.0f, { 0.25f, 0.46f, 0.89f }, 0, 0, 0, 0, 1, 1, 0, 0.12f, -60.0f, 18.0f };
// ---- 10d: ripples of swimmers and boats ----------------------------------------------------------------------------------------------------------------------------
// Rings around a point in front of the camera: seen on High and Ultra, from above and below, gone again without them, and nothing changes outside the field.
// PM_WATER_RIPPLES=ripples.bin (tools/TestWaterRipples.java) with PM_WATER_OUT writes ripples-<High, Ultra>.png of a boat's wake.
static uint16_t *ripple_rings(int n) {
    uint16_t *px = malloc((size_t)n * n * 4);
    for (int j = 0; j < n; j++) for (int i = 0; i < n; i++) {
        float x = ((float)i + 0.5f) * 64.0f / (float)n - 32.0f, z = ((float)j + 0.5f) * 64.0f / (float)n - 32.0f, r = fmaxf(sqrtf(x * x + z * z), 1e-3f);
        float g = 0.15f * sinf(r * 4.0f) * expf(-r * 0.12f);
        px[((size_t)j * n + i) * 2] = water_half(g * x / r);
        px[((size_t)j * n + i) * 2 + 1] = water_half(g * z / r);
    }
    return px;
}
static void test_ripples(PMDevice *d, uint64_t *seq, Ctx *x, const char *out) {
    const int W = 960, H = 540;
    Img a, b;
    img_init(d, &a, W, H);
    img_init(d, &b, W, H);
    for (int under = 0; under < 2; under++) for (int q = 1; q <= 2; q++) {
        int n = q == 2 ? 512 : 256;
        uint16_t *px = ripple_rings(n);
        Look L = under ? UNDER : BASE;
        if (!under) { L.glass = 0; L.floater = 0; L.pillar = 0; L.high = q == 2 ? 1 : 2; L.maxDepth = 18.0f; }
        Frame f;
        if (under) under_setup(&L, W, H, 0, &f); else setup(&L, W, H, 0, 0, 1234.5, &f);
        float t = fabsf(L.height / f.dir.y), cx = f.dir.x * t, cz = f.dir.z * t; // the middle of the picture
        int clouds = L.clouds ? 4 : 1;
        CHECK(pm_shaders_water_ripples(d, NULL, 0, 0, 0, 0, 0) == 0, "no ripples");
        // the first run settles the cloud history and the Hi-Z gate
        frame(d, seq, x, &L, &f, a.color, a.depth, W, H, MODE_CLASSIC, clouds, 0, NULL, NULL, false, false);
        frame(d, seq, x, &L, &f, a.color, a.depth, W, H, MODE_CLASSIC, clouds, 0, NULL, NULL, false, false);
        img_read(d, seq, &a);
        CHECK(pm_shaders_water_ripples(d, px, n, cx - 32.0f, cz - 32.0f, 1.0f / 64.0f, q) == 1, "ripples");
        frame(d, seq, x, &L, &f, b.color, b.depth, W, H, MODE_CLASSIC, clouds, 0, NULL, NULL, false, false);
        img_read(d, seq, &b);
        check_finite(b.px, (size_t)W * H, "ripples");
        long on = 0, all = 0;
        for (int y = H / 2 - 100; y < H / 2 + 100; y++) for (int i = W / 2 - 150; i < W / 2 + 150; i++) {
            size_t at = ((size_t)y * W + i) * 4;
            float l0 = luma3(a.px + at), l1 = luma3(b.px + at);
            all++; on += fabsf(l1 - l0) > 0.02f * fmaxf(l0, 0.05f);
        }
        long changed = img_diff(&a, &b);
        CHECK(pm_shaders_water_ripples(d, NULL, n, 500.0f, 500.0f, 1.0f / 64.0f, q) == 1, "ripples elsewhere");
        frame(d, seq, x, &L, &f, b.color, b.depth, W, H, MODE_CLASSIC, clouds, 0, NULL, NULL, false, false);
        img_read(d, seq, &b);
        long outside = img_diff(&a, &b);
        CHECK(pm_shaders_water_ripples(d, NULL, n, NAN, 0.0f, 1.0f / 64.0f, q) == 0, "garbage refused");
        frame(d, seq, x, &L, &f, b.color, b.depth, W, H, MODE_CLASSIC, clouds, 0, NULL, NULL, false, false);
        img_read(d, seq, &b);
        long off = img_diff(&a, &b);
        printf("  %s ripples %s, %s: %.1f %% of the middle changes visibly, %ld pixels in all, %ld with the field elsewhere, %ld without\n", d->m4 ? "Metal 4" : "Metal 3",
               under ? "from below" : "from above", q == 2 ? "Ultra" : "High", 100.0 * on / all, changed, outside, off);
        CHECK(on > all / 10, "ripples hardly show (%ld of %ld)", on, all);
        CHECK(outside == 0 && off == 0, "ripples change water they are not on (%ld, %ld)", outside, off);
        checks += 5;
        free(px);
    }
    const char *file = getenv("PM_WATER_RIPPLES");
    if (file && out) {
        uint16_t *px = malloc(512 * 512 * 4), *half = malloc(256 * 256 * 4);
        FILE *fp = fopen(file, "rb");
        CHECK(fp && fread(px, 4, 512 * 512, fp) == 512 * 512, "ripples %s (run TestWaterRipples with this directory)", file);
        fclose(fp);
        for (int j = 0; j < 256; j++) for (int i = 0; i < 256; i++) for (int c = 0; c < 2; c++) {
            float s = 0.0f;
            for (int k = 0; k < 4; k++) { __fp16 h; memcpy(&h, &px[(((size_t)j * 2 + (k >> 1)) * 512 + i * 2 + (k & 1)) * 2 + c], 2); s += 0.25f * (float)h; }
            half[((size_t)j * 256 + i) * 2 + c] = water_half(s);
        }
        void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, W, H));
        uint8_t *row = malloc((size_t)W * H * 4);
        for (int q = 1; q <= 2; q++) {
            Look L = LAKE_RIPPLES;
            L.high = q == 2 ? 1 : 2;
            Frame f;
            setup(&L, W, H, 0, 0, 1234.5, &f);
            float t = fabsf(L.height / f.dir.y);
            // the boat (20 + 32 blocks into the field, its middle row) a little past the middle of the picture
            pm_shaders_water_ripples(d, q == 2 ? px : half, q == 2 ? 512 : 256, f.dir.x * t - 38.0f, f.dir.z * t - 32.0f, 1.0f / 64.0f, q);
            frame(d, seq, x, &L, &f, a.color, a.depth, W, H, MODE_CLASSIC, 8, 0, NULL, NULL, false, false);
            graded8(d, seq, a.color, out8, W, H, L.scene, row);
            char path[1024];
            snprintf(path, sizeof(path), "%s/ripples-%s.png", out, q == 2 ? "Ultra" : "High");
            write_png(path, row, W, H);
        }
        pm_release(out8);
        free(row); free(px); free(half);
    }
    pm_shaders_water_ripples(d, NULL, 0, 0, 0, 0, 0);
    img_free(&a);
    img_free(&b);
}

// ---- 10c: holes in the reflection of a terraced bank -------------------------------------------------------------------------------------------------------------
// A reflected ray that finds nothing shows the sky; between two steps of a bank that was a ragged pale line. Counts pale pixels with the dark bank within 6 pixels on
// both sides, in the reflection alone. PM_WATER_OUT writes ragged-<n>.png (the frame) and ragged-<n>-refl.png.
static void test_ragged(PMDevice *d, uint64_t *seq, Ctx *x, const char *out) {
    const int W = 1470, H = 923;
    static const float VIEW[3][6] = { { 14.0f, 65.0f, 10.0f, 18.5f, 63.0f, 18.0f }, { 17.3f, 64.6f, 13.1f, 19.6f, 62.8f, 17.2f }, { 10.4f, 66.4f, 14.6f, 17.0f, 63.0f, 19.0f } };
    Img a;
    img_init(d, &a, W, H);
    void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, W, H));
    uint8_t *row = malloc((size_t)W * H * 4);
    long holes = 0, bank = 0;
    for (int hi = 1; hi <= 2; hi++) for (int v = 0; v < 3; v++) {
        Look L = BASE;
        L.scene = NOON; L.glass = 0; L.floater = 0; L.pillar = 0; L.clouds = 1; L.high = hi; L.flowing = 0;
        const float *V = VIEW[v];
        simd_float3 e = { V[0], V[1], V[2] }, f3 = simd_normalize((simd_float3){ V[3], V[4], V[5] } - e);
        L.height = e.y - 62.0f - 8.0f / 9.0f;
        L.pitch = asinf(f3.y);
        L.yaw = atan2f(f3.z, f3.x) - atan2f(sb[L.scene].sky.sun[2], sb[L.scene].sky.sun[0]);
        Frame f;
        setup(&L, W, H, 0, 0, 1234.5, &f);
        f.s.g[3] = 9.0f; f.s.f[1] = 0.0f;
        for (int k = 0; k < 3; k++) { f.s.c[k] = e[k]; f.w.cam[k] = e[k]; }
        f.w.cam[0] += 1.0f; f.w.cam[2] += 1024.0f - 32.0f;
        if (getenv("PM_WATER_SSR_PROBE")) f.w.misc[2] = (float)atof(getenv("PM_WATER_SSR_PROBE"));
        if (out) {
            frame(d, seq, x, &L, &f, a.color, a.depth, W, H, MODE_CLASSIC, 3, 0, NULL, NULL, false, false);
            graded8(d, seq, a.color, out8, W, H, L.scene, row);
            char path[1024];
            snprintf(path, sizeof(path), "%s/ragged-%d-%d.png", out, hi, v);
            write_png(path, row, W, H);
        }
        frame(d, seq, x, &L, &f, a.color, a.depth, W, H, MODE_CLASSIC, 3, 3, NULL, NULL, false, false);
        img_read(d, seq, &a);
        check_finite(a.px, (size_t)W * H, "ragged");
        if (getenv("PM_WATER_RAW_OUT")) raw_dump(d, a.px, (size_t)W * H * 4);
        if (out) {
            graded8(d, seq, a.color, out8, W, H, L.scene, row);
            char path[1024];
            snprintf(path, sizeof(path), "%s/ragged-%d-%d-refl.png", out, hi, v);
            write_png(path, row, W, H);
        }
        // the sky is far bluer than anything in this scene
        #define SKY(i) (a.px[(i) * 4 + 2] > 0.30f && a.px[(i) * 4 + 2] > a.px[(i) * 4])
        long h0 = holes, b0 = bank;
        for (int y = 6; y < H - 6; y++) for (int px = 6; px < W - 6; px++) {
            size_t i = (size_t)y * W + px;
            if (!SKY(i)) { bank++; continue; }
            bool l = false, r = false, u = false, b = false;
            for (int k = 1; k <= 6; k++) { l |= !SKY(i - k); r |= !SKY(i + k); u |= !SKY(i - (size_t)k * W); b |= !SKY(i + (size_t)k * W); }
            holes += (l && r) || (u && b);
        }
        #undef SKY
        printf("    %s view %d: %ld pale pixels in %ld of the bank\n", hi == 1 ? "Ultra" : "High", v, holes - h0, bank - b0);
    }
    printf("  %s reflection holes: %ld\n", d->m4 ? "Metal 4" : "Metal 3", holes);
    // about 5900 are real sky between the waves (the same with twice the ray steps); the ragged lines made it 8600
    CHECK(holes < 6500, "ragged pale lines in the reflection of a bank (%ld px)", holes);
    checks++;
    free(row);
    pm_release(out8);
    img_free(&a);
}

// ---- 11: looks ----------------------------------------------------------------------------------------------------------------------------------------------
static void graded8(PMDevice *d, uint64_t *seq, void *tex, void *out8, int w, int h, int scene, uint8_t *out) {
    void *rb = pm_buffer_create(d, (size_t)w * h * 4);
    float fr[40] = { 0 };
    assert(pm_shaders_resolve_graded(d, tex, out8, fr, 3, getenv("PM_WATER_NODITHER") ? 0.0f : 1.0f / 255.0f, 0, sb[scene].grade) == 1);
    pm_copy_texture_to_buffer(d, out8, 0, 0, 0, 0, w, h, rb, 0, w * 4);
    submit_and_wait(d, seq);
    memcpy(out, pm_buffer_contents(rb), (size_t)w * h * 4);
    pm_release(rb);
}

static const Look LOOKS[] = {
    //  name           scene    yaw    pitch  height tint                       flow pil flo gla high cl  uni slope  shore  maxD
    { "noon-ocean",    NOON,    0.35f, -0.10f, 5.0f, { 0.25f, 0.46f, 0.89f },  0,   1,  0,  0,  1,   1,  0,  0.10f, -60.0f, 24.0f },
    { "sunset-lake",   SUNSET,  0.05f, -0.06f, 3.0f, { 0.25f, 0.46f, 0.89f },  0,   1,  0,  0,  1,   1,  0,  0.15f, -25.0f, 10.0f },
    { "night",         NIGHT,   0.10f, -0.12f, 4.0f, { 0.25f, 0.46f, 0.89f },  0,   1,  0,  0,  1,   1,  0,  0.12f, -30.0f, 14.0f },
    { "rain",          RAIN,    1.20f, -0.14f, 4.0f, { 0.25f, 0.46f, 0.89f },  0,   1,  0,  0,  1,   1,  0,  0.12f, -30.0f, 14.0f },
    { "shallow-river", GOLDEN,  2.40f, -0.45f, 3.0f, { 0.25f, 0.55f, 0.85f },  1,   0,  0,  0,  0,   1,  0,  0.35f,  -8.0f,  2.5f },
    { "shore-grazing", NOON,   -1.40f, -0.03f, 1.6f, { 0.26f, 0.84f, 0.93f },  0,   1,  0,  0,  1,   1,  0,  0.08f,  -6.0f,  9.0f },
};

// PM_WATER_RAW_OUT=path: the shaded look buffers (classic, then OIT) appended to path.m3 / path.m4, to compare the above water output of two builds bit for bit.
static void raw_dump(PMDevice *d, const float *px, size_t n) {
    char path[1024];
    snprintf(path, sizeof(path), "%s.%s", getenv("PM_WATER_RAW_OUT"), d->m4 ? "m4" : "m3");
    FILE *fp = fopen(path, "ab");
    CHECK(fp, "raw dump %s", path);
    fwrite(px, 4, n, fp);
    fclose(fp);
}

static void test_looks(PMDevice *d, uint64_t *seq, Ctx *x, const char *out) {
    const int W = 960, H = 540, N = (int)(sizeof(LOOKS) / sizeof(LOOKS[0]));
    Img a;
    img_init(d, &a, W, H);
    void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, W, H));
    uint8_t *row = malloc((size_t)W * H * 4), *pair = malloc((size_t)W * 2 * H * 4);
    const int OW = W, OH = H / 2; // overview: each pair at half size, stacked
    uint8_t *ov = calloc((size_t)OW * OH * N * 4, 1);
    for (int l = 0; l < N; l++) {
        Look LP = LOOKS[l];
        if (getenv("PM_WATER_LOOKHIGH")) LP.high = atoi(getenv("PM_WATER_LOOKHIGH")); // tests: 0 Medium, 1 Ultra (full resolution SSR), 2 High (half resolution march)
        if (getenv("PM_WATER_PROBE") && l == 0) { LP.pitch = -0.52f; LP.maxDepth = 40.0f; LP.shore = -400.0f; }
        const Look *L = &LP;
        Frame f;
        setup(L, W, H, 0, 0, 1234.5, &f);
        for (int side = 0; side < 2; side++) {
            frame(d, seq, x, L, &f, a.color, a.depth, W, H, side == 0 ? MODE_VANILLA : MODE_CLASSIC, L->clouds ? 8 : 1, side && getenv("PM_WATER_LOOKDBG") ? atoi(getenv("PM_WATER_LOOKDBG")) : 0, NULL, NULL, false, false);
            readback_rgba16(d, seq, a.color, W, H, a.px);
            check_finite(a.px, (size_t)W * H, L->name);
            if (side && getenv("PM_WATER_RAW_OUT")) raw_dump(d, a.px, (size_t)W * H * 4);
            graded8(d, seq, a.color, out8, W, H, L->scene, row);
            if (getenv("PM_WATER_PROBE") && l == 0) {
                double acc[3] = { 0 };
                for (int yy = H / 2 - 10; yy <= H / 2 + 10; yy++) for (int xx = W / 2 - 10; xx <= W / 2 + 10; xx++) for (int c = 0; c < 3; c++) acc[c] += row[((size_t)yy * W + xx) * 4 + c];
                printf("    probe %s 30 deg down: sRGB %.0f %.0f %.0f\n", side ? "water" : "vanilla", acc[0] / 441, acc[1] / 441, acc[2] / 441);
            }
            for (int y = 0; y < H; y++) memcpy(pair + ((size_t)y * W * 2 + (size_t)side * W) * 4, row + (size_t)y * W * 4, (size_t)W * 4);
        }
        if (getenv("PM_WATER_RAW_OUT")) {
            frame(d, seq, x, L, &f, a.color, a.depth, W, H, MODE_OIT, L->clouds ? 8 : 1, 0, NULL, NULL, false, false);
            readback_rgba16(d, seq, a.color, W, H, a.px);
            raw_dump(d, a.px, (size_t)W * H * 4);
        }
        if (out) {
            char path[1024];
            snprintf(path, sizeof(path), "%s/water-%s.png", out, L->name);
            write_png(path, pair, W * 2, H);
            for (int y = 0; y < OH; y++) for (int xx = 0; xx < OW; xx++) for (int c = 0; c < 4; c++) {
                int sx = xx * 2, sy = y * 2;
                int v = 0;
                for (int k = 0; k < 4; k++) v += pair[(((size_t)(sy + (k >> 1)) * W * 2) + sx + (k & 1)) * 4 + c];
                ov[(((size_t)l * OH + y) * OW + xx) * 4 + c] = (uint8_t)(v / 4);
            }
        }
    }
    if (out) {
        char path[1024];
        snprintf(path, sizeof(path), "%s/water-overview.png", out);
        write_png(path, ov, OW, OH * N);
        printf("  look images (left: the current look, right: phase 8) in %s\n", out);
    }
    free(row); free(pair); free(ov);
    pm_release(out8);
    img_free(&a);
}

// ---- water colour under vertical camera motion (sunset lake, seabed in whole block steps) -------------------------------------------------------------------
static const Look LAKE = { "lake-down", SUNSET, 0.05f, -0.80f, 4.0f, { 0.25f, 0.46f, 0.89f }, 0, 0, 0, 0, 0, 1, 0, 0.15f, -25.0f, 6.0f };
static int g_flipScene = -1;
static int g_flipDbg = -1; // -1: the PM_WATER_FLIPDBG env or 0
// The water pixels of the frame: the ones a constant debug view (13: grey, 14: black) changes. The mean luminance is over them only.
static double lake_frame(PMDevice *d, uint64_t *seq, Ctx *x, Img *a, void *out8, int W, int H, float height, uint8_t *g8, float *lum) {
    Look L = LAKE;
    if (g_flipScene >= 0) L.scene = g_flipScene;
    else if (getenv("PM_WATER_FLIPSCENE")) L.scene = atoi(getenv("PM_WATER_FLIPSCENE"));
    if (getenv("PM_WATER_FLIPCLOUDS")) L.clouds = atoi(getenv("PM_WATER_FLIPCLOUDS"));
    L.height = height;
    L.yaw += g_flipYaw; L.pitch += g_flipPitch;
    Frame f;
    int dbg = g_flipDbg >= 0 ? g_flipDbg : (getenv("PM_WATER_FLIPDBG") ? atoi(getenv("PM_WATER_FLIPDBG")) : 0);
    uint8_t *gm[2] = { malloc((size_t)W * H * 4), malloc((size_t)W * H * 4) };
    for (int k = 0; k < 3; k++) {
        setup(&L, W, H, 0, 0, 1234.5, &f);
        frame(d, seq, x, &L, &f, a->color, a->depth, W, H, MODE_CLASSIC, 8, k == 0 ? dbg : 13 + (k - 1), NULL, NULL, false, false);
        readback_rgba16(d, seq, a->color, W, H, a->px);
        graded8(d, seq, a->color, out8, W, H, L.scene, k == 0 ? g8 : gm[k - 1]);
    }
    double m = 0, n = 0;
    for (size_t i = 0; i < (size_t)W * H; i++) {
        bool water = memcmp(gm[0] + i * 4, gm[1] + i * 4, 3) != 0;
        lum[i] = water ? 0.2126f * g8[i * 4] + 0.7152f * g8[i * 4 + 1] + 0.0722f * g8[i * 4 + 2] : -1.0f;
        if (water) { m += lum[i]; n++; }
    }
    free(gm[0]); free(gm[1]);
    return n > 0 ? m / n : 0.0;
}
// The light of the water body must not depend on how high the camera is relative to the cloud layer: the lake seen from 60 to 230 blocks (the camera passes
// the cloud base at 192) keeps its body luminance (view 4, water pixels only). Before the fix the hemisphere sky march started at the camera, so climbing
// moved the rays toward the sun and straight up across different cloud cover: golden hour 158 / 131 / 132 / 153 over 80 / 100 / 120 / 140 blocks.
static const double DRIFT_MAX[2] = { 0.22, 0.09 }; // largest relative change of the body luminance for 25 blocks of cloud drift (noon, golden); before the tap average 0.362 and 0.191
static void test_body_height(PMDevice *d, uint64_t *seq, Ctx *x) {
    const int W = 480, H = 270;
    Img a;
    img_init(d, &a, W, H);
    void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, W, H));
    uint8_t *g = malloc((size_t)W * H * 4);
    float *lum = malloc((size_t)W * H * 4);
    g_stepFloor = true;
    static const float heights[] = { 60, 80, 100, 120, 140, 160, 180, 200, 230 };
    static const int scenes[2] = { NOON, GOLDEN };
    for (int si = 0; si < 2; si++) {
        double lo = 1e9, hi = 0;
        for (int i = 0; i < 9; i++) {
            g_flipScene = scenes[si]; g_flipDbg = 4;
            double m = lake_frame(d, seq, x, &a, out8, W, H, heights[i], g, lum);
            g_flipScene = -1; g_flipDbg = -1;
            CHECK(m > 20.0, "water body visible at %.0f blocks (mean %.1f)", heights[i], m);
            lo = fmin(lo, m); hi = fmax(hi, m);
        }
        printf("  %s water body luminance over camera height 60..230, scene %d: %.1f to %.1f (ratio %.3f)\n", d->m4 ? "Metal 4" : "Metal 3", scenes[si], lo, hi, hi / lo);
        CHECK(hi / lo < 1.10, "water body brightness depends on the camera height (scene %d: %.1f to %.1f)", scenes[si], lo, hi);
    }
    // The clouds drift over the lake (or the camera flies on): the body light must not follow single puffs passing the zenith or the sun direction.
    for (int si = 0; si < 2; si++) {
        double lo = 1e9, hi = 0, prev = 0, step = 0;
        for (int i = 0; i < 24; i++) {
            g_flipScene = scenes[si]; g_flipDbg = 4; g_flipShift = 25.0f * i;
            double m = lake_frame(d, seq, x, &a, out8, W, H, 100.0f, g, lum);
            g_flipScene = -1; g_flipDbg = -1; g_flipShift = 0.0f;
            lo = fmin(lo, m); hi = fmax(hi, m);
            if (i) step = fmax(step, fabs(m / prev - 1.0));
            prev = m;
        }
        printf("  %s water body luminance as the clouds drift 0..575 blocks, scene %d: %.1f to %.1f (ratio %.3f), largest change per 25 blocks %.3f\n", d->m4 ? "Metal 4" : "Metal 3", scenes[si], lo, hi, hi / lo, step);
        CHECK(step < DRIFT_MAX[si], "water body brightness follows single cloud puffs (scene %d: %.3f per 25 blocks)", scenes[si], step);
    }
    // View 9 still composites fog and reflections. View 10 isolates its analytic clear-sky light.
    for (int view = 9; view <= 10; view++) {
        double lo = 1e9, hi = 0;
        for (int i = 0; i < 9; i++) {
            g_flipScene = GOLDEN; g_flipDbg = view;
            double m = lake_frame(d, seq, x, &a, out8, W, H, heights[i], g, lum);
            g_flipScene = -1; g_flipDbg = -1;
            lo = fmin(lo, m); hi = fmax(hi, m);
        }
        printf("  %s water body with the clear sky light, golden, view %d: %.1f to %.1f\n", d->m4 ? "Metal 4" : "Metal 3", view, lo, hi);
        CHECK(lo > 20.0 && hi / lo < (view == 9 ? 1.06 : 1.02), "the clear sky body view depends on the camera height (%.1f to %.1f)", lo, hi);
    }
    // The camera turns over the lake (yaw and pitch) at golden hour, where vanilla's fog color leans toward the sunrise color by the view direction (emulated on the fog
    // color, g_flipTint): the water's body light (view 8) must not follow the view; the whole water view (0, with the fog and the horizon reflection) does, which is
    // the control that the tint reaches the shader. The light takes its sky from the hemisphere map's zenith and sun taps, far above the horizon band the fog tints.
    for (int dbg = 8; dbg >= 0; dbg -= 8) {
        double lo = 1e9, hi = 0;
        g_flipTint = 1;
        for (int yi = 0; yi < 7; yi++) for (int pi = 0; pi < 3; pi++) {
            g_flipScene = GOLDEN; g_flipDbg = dbg; g_flipYaw = (yi - 3) * 0.35f; g_flipPitch = (pi - 1) * 0.12f;
            double m = lake_frame(d, seq, x, &a, out8, W, H, 100.0f, g, lum);
            g_flipScene = -1; g_flipDbg = -1; g_flipYaw = g_flipPitch = 0.0f;
            lo = fmin(lo, m); hi = fmax(hi, m);
        }
        g_flipTint = 0;
        printf("  %s water view %d over yaw -1.05..1.05 and pitch +-0.12 rad at golden hour with a view dependent fog tint: %.1f to %.1f (ratio %.3f)\n", d->m4 ? "Metal 4" : "Metal 3", dbg, lo, hi, hi / lo);
        if (dbg == 8) CHECK(lo > 5.0 && hi / lo < 1.02, "water body light follows the camera direction (%.1f to %.1f)", lo, hi);
        else CHECK(hi / lo > 1.2, "the yaw sweep does not see the fog tint (%.1f to %.1f): the test cannot fail", lo, hi);
    }
    g_stepFloor = false;
    free(g); free(lum);
    pm_release(out8);
    img_free(&a);
}
static void test_flip(PMDevice *d, uint64_t *seq, Ctx *x, const char *out) {
    const int W = 960, H = 540;
    Img a;
    img_init(d, &a, W, H);
    void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, W, H));
    uint8_t *g[2] = { malloc((size_t)W * H * 4), malloc((size_t)W * H * 4) };
    float *lum[2] = { malloc((size_t)W * H * 4), malloc((size_t)W * H * 4) };
    g_stepFloor = true;
    static const float heights[] = { 4, 6, 9, 14, 20, 30, 45 };
    const int N = (int)(sizeof(heights) / sizeof(heights[0]));
    double worstFrac = 0;
    uint8_t *sheet = out ? calloc((size_t)(W / 2) * N * (H / 2), 4) : NULL;
    for (int i = 0; i < N; i++) {
        double mean = lake_frame(d, seq, x, &a, out8, W, H, heights[i], g[0], lum[0]);
        double mean2 = lake_frame(d, seq, x, &a, out8, W, H, heights[i] * 1.04f, g[1], lum[1]);
        // 8x8 blocks of the lower half (water only): mean luminance change for a 4 % higher camera
        int bad = 0, blocks = 0;
        for (int by = H / 2; by < H / 8 * 8; by += 8) for (int bx = 0; bx < W / 8 * 8; bx += 8) {
            double s0 = 0, s1 = 0;
            bool all = true;
            for (int y = by; y < by + 8; y++) for (int xx = bx; xx < bx + 8; xx++) {
                float l0 = lum[0][(size_t)y * W + xx], l1 = lum[1][(size_t)y * W + xx];
                all = all && l0 >= 0.0f && l1 >= 0.0f;
                s0 += l0; s1 += l1;
            }
            if (!all) continue; // only blocks that are water in both frames
            blocks++;
            if (fabs(s1 - s0) > 0.25 * fmax(s0, 8.0 * 8.0 * 12.0)) bad++;
        }
        double frac = blocks ? (double)bad / blocks : 0.0;
        worstFrac = fmax(worstFrac, frac);
        printf("  %s water colour, camera %.0f -> %.1f blocks high: mean luminance %.1f / %.1f, %.2f %% of the water blocks change by more than 25 %%\n",
               d->m4 ? "Metal 4" : "Metal 3", heights[i], heights[i] * 1.04f, mean, mean2, 100.0 * frac);
        if (sheet) for (int y = 0; y < H / 2; y++) for (int xx = 0; xx < W / 2; xx++) for (int c = 0; c < 4; c++)
            sheet[((size_t)(i * (H / 2) + y) * (W / 2) + xx) * 4 + c] = g[0][((size_t)(y * 2) * W + xx * 2) * 4 + c];
    }
    if (sheet) {
        char path[1024];
        snprintf(path, sizeof(path), "%s/water-flip.png", out);
        write_png(path, sheet, W / 2, N * (H / 2));
        free(sheet);
    }
    g_stepFloor = false;
    CHECK(worstFrac < FLIP_BLOCK_MAX, "water colour flips under a 4 %% camera height change (%.3f of the blocks)", worstFrac);
    free(g[0]); free(g[1]); free(lum[0]); free(lum[1]);
    pm_release(out8);
    img_free(&a);
}

// Strict look check (PM_WATER_SEQ, compare two builds with a pixel diff): a moving camera sequence at full size, graded 8-bit output per frame, written raw (W*H*4 bytes each).
// PM_WATER_SEQ=dir: files dir/<scene>_<quality>_f<frame>.rgba8. Quality 0 Medium, 1 Ultra, 2 High.
static void test_seq(PMDevice *d, uint64_t *seq, Ctx *x, const char *out) {
    const int W = 2940, H = 1846, NF = 6;
    Img a;
    img_init(d, &a, W, H);
    void *out8 = pm_retain(make_tex(d, MTLPixelFormatRGBA8Unorm, W, H));
    uint8_t *row = malloc((size_t)W * H * 4);
    const char *tags[2] = { "golden", "rain" };
    for (int s = 0; s < 2; s++) {
        for (int q = 0; q <= 2; q++) {
            for (int k = 0; k < NF; k++) {
                Look L = s == 0 ? LOOKS[1] : LOOKS[3];
                L.scene = s == 0 ? GOLDEN : RAIN;
                L.high = q;
                L.yaw = (s == 0 ? 0.05f : 1.20f) + 0.03f * (float)k;   // pan
                L.pitch = (s == 0 ? -0.06f : -0.14f) + 0.008f * (float)k; // pitch change
                Frame f;
                setup(&L, W, H, 0, 0, 1234.5, &f);
                frame(d, seq, x, &L, &f, a.color, a.depth, W, H, MODE_CLASSIC, L.clouds ? 8 : 1, 0, NULL, NULL, false, false);
                graded8(d, seq, a.color, out8, W, H, L.scene, row);
                char path[1024];
                snprintf(path, sizeof(path), "%s/%s_q%d_f%d.rgba8", out, tags[s], q, k);
                FILE *fp = fopen(path, "wb");
                CHECK(fp, "seq write %s", path);
                fwrite(row, 1, (size_t)W * H * 4, fp);
                fclose(fp);
            }
        }
    }
    printf("SEQ done\n");
}

int main(void) {
    @autoreleasepool {
        const char *dir = getenv("PM_WATER_DIR"), *msl = getenv("PM_WATER_MSL");
        CHECK(dir && msl, "set PM_WATER_DIR (TestCloudModel and TestWaterModel blocks) and PM_WATER_MSL (patched dumps)");
        load_blocks(dir);
        if (getenv("PM_WATER_FOREST")) g_forest = (float)atof(getenv("PM_WATER_FOREST"));
        helper = extract_helper(read_text([[NSString stringWithUTF8String:msl] stringByAppendingPathComponent:@"v/vtrans-fragment-water.metal"]));
        const char *only = getenv("PM_WATER_ONLY");
        if (only && !*only) only = NULL;
        for (int m4 = 0; m4 <= 1; m4++) {
            if (getenv("PM_WATER_M3_ONLY") && m4) break;
            PMDevice *d = pm_device_create(1, m4);
            if (!d) { printf("SKIP %s (Metal unavailable)\n", m4 ? "Metal 4" : "Metal 3"); continue; }
            if (m4 && !d->m4) { printf("SKIP Metal 4 (%s)\n", d->m4Reason); pm_device_destroy(d); continue; }
            uint64_t seq = 0;
            NSError *err = nil;
            Ctx x;
            x.lib = pm_new_library(d, scene_source(), shaders_sun_options(), &err);
            CHECK(x.lib, "scene library: %s", err.localizedDescription.UTF8String);
            x.opaque = pipeline(d, x.lib, @"opaque_fs", true);
            x.water = pipeline(d, x.lib, @"water_fs", true);
            x.waterOit = pipeline(d, x.lib, @"water_oit_fs", true);
            x.waterVanilla = pipeline(d, x.lib, @"water_vanilla_fs", true);
            x.glass = pipeline(d, x.lib, @"glass_fs", true);
            x.dsAlways = pm_depth_state_create(d, 1, 0, 1);
            x.dsGe = pm_depth_state_create(d, 1, 5, 1);
            zeroShadow = pm_retain(make_tex(d, MTLPixelFormatR16Float, 256, 256));
            {
                float c[4] = { 0, 0, 0, 0 };
                void *colors[1] = { zeroShadow };
                int ld[1] = { 1 };
                CHECK(pm_pass_begin(d, 1, colors, ld, c, NULL, 0, 0.0, 256, 256, 0, 0, 256, 256, "zero") == 1, "zero pass");
                pm_pass_end(d);
            }
            for (int i = 0; i < 2000 && !pm_shaders_clouds_ready(d); i++) usleep(5000);
            CHECK(pm_shaders_clouds_ready(d), "cloud noise");
            if (!only || strstr(only, "mark")) test_mark_patch(d, msl);
            if (!only || strstr(only, "front")) test_front(d, &seq, &x);
            if (!only || strstr(only, "rounding")) test_rounding(d, &seq, &x);
            if (!only || strstr(only, "player")) test_player(d, &seq, &x);
            if (!only || strstr(only, "stab")) test_stability(d, &seq, &x);
            if (!only || strstr(only, "contact")) test_contact(d, &seq, &x);
            if (!only || strstr(only, "step")) test_step(d, &seq, &x);
            if (!only || strstr(only, "shoreline")) test_shoreline(d, &seq, &x, m4 ? NULL : getenv("PM_WATER_OUT"));
            if (!only || strstr(only, "strip")) test_strip(d, &seq, &x, m4 ? NULL : getenv("PM_WATER_OUT"));
            if (!only || strstr(only, "ragged")) test_ragged(d, &seq, &x, m4 ? NULL : getenv("PM_WATER_OUT"));
            if (!only || strstr(only, "ripples")) test_ripples(d, &seq, &x, m4 ? NULL : getenv("PM_WATER_OUT"));
            if (!only || strstr(only, "ssr")) test_ssr(d, &seq, &x);
            if (!only || strstr(only, "gate")) test_gate(d, &seq, &x);
            if (!only || strstr(only, "fresnel")) test_fresnel(d, &seq, &x);
            if (!only || strstr(only, "glint")) test_glint(d, &seq, &x);
            if (!only || strstr(only, "absorb")) test_absorption(d, &seq, &x);
            if (!only || strstr(only, "finite")) test_finite(d, &seq, &x);
            if (!only || strstr(only, "under")) test_under(d, &seq, &x);
            if (!only || strstr(only, "under")) test_under_seq(d, &seq, &x);
            if ((!only || strstr(only, "under")) && !(getenv("PM_WATER_BENCH") && !strcmp(getenv("PM_WATER_BENCH"), "0"))) bench_under(d, &seq, &x);
            if ((!only || strstr(only, "bench")) && !(getenv("PM_WATER_BENCH") && !strcmp(getenv("PM_WATER_BENCH"), "0"))) bench(d, &seq, &x);
            if (!only || strstr(only, "flip")) test_body_height(d, &seq, &x);
            if (!only || strstr(only, "flip")) test_flip(d, &seq, &x, m4 ? NULL : getenv("PM_WATER_OUT"));
            if (!only || strstr(only, "look")) test_looks(d, &seq, &x, m4 ? NULL : getenv("PM_WATER_OUT"));
            if (getenv("PM_WATER_SEQ") && m4 == atoi(getenv("PM_WATER_SEQ_M4") ? getenv("PM_WATER_SEQ_M4") : "0")) test_seq(d, &seq, &x, getenv("PM_WATER_SEQ"));
            pm_release(zeroShadow);
            pm_release(x.dsAlways);
            pm_release(x.dsGe);
            pm_device_destroy(d);
            printf("PASS %s water (%d checks)\n", m4 ? "Metal 4" : "Metal 3", checks);
        }
    }
    return 0;
}
