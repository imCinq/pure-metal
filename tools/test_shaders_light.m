// Offscreen regression for the Shaders phase 2 P1 light pass (Metal 3 and Metal 4, run it with the debug layer): pm_shaders_light_pass decodes the light
// packed into the alpha of the world color (written by the patched opaque terrain programs, see LightPackShaderPatch and light_pack.glsl) into a
// private RG8Uint light texture and restores the alpha. On the real native entry points (the file includes puremetal.m), for an RGBA8Unorm world
// target and an RGBA16Float one:
//   1. all 16 x 16 (sky, block) pairs, packed by the exact text of src/main/resources/assets/puremetal/shaders/light_pack.glsl (compiled here as
//      Metal source, so the shipped helper itself is under test, not a copy), survive: sky exactly (within 1 at block light 14 and 15), block within 1,
//      and 14 and 15 exactly; interpolated (fractional) light rounds as the helper says;
//   2. the RGB channels of every pixel are bit for bit what they were, and the alpha of a packed pixel is exactly 1.0 afterwards;
//   3. pixels that hold no packed data keep all four channels bit for bit: alpha 1.0 (unpatched terrain, entities), alpha >= 128/255 (including
//      exactly 128/255) and sky pixels (no geometry, alpha 0 and alpha 64/255: rejected by the depth mask); partial fragment alpha (0.25, 0.8,
//      the averaged alpha of mipmapped cutout) is packed like any other, the helper does not look at it; the light texture says "no data" (255, 255) for all of them;
//   4. the debug view colors packed pixels from the decoded light (sky blue, block orange) and all other pixels magenta, with the same light
//      texture and the same alpha result, and the pass is exactly one render encoder;
//   5. the test can fail: with the pass not run, packed pixels keep their packed alpha.
// clang -fobjc-arc -O2 -fsanitize=address -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/test_shaders_light.m -o /tmp/pm-shaders-light
// MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog /tmp/pm-shaders-light   (run from the repository root: it reads the helper from the source tree)
#include "../src/main/native/puremetal.m"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

enum { W = 96, H = 80, GRID = 64 };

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

static NSString *read_helper(void) {
    NSError *err = nil;
    NSString *text = [NSString stringWithContentsOfFile:@"src/main/resources/assets/puremetal/shaders/light_pack.glsl" encoding:NSUTF8StringEncoding error:&err];
    assert(text && !err);
    return text;
}

// The scene stands in for the opaque terrain draw: every pixel gets a color pattern, an alpha and a depth. Regions (W x H = 96 x 80):
//   G: x < 64, y < 64: one 4 x 4 cell per (sky = y / 4, block = x / 4) pair, alpha 1 packed through the helper, geometry;
//   H: x >= 64, y < 64: eight rows of 8 pixels with the special cases listed in expected();
//   I: y >= 64: alpha x / 95 through the helper (every pixel packs), geometry.
static NSString *scene_source(void) {
    return [NSString stringWithFormat:
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "#define vec2 float2\n"
         "%@\n"
         "struct V { float4 pos [[position]]; };\n"
         "struct SO { float4 color [[color(0)]]; float depth [[depth(any)]]; };\n"
         "vertex V scene_vs(uint vid [[vertex_id]]) {\n"
         "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
         "  V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;\n"
         "}\n"
         "fragment SO scene_fs(V in [[stage_in]]) {\n"
         "  uint x = uint(in.pos.x), y = uint(in.pos.y);\n"
         "  float3 rgb = float3(float(x) / 96.0, float(y) / 80.0, float((x * 7u + y * 3u) & 255u) / 255.0);\n"
         "  float a = 1.0;\n"
         "  float z = 0.5;\n"
         "  if (y >= 64u) {\n"
         "    a = pmPackLightAlpha(float(x) / 95.0, float2(float(x & 15u), float((x >> 2u) & 15u)));\n"
         "  } else if (x < 64u) {\n"
         "    a = pmPackLightAlpha(1.0, float2(float(x / 4u), float(y / 4u)));\n"
         "  } else {\n"
         "    uint row = y / 8u;\n"
         "    if (row == 0u) { a = pmPackLightAlpha(0.25, float2(5.0, 9.0)); }\n"
         "    else if (row == 1u) { a = 0.0; z = 0.0; }\n"
         "    else if (row == 2u) { a = pmPackLightAlpha(0.8, float2(5.0, 9.0)); }\n"
         "    else if (row == 3u) { a = 128.0 / 255.0; }\n"
         "    else if (row == 4u) { a = 127.0 / 255.0; }\n"
         "    else if (row == 5u) { a = 0.0; }\n"
         "    else if (row == 6u) { a = 64.0 / 255.0; z = 0.0; }\n"
         "    else if (row == 7u) { a = pmPackLightAlpha(1.0, float2(13.6, 2.4)); }\n"
         "  }\n"
         "  SO o; o.color = float4(rgb, a); o.depth = z; return o;\n"
         "}\n", read_helper()];
}

// Independent C model of what the scene region says: packed (decoded) or not, and the decoded light.
typedef struct { int packed; int sky, block; } Expect;

