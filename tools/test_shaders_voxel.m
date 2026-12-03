// Offscreen regression for the Shaders phase 3 voxel volume native pieces (Metal 3 and Metal 4, run it with the debug layer), on the real entry points
// (the file includes puremetal.m):
//   1. 3D upload: pm_texture3d_create (R8Uint 3D, R16Uint 2D) and pm_copy_buffer_to_texture3d_batch. A pre-filled volume is zeroed column by column from a
//      zero buffer and read back all zero (control: before the zeroing it reads back the fill, so the test can fail); a column of the 256 x 256 x 384 volume at
//      a negative chunk (-3, -5) lands at texel (x & 255, z & 255, y) and nothing else changes; one 25 MB copy covers the whole volume; two ordered calls over
//      the same region leave the second one; section boxes land at their origin; the 2D R16Uint heightmap takes a 16 x 16 box; refused batches (outside the
//      texture, odd R16 offset, source too small, wrong pixel format) encode nothing and report 0.
//   2. The coarse grid built from a random volume never says empty over a solid voxel (checked for every solid voxel).
//   3. The march (vox_trace of the shipped debug shader, compiled here as a compute kernel) against a double precision per-voxel reference on 20000 random
//      rays through a sparse random volume with shapes 1..62 (boxes included), a window with negative origin, unknown columns and rays that start outside the
//      volume: hit flag, distance (1e-3) and normal agree, with a handful of float vs double tie cases tolerated.
//   4. pm_shaders_voxel_debug on an RGBA8 and an RGBA16F world: voxels mode shows the wall shaded by its class and normal, the sky, an unknown column; the
//      diff mode shows green (depth agrees), red (volume nearer), blue (volume farther), yellow (nothing in the volume where depth has geometry).
// clang -fobjc-arc -O2 -fsanitize=address -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/test_shaders_voxel.m -o /tmp/pm-shaders-voxel
// MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog /tmp/pm-shaders-voxel
#include "../src/main/native/puremetal.m"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

#define VX 256
#define VZ 256
#define VY 384
#define VOL_BYTES ((size_t)VX * VZ * VY)

static void submit_and_wait(PMDevice *d, uint64_t *seq) {
    pm_submit(d, ++(*seq));
    assert(pm_wait(d, *seq, 10000000000LL) && !pm_device_failed(d));
}

static void read_texture(PMDevice *d, void *tex, void *buf, size_t w, size_t h, size_t depth, size_t bpp) {
    id<MTLBlitCommandEncoder> blit = blit_encoder(d, 2);
    assert(blit);
    PM_IF_M4(d) m4_blit_deps(d, &d->blitHaz, (id<MTL4ComputeCommandEncoder>)blit, tex_key_ptr(tex), buf, true);
    [blit copyFromTexture:PM_OBJ(id<MTLTexture>, tex) sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
               sourceSize:MTLSizeMake(w, h, depth) toBuffer:PM_OBJ(id<MTLBuffer>, buf) destinationOffset:0
        destinationBytesPerRow:w * bpp destinationBytesPerImage:w * h * bpp];
}

static PMCopy3D copy3d(uint64_t off, uint32_t bpr, uint32_t bpi, uint32_t x, uint32_t y, uint32_t z, uint32_t w, uint32_t h, uint32_t dd) {
    PMCopy3D c = { off, bpr, bpi, x, y, z, w, h, dd, 0 };
    return c;
}

static uint32_t rng_state = 12345u;
static uint32_t rnd(void) {
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 17;
    rng_state ^= rng_state << 5;
    return rng_state;
}
static double rndf(void) { return (double)(rnd() >> 8) / 16777216.0; }

static const char *mode_name(PMDevice *d) { return d->m4 ? "Metal 4" : "Metal 3"; }

// ---- 1. upload ---------------------------------------------------------------------------------------------------------------

