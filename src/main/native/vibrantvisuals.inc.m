// Vibrant Visuals: runs the passes of Pure Metal's Vibrant Visuals pipeline (assets/puremetal/vibrantvisuals/<dimension>.metallib, made at build time from
// vibrantvisuals/shaders by tools/vibrantvisuals/TranslateVibrantVisuals.java). Included at the end of puremetal.m, so it shares its encoder helpers.
// visual/vibrantvisuals/VibrantVisuals.java owns the order of the passes, the buffers and their flips; this file only creates objects and encodes one pass at a time.

// Format codes of MetalVibrantVisuals.java: the colortex formats of pipeline.txt, plus R32Float for the depth copies.
static MTLPixelFormat vv_format(int code) {
    switch (code) {
        case 0: return MTLPixelFormatRGBA8Unorm;
        case 1: return MTLPixelFormatRGBA16Unorm;
        case 2: return MTLPixelFormatRGBA16Float;
        case 3: return MTLPixelFormatRGBA32Float;
        case 4: return MTLPixelFormatRG11B10Float;
        case 5: return MTLPixelFormatR32Float;
        default: return MTLPixelFormatInvalid;
    }
}

// The library of one dimension from the metallib bytes. Retained, or NULL (logged).
PM_EXPORT void *pm_vv_library(PMDevice *d, const void *bytes, long length) {
    @autoreleasepool {
        if (!d || !bytes || length <= 0) return NULL;
        dispatch_data_t data = dispatch_data_create(bytes, (size_t)length, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        NSError *error = nil;
        id<MTLLibrary> lib = [DEV_MTL(d) newLibraryWithData:data error:&error];
        if (!lib) {
            NSLog(@"Pure Metal: the Vibrant Visuals library did not load (%@)", error.localizedDescription);
            return NULL;
        }
        return pm_retain(lib);
    }
}

// The pipeline of one pass: functions `vs` and `fs` of `lib`, `count` color attachments with the given format codes, no blending.
// Retained, or NULL (logged).
PM_EXPORT void *pm_vv_pipeline(PMDevice *d, void *lib, const char *vs, const char *fs, const int *formats, int count) {
    @autoreleasepool {
        if (!d || !lib || !vs || !fs || !formats || count < 1 || count > 8) return NULL;
        id<MTLLibrary> l = PM_OBJ(id<MTLLibrary>, lib);
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.label = [NSString stringWithFormat:@"Vibrant Visuals %s", fs];
        p.vertexFunction = [l newFunctionWithName:[NSString stringWithUTF8String:vs]];
        p.fragmentFunction = [l newFunctionWithName:[NSString stringWithUTF8String:fs]];
        for (int i = 0; i < count; i++) {
            MTLPixelFormat f = vv_format(formats[i]);
            if (f == MTLPixelFormatInvalid) return NULL;
            p.colorAttachments[i].pixelFormat = f;
        }
        NSError *error = nil;
        id<MTLRenderPipelineState> state = p.vertexFunction && p.fragmentFunction ? [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error] : nil;
        if (!state) {
            NSLog(@"Pure Metal: the Vibrant Visuals pipeline %s/%s failed (%@)", vs, fs, error ? error.localizedDescription : @"function missing");
            return NULL;
        }
        return pm_retain(state);
    }
}

// A render target the passes read and write (private storage). Retained, or NULL. Under Metal 4 it joins the residency set with the
// next command buffer, so the caller must not encode with it in the frame that created it.
PM_EXPORT void *pm_vv_texture(PMDevice *d, int format, int width, int height, const char *label) {
    @autoreleasepool {
        MTLPixelFormat f = vv_format(format);
        if (!d || f == MTLPixelFormatInvalid || width < 1 || height < 1 || width > 16384 || height > 16384) return NULL;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:(NSUInteger)width height:(NSUInteger)height mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> t = [DEV_MTL(d) newTextureWithDescriptor:td];
        if (!t) return NULL;
        t.label = [NSString stringWithFormat:@"Vibrant Visuals %s", label ? label : "buffer"];
        return pm_retain(t);
    }
}

// A read-only RGBA8 texture filled from `pixels` (rows top first, width * 4 bytes each): textures the passes sample (the game's clouds). Retained, or NULL.
PM_EXPORT void *pm_vv_texture_rgba8(PMDevice *d, int width, int height, const void *pixels) {
    @autoreleasepool {
        if (!d || !pixels || width < 1 || height < 1 || width > 16384 || height > 16384) return NULL;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:(NSUInteger)width
                                                                                     height:(NSUInteger)height mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> t = [DEV_MTL(d) newTextureWithDescriptor:td];
        if (!t) return NULL;
        [t replaceRegion:MTLRegionMake2D(0, 0, (NSUInteger)width, (NSUInteger)height) mipmapLevel:0 withBytes:pixels bytesPerRow:(NSUInteger)width * 4];
        t.label = @"Vibrant Visuals texture";
        return pm_retain(t);
    }
}

// Clears `count` targets to `rgba` (four floats per target), one render pass each, nothing drawn. Returns how many were cleared.
PM_EXPORT int pm_vv_clear(PMDevice *d, void *const *targets, const float *rgba, int count) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!d || !targets || !rgba || count < 1) return 0;
        end_blit(d);
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return 0;
        int done = 0;
        for (int i = 0; i < count; i++) {
            if (!targets[i]) continue;
            MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
            rp.colorAttachments[0].texture = PM_OBJ(id<MTLTexture>, targets[i]);
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(rgba[i * 4], rgba[i * 4 + 1], rgba[i * 4 + 2], rgba[i * 4 + 3]);
            id<MTLRenderCommandEncoder> e = new_render_encoder_kind(d, cb, rp, 1, "Vibrant Visuals clear", -1);
            if (!e) break;
            PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
            [e endEncoding];
            done++;
        }
        return done;
    }
}

