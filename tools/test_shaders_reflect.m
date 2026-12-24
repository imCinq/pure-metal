// Offscreen regression for Reflective Materials on the real entry points (the file includes puremetal.m), Metal 3 and Metal 4; run it with the debug layer.
// A small block world is traced on the CPU into a world color (packed light in alpha) and a depth buffer, and the same blocks fill the voxel, coarse and
// material volumes. Checks, on RGBA8 and RGBA16F:
//   1. only pixels of blocks with a level change; stone, sky and pixels without light data (entities) stay bit identical, and the alpha is always kept;
//   2. the polished floor in front of the red wall turns red (a hit the camera sees), the polished wall facing the camera reflects what is behind it (a hit off
//      screen, neutral), the floor under the open sky takes the sky's color; polished metal changes a pixel more than satin metal and gems, and the block's own color stays the larger part;
//   3. refusals: wrong block sizes, a NaN block, a wrong material volume, no light texture of this size: nothing is encoded, 0 is returned;
//   4. nothing non-finite is written.
// PM_REFLECT_OUT=<existing directory> writes before / after / level / reflection images. PM_REFLECT_BENCH=1 prints the GPU cost at 2940 x 1846.
// clang -fobjc-arc -O2 -DPM_TEST_SYNC_PIPES -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface -framework ImageIO tools/test_shaders_reflect.m -o /tmp/pm-shaders-reflect
// MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog /tmp/pm-shaders-reflect
#include "../src/main/native/puremetal.m"
#import <ImageIO/ImageIO.h>
#include <math.h>
#include <simd/simd.h>
#include <stdio.h>

#define CHECK(c, ...) do { if (!(c)) { printf("FAIL line %d: ", __LINE__); printf(__VA_ARGS__); printf("\n"); exit(1); } } while (0)

static void submit_and_wait(PMDevice *d, uint64_t *seq) {
    pm_submit(d, ++(*seq));
    CHECK(pm_wait(d, *seq, 20000000000LL) && !pm_device_failed(d), "submit: %s", d->error);
}

// ---- the world: x, z in -128..127, y in 0..383 ---------------------------------------------------------------------------------
enum { AIR, STONE, RED, IRON, GOLD, COPPER, GEM, GREEN };
static int block_at(int x, int y, int z) {
    if (x < -128 || x > 127 || z < -128 || z > 127 || y < 60) return AIR;
    if (y < 64) return y == 63 && x >= -7 && x <= 7 && z >= -20 && z <= -3 ? (x < -2 ? IRON : x < 3 ? COPPER : GEM) : STONE;
    if (z == -21 && y < 69 && x >= -7 && x <= 7) return RED;
    if (z == -9 && x >= -6 && x <= -4 && y < 67) return IRON;
    if (z == -9 && x >= 4 && x <= 6 && y < 67) return GOLD;
    if (z == 5 && x >= -9 && x <= 9 && y < 72) return GREEN; // behind the camera
    return AIR;
}
static int level_of(int b) { return b == IRON || b == GOLD ? 3 : b == COPPER ? 2 : b == GEM ? 1 : 0; }
static simd_float3 albedo_of(int b) {
    switch (b) {
        case RED: return simd_make_float3(0.75f, 0.10f, 0.08f);
        case IRON: return simd_make_float3(0.80f, 0.80f, 0.80f);
        case GOLD: return simd_make_float3(0.95f, 0.78f, 0.22f);
        case COPPER: return simd_make_float3(0.75f, 0.42f, 0.31f);
        case GEM: return simd_make_float3(0.60f, 0.45f, 0.38f);
        case GREEN: return simd_make_float3(0.10f, 0.60f, 0.10f);
        default: return simd_make_float3(0.45f, 0.45f, 0.45f);
    }
}