static void test_upload(PMDevice *d, uint64_t *seq) {
    void *vol = pm_texture3d_create(d, 0, VX, VZ, VY);
    void *crs = pm_texture3d_create(d, 0, 32, 32, 48);
    void *hgt = pm_texture3d_create(d, 1, 512, 512, 0);
    assert(vol && crs && hgt);
    assert(pm_texture3d_create(d, 2, 4, 4, 4) == NULL && pm_texture3d_create(d, 0, 4096, 4, 4) == NULL);
    id<MTLTexture> tv = PM_OBJ(id<MTLTexture>, vol), th = PM_OBJ(id<MTLTexture>, hgt);
    assert(tv.textureType == MTLTextureType3D && tv.storageMode == MTLStorageModePrivate && tv.pixelFormat == MTLPixelFormatR8Uint);
    assert(th.textureType == MTLTextureType2D && th.pixelFormat == MTLPixelFormatR16Uint);

    void *zero = pm_buffer_create(d, 128 * 1024);
    memset(pm_buffer_contents(zero), 0, 128 * 1024);
    void *stage = pm_buffer_create(d, VOL_BYTES);
    void *rb = pm_buffer_create(d, VOL_BYTES);
    uint8_t *sp = pm_buffer_contents(stage);
    const uint8_t *rp = pm_buffer_contents(rb);

    // Fill every column with 0xAA, read back (the control), then zero column by column from the zero buffer.
    memset(sp, 0xAA, 98304);
    PMCopy3D *cols = calloc(256, sizeof(PMCopy3D));
    for (int i = 0; i < 256; i++) cols[i] = copy3d(0, 16, 256, (i & 15) * 16, (i >> 4) * 16, 0, 16, 16, VY);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, cols, 256, vol) == 256);
    read_texture(d, vol, rb, VX, VZ, VY, 1);
    submit_and_wait(d, seq);
    for (size_t i = 0; i < VOL_BYTES; i += 4093) assert(rp[i] == 0xAA);
    assert(rp[VOL_BYTES - 1] == 0xAA);
    assert(pm_copy_buffer_to_texture3d_batch(d, zero, cols, 256, vol) == 256);
    read_texture(d, vol, rb, VX, VZ, VY, 1);
    submit_and_wait(d, seq);
    for (size_t i = 0; i < VOL_BYTES; i++) assert(rp[i] == 0);
    printf("  %s zeroing: 256 columns pre-filled with 0xAA read back as 0xAA, then all zero\n", mode_name(d));

    // A column at chunk (-3, -5): world block (x, y, z) -> texel (x & 255, z & 255, y - minY).
    const int cx = -3, cz = -5, minY = -64;
    for (int lz = 0; lz < 16; lz++)
        for (int y = 0; y < VY; y++)
            for (int lx = 0; lx < 16; lx++) {
                int wx = cx * 16 + lx, wz = cz * 16 + lz;
                int val = (wx * 7 + wz * 13 + (y + minY) * 3) % 200;
                if (val < 0) val += 200;
                sp[y * 256 + lz * 16 + lx] = (uint8_t)(1 + val);
            }
    int sx = cx & 15, sz = cz & 15;
    assert(sx == 13 && sz == 11);
    PMCopy3D one = copy3d(0, 16, 256, sx * 16, sz * 16, 0, 16, 16, VY);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &one, 1, vol) == 1);
    read_texture(d, vol, rb, VX, VZ, VY, 1);
    submit_and_wait(d, seq);
    long nonzero = 0;
    for (int y = 0; y < VY; y++)
        for (int z = 0; z < VZ; z++)
            for (int x = 0; x < VX; x++) {
                uint8_t v = rp[((size_t)y * VZ + z) * VX + x];
                nonzero += v != 0;
                int inColumn = x >= sx * 16 && x < sx * 16 + 16 && z >= sz * 16 && z < sz * 16 + 16;
                if (!inColumn) { assert(v == 0); continue; }
                int wx = cx * 16 + (x - sx * 16), wz = cz * 16 + (z - sz * 16);
                assert((wx & 255) == x && (wz & 255) == z);
                int val = (wx * 7 + wz * 13 + (y + minY) * 3) % 200;
                if (val < 0) val += 200;
                assert(v == (uint8_t)(1 + val));
            }
    assert(nonzero == 16 * 16 * VY);
    printf("  %s negative chunk (-3, -5): %ld texels at slot (13, 11), all others untouched\n", mode_name(d), nonzero);

    // One copy of the whole volume (25 MB).
    for (size_t i = 0; i < VOL_BYTES; i++) sp[i] = (uint8_t)((uint32_t)i * 2654435761u >> 24);
    PMCopy3D all = copy3d(0, VX, VX * VZ, 0, 0, 0, VX, VZ, VY);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &all, 1, vol) == 1);
    read_texture(d, vol, rb, VX, VZ, VY, 1);
    submit_and_wait(d, seq);
    assert(memcmp(sp, rp, VOL_BYTES) == 0);

    // Two ordered calls over the same region: the second wins. Section boxes (16^3) at an origin.
    memset(sp, 0x11, 4096);
    memset(sp + 4096, 0x22, 4096);
    PMCopy3D sec1 = copy3d(0, 16, 256, 48, 32, 160, 16, 16, 16);
    PMCopy3D sec2 = copy3d(4096, 16, 256, 48, 32, 160, 16, 16, 16);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &sec1, 1, vol) == 1);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &sec2, 1, vol) == 1);
    read_texture(d, vol, rb, VX, VZ, VY, 1);
    submit_and_wait(d, seq);
    for (int y = 160; y < 176; y++) for (int z = 32; z < 48; z++) for (int x = 48; x < 64; x++) assert(rp[((size_t)y * VZ + z) * VX + x] == 0x22);
    printf("  %s one 25 MB copy and ordered overlapping calls\n", mode_name(d));

    // 2D heightmap R16Uint.
    void *hrb = pm_buffer_create(d, 512 * 512 * 2);
    uint16_t *hs = pm_buffer_contents(stage);
    for (int i = 0; i < 256; i++) hs[i] = (uint16_t)(1000 + i * 37);
    PMCopy3D hc = copy3d(0, 32, 512, 5 * 16, 29 * 16, 0, 16, 16, 1);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &hc, 1, hgt) == 1);
    read_texture(d, hgt, hrb, 512, 512, 1, 2);
    submit_and_wait(d, seq);
    const uint16_t *hp = pm_buffer_contents(hrb);
    for (int z = 0; z < 16; z++) for (int x = 0; x < 16; x++) assert(hp[(29 * 16 + z) * 512 + 5 * 16 + x] == (uint16_t)(1000 + (z * 16 + x) * 37));

    // Refusals: nothing may be encoded, so the volume must not change.
    PMCopy3D beyondX = copy3d(0, 16, 256, 250, 0, 0, 16, 16, 1);
    PMCopy3D beyondZ = copy3d(0, 16, 256, 0, 0, 380, 16, 16, 8);
    PMCopy3D narrow = copy3d(0, 8, 128, 0, 0, 0, 16, 16, 1);
    PMCopy3D fine = copy3d(0, 16, 256, 0, 0, 0, 16, 16, 16);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &beyondX, 1, vol) == 0);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &beyondZ, 1, vol) == 0);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &narrow, 1, vol) == 0);
    PMCopy3D mixed[2] = { fine, beyondX };
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, mixed, 2, vol) == 0); // one bad copy refuses the whole batch
    // A Java -1 (staging overflow) sign-extends to 2^64 - 1 and must not wrap into range; nor may near-wrap offsets or a source range that ends exactly past the buffer.
    PMCopy3D neg = copy3d((uint64_t)-1, 16, 256, 0, 0, 0, 16, 16, 16);
    PMCopy3D nearWrap = copy3d((uint64_t)-4096, 16, 256, 0, 0, 0, 16, 16, 16);
    PMCopy3D pastEnd = copy3d(VOL_BYTES - 4095, 16, 256, 0, 0, 0, 16, 16, 16);
    PMCopy3D lastOk = copy3d(VOL_BYTES - 4096, 16, 256, 240, 240, 368, 16, 16, 16);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &neg, 1, vol) == 0);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &nearWrap, 1, vol) == 0);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &pastEnd, 1, vol) == 0);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &lastOk, 1, vol) == 1);
    PMCopy3D hugeImage = copy3d(0, 16, 0xFFFFFFFFu, 0, 0, 0, 16, 16, 16);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &hugeImage, 1, vol) == 0);
    PMCopy3D odd = copy3d(1, 32, 512, 0, 0, 0, 16, 16, 1);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &odd, 1, hgt) == 0);  // odd source offset for R16
    void *tiny = pm_buffer_create(d, 1000);
    assert(pm_copy_buffer_to_texture3d_batch(d, tiny, &fine, 1, vol) == 0);  // source too small
    MTLTextureDescriptor *pd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO];
    id<MTLTexture> plain = [DEV_MTL(d) newTextureWithDescriptor:pd];
    PMCopy3D flat = copy3d(0, 64, 1024, 0, 0, 0, 16, 16, 1);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &flat, 1, (__bridge void *)plain) == 0); // unsupported pixel format
    read_texture(d, vol, rb, VX, VZ, VY, 1);
    submit_and_wait(d, seq);
    for (int y = 160; y < 176; y++) for (int z = 32; z < 48; z++) for (int x = 48; x < 64; x++) assert(rp[((size_t)y * VZ + z) * VX + x] == 0x22);
    assert(rp[0] == (uint8_t)(0u * 2654435761u >> 24));
    assert(rp[1] == (uint8_t)(1u * 2654435761u >> 24));
    printf("  %s refused batches encode nothing\n", mode_name(d));
    free(cols);
    pm_release(vol); pm_release(crs); pm_release(hgt); pm_release(zero); pm_release(stage); pm_release(rb); pm_release(hrb); pm_release(tiny);
}