// One fullscreen pass: `pipe` (from pm_vv_pipeline, its attachment formats matching `targets`) draws one triangle into `targets`
// (all the same size, fully written, so nothing is loaded), with `textures[i]` and `samplers[i]` at fragment slot i and the uniform
// block `ubo` at buffer 0 of both stages. Runs outside any render pass (the world pass parked by the caller is ended here).
// Returns 1 when encoded, 0 when refused (nothing encoded).
PM_EXPORT int pm_vv_pass(PMDevice *d, void *pipe, void *const *targets, int targetCount, void *const *textures, void *const *samplers, int texCount,
                         const void *ubo, int uboBytes, const char *label) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!d || !pipe || !targets || targetCount < 1 || targetCount > 8 || texCount < 0 || texCount > 16 || !ubo || uboBytes <= 0 || uboBytes > 4096) return 0;
        if (texCount > 0 && (!textures || !samplers)) return 0;
        id<MTLTexture> first = PM_OBJ(id<MTLTexture>, targets[0]);
        if (!first) return 0;
        NSUInteger w = first.width, h = first.height;
        for (int i = 0; i < targetCount; i++) {
            id<MTLTexture> t = PM_OBJ(id<MTLTexture>, targets[i]);
            if (!t || t.width != w || t.height != h) return 0;
        }
        for (int i = 0; i < texCount; i++) {
            if (!textures[i] || !samplers[i]) return 0;
        }
        end_blit(d);
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return 0;
        MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
        for (int i = 0; i < targetCount; i++) {
            rp.colorAttachments[i].texture = PM_OBJ(id<MTLTexture>, targets[i]);
            rp.colorAttachments[i].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[i].storeAction = MTLStoreActionStore;
        }
        id<MTLRenderCommandEncoder> e = new_render_encoder(d, cb, rp, label, -1);
        if (!e) return 0;
        e.label = [NSString stringWithUTF8String:label ? label : "Vibrant Visuals"];
        d->stats[0]++;
        PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
        [e setRenderPipelineState:PM_OBJ(id<MTLRenderPipelineState>, pipe)];
        [e setViewport:(MTLViewport){ 0.0, 0.0, (double)w, (double)h, 0.0, 1.0 }];
        [e setScissorRect:(MTLScissorRect){ 0, 0, w, h }];
        [e setCullMode:MTLCullModeNone];
        bind_bytes(d, e, PM_STAGE_VERTEX | PM_STAGE_FRAGMENT, ubo, (NSUInteger)uboBytes, 0);
        for (int i = 0; i < texCount; i++) {
            bind_texture(d, e, PM_STAGE_FRAGMENT, PM_OBJ(id<MTLTexture>, textures[i]), (NSUInteger)i);
            bind_sampler(d, e, PM_STAGE_FRAGMENT, PM_OBJ(id<MTLSamplerState>, samplers[i]), (NSUInteger)i);
        }
        sun_close_pass(d, e);
        return 1;
    }
}

