#pragma once

#include "metal_texture.h"

static inline id<MTLRenderPipelineState> scene_pipeline(PMDevice *d, id<MTLLibrary> lib, NSString *fs, MTLPixelFormat fmt, bool depth) {
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"scene_vs"];
    pd.fragmentFunction = [lib newFunctionWithName:fs];
    pd.colorAttachments[0].pixelFormat = fmt;
    if (depth) pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    NSError *err = nil;
    id<MTLRenderPipelineState> p = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:pd error:&err];
    CHECK(p, "pipeline %s: %s", fs.UTF8String, err.localizedDescription.UTF8String);
    return p;
}

static inline void write_png(const char *path, const uint8_t *rgba, int w, int h) {
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef ctx = CGBitmapContextCreate((void *)rgba, w, h, 8, (size_t)w * 4, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, (CFIndex)strlen(path), false);
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(dst, img, NULL);
    CHECK(CGImageDestinationFinalize(dst), "png %s", path);
    CFRelease(dst); CFRelease(url); CGImageRelease(img); CGContextRelease(ctx); CGColorSpaceRelease(cs);
}

static inline void readback_rgba16(PMDevice *d, uint64_t *seq, void *tex, int w, int h, float *out) {
    void *rb = pm_buffer_create(d, (size_t)w * h * 8);
    pm_copy_texture_to_buffer(d, tex, 0, 0, 0, 0, w, h, rb, 0, w * 8);
    submit_and_wait(d, seq);
    const uint16_t *p = pm_buffer_contents(rb);
    for (size_t i = 0; i < (size_t)w * h * 4; i++) out[i] = half_to_float(p[i]);
    pm_release(rb);
}