// ---- 2 and 3. coarse grid and the march ---------------------------------------------------------------------------------------

static uint8_t *g_vox;    // [y][z][x] by texel
static uint8_t *g_coarse; // [y][z][x] by coarse texel
static int g_win[3] = { -176, 0, -48 };   // window min block x, (volume min y), window min block z
static uint32_t g_filled[8];
static uint8_t g_boxes[PM_VOX_BOX_BYTES];

static inline size_t tex_index(int lx, int ly, int lz) {
    int tx = (g_win[0] + lx) & 255, tz = (g_win[2] + lz) & 255;
    return ((size_t)ly * VZ + tz) * VX + tx;
}

static void set_box(int id, int slot, int x0, int y0, int z0, int x1, int y1, int z1) {
    uint8_t *b = &g_boxes[(id * 3 + slot) * 6];
    b[0] = x0; b[1] = y0; b[2] = z0; b[3] = x1; b[4] = y1; b[5] = z1;
}

static void build_table(void) {
    memset(g_boxes, 0, sizeof(g_boxes));
    set_box(1, 0, 0, 0, 0, 16, 16, 16);
    set_box(2, 0, 0, 0, 0, 16, 16, 16);
    for (int e = 1; e <= 8; e++) set_box(2 + e, 0, 0, 0, 0, 16, 2 * e, 16);
    set_box(11, 0, 0, 8, 0, 16, 16, 16);
    set_box(12, 0, 0, 0, 0, 16, 8, 16); set_box(12, 1, 0, 8, 0, 16, 16, 8);                        // a stair
    set_box(34, 0, 0, 8, 0, 16, 16, 16); set_box(34, 1, 0, 0, 0, 8, 8, 16); set_box(34, 2, 8, 0, 8, 16, 8, 16);
    set_box(42, 0, 6, 0, 6, 10, 16, 10); set_box(42, 1, 10, 0, 7, 16, 16, 9);                       // a post with an arm
    set_box(58, 0, 0, 0, 0, 4, 16, 16);
    set_box(62, 0, 4, 0, 4, 12, 8, 12);
}

static int filled_at(int lx, int lz) {
    uint32_t ix = ((uint32_t)(g_win[0] >> 4) + (uint32_t)(lx >> 4)) & 15u;
    uint32_t iz = ((uint32_t)(g_win[2] >> 4) + (uint32_t)(lz >> 4)) & 15u;
    uint32_t bit = iz * 16u + ix;
    return (g_filled[bit >> 5] >> (bit & 31)) & 1;
}

typedef struct { int hit, unknown; double t; double n[3]; int id; } RefHit;