// Vibrant Visuals' shadow map without a shadow geometry pass: Pure Metal's voxel volume (MetalVoxels) stands in for the casters. Per texel a ray runs
// against the light through the volume, and the texel takes the light-space z (along r2, from the origin) of the first solid voxel or player box it
// meets, or -1e30 when it meets none (vibrantvisuals/shaders/lib/shadow.glsl reads it). VVShadowP (VibrantVisualsShadow.java): r0..r2 the rows of the
// light space (r2 towards the light; r0.w: the volume y above which no block was seen, rays start there); org.xyz the volume position of the origin;
// cell.xyz the camera's cell, cell.w its size; cfg x the map's half size, y its texel, z its resolution, w the light-space z the rays start at.
static NSString *const VV_SHADOW_SHADER = PM_MSL(
// r0..r2 the light space rows (r0.w the top), org the volume position of the origin, cell the camera's cell (w its size), cfg (extent, texel,
// resolution, ray start); oldOrg/oldCell: the map `old` to reuse (its origin in this frame's volume coordinates, w 1 = reuse) and its cell; box.x the
// player boxes to test.
struct VVShadowP { float4 r0; float4 r1; float4 r2; float4 org; float4 cell; float4 cfg; float4 oldOrg; float4 oldCell; float4 box; };
// A player box: c.xyz centre (volume), c.w, u.w, v.w half extents along u, v and their cross product.
struct VVBox { float4 c; float4 u; float4 v; };
fragment float pm_vv_shadow_fs(VoxV in [[stage_in]], constant VoxP &p [[buffer(0)]], constant VVShadowP &s [[buffer(1)]], constant VVBox *boxes [[buffer(2)]],
                               texture3d<uint, access::read> vol [[texture(0)]], texture3d<uint, access::read> coarse [[texture(1)]],
                               texture2d<float, access::read> old [[texture(2)]]) {
    float2 ls = (in.pos.xy / s.cfg.z * 2.0 - 1.0) * s.cfg.x;
    float3 o = s.org.xyz + s.r0.xyz * ls.x + s.r1.xyz * ls.y + s.r2.xyz * s.cfg.w;
    float3 d = -s.r2.xyz;
    // after a cell change the old map holds this ray at a whole texel offset (both origins sit on the texel grid): its depth, moved to this origin
    if (s.oldOrg.w > 0.5) {
        float3 rel = o - s.oldOrg.xyz;
        float2 q = (float2(dot(s.r0.xyz, rel), dot(s.r1.xyz, rel)) / s.cfg.x * 0.5 + 0.5) * s.cfg.z;
        float2 qi = floor(q);
        if (all(qi >= 0.0) && all(qi < s.cfg.z) && all(abs(q - qi - 0.5) < 0.25)) {
            float od = old.read(uint2(qi)).r;
            return od < -1.0e29 ? od : od + dot(s.r2.xyz, s.oldOrg.xyz - s.org.xyz);
        }
    }
    // the nearest player box along the ray (slab test in the box's frame), as a distance from o
    float hit = 1.0e30;
    for (int i = 0; i < int(s.box.x); i++) {
        float3 u = boxes[i].u.xyz, v = boxes[i].v.xyz, w = cross(u, v);
        float3 h = float3(boxes[i].c.w, boxes[i].u.w, boxes[i].v.w);
        float3 rel = o - boxes[i].c.xyz;
        float3 ro = float3(dot(rel, u), dot(rel, v), dot(rel, w));
        float3 rd = float3(dot(d, u), dot(d, v), dot(d, w));
        float3 inv = 1.0 / select(rd, float3(1.0e-6), abs(rd) < 1.0e-6);
        float3 t1 = (-h - ro) * inv, t2 = (h - ro) * inv;
        float3 lo = min(t1, t2), hi = max(t1, t2);
        float tn = max(max(lo.x, lo.y), lo.z), tf = min(min(hi.x, hi.y), hi.z);
        if (tn <= tf && tf > 0.0) hit = min(hit, max(tn, 0.0));
    }
    float t0 = d.y < -1.0e-4 && o.y > s.r0.w ? (o.y - s.r0.w) / -d.y : 0.0;
    float len = min(s.cfg.w + 356.0, hit) - t0;
    if (len > 0.0) {
        VoxHit r = vox_trace_ex(p, vol, coarse, o + d * t0, d, len, 2u, -1.0e30);
        if (r.hit) hit = min(hit, t0 + r.t);
    }
    if (hit > 1.0e29) return -1.0e30;
    return s.cfg.w - hit;
}
);