typedef struct { int b, axis; double t; int cell[3]; simd_double3 p; } Hit;
static Hit trace_cpu(simd_double3 o, simd_double3 dir) {
    Hit h = { 0 };
    int v[3], st[3], ax = 1;
    double tn[3], td[3], t = 0;
    for (int i = 0; i < 3; i++) {
        v[i] = (int)floor(o[i]);
        st[i] = dir[i] > 0 ? 1 : -1;
        td[i] = fabs(dir[i]) < 1e-12 ? 1e30 : fabs(1.0 / dir[i]);
        tn[i] = fabs(dir[i]) < 1e-12 ? 1e30 : ((dir[i] > 0 ? v[i] + 1 - o[i] : o[i] - v[i]) * td[i]);
    }
    while (t < 200) {
        int b = block_at(v[0], v[1], v[2]);
        if (b) { h.b = b; h.axis = ax; h.t = t; memcpy(h.cell, v, sizeof(v)); h.p = o + dir * t; return h; }
        ax = tn[0] <= tn[1] && tn[0] <= tn[2] ? 0 : tn[1] <= tn[2] ? 1 : 2;
        t = tn[ax]; tn[ax] += td[ax]; v[ax] += st[ax];
    }
    return h;
}

typedef struct { int W, H; float *rgba, *depth; uint8_t *lvl, *kind; int *block, *axis; simd_float4x4 vp, inv; } Frame;
static const simd_double3 CAM = { 0.5, 66.6, 0.5 };
static const simd_float3 SKY_UP = { 0.25f, 0.45f, 0.95f };

static Frame make_frame(int W, int H) {
    Frame f = { W, H, malloc((size_t)W * H * 16), malloc((size_t)W * H * 4), calloc(1, (size_t)W * H), calloc(1, (size_t)W * H), calloc(4, (size_t)W * H),
        calloc(4, (size_t)W * H) };
    float fy = 1.0f, a = (float)H / W, n = 0.05f, pitch = 0.28f, c = cosf(pitch), s = sinf(pitch);
    // clip = (fy a x, -fy y, n, -z): the game's matrix after the backend's y flip, reverse Z, infinite far; then a look slightly down.
    simd_float4x4 proj = simd_matrix((simd_float4){ fy * a, 0, 0, 0 }, (simd_float4){ 0, -fy, 0, 0 }, (simd_float4){ 0, 0, 0, -1 }, (simd_float4){ 0, 0, n, 0 });
    simd_float4x4 rot = simd_matrix((simd_float4){ 1, 0, 0, 0 }, (simd_float4){ 0, c, s, 0 }, (simd_float4){ 0, -s, c, 0 }, (simd_float4){ 0, 0, 0, 1 });
    f.vp = simd_mul(proj, rot);
    f.inv = simd_inverse(f.vp);
    dispatch_apply((size_t)H, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t y) {
        for (int x = 0; x < W; x++) {
            size_t i = y * W + x;
            simd_float2 ndc = { (x + 0.5f) / W * 2 - 1, (y + 0.5f) / H * 2 - 1 };
            simd_float4 p = simd_mul(f.inv, (simd_float4){ ndc.x, ndc.y, 0.5f, 1 });
            simd_double3 dir = simd_normalize((simd_double3){ p.x / p.w, p.y / p.w, p.z / p.w });
            Hit h = trace_cpu(CAM, dir);
            simd_float3 col = SKY_UP;
            float al = 0;
            f.depth[i] = 0;
            if (h.b) {
                simd_double3 q = h.p - CAM;
                simd_float4 cl = simd_mul(f.vp, (simd_float4){ (float)q.x, (float)q.y, (float)q.z, 1 });
                f.depth[i] = cl.z / cl.w;
                float sh = h.axis == 1 ? 1.0f : h.axis == 0 ? 0.6f : 0.8f;
                int tx = (int)floor((h.axis == 0 ? h.p.z : h.p.x) * 16), ty = (int)floor((h.axis == 1 ? h.p.z : h.p.y) * 16);
                sh *= 0.94f + 0.06f * (float)((((unsigned)tx * 73856093u) ^ ((unsigned)ty * 19349663u)) % 7u) / 6.0f;
                col = albedo_of(h.b) * sh;
                f.lvl[i] = (uint8_t)level_of(h.b);
                f.block[i] = h.b;
                f.axis[i] = h.axis;
                al = (float)(15 << 3) / 255.0f;
                // An "entity": a disc on the iron pillar without light data.
                double ex = h.p.x + 4.5, ey = h.p.y - 65.5;
                if (h.b == IRON && h.axis == 2 && ex * ex + ey * ey < 0.25) { al = 1.0f; f.lvl[i] = 0; f.kind[i] = 1; }
            }
            f.rgba[i * 4] = col.x; f.rgba[i * 4 + 1] = col.y; f.rgba[i * 4 + 2] = col.z; f.rgba[i * 4 + 3] = al;
        }
    });
    return f;
}