static int ref_box(int id, const double ro[3], const double inv[3], const double dd[3], double tLo, const double nIn[3], double *tHit, double n[3]) {
    int found = 0;
    double best = 1e30;
    for (int i = 0; i < 3; i++) {
        const uint8_t *b = &g_boxes[(id * 3 + i) * 6];
        double mn[3] = { b[0] / 16.0, b[1] / 16.0, b[2] / 16.0 }, mx[3] = { b[3] / 16.0, b[4] / 16.0, b[5] / 16.0 };
        if (mx[0] <= mn[0] || mx[1] <= mn[1] || mx[2] <= mn[2]) continue;
        double lo[3], hi[3];
        for (int a = 0; a < 3; a++) {
            double t0 = (mn[a] - ro[a]) * inv[a], t1 = (mx[a] - ro[a]) * inv[a];
            lo[a] = fmin(t0, t1); hi[a] = fmax(t0, t1);
        }
        double tn = fmax(fmax(lo[0], lo[1]), lo[2]), tf = fmin(fmin(hi[0], hi[1]), hi[2]);
        if (tn <= tf && tf >= tLo) {
            double th = fmax(tn, tLo);
            if (th < best) {
                best = th;
                double nn[3] = { nIn[0], nIn[1], nIn[2] };
                if (tn > tLo) {
                    int ax = (lo[0] >= lo[1] && lo[0] >= lo[2]) ? 0 : (lo[1] >= lo[2] ? 1 : 2);
                    nn[0] = nn[1] = nn[2] = 0;
                    nn[ax] = dd[ax] > 0 ? -1.0 : (dd[ax] < 0 ? 1.0 : 0.0);
                }
                memcpy(n, nn, sizeof(nn));
                found = 1;
            }
        }
    }
    *tHit = best;
    return found;
}

static RefHit ref_trace(const double o[3], const double d[3], double tMax) {
    RefHit r = { 0, 0, tMax, { 0, 1, 0 }, 0 };
    double dd[3], inv[3];
    for (int a = 0; a < 3; a++) { dd[a] = fabs(d[a]) < 1e-8 ? 1e-8 : d[a]; inv[a] = 1.0 / dd[a]; }
    const double hi[3] = { 256.0, 384.0, 256.0 };
    double tIn = 0.0, tOut = tMax;
    for (int a = 0; a < 3; a++) {
        double ta = (0.0 - o[a]) * inv[a], tb = (hi[a] - o[a]) * inv[a];
        tIn = fmax(tIn, fmin(ta, tb));
        tOut = fmin(tOut, fmax(ta, tb));
    }
    if (tIn >= tOut) return r;
    double t = tIn;
    int v[3], stp[3];
    double tn[3], td[3];
    const int lim[3] = { 255, 383, 255 };
    for (int a = 0; a < 3; a++) {
        double p = o[a] + dd[a] * t;
        v[a] = (int)floor(p);
        if (v[a] < 0) v[a] = 0;
        if (v[a] > lim[a]) v[a] = lim[a];
        stp[a] = dd[a] > 0 ? 1 : -1;
        tn[a] = ((v[a] + (dd[a] > 0 ? 1 : 0)) - o[a]) * inv[a];
        td[a] = fabs(inv[a]);
    }
    double nrm[3] = { 0, 1, 0 };
    int lastCol = -1;
    for (int i = 0; i < 2000; i++) {
        int col = ((g_win[0] + v[0]) >> 4) * 1000 + ((g_win[2] + v[2]) >> 4);
        if (col != lastCol) {
            lastCol = col;
            if (!filled_at(v[0], v[2])) { r.hit = 1; r.unknown = 1; r.t = t; memcpy(r.n, nrm, sizeof(nrm)); return r; }
        }
        int id = g_vox[tex_index(v[0], v[1], v[2])];
        if (id) {
            if (id <= 2) { r.hit = 1; r.t = t; memcpy(r.n, nrm, sizeof(nrm)); r.id = id; return r; }
            double ro[3] = { o[0] - v[0], o[1] - v[1], o[2] - v[2] }, th, nh[3];
            if (ref_box(id, ro, inv, dd, t, nrm, &th, nh)) { r.hit = 1; r.t = th; memcpy(r.n, nh, sizeof(nh)); r.id = id; return r; }
        }
        int ax = (tn[0] <= tn[1] && tn[0] <= tn[2]) ? 0 : (tn[1] <= tn[2] ? 1 : 2);
        if (tn[ax] >= tOut) break;
        t = tn[ax];
        v[ax] += stp[ax];
        tn[ax] += td[ax];
        nrm[0] = nrm[1] = nrm[2] = 0;
        nrm[ax] = -(double)stp[ax];
        if (v[ax] < 0 || v[ax] > lim[ax]) break;
    }
    return r;
}

// The shipped march, run as a compute kernel over a list of rays.
static NSString *trace_source(void) {
    return [SHADERS_VOXEL_SHADER stringByAppendingString:@
        "kernel void pm_test_trace(constant VoxP &p [[buffer(0)]], device const float4 *ro [[buffer(1)]], device const float4 *rd [[buffer(2)]],\n"
         "                         device float4 *res [[buffer(3)]], texture3d<uint, access::read> vol [[texture(0)]],\n"
         "                         texture3d<uint, access::read> coarse [[texture(1)]], uint gid [[thread_position_in_grid]]) {\n"
         "  VoxHit h = vox_trace(p, vol, coarse, ro[gid].xyz, rd[gid].xyz, ro[gid].w);\n"
         "  res[2 * gid] = float4(h.hit ? (h.unknown ? 2.0 : 1.0) : 0.0, h.t, float(h.id), h.tEnd);\n"
         "  res[2 * gid + 1] = float4(h.n, 0.0);\n"
         "}\n"];
}