// The pipeline of the shadow map pass (one R32Float target). Retained, or NULL (logged).
PM_EXPORT void *pm_vv_shadow_pipeline(PMDevice *d) {
    @autoreleasepool {
        if (!d) return NULL;
        NSError *error = nil;
        id<MTLLibrary> lib = pm_new_library(d, [SHADERS_VOXEL_SHADER stringByAppendingString:VV_SHADOW_SHADER], shaders_safe_options(), &error);
        if (!lib) {
            NSLog(@"Pure Metal: the Vibrant Visuals shadow shader failed to compile (%@)", error.localizedDescription);
            return NULL;
        }
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.label = @"Vibrant Visuals shadow";
        p.vertexFunction = [lib newFunctionWithName:@"pm_sh_vox_vs"];
        p.fragmentFunction = [lib newFunctionWithName:@"pm_vv_shadow_fs"];
        p.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
        id<MTLRenderPipelineState> state = p.vertexFunction && p.fragmentFunction ? [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error] : nil;
        if (!state) {
            NSLog(@"Pure Metal: the Vibrant Visuals shadow pipeline failed (%@)", error ? error.localizedDescription : @"function missing");
            return NULL;
        }
        return pm_retain(state);
    }
}

// Traces the shadow map into `target` (R32Float). `volume`/`coarse` are MetalVoxels' textures, `old` the map to reuse
// (VVShadowP oldOrg.w; any R32Float texture but `target` when unused), `vox` a PMVoxDebugParams (window, filled columns, box table), `params` an VVShadowP
// (144 bytes), `boxes` `boxCount` VVBox (48 bytes each, at most 64). `rectCount` 0: the whole map, its content dropped; else only the `rects` (x, y, width,
// height in texels, clipped to the map), the rest kept. Returns 1 when encoded, 0 when refused (nothing encoded).
PM_EXPORT int pm_vv_shadow(PMDevice *d, void *pipe, void *target, void *old, void *volume, void *coarse, const void *vox, int voxBytes,
                           const void *params, int paramBytes, const int32_t *rects, int rectCount, const void *boxes, int boxCount) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!d || !pipe || !target || !old || old == target || !volume || !coarse || !vox || voxBytes != (int)sizeof(PMVoxDebugParams) || !params
                || paramBytes != 144 || rectCount < 0 || rectCount > 64 || (rectCount > 0 && !rects) || boxCount < 0 || boxCount > 64 || (boxCount > 0 && !boxes)) return 0;
        id<MTLTexture> t = PM_OBJ(id<MTLTexture>, target);
        id<MTLTexture> ot = PM_OBJ(id<MTLTexture>, old);
        id<MTLTexture> vol = PM_OBJ(id<MTLTexture>, volume);
        id<MTLTexture> crs = PM_OBJ(id<MTLTexture>, coarse);
        if (t.pixelFormat != MTLPixelFormatR32Float || ot.pixelFormat != MTLPixelFormatR32Float) return 0;
        if (vol.textureType != MTLTextureType3D || vol.pixelFormat != MTLPixelFormatR8Uint || vol.width != 256 || vol.height != 256 || vol.depth != 384
                || crs.textureType != MTLTextureType3D || crs.pixelFormat != MTLPixelFormatR8Uint || crs.width != 32 || crs.height != 32 || crs.depth != 48) {
            return 0;
        }
        MTLScissorRect clip[64];
        int clips = 0;
        for (int i = 0; i < rectCount; i++) {
            long x0 = MAX(0, rects[i * 4]), y0 = MAX(0, rects[i * 4 + 1]);
            long x1 = MIN((long)t.width, (long)rects[i * 4] + rects[i * 4 + 2]), y1 = MIN((long)t.height, (long)rects[i * 4 + 1] + rects[i * 4 + 3]);
            if (x1 > x0 && y1 > y0) clip[clips++] = (MTLScissorRect){ (NSUInteger)x0, (NSUInteger)y0, (NSUInteger)(x1 - x0), (NSUInteger)(y1 - y0) };
        }
        if (rectCount > 0 && clips == 0) return 1;
        end_blit(d);
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return 0;
        MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
        rp.colorAttachments[0].texture = t;
        rp.colorAttachments[0].loadAction = rectCount > 0 ? MTLLoadActionLoad : MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        bool timed = !d->m4 && d->passTiming && pass_time_begin(d, cb, rp, "Vibrant Visuals shadow", (int)t.width, (int)t.height, false);
        int m4Key = d->m4 && d->passTiming ? pass_time_key(d, "Vibrant Visuals shadow", (int)t.width, (int)t.height, false) : -1;
        id<MTLRenderCommandEncoder> e = new_render_encoder(d, cb, rp, "Vibrant Visuals shadow", m4Key);
        if (!e && timed) pass_time_undo(d);
        if (!e) return 0;
        e.label = @"Vibrant Visuals shadow";
        d->stats[0]++;
        PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
        [e setRenderPipelineState:PM_OBJ(id<MTLRenderPipelineState>, pipe)];
        [e setViewport:(MTLViewport){ 0.0, 0.0, (double)t.width, (double)t.height, 0.0, 1.0 }];
        [e setCullMode:MTLCullModeNone];
        float block[36];
        memcpy(block, params, 144);
        block[32] = (float)boxCount;
        static const float noBox[12];
        bind_bytes(d, e, PM_STAGE_FRAGMENT, vox, sizeof(PMVoxDebugParams), 0);
        bind_bytes(d, e, PM_STAGE_FRAGMENT, block, 144, 1);
        bind_bytes(d, e, PM_STAGE_FRAGMENT, boxCount > 0 ? boxes : noBox, boxCount > 0 ? (NSUInteger)boxCount * 48 : 48, 2);
        bind_texture(d, e, PM_STAGE_FRAGMENT, vol, 0);
        bind_texture(d, e, PM_STAGE_FRAGMENT, crs, 1);
        bind_texture(d, e, PM_STAGE_FRAGMENT, ot, 2);
        if (clips == 0) {
            [e setScissorRect:(MTLScissorRect){ 0, 0, t.width, t.height }];
        } else {
            for (int i = 0; i < clips - 1; i++) {
                [e setScissorRect:clip[i]];
                [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            }
            [e setScissorRect:clip[clips - 1]];
        }
        sun_close_pass(d, e);
        return 1;
    }
}