typedef struct { void *vol, *crs, *mat; } Volumes;
static Volumes make_volumes(PMDevice *d, uint64_t *seq) {
    Volumes v = { pm_texture3d_create(d, 0, 256, 256, 432), pm_texture3d_create(d, 0, 32, 32, 48), pm_texture3d_create(d, 0, 256, 256, 96) };
    CHECK(v.vol && v.crs && v.mat, "volumes");
    size_t size = (size_t)256 * 256 * 432;
    void *bufs[3];
    for (int i = 0; i < 3; i++) { bufs[i] = pm_buffer_create(d, size); memset(pm_buffer_contents(bufs[i]), 0, size); }
    uint8_t *vox = pm_buffer_contents(bufs[0]), *crs = pm_buffer_contents(bufs[1]), *mat = pm_buffer_contents(bufs[2]);
    for (int y = 0; y < 384; y++) for (int z = -128; z < 128; z++) for (int x = -128; x < 128; x++) {
        int b = block_at(x, y, z);
        if (!b) continue;
        size_t tx = x & 255, tz = z & 255;
        vox[((size_t)y * 256 + tz) * 256 + tx] = 1;
        crs[((size_t)(y >> 3) * 32 + (tz >> 3)) * 32 + (tx >> 3)] = 1;
        mat[((size_t)(y >> 2) * 256 + tz) * 256 + tx] |= (uint8_t)(level_of(b) << ((y & 3) * 2));
    }
    PMCopy3D c0 = { 0, 256, 65536, 0, 0, 0, 256, 256, 432, 0 }, c1 = { 0, 32, 1024, 0, 0, 0, 32, 32, 48, 0 }, c2 = { 0, 256, 65536, 0, 0, 0, 256, 256, 96, 0 };
    CHECK(pm_copy_buffer_to_texture3d_batch(d, bufs[0], &c0, 1, v.vol) == 1 && pm_copy_buffer_to_texture3d_batch(d, bufs[1], &c1, 1, v.crs) == 1
        && pm_copy_buffer_to_texture3d_batch(d, bufs[2], &c2, 1, v.mat) == 1, "volume upload");
    submit_and_wait(d, seq);
    for (int i = 0; i < 3; i++) pm_release(bufs[i]);
    return v;
}