static void build_random_volume(void) {
    g_vox = calloc(VOL_BYTES, 1);
    g_coarse = calloc(32 * 32 * 48, 1);
    static const int ids[] = { 1, 1, 1, 2, 3, 5, 7, 10, 11, 12, 34, 42, 58, 62 };
    // Sparse: 8x8x8 cells switched on with probability 0.12, voxels inside solid with probability 0.3 (so most space is empty and the coarse grid skips it).
    for (int cy = 0; cy < 48; cy++)
        for (int cz = 0; cz < 32; cz++)
            for (int cx = 0; cx < 32; cx++) {
                if (rndf() > 0.12) continue;
                for (int y = 0; y < 8; y++) for (int z = 0; z < 8; z++) for (int x = 0; x < 8; x++) {
                    if (rndf() > 0.3) continue;
                    g_vox[tex_index(cx * 8 + x, cy * 8 + y, cz * 8 + z)] = (uint8_t)ids[rnd() % (sizeof(ids) / sizeof(ids[0]))];
                }
            }
    // Coarse grid by the same rule as VoxelMath.coarseOfSection: a cell is 1 when any of its 512 voxels is nonzero.
    for (int cy = 0; cy < 48; cy++)
        for (int cz = 0; cz < 32; cz++)
            for (int cx = 0; cx < 32; cx++) {
                int any = 0;
                for (int y = 0; y < 8 && !any; y++) for (int z = 0; z < 8 && !any; z++) for (int x = 0; x < 8 && !any; x++)
                    any = g_vox[tex_index(cx * 8 + x, cy * 8 + y, cz * 8 + z)] != 0;
                int tx = ((g_win[0] >> 3) + cx) & 31, tz = ((g_win[2] >> 3) + cz) & 31;
                g_coarse[((size_t)cy * 32 + tz) * 32 + tx] = (uint8_t)any;
            }
    // The coarse grid may never say empty over a solid voxel.
    long solid = 0;
    for (int y = 0; y < VY; y++) for (int z = 0; z < VZ; z++) for (int x = 0; x < VX; x++) {
        if (!g_vox[tex_index(x, y, z)]) continue;
        solid++;
        int tx = ((g_win[0] >> 3) + (x >> 3)) & 31, tz = ((g_win[2] >> 3) + (z >> 3)) & 31;
        assert(g_coarse[((size_t)(y >> 3) * 32 + tz) * 32 + tx] != 0);
    }
    printf("  coarse grid: %ld solid voxels, none under an empty coarse cell\n", solid);
}