// Vibrant Visuals' water. The translucent terrain draws water through the water mark variant of its pipeline (WaterMarkPatch): each water fragment
// writes its depth, info word and normal into a mark buffer (three words per pixel; the normal is unused here) and, with the info block's size.z set, color 0 (alpha 0: the
// world color stays as it is, only the depth is written). pm_vv_water_resolve turns the marks into a
// texture the translated passes can read (vibrantvisuals/shaders/water.fsh writes the water surface from it).

// A private buffer of `bytes` (the mark buffer). Retained, or NULL.
PM_EXPORT void *pm_vv_buffer(PMDevice *d, long bytes) {
    @autoreleasepool {
        if (!d || bytes <= 0) return NULL;
        id<MTLBuffer> b = [DEV_MTL(d) newBufferWithLength:(NSUInteger)bytes options:MTLResourceStorageModePrivate];
        if (!b) return NULL;
        b.label = @"Vibrant Visuals water mark";
        return pm_retain(b);
    }
}

// Fills `buffer` with zeros (outside any render pass, on the frame's blit encoder). 1 when encoded.
PM_EXPORT int pm_vv_buffer_clear(PMDevice *d, void *buffer) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!d || !buffer) return 0;
        id<MTLBuffer> b = PM_OBJ(id<MTLBuffer>, buffer);
        id<MTLBlitCommandEncoder> blit = blit_encoder(d, 3);
        if (!blit) return 0;
        PM_IF_M4(d) m4_blit_deps(d, &d->blitHaz, (id<MTL4ComputeCommandEncoder>)blit, NULL, buffer, true);
        [blit fillBuffer:b range:NSMakeRange(0, b.length) value:0];
        end_blit(d);
        return 1;
    }
}