static void fill(const Frame *f, PMVoxDebugParams *vp, PMReflParams *rp, PMSkyParams *sky, int debug) {
    memset(vp, 0, sizeof(*vp)); memset(rp, 0, sizeof(*rp)); memset(sky, 0, sizeof(*sky));
    memcpy(vp->invProj, &f->inv, 64);
    for (int i = 0; i < 3; i++) { vp->camBlock[i] = (int)floor(CAM[i]); vp->camFrac[i] = (float)(CAM[i] - floor(CAM[i])); }
    vp->winMin[0] = vp->winMin[2] = -128;
    vp->dims[0] = f->W; vp->dims[1] = f->H; vp->dims[3] = 256;
    memset(vp->filled, 0xff, sizeof(vp->filled));
    memcpy(rp->vp, &f->vp, 64);
    rp->size[0] = f->W; rp->size[1] = f->H; rp->size[2] = 1.0f / f->W; rp->size[3] = 1.0f / f->H;
    rp->sunDir[0] = 0.4f; rp->sunDir[1] = 0.8f; rp->sunDir[2] = -0.447f; rp->sunDir[3] = 2.5f;
    rp->sunCol[0] = 1.0f; rp->sunCol[1] = 0.95f; rp->sunCol[2] = 0.85f;
    rp->cfg[0] = 1; rp->cfg[1] = debug; rp->cfg[2] = 96; rp->cfg[3] = 2.0f / f->H;
    rp->fog[0] = rp->fog[2] = 180; rp->fog[1] = rp->fog[3] = 200;
    rp->fogCol[0] = rp->fogCol[1] = rp->fogCol[2] = 0.7f; rp->fogCol[3] = 1;
    memcpy(sky->invViewProj, &f->inv, 64);
    sky->size[0] = f->W; sky->size[1] = f->H;
    for (int i = 0; i < 128; i++) for (int c = 0; c < 3; c++) sky->lut[i][c] = 1.0f;
    for (int c = 0; c < 3; c++) { sky->zenith[c] = SKY_UP[c]; sky->fog[c] = 0.7f; }
    sky->zenith[3] = 0.05f;
    sky->sunCol[3] = 1.0f;
}

typedef struct { void *color, *depth, *cbuf, *zbuf, *rb; int sixteen; size_t pixel; } Target;
static Target make_target(PMDevice *d, const Frame *f, int sixteen) {
    Target t = { .sixteen = sixteen, .pixel = sixteen ? 8 : 4 };
    size_t n = (size_t)f->W * f->H;
    MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:sixteen ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA8Unorm
        width:f->W height:f->H mipmapped:NO];
    cd.storageMode = MTLStorageModePrivate; cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    t.color = pm_retain([DEV_MTL(d) newTextureWithDescriptor:cd]);
    cd.pixelFormat = MTLPixelFormatDepth32Float;
    t.depth = pm_retain([DEV_MTL(d) newTextureWithDescriptor:cd]);
    t.cbuf = pm_buffer_create(d, n * t.pixel); t.zbuf = pm_buffer_create(d, n * 4); t.rb = pm_buffer_create(d, n * t.pixel);
    for (size_t i = 0; i < n * 4; i++) {
        if (sixteen) ((_Float16 *)pm_buffer_contents(t.cbuf))[i] = (_Float16)f->rgba[i];
        else ((uint8_t *)pm_buffer_contents(t.cbuf))[i] = (uint8_t)(fminf(fmaxf(f->rgba[i], 0), 1) * 255.0f + 0.5f);
    }
    memcpy(pm_buffer_contents(t.zbuf), f->depth, n * 4);
    return t;
}
static void free_target(Target *t) {
    pm_release(t->color); pm_release(t->depth); pm_release(t->cbuf); pm_release(t->zbuf); pm_release(t->rb);
}
static void upload(PMDevice *d, const Frame *f, Target *t) {
    pm_copy_buffer_to_texture(d, t->cbuf, 0, f->W * t->pixel, f->H, t->color, 0, 0, 0, 0, f->W, f->H);
    pm_copy_buffer_to_texture(d, t->zbuf, 0, f->W * 4, f->H, t->depth, 0, 0, 0, 0, f->W, f->H);
    CHECK(pm_shaders_light_pass(d, t->color, t->depth, 0) == 1, "light pass");
}
static float *read_back(PMDevice *d, uint64_t *seq, const Frame *f, Target *t) {
    pm_copy_texture_to_buffer(d, t->color, 0, 0, 0, 0, f->W, f->H, t->rb, 0, f->W * t->pixel);
    submit_and_wait(d, seq);
    size_t n = (size_t)f->W * f->H * 4;
    float *o = malloc(n * 4);
    for (size_t i = 0; i < n; i++) o[i] = t->sixteen ? (float)((_Float16 *)pm_buffer_contents(t->rb))[i] : ((uint8_t *)pm_buffer_contents(t->rb))[i] / 255.0f;
    return o;
}