static int pack_code(float lightBlock, float lightSky) {
    unsigned block = (unsigned)fminf(fmaxf(lightBlock + 0.5f, 0.0f), 15.0f);
    unsigned sky = (unsigned)fminf(fmaxf(lightSky + 0.5f, 0.0f), 15.0f);
    unsigned b3 = lightBlock >= 14.5f ? 7 : (block * 6 + 6) / 13; // solid programs
    if (lightBlock < 14.5f && b3 > 6) b3 = 6;
    if (b3 == 7) sky = ((sky * 7 + 7) / 15) * 2 + (lightBlock > 14.75f ? 1 : 0); // three bits of sky light, one that tells 15 from 14
    return (int)((sky << 3) | b3);
}

static Expect decode_code(int code) {
    int b3 = code & 7;
    Expect e = { 1, b3 == 7 ? ((code >> 4) * 15 + 3) / 7 : code >> 3, b3 == 7 ? 14 + ((code >> 3) & 1) : (b3 * 13 + 3) / 6 };
    return e;
}

static Expect expected(int x, int y) {
    Expect none = { 0, 255, 255 };
    if (y >= 64) return decode_code(pack_code((float)(x & 15), (float)((x >> 2) & 15)));
    if (x < 64) return decode_code(pack_code((float)(x / 4), (float)(y / 4)));
    switch (y / 8) {
        case 0: case 2: return decode_code(pack_code(5.0f, 9.0f)); // partial alpha (0.25, 0.8) packs too: mipmapped cutout alpha
        case 4: return decode_code(127);
        case 5: return decode_code(0);
        case 7: return decode_code(pack_code(13.6f, 2.4f));
        default: return none;
    }
}

typedef struct {
    void *color;
    void *depth;
    void *rbColor, *rbLight;
    size_t pixel;   // bytes per color pixel
} Target;