// The mark binding for a water mark variant in the open render pass (as pm_pass_bind_water): `buffer` at fragment buffer 28, the 64 byte info
// block `info` (still, flow, overlay sprite rectangles; size: width, height, 1, 0) at 29. 0 when no render pass is open.
PM_EXPORT int pm_vv_bind_water(PMDevice *d, void *buffer, const void *info) {
    PM_ENC_SCOPE(PM_ENC_BIND);
    @autoreleasepool {
        if (!d || !d->render || !buffer || !info) return 0;
        id<MTLRenderCommandEncoder> e = REN(d);
        id<MTLBuffer> mark = PM_OBJ(id<MTLBuffer>, buffer);
        PM_IF_M4(d) {
            m4_use(d, (id<MTL4CommandEncoder>)e, buffer, MTLStageFragment, true, true, "Vibrant Visuals water mark");
            m4_set_buffer(d, 28, mark, 0);
            m4_set_bytes(d, 29, info, 64);
            return 1;
        }
        [e setFragmentBuffer:mark offset:0 atIndex:28];
        [e setFragmentBytes:info length:64 atIndex:29];
        return 1;
    }
}

// Vibrant Visuals block materials: the material id (vibrantvisuals/shaders/materials.txt) of every block atlas texel (w x h bytes, visual/vibrantvisuals/VibrantVisualsMaterials.java), read by the Vibrant Visuals
// G-buffer fragment variant (VibrantVisualsMaterials.fragment) at fragment buffer 26 with its size (uint4 w, h, 0, 0) at 25. A null grid or a bad size drops it
// (the variant then reads material 0). 1 = a grid is held.
static void *vv_mat_grid, *vv_mat_zero;
static uint32_t vv_mat_info[4];
PM_EXPORT int pm_vv_material_grid(PMDevice *d, const uint8_t *grid, int w, int h) {
    @autoreleasepool {
        if (!d) return 0;
        id<MTLBuffer> b = nil;
        if (grid && w >= 1 && h >= 1 && w <= 16384 && h <= 16384) {
            b = [DEV_MTL(d) newBufferWithBytes:grid length:(NSUInteger)w * (NSUInteger)h options:MTLResourceStorageModeShared];
            b.label = @"Vibrant Visuals materials";
        }
        void *old = vv_mat_grid;
        vv_mat_grid = b ? pm_retain(b) : NULL;
        vv_mat_info[0] = b ? (uint32_t)w : 0u;
        vv_mat_info[1] = b ? (uint32_t)h : 0u;
        pm_release(old);
        return b ? 1 : 0;
    }
}

// The material binding of a Vibrant Visuals G-buffer draw in the open render pass: the grid (or, without one, a zeroed stand-in and size 0, so the variant reads
// material 0). 0 when no render pass is open.
PM_EXPORT int pm_vv_bind_materials(PMDevice *d) {
    PM_ENC_SCOPE(PM_ENC_BIND);
    @autoreleasepool {
        if (!d || !d->render) return 0;
        if (!vv_mat_zero) {
            id<MTLBuffer> z = [DEV_MTL(d) newBufferWithLength:16 options:MTLResourceStorageModeShared];
            if (!z) return 0;
            memset(z.contents, 0, 16);
            vv_mat_zero = pm_retain(z);
        }
        bool held = vv_mat_grid != NULL;
        id<MTLBuffer> grid = PM_OBJ(id<MTLBuffer>, held ? vv_mat_grid : vv_mat_zero);
        uint32_t info[4] = {held ? vv_mat_info[0] : 0u, held ? vv_mat_info[1] : 0u, 0u, 0u};
        id<MTLRenderCommandEncoder> e = REN(d);
        PM_IF_M4(d) {
            m4_use(d, (id<MTL4CommandEncoder>)e, (__bridge void *)grid, MTLStageFragment, true, false, "Vibrant Visuals materials");
            m4_set_buffer(d, 26, grid, 0);
            m4_set_bytes(d, 25, info, sizeof(info));
            return 1;
        }
        [e setFragmentBuffer:grid offset:0 atIndex:26];
        [e setFragmentBytes:info length:sizeof(info) atIndex:25];
        return 1;
    }
}

