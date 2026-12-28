#pragma once

static inline id<MTLTexture> make_private_tex(PMDevice *d, MTLPixelFormat fmt, NSUInteger w, NSUInteger h, MTLTextureUsage usage) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = usage;
    return [DEV_MTL(d) newTextureWithDescriptor:td];
}

static inline id<MTLTexture> make_tex(PMDevice *d, MTLPixelFormat fmt, NSUInteger w, NSUInteger h) {
    return make_private_tex(d, fmt, w, h, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
}

static inline float half_to_float(uint16_t bits) {
    _Float16 h;
    memcpy(&h, &bits, sizeof(h));
    return (float)h;
}
