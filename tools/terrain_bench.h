#pragma once

static uint32_t rngState = 12345u;
static uint32_t rnd(void) { rngState = rngState * 1664525u + 1013904223u; return rngState >> 8; }
static float frand(void) { return (float)(rnd() & 0xFFFF) / 65536.0f; }

static float terrainHeight(int x, int z) {
    float h = 20.0f + 8.0f * sinf(x * 0.045f) * cosf(z * 0.037f) + 5.0f * sinf((x + z) * 0.11f) + 3.0f * sinf(x * 0.23f) * sinf(z * 0.19f);
    h = floorf(h);
    return h < 2 ? 2 : (h > 46 ? 46 : h);
}

static id<MTLTexture> makeLightmap(id<MTLDevice> dev) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO];
    td.storageMode = MTLStorageModeShared; td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [dev newTextureWithDescriptor:td]; uint8_t px[16 * 16 * 4];
    for (int y = 0; y < 16; y++) for (int x = 0; x < 16; x++) {
        float sky = 0.35f + 0.65f * y / 15.0f, blk = 0.25f + 0.75f * x / 15.0f, l = fmaxf(sky, blk);
        uint8_t *p = px + (y * 16 + x) * 4; p[0] = (uint8_t)(255 * l); p[1] = (uint8_t)(255 * l); p[2] = (uint8_t)(255 * fminf(1.0f, l * 1.05f)); p[3] = 255;
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:px bytesPerRow:64];
    return tex;
}

static id<MTLLibrary> library(id<MTLDevice> dev, NSString *source, BOOL safe, NSString *what) {
    MTLCompileOptions *o = [MTLCompileOptions new];
    o.languageVersion = MTLLanguageVersion3_0; o.preserveInvariance = YES; // as pm_library_create
    if (@available(macOS 15.0, *)) o.mathMode = safe ? MTLMathModeSafe : MTLMathModeRelaxed;
    NSError *e = nil; id<MTLLibrary> lib = [dev newLibraryWithSource:source options:o error:&e];
    if (!lib) { fprintf(stderr, "compile %s failed: %s\n", what.UTF8String, e.localizedDescription.UTF8String); exit(2); }
    return lib;
}

static NSString *readFile(NSString *path) {
    NSError *e = nil; NSString *s = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:&e];
    if (!s) { fprintf(stderr, "cannot read %s\n", path.UTF8String); exit(2); }
    return s;
}