static NSString *const VV_WATER_SHADER = @"#include <metal_stdlib>\nusing namespace metal;\n" PM_MSL(
struct VVWV { float4 pos [[position]]; };
vertex VVWV pm_vv_water_vs(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    VVWV o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;
}
fragment float4 pm_vv_water_fs(VVWV in [[stage_in]], device const uint *m [[buffer(0)]], constant uint4 &sz [[buffer(1)]]) {
    uint2 q = uint2(in.pos.xy);
    if (q.x >= sz.x || q.y >= sz.y) return float4(0.0);
    uint idx = (q.y * sz.x + q.x) * 3u;
    uint key = m[idx];
    uint info = m[idx + 1u];
    if (key == 0u || (info >> 31) == 0u) return float4(0.0);
    // see WaterMarkPatch: z face + 8 x flowing + 16 x block light; w texture brightness (5 bits) + 32 x slope a (6 bits) + 2048 x slope b (6 bits)
    return float4(as_type<float>(key), float(info & 63u) / 63.0, float(((info >> 27) & 7u) | (((info >> 30) & 1u) << 3) | (((info >> 6) & 15u) << 4)),
                  float((info >> 10) & 131071u));
}
);

// The pipeline of the resolve pass (one RGBA32Float target). Retained, or NULL (logged).
PM_EXPORT void *pm_vv_water_pipeline(PMDevice *d) {
    @autoreleasepool {
        if (!d) return NULL;
        NSError *error = nil;
        id<MTLLibrary> lib = pm_new_library(d, VV_WATER_SHADER, shaders_safe_options(), &error);
        if (!lib) {
            NSLog(@"Pure Metal: the Vibrant Visuals water shader failed to compile (%@)", error.localizedDescription);
            return NULL;
        }
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.label = @"Vibrant Visuals water";
        p.vertexFunction = [lib newFunctionWithName:@"pm_vv_water_vs"];
        p.fragmentFunction = [lib newFunctionWithName:@"pm_vv_water_fs"];
        p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA32Float;
        id<MTLRenderPipelineState> state = p.vertexFunction && p.fragmentFunction ? [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error] : nil;
        if (!state) {
            NSLog(@"Pure Metal: the Vibrant Visuals water pipeline failed (%@)", error ? error.localizedDescription : @"function missing");
            return NULL;
        }
        return pm_retain(state);
    }
}

// Resolves the marks of `buffer` (a w x h grid) into `target` (RGBA32Float, the same size): x the nearest water's depth (the game's reverse Z,
// 0 = no water), y its sky light (0..1), z its face (0 up, 1 down, 2 +x, 3 -x, 4 +z, 5 -z, 6 other) + 8 on the flowing or overlay sprite + 16 x its
// block light (0..15), w the vanilla texel's brightness (0..31) + 32 x the relief's first slope + 2048 x its second (each 0..63, 32 = flat).
// Same contract as pm_vv_pass. 1 when encoded.
PM_EXPORT int pm_vv_water_resolve(PMDevice *d, void *pipe, void *target, void *buffer) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!d || !pipe || !target || !buffer) return 0;
        id<MTLTexture> t = PM_OBJ(id<MTLTexture>, target);
        id<MTLBuffer> mark = PM_OBJ(id<MTLBuffer>, buffer);
        if (t.pixelFormat != MTLPixelFormatRGBA32Float || mark.length < (NSUInteger)t.width * t.height * 12) return 0;
        end_blit(d);
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return 0;
        MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
        rp.colorAttachments[0].texture = t;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> e = new_render_encoder(d, cb, rp, "Vibrant Visuals water", -1);
        if (!e) return 0;
        e.label = @"Vibrant Visuals water";
        d->stats[0]++;
        PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
        [e setRenderPipelineState:PM_OBJ(id<MTLRenderPipelineState>, pipe)];
        [e setViewport:(MTLViewport){ 0.0, 0.0, (double)t.width, (double)t.height, 0.0, 1.0 }];
        [e setScissorRect:(MTLScissorRect){ 0, 0, t.width, t.height }];
        [e setCullMode:MTLCullModeNone];
        uint32_t sz[4] = { (uint32_t)t.width, (uint32_t)t.height, 0, 0 };
        bool m4Bound = false;
        PM_IF_M4(d) {
            m4_use(d, (id<MTL4CommandEncoder>)e, buffer, MTLStageFragment, true, false, "Vibrant Visuals water marks");
            m4_set_buffer(d, 0, mark, 0);
            m4Bound = true;
        }
        if (!m4Bound) [e setFragmentBuffer:mark offset:0 atIndex:0];
        bind_bytes(d, e, PM_STAGE_FRAGMENT, sz, sizeof(sz), 1);
        sun_close_pass(d, e);
        return 1;
    }
}