static void write_png(const char *dir, const char *name, const float *rgba, int w, int h) {
    uint8_t *b = malloc((size_t)w * h * 4);
    for (size_t i = 0; i < (size_t)w * h * 4; i++) b[i] = i % 4 == 3 ? 255 : (uint8_t)(fminf(fmaxf(rgba[i], 0), 1) * 255.0f + 0.5f);
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef cx = CGBitmapContextCreate(b, w, h, 8, (size_t)w * 4, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGImageRef img = CGBitmapContextCreateImage(cx);
    NSURL *url = [NSURL fileURLWithPath:[NSString stringWithFormat:@"%s/%s.png", dir, name]];
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(dst, img, NULL);
    CHECK(CGImageDestinationFinalize(dst), "png %s", name);
    CFRelease(dst); CGImageRelease(img); CGContextRelease(cx); CGColorSpaceRelease(cs); free(b);
}

// Mean color over the pixels of a block's face.
static simd_float3 mean(const Frame *f, const float *c, int block, int axis) {
    simd_double3 s = 0; double n = 0;
    for (size_t i = 0; i < (size_t)f->W * f->H; i++) if (f->block[i] == block && f->axis[i] == axis && !f->kind[i]) {
        s += (simd_double3){ c[i * 4], c[i * 4 + 1], c[i * 4 + 2] }; n++;
    }
    CHECK(n > 20, "block %d axis %d is in view", block, axis);
    return simd_float(s / n);
}

static int run(PMDevice *d, Target *t, Volumes *v, const PMVoxDebugParams *vp, const PMReflParams *rp, const PMSkyParams *sky) {
    return pm_shaders_reflect(d, t->color, t->depth, v->vol, v->crs, v->mat, vp, (int)sizeof(*vp), rp, (int)sizeof(*rp), sky, sky ? (int)sizeof(*sky) : 0);
}

static void test(PMDevice *d, uint64_t *seq, Volumes *v, int sixteen) {
    const char *dir = getenv("PM_REFLECT_OUT");
    Frame f = make_frame(960, 600);
    Target t = make_target(d, &f, sixteen);
    PMVoxDebugParams *vp = malloc(sizeof(*vp)); PMReflParams rp; PMSkyParams *sky = malloc(sizeof(*sky));
    fill(&f, vp, &rp, sky, 0);
    if (!d->shLight) CHECK(run(d, &t, v, vp, &rp, sky) == 0, "no light texture is refused");
    upload(d, &f, &t);
    float *before = read_back(d, seq, &f, &t);
    upload(d, &f, &t);
    PMReflParams bad = rp;
    bad.fog[1] = NAN;
    CHECK(run(d, &t, v, vp, &bad, sky) == 0, "NaN block is refused");
    CHECK(pm_shaders_reflect(d, t.color, t.depth, v->vol, v->crs, v->mat, vp, 12, &rp, (int)sizeof(rp), sky, (int)sizeof(*sky)) == 0, "size is refused");
    CHECK(pm_shaders_reflect(d, t.color, t.depth, v->vol, v->crs, v->crs, vp, (int)sizeof(*vp), &rp, (int)sizeof(rp), sky, (int)sizeof(*sky)) == 0, "material size");
    CHECK(run(d, &t, v, vp, &rp, sky) == 1, "encoded");
    float *after = read_back(d, seq, &f, &t);
    size_t n = (size_t)f.W * f.H, changed = 0, material = 0, leaked = 0;
    for (size_t i = 0; i < n; i++) {
        bool same = !memcmp(before + i * 4, after + i * 4, 12);
        CHECK(before[i * 4 + 3] == after[i * 4 + 3], "alpha kept");
        for (int c = 0; c < 3; c++) CHECK(isfinite(after[i * 4 + c]) && after[i * 4 + c] >= 0, "finite");
        if (f.lvl[i]) { material++; changed += !same; } else leaked += !same;
    }
    CHECK(leaked == 0, "%zu pixels without a level changed", leaked);
    CHECK(changed > material * 97 / 100, "%zu of %zu material pixels changed", changed, material);
    simd_float3 i0 = mean(&f, before, IRON, 2), i1 = mean(&f, after, IRON, 2);
    CHECK(simd_length(i1 - i0) > 0.02f, "the iron wall reflects what is behind the camera");
    // Pixel pairs on the floor: just in front of the red wall, and by level.
    double red = 0, redN = 0;
    for (size_t i = 0; i < n; i++) if (f.block[i] == IRON && f.axis[i] == 1) {
        float dr = (after[i * 4] - after[i * 4 + 2]) - (before[i * 4] - before[i * 4 + 2]);
        if (dr > 0.05f) red++;
        redN++;
    }
    CHECK(red > 50, "the red wall shows in the iron floor (%.0f of %.0f)", red, redN);
    // The iron floor close to the camera mirrors the open sky: relatively bluer than before.
    double blue = 0, blueN = 0;
    for (size_t i = (size_t)f.W * (f.H * 3 / 4); i < n; i++) if (f.block[i] == IRON && f.axis[i] == 1) {
        blue += (after[i * 4 + 2] - after[i * 4]) - (before[i * 4 + 2] - before[i * 4]);
        blueN++;
    }
    CHECK(blueN > 100 && blue / blueN > 0.04, "the sky shows in the floor (%.3f over %.0f)", blue / blueN, blueN);
    float chg[4] = { 0 }; int blk[4] = { 0, GEM, COPPER, IRON };
    for (int l = 1; l < 4; l++) {
        double s = 0, c = 0;
        for (size_t i = 0; i < n; i++) if (f.block[i] == blk[l] && f.axis[i] == 1) {
            for (int k = 0; k < 3; k++) s += fabsf(after[i * 4 + k] - before[i * 4 + k]);
            c++;
        }
        chg[l] = (float)(s / c);
    }
    CHECK(chg[1] < chg[3] && chg[2] < chg[3] && chg[3] < 0.6f, "levels: %.3f %.3f %.3f", chg[1], chg[2], chg[3]);
    if (dir && sixteen && !d->m4) {
        write_png(dir, "before", before, f.W, f.H);
        write_png(dir, "after", after, f.W, f.H);
        for (int k = 1; k <= 2; k++) {
            fill(&f, vp, &rp, sky, k);
            upload(d, &f, &t);
            CHECK(run(d, &t, v, vp, &rp, sky) == 1, "debug view");
            float *o = read_back(d, seq, &f, &t);
            write_png(dir, k == 1 ? "levels" : "reflections", o, f.W, f.H);
            free(o);
        }
    }
    // With Water's hemisphere map (here plain green) the sky in the reflection is the map's, not the analytic one.
    MTLTextureDescriptor *hd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:64 height:64 mipmapped:NO];
    hd.usage = MTLTextureUsageShaderRead;
    void *hemi = pm_retain([DEV_MTL(d) newTextureWithDescriptor:hd]), *hb = pm_buffer_create(d, 64 * 64 * 8);
    for (int i = 0; i < 64 * 64 * 4; i++) ((_Float16 *)pm_buffer_contents(hb))[i] = i % 4 == 1 ? 1 : 0;
    pm_copy_buffer_to_texture(d, hb, 0, 64 * 8, 64, hemi, 0, 0, 0, 0, 64, 64);
    void *oldHemi = d->shWaterHemi;
    int oldDrawn = d->shWaterHemiDrawn;
    d->shWaterHemi = hemi; d->shWaterHemiDrawn = 1;
    fill(&f, vp, &rp, sky, 2);
    upload(d, &f, &t);
    CHECK(run(d, &t, v, vp, &rp, sky) == 1, "encoded with the hemisphere map");
    float *hm = read_back(d, seq, &f, &t);
    d->shWaterHemi = oldHemi; d->shWaterHemiDrawn = oldDrawn;
    size_t mid = (size_t)f.W * (f.H * 3 / 4) + 150;
    CHECK(f.block[mid] == IRON && hm[mid * 4 + 1] > 0.5f && hm[mid * 4 + 2] < 0.35f, "map color %.2f %.2f %.2f", hm[mid * 4], hm[mid * 4 + 1], hm[mid * 4 + 2]);
    free(hm); pm_release(hemi); pm_release(hb);
    // No sky block this frame: the fog color stands in, still finite.
    fill(&f, vp, &rp, sky, 0);
    upload(d, &f, &t);
    CHECK(run(d, &t, v, vp, &rp, NULL) == 1, "encoded without a sky");
    free(read_back(d, seq, &f, &t));
    printf("  %s %s: %zu material pixels, change by level %.3f %.3f %.3f\n", d->m4 ? "Metal 4" : "Metal 3", sixteen ? "RGBA16F" : "RGBA8", material, chg[1], chg[2], chg[3]);
    free(before); free(after); free(vp); free(sky);
    free_target(&t);
    free(f.rgba); free(f.depth); free(f.lvl); free(f.kind); free(f.block); free(f.axis);
}