static void render_scene(PMDevice *d, id<MTLRenderPipelineState> pipe, void *depthState, const Target *t) {
    void *colors[1] = { t->color };
    int clearLoad[1] = { 1 };
    float clear[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
    assert(pm_pass_begin(d, 1, colors, clearLoad, clear, t->depth, 1, 0.0, W, H, 0, 0, W, H, "scene") == 1);
    pm_pass_set_pipeline(d, (__bridge void *)pipe, depthState, 0, 0, 0.0f, 0.0f);
    pm_pass_set_viewport(d, 0, 0, W, H);
    pm_pass_draw(d, 0, 3, 1, 0, 0);
    pm_pass_end(d);
}

static float half_to_float(uint16_t bits) {
    _Float16 h;
    memcpy(&h, &bits, sizeof(h));
    return (float)h;
}

static void run_one(PMDevice *d, uint64_t *seq, MTLPixelFormat format, int debug, int runPass, const char *what) {
    NSError *err = nil;
    id<MTLLibrary> lib = pm_new_library(d, scene_source(), shaders_safe_options(), &err);
    if (!lib) NSLog(@"scene shader: %@", err);
    assert(lib && !err);
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"scene_vs"];
    pd.fragmentFunction = [lib newFunctionWithName:@"scene_fs"];
    pd.colorAttachments[0].pixelFormat = format;
    pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    id<MTLRenderPipelineState> pipe = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:pd error:&err];
    assert(pipe && !err);
    void *depthState = pm_depth_state_create(d, 1, 5, 1); // GreaterEqual with the depth cleared to 0: every fragment passes and writes its z

    const MTLTextureUsage usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    BOOL sixteen = format == MTLPixelFormatRGBA16Float;
    size_t pixel = sixteen ? 8 : 4;
    Target t = {
        .color = pm_retain(make_private_tex(d, format, W, H, usage)), .depth = pm_retain(make_private_tex(d, MTLPixelFormatDepth32Float, W, H, usage)),
        .rbColor = pm_buffer_create(d, W * H * pixel * 2), .rbLight = pm_buffer_create(d, W * H * 2), .pixel = pixel,
    };
    (void)pm_take_stat(d, 0);
    render_scene(d, pipe, depthState, &t);
    pm_copy_texture_to_buffer(d, t.color, 0, 0, 0, 0, W, H, t.rbColor, 0, W * pixel);
    if (runPass) {
        assert(pm_shaders_light_pass(d, t.color, t.depth, debug) == 1);
        // The scene pass (counted when the parked pass ends inside the light pass) and the light pass itself: two render encoders, one of them ours.
        assert(pm_take_stat(d, 0) == 2);
        pm_copy_texture_to_buffer(d, d->shLight, 0, 0, 0, 0, W, H, t.rbLight, 0, W * 2);
    }
    pm_copy_texture_to_buffer(d, t.color, 0, 0, 0, 0, W, H, t.rbColor, W * H * pixel, W * pixel);
    submit_and_wait(d, seq);
    const uint8_t *before = pm_buffer_contents(t.rbColor), *after = before + W * H * pixel;
    const uint8_t *light = pm_buffer_contents(t.rbLight);

    int packedCount = 0, noDataCount = 0;
    int seenEmissive = 0, seenBlock[16] = { 0 };
    for (int y = 0; y < H; y++) {
        for (int x = 0; x < W; x++) {
            size_t i = ((size_t)y * W + x) * pixel;
            Expect e = expected(x, y);
            // The scene wrote what the model says before the pass ran: packed pixels hold alpha < 128/255, the rest alpha >= 128/255, or sky.
            float alphaBefore = sixteen ? half_to_float(*(const uint16_t *)(before + i + 6)) : before[i + 3] / 255.0f;
            if (e.packed) assert(alphaBefore < 0.5f);

            if (!runPass) {
                // Control: nothing ran, so the packed alpha is still there (the test can fail).
                assert(memcmp(before + i, after + i, pixel) == 0);
                packedCount += e.packed;
                continue;
            }
            if (e.packed) {
                packedCount++;
                // RGB untouched (unless the debug view recolors it), alpha 1.0, or 254/255 for an emissive pixel.
                if (!debug) assert(memcmp(before + i, after + i, 6 * (sixteen ? 1 : 0) + (sixteen ? 0 : 3)) == 0);
                if (sixteen) assert(fabsf(half_to_float(*(const uint16_t *)(after + i + 6)) - (e.block >= 14 ? 254.0f / 255.0f : 1.0f)) < 0.5f / 255.0f);
                else assert(after[i + 3] == (e.block >= 14 ? 254 : 255));
                assert(light[(y * W + x) * 2] == e.sky && light[(y * W + x) * 2 + 1] == e.block);
                if (y < GRID && x < GRID) {
                    int sky = y / 4, block = x / 4;
                    assert(block == 15 ? abs(e.sky - sky) <= 1 && (sky % 15 != 0 || e.sky == sky) : e.sky == sky);
                    assert(abs(e.block - block) <= 1);
                    assert((e.block == 15) == (block == 15)); // the emissive flag: a solid program flags light 15 only
                    if (e.block == 15) seenEmissive = 1;
                    seenBlock[e.block] = 1;
                }
                if (debug) {
                    float sk = e.sky / 15.0f, bl = e.block / 15.0f;
                    float expect[3] = { fminf(bl, 1.0f), fminf(0.25f * sk + 0.5f * bl, 1.0f), fminf(sk, 1.0f) };
                    for (int c = 0; c < 3; c++) {
                        float got = sixteen ? half_to_float(*(const uint16_t *)(after + i + 2 * c)) : after[i + c] / 255.0f;
                        assert(fabsf(got - expect[c]) < (sixteen ? 2e-3f : 1.01f / 255.0f));
                    }
                }
            } else {
                noDataCount++;
                // Alpha is never touched; so is the color unless the debug view paints it magenta.
                size_t keep = sixteen ? 2 : 1, alphaOffset = sixteen ? 6 : 3;
                assert(memcmp(before + i + alphaOffset, after + i + alphaOffset, keep) == 0);
                if (!debug) assert(memcmp(before + i, after + i, pixel) == 0);
                else {
                    for (int c = 0; c < 3; c++) {
                        float got = sixteen ? half_to_float(*(const uint16_t *)(after + i + 2 * c)) : after[i + c] / 255.0f;
                        assert(got == (c == 1 ? 0.0f : 1.0f));
                    }
                }
                assert(light[(y * W + x) * 2] == 255 && light[(y * W + x) * 2 + 1] == 255);
            }
        }
    }
    assert(packedCount == 64 * 64 + 5 * 8 * 32 + 16 * W); // G cells, three packed rows of H, and all of I
    if (runPass) {
        assert(seenEmissive);
        for (int b = 0; b < 16; b++) assert(seenBlock[b] || b == 15 ? 1 : (b <= 14)); // every decoded level exists (block 15 is emissive only)
    }
    printf("  %s %s%s: %d packed pixels, %d without data%s\n", d->m4 ? "Metal 4" : "Metal 3", what, debug ? " (debug view)" : "", packedCount, noDataCount,
           runPass ? "" : " (control: packed alpha stays without the pass)");
    pm_release(t.color); pm_release(t.depth); pm_release(t.rbColor); pm_release(t.rbLight);
    pm_release(depthState);
}

static void run_suite(PMDevice *d, uint64_t *seq) {
    assert(d->shLight == NULL && d->shLightLibrary == NULL);
    for (int sixteen = 0; sixteen <= 1; sixteen++) {
        MTLPixelFormat format = sixteen ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA8Unorm;
        const char *what = sixteen ? "RGBA16F" : "RGBA8";
        run_one(d, seq, format, 0, 0, what);
        run_one(d, seq, format, 0, 1, what);
        run_one(d, seq, format, 1, 1, what);
    }
    assert(d->shLight && d->shLightW == W && d->shLightH == H);
    pm_shaders_light_release(d);
    assert(d->shLight == NULL);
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
            printf("PASS shaders light (%s)\n", d->m4 ? "Metal 4" : "Metal 3");
            pm_device_destroy(d);
        }
    }
    return 0;
}