static void test_march(PMDevice *d, uint64_t *seq) {
    void *vol = pm_texture3d_create(d, 0, VX, VZ, VY);
    void *crs = pm_texture3d_create(d, 0, 32, 32, 48);
    void *stage = pm_buffer_create(d, VOL_BYTES);
    memcpy(pm_buffer_contents(stage), g_vox, VOL_BYTES);
    PMCopy3D all = copy3d(0, VX, VX * VZ, 0, 0, 0, VX, VZ, VY);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &all, 1, vol) == 1);
    submit_and_wait(d, seq);
    memcpy(pm_buffer_contents(stage), g_coarse, 32 * 32 * 48);
    PMCopy3D call = copy3d(0, 32, 32 * 32, 0, 0, 0, 32, 32, 48);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &call, 1, crs) == 1);
    submit_and_wait(d, seq);

    enum { N = 20000 };
    id<MTLBuffer> ro = [DEV_MTL(d) newBufferWithLength:N * 16 options:MTLResourceStorageModeShared];
    id<MTLBuffer> rd = [DEV_MTL(d) newBufferWithLength:N * 16 options:MTLResourceStorageModeShared];
    id<MTLBuffer> res = [DEV_MTL(d) newBufferWithLength:N * 32 options:MTLResourceStorageModeShared];
    float *o = ro.contents, *dir = rd.contents;
    for (int i = 0; i < N; i++) {
        // Origins inside the volume for most rays, above and beside it for some (the march must find the entry).
        double p[3] = { rndf() * 256.0, rndf() * 384.0, rndf() * 256.0 };
        if (i % 7 == 0) { p[1] = 384.0 + rndf() * 40.0; }
        if (i % 11 == 0) { p[0] = -30.0 + rndf() * 20.0; }
        double v[3], l;
        do { v[0] = rndf() * 2 - 1; v[1] = rndf() * 2 - 1; v[2] = rndf() * 2 - 1; l = sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]); } while (l < 0.1 || l > 1.0);
        if (i % 7 == 0 && v[1] > 0) v[1] = -v[1];
        if (i % 11 == 0 && v[0] < 0) v[0] = -v[0];
        l = sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
        // The inputs of both tracers are the same floats.
        for (int a = 0; a < 3; a++) { o[i * 4 + a] = (float)p[a]; dir[i * 4 + a] = (float)(v[a] / l); }
        o[i * 4 + 3] = 300.0f;
        dir[i * 4 + 3] = 0.0f;
    }
    PMVoxDebugParams *params = calloc(1, sizeof(PMVoxDebugParams));
    params->winMin[0] = g_win[0]; params->winMin[1] = g_win[1]; params->winMin[2] = g_win[2];
    // Three of the 256 columns are unknown (never filled), around the middle of the window.
    memset(g_filled, 0xFF, sizeof(g_filled));
    const int unknownLx[3] = { 100, 130, 20 }, unknownLz[3] = { 120, 120, 200 };
    for (int u = 0; u < 3; u++) {
        uint32_t ix = ((uint32_t)(g_win[0] >> 4) + (uint32_t)(unknownLx[u] >> 4)) & 15u, iz = ((uint32_t)(g_win[2] >> 4) + (uint32_t)(unknownLz[u] >> 4)) & 15u;
        uint32_t bit = iz * 16 + ix;
        g_filled[bit >> 5] &= ~(1u << (bit & 31));
    }
    memcpy(params->filled, g_filled, sizeof(g_filled));
    memcpy(params->boxes, g_boxes, sizeof(g_boxes));

    NSError *err = nil;
    id<MTLLibrary> lib = pm_new_library(d, trace_source(), shaders_safe_options(), &err);
    if (!lib) NSLog(@"trace kernel: %@", err);
    assert(lib);
    id<MTLComputePipelineState> cps = [DEV_MTL(d) newComputePipelineStateWithFunction:[lib newFunctionWithName:@"pm_test_trace"] error:&err];
    assert(cps);
    id<MTLCommandQueue> q = [DEV_MTL(d) newCommandQueue];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setComputePipelineState:cps];
    [ce setBytes:params length:sizeof(PMVoxDebugParams) atIndex:0];
    [ce setBuffer:ro offset:0 atIndex:1];
    [ce setBuffer:rd offset:0 atIndex:2];
    [ce setBuffer:res offset:0 atIndex:3];
    [ce setTexture:PM_OBJ(id<MTLTexture>, vol) atIndex:0];
    [ce setTexture:PM_OBJ(id<MTLTexture>, crs) atIndex:1];
    [ce dispatchThreads:MTLSizeMake(N, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [ce endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    assert(cb.status == MTLCommandBufferStatusCompleted);

    const float *out = res.contents;
    int hits = 0, unknowns = 0, boxHits = 0, mismatches = 0;
    for (int i = 0; i < N; i++) {
        double oo[3] = { o[i * 4], o[i * 4 + 1], o[i * 4 + 2] }, dv[3] = { dir[i * 4], dir[i * 4 + 1], dir[i * 4 + 2] };
        RefHit r = ref_trace(oo, dv, 300.0);
        int gotHit = out[8 * i] > 0.5f, gotUnknown = out[8 * i] > 1.5f;
        int ok = gotHit == r.hit && gotUnknown == r.unknown;
        if (ok && r.hit) {
            ok = fabs(out[8 * i + 1] - r.t) < 1e-3 + 2e-6 * r.t;
            if (ok && !r.unknown) ok = (int)out[8 * i + 2] == r.id;
            if (ok) for (int a = 0; a < 3; a++) ok = ok && fabs((double)out[8 * i + 4 + a] - r.n[a]) < 1e-3;
        }
        hits += r.hit && !r.unknown;
        unknowns += r.unknown;
        boxHits += r.hit && !r.unknown && r.id > 2;
        if (!ok) {
            mismatches++;
            if (mismatches <= 8) printf("    ray %d: got hit=%d unk=%d t=%f id=%d | ref hit=%d unk=%d t=%f id=%d\n", i, gotHit, gotUnknown, out[8 * i + 1], (int)out[8 * i + 2], r.hit, r.unknown, r.t, r.id);
        }
    }
    printf("  %s march: %d rays, %d solid hits (%d on boxes), %d unknown-column hits, %d mismatches against the double precision reference\n", mode_name(d), N,
           hits, boxHits, unknowns, mismatches);
    assert(hits > 2000 && boxHits > 500 && unknowns > 100);
    assert(mismatches <= 6); // float versus double ties at voxel corners
    free(params);
    pm_release(vol); pm_release(crs); pm_release(stage);
}

// ---- 4. the debug pass ---------------------------------------------------------------------------------------------------------

enum { W = 64, H = 48 };

static float half_to_float(uint16_t bits) {
    _Float16 h;
    memcpy(&h, &bits, sizeof(h));
    return (float)h;
}

static void make_params(PMVoxDebugParams *p, int mode, int unknownWall) {
    memset(p, 0, sizeof(*p));
    // A Vulkan style reverse-Z projection (the vanilla matrix after the backend's y flip is exactly this convention: view y up lands in the top rows):
    // fov 90 degrees, aspect W / H, near 0.1, infinite far. Column-major: P * v = (a * x, -f * y, n, -z).
    double f = 1.0, a = (double)H / W, n = 0.1;
    // Inverse of P: x_view = clip.x / (a_x) ... built analytically for this matrix.
    // clip = (ax * x, ay * y, n, -z) with ax = f * a, ay = -f. A point (ndcx, ndcy, ndcz, 1) unprojects to w = -z = n / ndcz.
    float inv[16] = { 0 };
    // x = clip.x / ax with clip.x = ndcx * w; y = clip.y / ay; z = -w; w = n / ndcz  =>  inverse maps (ndcx, ndcy, ndcz, 1) to (x, y, z, 1/w) scaled.
    // As a matrix on (ndcx, ndcy, ndcz, 1): out.x = ndcx / ax, out.y = ndcy / ay, out.z = -1 ... divide by out.w = ndcz / n gives x = ndcx n / (ax ndcz) ...
    inv[0] = (float)(1.0 / (f * a));      // column 0: ndcx -> out.x
    inv[5] = (float)(1.0 / -f);           // column 1: ndcy -> out.y
    inv[11] = (float)(1.0 / n);           // column 2 row 3: ndcz -> out.w
    inv[14] = -1.0f;                      // column 3 row 2: 1 -> out.z = -1
    // out = (ndcx / ax, ndcy / ay, -1, ndcz / n): divided by out.w gives view = (ndcx n / (ax ndcz), ndcy n / (ay ndcz), -n / ndcz).
    memcpy(p->invProj, inv, sizeof(inv));
    // Identity view rotation and no bob: the effective view-projection is the projection (rot is reserved and stays zero).
    // Camera at world (0.5, 64.5, 0.5); window min (-128, 0, -128) so the camera is at window-local (128.5, 64.5, 128.5).
    p->camFrac[0] = 0.5f; p->camFrac[1] = 0.5f; p->camFrac[2] = 0.5f;
    p->camBlock[0] = 0; p->camBlock[1] = 64; p->camBlock[2] = 0;
    p->winMin[0] = -128; p->winMin[1] = 0; p->winMin[2] = -128;
    p->dims[0] = W; p->dims[1] = H; p->dims[2] = (uint32_t)mode; p->dims[3] = 256;
    memset(p->filled, 0xFF, sizeof(p->filled));
    if (unknownWall) {
        // The columns the wall stands in: chunk x -1..0 at chunk z -1 (z block -6 is in chunk -1).
        for (int cx = -1; cx <= 0; cx++) {
            uint32_t bit = (uint32_t)(((-1) & 15) * 16 + (cx & 15));
            p->filled[bit >> 5] &= ~(1u << (bit & 31));
        }
    }
    memcpy(p->boxes, g_boxes, sizeof(g_boxes));
}

typedef struct { void *color; void *depth; void *rb; int sixteen; } PassTarget;

static void read_pixel(const PassTarget *t, int x, int y, float rgb[3]) {
    const uint8_t *base = pm_buffer_contents(t->rb);
    if (t->sixteen) {
        const uint16_t *px = (const uint16_t *)(base + ((size_t)y * W + x) * 8);
        for (int c = 0; c < 3; c++) rgb[c] = half_to_float(px[c]);
    } else {
        const uint8_t *px = base + ((size_t)y * W + x) * 4;
        for (int c = 0; c < 3; c++) rgb[c] = px[c] / 255.0f;
    }
}

static int near3(const float got[3], float r, float g, float b, float tol) {
    return fabsf(got[0] - r) <= tol && fabsf(got[1] - g) <= tol && fabsf(got[2] - b) <= tol;
}

static void run_pass(PMDevice *d, uint64_t *seq, void *vol, void *crs, int sixteen) {
    MTLPixelFormat format = sixteen ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA8Unorm;
    size_t pixel = sixteen ? 8 : 4;
    MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:W height:H mipmapped:NO];
    cd.storageMode = MTLStorageModePrivate;
    cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:W height:H mipmapped:NO];
    dd.storageMode = MTLStorageModePrivate;
    dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    PassTarget t = { pm_retain([DEV_MTL(d) newTextureWithDescriptor:cd]), pm_retain([DEV_MTL(d) newTextureWithDescriptor:dd]), pm_buffer_create(d, W * H * pixel), sixteen };
    PMVoxDebugParams *params = calloc(1, sizeof(PMVoxDebugParams));

    // The world: a wall of full cubes at world z = -6 (x -10..9, y 60..64), seen from (0.5, 64.5, 0.5) looking toward -z. View depth to the wall face (z = -5)
    // is 5.5 blocks everywhere on it. The depth buffer for the diff mode is filled per case below.
    memset(g_vox, 0, VOL_BYTES);
    g_win[0] = -128; g_win[1] = 0; g_win[2] = -128;
    for (int wx = -10; wx < 10; wx++) for (int y = 60; y < 65; y++) g_vox[tex_index(wx + 128, y, -6 + 128)] = 1;
    void *stage = pm_buffer_create(d, VOL_BYTES);
    memcpy(pm_buffer_contents(stage), g_vox, VOL_BYTES);
    PMCopy3D all = copy3d(0, VX, VX * VZ, 0, 0, 0, VX, VZ, VY);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &all, 1, vol) == 1);
    memset(g_coarse, 0, 32 * 32 * 48);
    for (int wx = -10; wx < 10; wx++) for (int y = 60; y < 65; y++) {
        int lx = wx + 128, lz = -6 + 128;
        g_coarse[((size_t)(y >> 3) * 32 + (((g_win[2] >> 3) + (lz >> 3)) & 31)) * 32 + (((g_win[0] >> 3) + (lx >> 3)) & 31)] = 1;
    }
    memcpy(pm_buffer_contents(stage), g_coarse, 32 * 32 * 48);
    PMCopy3D call = copy3d(0, 32, 32 * 32, 0, 0, 0, 32, 32, 48);
    assert(pm_copy_buffer_to_texture3d_batch(d, stage, &call, 1, crs) == 1);
    submit_and_wait(d, seq);

    void *depthState = pm_depth_state_create(d, 1, 5, 1);
    NSError *err = nil;
    NSString *scene = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct V { float4 pos [[position]]; };\n"
        "struct SO { float4 color [[color(0)]]; float depth [[depth(any)]]; };\n"
        "struct Z { float wall; float other; float region; };\n"
        "vertex V scene_vs(uint vid [[vertex_id]]) { float2 p = float2((vid << 1) & 2, vid & 2); V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o; }\n"
        "fragment SO scene_fs(V in [[stage_in]], constant Z &z [[buffer(0)]]) {\n"
        "  SO o; o.color = float4(0.5, 0.5, 0.5, 1.0);\n"
        // Depth: the pixel of the wall center region gets z.wall; the top rows (sky, nothing) get 0; the bottom rows (floor, nothing in the volume) get z.other.
        "  uint y = uint(in.pos.y);\n"
        "  o.depth = y < 6u ? 0.0 : (y >= 40u ? z.other : z.wall);\n"
        "  return o;\n"
        "}\n";
    id<MTLLibrary> lib = pm_new_library(d, scene, shaders_safe_options(), &err);
    assert(lib);
    MTLRenderPipelineDescriptor *pdsc = [MTLRenderPipelineDescriptor new];
    pdsc.vertexFunction = [lib newFunctionWithName:@"scene_vs"];
    pdsc.fragmentFunction = [lib newFunctionWithName:@"scene_fs"];
    pdsc.colorAttachments[0].pixelFormat = format;
    pdsc.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    id<MTLRenderPipelineState> scenePipe = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:pdsc error:&err];
    assert(scenePipe);

    // Reverse-Z depth value of a view depth: z_ndc = near / view depth.
    const float wallDepth = 0.1f / 5.5f;
    struct { int mode, unknown; float wall, other; const char *what; } cases[] = {
        { 1, 0, wallDepth, 0.1f / 10.0f, "voxels" },
        { 1, 1, wallDepth, 0.1f / 10.0f, "voxels, wall columns unknown" },
        { 2, 0, wallDepth, 0.1f / 10.0f, "diff, depth agrees" },
        { 2, 0, 0.1f / 8.5f, 0.1f / 10.0f, "diff, volume nearer than the depth" },
        { 2, 0, 0.1f / 3.0f, 0.1f / 10.0f, "diff, volume farther than the depth" },
    };
    for (size_t k = 0; k < sizeof(cases) / sizeof(cases[0]); k++) {
        void *colors[1] = { t.color };
        int clearLoad[1] = { 1 };
        float clear[4] = { 0, 0, 0, 0 };
        assert(pm_pass_begin(d, 1, colors, clearLoad, clear, t.depth, 1, 0.0, W, H, 0, 0, W, H, "scene") == 1);
        pm_pass_set_pipeline(d, (__bridge void *)scenePipe, depthState, 0, 0, 0.0f, 0.0f);
        pm_pass_set_viewport(d, 0, 0, W, H);
        float z[3] = { cases[k].wall, cases[k].other, 0.0f };
        pm_pass_set_bytes(d, z, (int)sizeof(z), 0);
        pm_pass_draw(d, 0, 3, 1, 0, 0);
        pm_pass_end(d);
        make_params(params, cases[k].mode, cases[k].unknown);
        assert(pm_shaders_voxel_debug(d, t.color, t.depth, vol, crs, params, (int)sizeof(PMVoxDebugParams)) == 1);
        assert(!pm_device_failed(d));
        pm_copy_texture_to_buffer(d, t.color, 0, 0, 0, 0, W, H, t.rb, 0, W * pixel);
        submit_and_wait(d, seq);
        float c[3];
        // Wall pixel: image center (32, 24) looks at the wall; sky pixel (32, 2); floor pixel (32, 44).
        read_pixel(&t, 32, 24, c);
        if (cases[k].mode == 1 && !cases[k].unknown) {
            // Face normal (0, 0, 1): ndl = 0.35 + 0.65 * 0.45 / |sun| ; class 1 gray 0.72.
            float ndl = 0.35f + 0.65f * (0.45f / sqrtf(0.4f * 0.4f + 0.8f * 0.8f + 0.45f * 0.45f));
            assert(near3(c, 0.72f * ndl, 0.72f * ndl, 0.72f * ndl, 0.012f));
            read_pixel(&t, 32, 2, c);   // above the wall (sky): the sky color for a ray going up
            assert(c[2] > c[0] && c[2] > 0.8f);
            read_pixel(&t, 32, 44, c);  // below: the floor is not in the volume: sky gradient of a downward ray (saturate(dir.y) = 0)
            assert(near3(c, 0.62f, 0.74f, 0.92f, 0.012f));
        } else if (cases[k].mode == 1) {
            assert(c[0] > 0.1f && fabsf(c[0] - c[2]) < 0.012f && c[1] < 0.012f); // magenta: unknown column
        } else if (cases[k].what[6] == 'd' && strstr(cases[k].what, "agrees")) {
            assert(near3(c, 0.5f * 0.65f, 0.5f * 0.65f + 0.35f, 0.5f * 0.65f, 0.012f));            // green tint
            read_pixel(&t, 32, 2, c);   // sky depth 0 and no hit above the wall: untouched
            assert(near3(c, 0.5f, 0.5f, 0.5f, 0.012f));
            read_pixel(&t, 32, 44, c);  // geometry (depth) where the volume is empty: yellow
            assert(near3(c, 0.5f * 0.3f + 0.7f, 0.5f * 0.3f + 0.7f, 0.5f * 0.3f, 0.012f));
        } else if (strstr(cases[k].what, "nearer")) {
            assert(near3(c, 0.5f * 0.3f + 0.7f, 0.5f * 0.3f, 0.5f * 0.3f, 0.012f));                 // red: voxel hit at 5.5, depth says 8.5
        } else {
            assert(near3(c, 0.5f * 0.3f, 0.5f * 0.3f + 0.7f * 0.2f, 0.5f * 0.3f + 0.7f, 0.012f));   // blue: voxel hit at 5.5, depth says 3
        }
    }
    printf("  %s %s: voxel and diff views (wall, sky, floor, unknown columns)\n", mode_name(d), sixteen ? "RGBA16F" : "RGBA8");
    // Refusals: a 3D texture of the wrong size and a wrong parameter size encode nothing.
    assert(pm_shaders_voxel_debug(d, t.color, t.depth, vol, crs, params, 12) == 0);
    assert(pm_shaders_voxel_debug(d, t.color, t.depth, crs, crs, params, (int)sizeof(PMVoxDebugParams)) == 0);
    free(params);
    pm_release(t.color); pm_release(t.depth); pm_release(t.rb); pm_release(stage); pm_release(depthState);
}

static void test_pass(PMDevice *d, uint64_t *seq) {
    void *vol = pm_texture3d_create(d, 0, VX, VZ, VY);
    void *crs = pm_texture3d_create(d, 0, 32, 32, 48);
    run_pass(d, seq, vol, crs, 0);
    run_pass(d, seq, vol, crs, 1);
    assert(d->shVoxPipeline[0] && d->shVoxPipeline[1] && d->shVoxLibrary);
    pm_release(vol); pm_release(crs);
}

int main(void) {
    @autoreleasepool {
        build_table();
        rng_state = 987654321u;
        build_random_volume();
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
            test_upload(d, &seq);
            test_march(d, &seq);
            // test_pass rebuilds g_vox as a wall scene, so it runs last.
            test_pass(d, &seq);
            printf("PASS shaders voxel (%s)\n", d->m4 ? "Metal 4" : "Metal 3");
            pm_device_destroy(d);
            rng_state = 987654321u;
            g_win[0] = -176; g_win[1] = 0; g_win[2] = -48;
            free(g_vox); free(g_coarse);
            build_random_volume();
        }
    }
    return 0;
}