// GPU time of N passes in one command buffer minus the same without them (Metal 3 only: the time comes from the command buffer).
static void bench(PMDevice *d, uint64_t *seq, Volumes *v, const char *what) {
    Frame f = make_frame(2940, 1846);
    Target t = make_target(d, &f, 1);
    PMVoxDebugParams *vp = malloc(sizeof(*vp)); PMReflParams rp; PMSkyParams *sky = malloc(sizeof(*sky));
    fill(&f, vp, &rp, sky, 0);
    double ms[2][9];
    for (int k = 0; k < 9; k++) for (int on = 0; on < 2; on++) {
        upload(d, &f, &t);
        for (int i = 0; on && i < 8; i++) CHECK(run(d, &t, v, vp, &rp, sky) == 1, "bench pass");
        id<MTLCommandBuffer> cb = current_cb(d);
        submit_and_wait(d, seq);
        ms[on][k] = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
    }
    for (int on = 0; on < 2; on++) for (int i = 0; i < 9; i++) for (int j = i + 1; j < 9; j++) if (ms[on][j] < ms[on][i]) {
        double x = ms[on][i]; ms[on][i] = ms[on][j]; ms[on][j] = x;
    }
    size_t m = 0;
    for (size_t i = 0; i < (size_t)f.W * f.H; i++) m += f.lvl[i] != 0;
    printf("  bench 2940 x 1846, %s, %.0f%% of the screen: %.3f ms per pass (all passes)\n", what, 100.0 * m / ((double)f.W * f.H), (ms[1][4] - ms[0][4]) / 8);
    free_target(&t); free(vp); free(sky);
    free(f.rgba); free(f.depth); free(f.lvl); free(f.kind); free(f.block); free(f.axis);
}

int main(void) {
    @autoreleasepool {
        for (int m4 = 0; m4 <= 1; m4++) {
            PMDevice *d = pm_device_create(1, m4);
            if (!d || (m4 && !d->m4)) {
                printf("SKIP %s\n", m4 ? "Metal 4" : "Metal 3");
                if (d) pm_device_destroy(d);
                continue;
            }
            uint64_t seq = 0;
            Volumes v = make_volumes(d, &seq);
            test(d, &seq, &v, 0);
            test(d, &seq, &v, 1);
            if (!m4 && getenv("PM_REFLECT_BENCH")) {
                bench(d, &seq, &v, "materials");
                void *mat = v.mat;
                v.mat = pm_texture3d_create(d, 0, 256, 256, 96); // all zero: the cost of the screen test and the copy alone
                bench(d, &seq, &v, "no material (fixed cost)");
                pm_release(v.mat);
                v.mat = mat;
            }
            pm_shaders_reflect_release(d);
            CHECK(!d->shReflT, "trace targets released");
            pm_release(v.vol); pm_release(v.crs); pm_release(v.mat);
            printf("PASS shaders reflect (%s)\n", d->m4 ? "Metal 4" : "Metal 3");
            pm_device_destroy(d);
        }
    }
    return 0;
}
