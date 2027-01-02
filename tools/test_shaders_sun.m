// Offscreen regression for the Shaders phase 4 sun pass (voxel sun shadows, contact shadows, filter, relight) on the real entry points (the file includes
// puremetal.m), Metal 3 and Metal 4, run it with the debug layer. A synthetic voxel scene (floor, wall, overhang, stairs, slab, fence, leaves, a far hill that
// only the heightmap knows) is seen from a camera whose depth buffer comes from a double precision CPU ray cast of the very same voxels, so the CPU reference
// and the GPU see one world. Checks:
//   1. shadow visibility (the shadow debug view, after the filter) against a CPU reference trace at pixels away from shadow edges;
//   2. no acne: a flat floor at grazing sun elevations (2, 3, 6, 15 degrees) stays lit everywhere;
//   3. no peter-panning: floor pixels at the foot of the wall on the shadow side are dark, on the sun side lit;
//   4. unknown (unloaded) columns cast nothing; the same wall cast with the column known does;
//   5. the heightmap: a hill beyond the volume shades the pixels it should and only those;
//   6. stability under sub-pixel projection jitter: the shadow edge keeps its world position;
//   7. relight: sky light 0 gets no change (sealed box, cave), open sky gets sun; block light stays warm under shadow, a shadow without block light is cool;
//      leaves are dappled (neither all lit nor all dark); the normals debug view reads (0, 1, 0) on the floor;
//   8. nothing non-finite is ever written, also from garbage depth, a zero sized frame and absurd parameters;
//   9. Off and Low: pm_shaders_sun_pass is never called there (Java), the native entry refuses mismatched sizes and wrong textures and encodes nothing;
//  10. GPU time of the whole sun pass at 2560 x 1440 on a random terrain (printed). The terrain is realistic by default: ground at volume y 128, shapes, trees,
//      grass drawn as crossed cutout quads and cutout leaves in the depth buffer (silhouettes), light data in 40 x 40 pixel patches; PM_SUN_PRESET=medium, high or ultra
//      sets the game's settings and AO, PM_SUN_BIG=1 the 2940 x 1846 render size, PM_SUN_CAVE=1 sky light 0..4, PM_SUN_FAR=1 every receiver beyond the volume. PM_SUN_DUMP / PM_SUN_REF write and compare the
//      final color, visibility and AO views of one frame (tools/test_shaders_speed_compare.sh: a base revision against the working tree).
//  11. far terraces: a stair-stepped hillside under a low sun keeps its shading while the camera flies away and the voxel window leaves it (heightmap walk), with
//      the frame to frame change printed (PM_SUN_TERRACE_ONLY=1 runs only this, PM_SUN_TERRACE_VERBOSE=1 prints every step).
//  12. relight face flicker: the terraces with thin stalks under a still camera with the MetalFX Halton jitter and under sub-pixel camera motion, Medium and High: the
//      same block face keeps its luminance from frame to frame (PM_SUN_JFLICKER_ONLY=1 runs only this).
//  13. PM_SUN_GLASS_ONLY=1 checks a red skylight and a blue pane on Ultra and identical clear/window frames on High.
// clang -fobjc-arc -O2 -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/test_shaders_sun.m -o /tmp/pm-shaders-sun
// MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog /tmp/pm-shaders-sun
#include "../src/main/native/puremetal.m"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>
#include "metal_texture.h"
#include "voxel_reference.h"

#define VX 256
#define VZ 256
#define VY 384
#define VOL_BYTES ((size_t)VX * VZ * VY)

static int g_checks = 0;
static int g_failed; // PM_KEEP_GOING=1: report every failed check instead of stopping at the first; the exit code still says it
#define CHECK(cond, ...) do { g_checks++; if (!(cond)) { printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); g_failed++; if (!getenv("PM_KEEP_GOING")) exit(1); } } while (0)

static void submit_and_wait(PMDevice *d, uint64_t *seq) {
    pm_submit(d, ++(*seq));
    assert(pm_wait(d, *seq, 20000000000LL) && !pm_device_failed(d));
}
static PMCopy3D copy3d(uint64_t off, uint32_t bpr, uint32_t bpi, uint32_t x, uint32_t y, uint32_t z, uint32_t w, uint32_t h, uint32_t dd) {
    PMCopy3D c = { off, bpr, bpi, x, y, z, w, h, dd, 0 };
    return c;
}
static const char *mode_name(PMDevice *d) { return d->m4 ? "Metal 4" : "Metal 3"; }

// ---- the scene ---------------------------------------------------------------------------------------------------------------------

static uint8_t *g_vox;      // [y][z][x] by texel
static uint8_t *g_coarse;
static uint16_t *g_height;  // 512 x 512 heightmap texels (height relative to the volume's first layer, 0 = unknown)
static int g_win[3] = { -128, 0, -128 };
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
    set_box(12, 0, 0, 0, 0, 16, 8, 16); set_box(12, 1, 0, 8, 0, 16, 16, 8);
    set_box(42, 0, 6, 0, 6, 10, 16, 10);
}
// World block coordinates (x, y, z) -> the volume.
static void put(int wx, int wy, int wz, int id) { g_vox[tex_index(wx - g_win[0], wy - g_win[1], wz - g_win[2])] = (uint8_t)id; }
static int get(int wx, int wy, int wz) {
    int lx = wx - g_win[0], lz = wz - g_win[2];
    if (lx < 0 || lx >= 256 || lz < 0 || lz >= 256 || wy < 0 || wy >= VY) return 0;
    return g_vox[tex_index(lx, wy - g_win[1], lz)];
}
static void finish_scene(void) {
    const char *mode = getenv("PUREMETAL_SHADOW_TOPS");
    bool tops = !(mode && strcmp(mode, "0") == 0);
    memset(g_coarse, 0, 32 * 32 * 48);
    for (int y = 0; y < VY; y++) for (int lz = 0; lz < 256; lz++) for (int lx = 0; lx < 256; lx++) {
        unsigned id = g_vox[tex_index(lx, y, lz)];
        if (!id) continue;
        int tx = ((g_win[0] >> 3) + (lx >> 3)) & 31, tz = ((g_win[2] >> 3) + (lz >> 3)) & 31;
        uint8_t *cell = g_coarse + ((size_t)(y >> 3) * 32 + tz) * 32 + tx;
        if (!tops) { *cell = 1; continue; }
        // Ascending Y, same two bounds as VoxelMath. Include panes in the stationary walk.
        unsigned packed = *cell ? *cell - 1u : 0u;
        unsigned height = (y & 7) + 1u;
        if (id == 2 || (id >= 64 && id < 95) || id >= 240) packed = (packed & 15u) | (height << 4);
        if (id != 2 && (id < 64 || id >= 95)) packed = (packed & 240u) | height;
        *cell = (uint8_t)(packed + 1u);
    }
    memset(g_filled, 0xFF, sizeof(g_filled));
}
static void set_column_known(int chunkX, int chunkZ, int known) {
    int ix = (chunkX - (g_win[0] >> 4)) & 15, iz = (chunkZ - (g_win[2] >> 4)) & 15;
    (void)ix; (void)iz;
    uint32_t bit = (uint32_t)((chunkZ & 15) * 16 + (chunkX & 15));
    if (known) g_filled[bit >> 5] |= 1u << (bit & 31); else g_filled[bit >> 5] &= ~(1u << (bit & 31));
}
static void fill_heightmap(void) {
    // Heightmap window minimum = volume window minimum - 128 (see ShaderPasses.prepareSun): x, z in [-256, 256). Inside the volume the height is read from the
    // voxels, outside from the "far" terrain: flat 64, plus the hill below.
    for (int tz = 0; tz < 512; tz++) for (int tx = 0; tx < 512; tx++) g_height[tz * 512 + tx] = 0;
    for (int wz = g_win[2] - 128; wz < g_win[2] - 128 + 512; wz++) for (int wx = g_win[0] - 128; wx < g_win[0] - 128 + 512; wx++) {
        int h = 64;
        int inVolume = wx >= g_win[0] && wx < g_win[0] + 256 && wz >= g_win[2] && wz < g_win[2] + 256;
        if (inVolume) {
            h = 0;
            for (int y = VY - 1; y >= 0; y--) if (get(wx, y, wz) != 0) { h = y + 1; break; }
        } else if (wx >= g_win[0] + 288 && wx < g_win[0] + 328 && wz >= g_win[2] + 88 && wz < g_win[2] + 168) {
            h = 90; // the far hill (only the heightmap knows it)
        }
        // Stored like VoxelFeed: first free layer + 1, so 0 stays the unknown sentinel and an empty column reads 1.
        g_height[(wz & 511) * 512 + (wx & 511)] = (uint16_t)(h + 1);
    }
}
static void build_flat_floor(void) {
    memset(g_vox, 0, VOL_BYTES);
    for (int wz = g_win[2] + 8; wz < g_win[2] + 248; wz++) for (int wx = g_win[0] + 8; wx < g_win[0] + 248; wx++) for (int y = 56; y <= 63; y++) put(wx, y, wz, 1);
}
static void build_stage(void) {
    build_flat_floor();
    for (int z = -6; z <= 6; z++) for (int y = 64; y <= 67; y++) { put(8, y, z, 1); put(9, y, z, 1); }          // wall x 8..10, 4 high
    for (int x = -14; x <= -8; x++) for (int z = -12; z <= -6; z++) put(x, 66, z, 1);                         // overhang roof (floating, 2 above the floor)
    for (int x = -4; x <= -1; x++) put(x, 64, 6, 12);                                                         // stairs
    put(2, 64, 10, 6);                                                                                         // bottom slab
    put(6, 64, -12, 42); put(6, 65, -12, 42);                                                                  // a fence post, 2 high
    for (int x = -20; x <= -18; x++) for (int z = 8; z <= 10; z++) for (int y = 67; y <= 68; y++) put(x, y, z, 2); // leaves cluster
    finish_scene();
    fill_heightmap();
}

// ---- CPU reference: ray cast through the voxels (double precision DDA, shapes by their box table) ------------------------------------

typedef struct { int hit, unknown; double t; double n[3]; int id; } RefHit;
// Benchmark realism (test_perf only): grass cells (id 26) are drawn as two crossed cutout quads and leaf faces have transparent texels, so the depth buffer has the
// silhouettes of a real frame (the voxel volume, and so every shadow trace, is unchanged).
static int g_plantQuads = 0, g_flatCover = 0;
static uint32_t ref_hash3(int a, int b, int c) { uint32_t h = (uint32_t)a * 73856093u ^ (uint32_t)b * 19349663u ^ (uint32_t)c * 83492791u; h ^= h >> 13; h *= 0x5bd1e995u; return h ^ (h >> 15); }
static const uint32_t *g_leafCutMask = NULL; // when set (tools/test_shaders_flicker.m): leaf cutouts follow this 16 x 16 mask (slot layout of SunP.masks) on the entry face
static double g_leafPixRad = 0.0; // when set (tools/test_shaders_flicker.m game-like case): pixel angle in radians, cutouts use the mipmapped alpha
static double leaf_mip_alpha(int ix, int iy, int l) {
    int s = 1 << l, x0 = ix & ~(s - 1), y0 = iy & ~(s - 1), n = 0;
    for (int y = y0; y < y0 + s; y++) for (int x = x0; x < x0 + s; x++) n += (g_leafCutMask[y >> 1] >> (((y & 1) << 4) + x)) & 1u;
    return (double)n / (s * s);
}
static int ref_leaf_opaque(const double o[3], const double dd[3], double t, const int v[3]) {
    double q[3] = { o[0] + dd[0] * t - v[0], o[1] + dd[1] * t - v[1], o[2] + dd[2] * t - v[2] };
    if (g_leafCutMask) {
        // the entry face is the coordinate closest to a block boundary; u, v as sun_leaf_cov addresses the texture
        double e[3]; for (int a = 0; a < 3; a++) e[a] = fmin(fabs(q[a]), fabs(1.0 - q[a]));
        int ax = (e[0] <= e[1] && e[0] <= e[2]) ? 0 : (e[1] <= e[2] ? 1 : 2);
        double g[3]; for (int a = 0; a < 3; a++) g[a] = fmin(fmax(q[a], 0.0), 0.9999);
        double u = g[0], vv = g[2];
        if (ax == 0) { u = g[2]; vv = fmin(1.0 - g[1], 0.9999); } else if (ax == 2) { u = g[0]; vv = fmin(1.0 - g[1], 0.9999); }
        int ix = (int)(u * 16.0), iy = (int)(vv * 16.0);
        if (g_leafPixRad > 0.0) {
            // the game's mipmapped cutout: alpha from the 2^L texel box average, linear between levels (nearest within a level), opaque at alpha >= 0.5
            double lod = log2(fmax(t * g_leafPixRad * 16.0 / fmax(fabs(dd[ax]), 0.05), 1e-6));
            if (lod > 0.0) {
                lod = fmin(lod, 4.0);
                int l0 = (int)lod; double fr = lod - l0;
                double a0 = leaf_mip_alpha(ix, iy, l0), a1 = l0 < 4 ? leaf_mip_alpha(ix, iy, l0 + 1) : a0;
                return a0 + (a1 - a0) * fr >= 0.5;
            }
        }
        return (g_leafCutMask[iy >> 1] >> (((iy & 1) << 4) + ix)) & 1u;
    }
    int a = (int)fmin(fmax(q[0] * 16.0, 0.0), 15.0), b = (int)fmin(fmax(q[1] * 16.0, 0.0), 15.0), c = (int)fmin(fmax(q[2] * 16.0, 0.0), 15.0);
    return (ref_hash3(v[0] * 16 + a, v[1] * 16 + b, v[2] * 16 + c) & 255u) < 180u;
}
static int ref_plant(const double ro[3], const double dd[3], double tLo, double tHi, const int v[3], double *tHit, double n[3]) {
    double best = 1e30;
    for (int k = 0; k < 2; k++) {
        // plane x - z = 0 (k 0) or x + z = 1 (k 1)
        double den = k == 0 ? dd[0] - dd[2] : dd[0] + dd[2];
        if (fabs(den) < 1e-9) continue;
        double tt = k == 0 ? -(ro[0] - ro[2]) / den : (1.0 - ro[0] - ro[2]) / den;
        if (tt < tLo || tt > tHi || tt >= best) continue;
        double x = ro[0] + dd[0] * tt, y = ro[1] + dd[1] * tt;
        if (x < 0.0 || x > 1.0 || y < 0.0 || y > 0.85) continue;
        int cu = (int)(x * 16.0), cv = (int)(y * 16.0);
        uint32_t hb = ref_hash3(v[0] * 2 + k, v[2], cu);
        int bladeTop = 6 + (int)(hb % 8u); // blades of different heights
        if (cv > bladeTop || (hb >> 8) % 3u == 0u) continue;
        best = tt;
        double s = 1.0 / sqrt(2.0);
        n[0] = s; n[1] = 0.0; n[2] = k == 0 ? -s : s;
        if (n[0] * dd[0] + n[2] * dd[2] > 0.0) { n[0] = -n[0]; n[2] = -n[2]; }
    }
    *tHit = best;
    return best < 1e29;
}
// The free space of g_vox per 4 x 4 x 4 cell: 0 the cell holds a block, else the size (4, 8 or 32) of the largest aligned empty cube around it. The frame's rays
// jump over those cubes (only set while make_frame casts them).
static const uint8_t *g_refCells;
static inline size_t ref_cell(int x, int y, int z) { return ((size_t)(y >> 2) * 64 + (size_t)(z >> 2)) * 64 + (size_t)(x >> 2); }
static uint8_t *build_ref_cells(void) {
    uint8_t *cells = malloc(64 * 64 * 96);
    const uint8_t *vox = g_vox;
    // One slab of 32 layers per job: no cube crosses it.
    dispatch_apply(12, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t slab) {
        int y0 = (int)slab * 32;
        uint8_t full8[4][32][32], full32[8][8];
        memset(cells + ref_cell(0, y0, 0), 4, 64 * 64 * 8);
        memset(full8, 0, sizeof(full8)); memset(full32, 0, sizeof(full32));
        for (int y = y0; y < y0 + 32; y++) for (int z = 0; z < 256; z++) for (int x = 0; x < 256; x += 4) {
            uint32_t row;
            memcpy(&row, vox + tex_index(x, y, z), 4); // the window origin is a multiple of 4: the run never wraps
            if (row) { cells[ref_cell(x, y, z)] = 0; full8[(y - y0) >> 3][z >> 3][x >> 3] = 1; full32[z >> 5][x >> 5] = 1; }
        }
        for (int y = y0; y < y0 + 32; y += 4) for (int z = 0; z < 256; z += 4) for (int x = 0; x < 256; x += 4) {
            if (!full32[z >> 5][x >> 5]) cells[ref_cell(x, y, z)] = 32;
            else if (!full8[(y - y0) >> 3][z >> 3][x >> 3]) cells[ref_cell(x, y, z)] = 8;
        }
    });
    return cells;
}
// o in the voxel frame (window minimum at the origin).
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
    for (int i = 0; i < 4000; i++) {
        int size = g_refCells ? g_refCells[ref_cell(v[0], v[1], v[2])] : 0;
        if (size) {
            // An empty cube: go to its far side in one step. The crossed axis enters the next cube; the others stay inside this one.
            double te[3];
            int lo[3];
            for (int a = 0; a < 3; a++) { lo[a] = v[a] & ~(size - 1); te[a] = ((lo[a] + (stp[a] > 0 ? size : 0)) - o[a]) * inv[a]; }
            int ax = (te[0] <= te[1] && te[0] <= te[2]) ? 0 : (te[1] <= te[2] ? 1 : 2);
            if (te[ax] >= tOut) break;
            t = te[ax];
            for (int a = 0; a < 3; a++) {
                if (a == ax) v[a] = stp[a] > 0 ? lo[a] + size : lo[a] - 1;
                else {
                    int q = (int)floor(o[a] + dd[a] * t);
                    v[a] = q < lo[a] ? lo[a] : (q > lo[a] + size - 1 ? lo[a] + size - 1 : q);
                }
                tn[a] = ((v[a] + (stp[a] > 0 ? 1 : 0)) - o[a]) * inv[a];
            }
            nrm[0] = nrm[1] = nrm[2] = 0;
            nrm[ax] = -(double)stp[ax];
            if (v[ax] < 0 || v[ax] > lim[ax]) break;
            continue;
        }
        int id = g_vox[tex_index(v[0], v[1], v[2])];
        if (id == 27 && g_flatCover && dd[1] < 0) {
            // Leaf litter sits 0.25 model units above the floor, with gaps.
            double th = (v[1] + 1.0/64 - o[1]) / dd[1];
            int x = (int)floor((o[0] + th*dd[0])*16), z = (int)floor((o[2] + th*dd[2])*16);
            if (th >= t && th < fmin(tn[0], tn[2]) && ((x + 3*z) & 3) == 0) {
                r.hit = 1; r.t = th; r.n[1] = 1; r.id = id; return r;
            }
        } else if (id == 26 && g_plantQuads) { // the benchmark's grass: two crossed cutout quads per cell, as the game draws them (the shadow trace sees the cell as empty)
            double ro[3] = { o[0] - v[0], o[1] - v[1], o[2] - v[2] }, th, nh[3];
            if (ref_plant(ro, dd, t, fmin(fmin(tn[0], tn[1]), tn[2]), v, &th, nh)) { r.hit = 1; r.t = th; memcpy(r.n, nh, sizeof(nh)); r.id = id; return r; }
        } else if (id == 2 && g_plantQuads && !ref_leaf_opaque(o, dd, t, v)) {
            // cutout leaves: the ray goes on through a transparent texel of the entry face
        } else if (id) {
            if (id <= 2) { r.hit = 1; r.t = t; memcpy(r.n, nrm, sizeof(nrm)); r.id = id; return r; }
            double ro[3] = { o[0] - v[0], o[1] - v[1], o[2] - v[2] }, th, nh[3];
            if (ref_box(g_boxes, id, ro, inv, dd, t, nrm, &th, nh)) { r.hit = 1; r.t = th; memcpy(r.n, nh, sizeof(nh)); r.id = id; return r; }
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
// Is the world point q (voxel frame) inside some box of its voxel (leaves excluded: they are tested apart).
static int point_solid(const double q[3]) {
    int v[3] = { (int)floor(q[0]), (int)floor(q[1]), (int)floor(q[2]) };
    if (v[0] < 0 || v[0] > 255 || v[1] < 0 || v[1] > 383 || v[2] < 0 || v[2] > 255) return 0;
    int id = g_vox[tex_index(v[0], v[1], v[2])];
    if (!id) return 0;
    if (id <= 2) return 1;
    double f[3] = { q[0] - v[0], q[1] - v[1], q[2] - v[2] };
    for (int i = 0; i < 3; i++) {
        const uint8_t *b = &g_boxes[(id * 3 + i) * 6];
        if (b[3] <= b[0]) continue;
        if (f[0] >= b[0] / 16.0 && f[0] <= b[3] / 16.0 && f[1] >= b[1] / 16.0 && f[1] <= b[4] / 16.0 && f[2] >= b[2] / 16.0 && f[2] <= b[5] / 16.0) return 1;
    }
    return 0;
}
// The reference shadow of a receiver: start like the shader (normal bias 0.015 + 0.0006 w, light bias 0.005 + 0.0003 w), march in steps of 0.004 through
// the volume (start voxel of full cubes skipped like the shader) and then the heightmap. Returns 1 when blocked. Scenes with leaves are not used here.
static int ref_shadow(const double P[3], const double N[3], const double L[3], double w) {
    double o[3];
    for (int a = 0; a < 3; a++) o[a] = P[a] + N[a] * (0.015 + 0.0006 * w) + L[a] * (0.005 + 0.0003 * w);
    int v0[3] = { (int)floor(o[0]), (int)floor(o[1]), (int)floor(o[2]) };
    for (double t = 0.0; t < 400.0; t += 0.004) {
        double q[3] = { o[0] + L[0] * t, o[1] + L[1] * t, o[2] + L[2] * t };
        if (q[1] > 384.0) return 0;
        int inVol = q[0] >= 0 && q[0] < 256 && q[2] >= 0 && q[2] < 256;
        if (inVol) {
            int v[3] = { (int)floor(q[0]), (int)floor(q[1]), (int)floor(q[2]) };
            int id = (v[1] >= 0 && v[1] < 384) ? g_vox[tex_index(v[0], v[1], v[2])] : 0;
            if (id && id <= 2 && v[0] == v0[0] && v[1] == v0[1] && v[2] == v0[2]) continue; // the start voxel of a full cube is skipped (acne guard)
            if (filled_at(g_win, g_filled, v[0], v[2]) && point_solid(q)) return 1;
        } else if (t > 2.5 + 0.02 * w) {
            int wx = (int)floor(q[0] + g_win[0]), wz = (int)floor(q[2] + g_win[2]);
            int ix = wx - (g_win[0] - 128), iz = wz - (g_win[2] - 128);
            if (ix < 0 || ix >= 512 || iz < 0 || iz >= 512) return 0;
            double h = (double)g_height[(wz & 511) * 512 + (wx & 511)] - 1.0;
            if (h >= 0 && q[1] < h - 0.35) return 1;
        }
    }
    return 0;
}

// ---- camera and frames ----------------------------------------------------------------------------------------------------------------

typedef struct { double pos[3]; double yawDeg, pitchDeg, fovyDeg; } Cam;
typedef struct {
    int W, H;
    float *depth;            // reverse-Z (view depth w -> near / w), 0 for the sky
    double *hit;             // voxel frame hit position, 3 per pixel
    double *nrm;             // axis normal of the hit, 3 per pixel
    double *view;            // view depth w per pixel
    uint8_t *material;       // CPU ray hit, independent of GPU surface classification
    uint8_t *sky, *blk;      // per pixel light data (sky 255 = none)
    float vp[16], inv[16];
    float jit[2];            // clip-space jitter of vp (2 j / size), sent to the sun pass like TemporalUpscaler.levelJitterClip (0 without jitter)
    Cam cam;
} Frame;

static void mat_mul(const double *a, const double *b, double *o) { // column-major 4x4
    double t[16];
    for (int c = 0; c < 4; c++) for (int r = 0; r < 4; r++) {
        double s = 0; for (int k = 0; k < 4; k++) s += a[k * 4 + r] * b[c * 4 + k];
        t[c * 4 + r] = s;
    }
    memcpy(o, t, sizeof(t));
}
static int mat_inv(const double *m, double *out) {
    double a[4][8];
    for (int r = 0; r < 4; r++) for (int c = 0; c < 4; c++) { a[r][c] = m[c * 4 + r]; a[r][4 + c] = r == c; }
    for (int i = 0; i < 4; i++) {
        int piv = i;
        for (int r = i + 1; r < 4; r++) if (fabs(a[r][i]) > fabs(a[piv][i])) piv = r;
        if (fabs(a[piv][i]) < 1e-300) return 0;
        for (int c = 0; c < 8; c++) { double t = a[i][c]; a[i][c] = a[piv][c]; a[piv][c] = t; }
        double d = a[i][i];
        for (int c = 0; c < 8; c++) a[i][c] /= d;
        for (int r = 0; r < 4; r++) if (r != i) { double f = a[r][i]; for (int c = 0; c < 8; c++) a[r][c] -= f * a[i][c]; }
    }
    for (int r = 0; r < 4; r++) for (int c = 0; c < 4; c++) out[c * 4 + r] = a[r][4 + c];
    return 1;
}
static void build_camera_matrices(Frame *f, double jx, double jy, double vpD[16], double invD[16]) {
    Cam *c = &f->cam;
    double yaw = c->yawDeg * M_PI / 180.0, pit = c->pitchDeg * M_PI / 180.0;
    double fwd[3] = { cos(pit) * sin(yaw), sin(pit), -cos(pit) * cos(yaw) };
    double up[3] = { 0, 1, 0 };
    double right[3] = { fwd[1] * up[2] - fwd[2] * up[1], fwd[2] * up[0] - fwd[0] * up[2], fwd[0] * up[1] - fwd[1] * up[0] };
    double rl = sqrt(right[0] * right[0] + right[1] * right[1] + right[2] * right[2]);
    for (int i = 0; i < 3; i++) right[i] /= rl;
    double u[3] = { right[1] * fwd[2] - right[2] * fwd[1], right[2] * fwd[0] - right[0] * fwd[2], right[0] * fwd[1] - right[1] * fwd[0] };
    // The view rotation (rows right, up, -fwd), column-major.
    double R[16] = { right[0], u[0], -fwd[0], 0, right[1], u[1], -fwd[1], 0, right[2], u[2], -fwd[2], 0, 0, 0, 0, 1 };
    double fl = 1.0 / tan(c->fovyDeg * M_PI / 360.0), n = 0.05;
    double P[16] = { 0 };
    P[0] = fl * (double)f->H / f->W;
    P[5] = -fl;
    P[14] = n;
    P[11] = -1.0;
    // Sub-pixel jitter in pixels: shifts the ndc position by 2 j / size.
    P[8] = -2.0 * jx / f->W;
    P[9] = -2.0 * jy / f->H;
    mat_mul(P, R, vpD);
    assert(mat_inv(vpD, invD));
}
static void make_frame(Frame *f, int W, int H, const Cam *cam, double jx, double jy) {
    memset(f, 0, sizeof(*f));
    f->W = W; f->H = H; f->cam = *cam;
    f->jit[0] = (float)(2.0 * jx / W); f->jit[1] = (float)(2.0 * jy / H);
    f->depth = calloc((size_t)W * H, 4);
    f->hit = calloc((size_t)W * H * 3, 8);
    f->nrm = calloc((size_t)W * H * 3, 8);
    f->view = calloc((size_t)W * H, 8);
    f->material = calloc((size_t)W * H, 1);
    f->sky = malloc((size_t)W * H);
    f->blk = calloc((size_t)W * H, 1);
    memset(f->sky, 15, (size_t)W * H);
    double vpD[16], invD[16];
    build_camera_matrices(f, jx, jy, vpD, invD);
    for (int i = 0; i < 16; i++) { f->vp[i] = (float)vpD[i]; f->inv[i] = (float)invD[i]; }
    double o[3] = { cam->pos[0] - g_win[0], cam->pos[1] - g_win[1], cam->pos[2] - g_win[2] };
    // Rows in parallel (the CPU ray cast only reads the scene).
    const double *invP = invD, *vpP = vpD, *oP = o;
    assert((g_win[0] & 3) == 0 && (g_win[2] & 3) == 0);
    uint8_t *cells = build_ref_cells();
    g_refCells = getenv("PM_SUN_REF_PLAIN") ? NULL : cells;
    dispatch_apply((size_t)H, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t yy) {
    int y = (int)yy;
    for (int x = 0; x < W; x++) {
        double ndcx = (x + 0.5) / W * 2.0 - 1.0, ndcy = (y + 0.5) / H * 2.0 - 1.0;
        double a[4], b[4], ha[4] = { ndcx, ndcy, 1.0, 1.0 }, hb[4] = { ndcx, ndcy, 0.5, 1.0 };
        for (int r = 0; r < 4; r++) {
            a[r] = invP[0 * 4 + r] * ha[0] + invP[1 * 4 + r] * ha[1] + invP[2 * 4 + r] * ha[2] + invP[3 * 4 + r] * ha[3];
            b[r] = invP[0 * 4 + r] * hb[0] + invP[1 * 4 + r] * hb[1] + invP[2 * 4 + r] * hb[2] + invP[3 * 4 + r] * hb[3];
        }
        double pa[3] = { a[0] / a[3], a[1] / a[3], a[2] / a[3] }, pb[3] = { b[0] / b[3], b[1] / b[3], b[2] / b[3] };
        double dir[3] = { pb[0] - pa[0], pb[1] - pa[1], pb[2] - pa[2] };
        double dl = sqrt(dir[0] * dir[0] + dir[1] * dir[1] + dir[2] * dir[2]);
        for (int k = 0; k < 3; k++) dir[k] /= dl;
        double org[3] = { oP[0] + pa[0], oP[1] + pa[1], oP[2] + pa[2] };
        RefHit r = ref_trace(org, dir, 1000.0);
        size_t i = (size_t)y * W + x;
        f->material[i] = r.id;
        if (!r.hit) { f->sky[i] = 0; continue; }
        double hp[3] = { org[0] + dir[0] * r.t, org[1] + dir[1] * r.t, org[2] + dir[2] * r.t };
        double cr[4] = { hp[0] - oP[0], hp[1] - oP[1], hp[2] - oP[2], 1.0 };
        double clip[4];
        for (int rr = 0; rr < 4; rr++) clip[rr] = vpP[0 * 4 + rr] * cr[0] + vpP[1 * 4 + rr] * cr[1] + vpP[2 * 4 + rr] * cr[2] + vpP[3 * 4 + rr] * cr[3];
        f->depth[i] = (float)(clip[2] / clip[3]);
        f->view[i] = clip[3];
        for (int k = 0; k < 3; k++) { f->hit[i * 3 + k] = hp[k]; f->nrm[i * 3 + k] = r.n[k]; }
    }
    });
    g_refCells = NULL;
    free(cells);
}
static void free_frame(Frame *f) { free(f->depth); free(f->hit); free(f->material); free(f->nrm); free(f->view); free(f->sky); free(f->blk); }

// ---- GPU side -------------------------------------------------------------------------------------------------------------------------

typedef struct {
    float light[3], color[3], dayness, floorV;   // direction to the light (unit), direct color, dayness, shadow floor
    float brightness;
    int flags, debug;
    int sixteen;
    float fogEnd;
    float penumbraScale;
    int taps, passes, top, div, htop;
    float rain, rainSeconds;
    void *blockGrid;
    int blockStrength, opaqueLeaves;
    float tangent;
} SunCfg;
static SunCfg default_cfg(void) {
    SunCfg c; memset(&c, 0, sizeof(c));
    double e = 40.0 * M_PI / 180.0, az = 30.0 * M_PI / 180.0;
    c.light[0] = (float)(cos(e) * sin(az)); c.light[1] = (float)sin(e); c.light[2] = (float)(cos(e) * cos(az));
    c.color[0] = 1.00f * 0.80f; c.color[1] = 0.86f * 0.80f; c.color[2] = 0.62f * 0.80f;
    c.taps = 16; c.passes = 1; c.top = 0; c.tangent = 0.033f; c.div = 2;
    c.dayness = 1.0f; c.floorV = 0.0f; c.brightness = 0.5f;
    c.flags = 7; c.debug = 0; c.sixteen = 1; c.fogEnd = 1.0e6f;
    return c;
}
static void set_light_elevation(SunCfg *c, double elevDeg, double azDeg) {
    double e = elevDeg * M_PI / 180.0, az = azDeg * M_PI / 180.0;
    c->light[0] = (float)(cos(e) * sin(az)); c->light[1] = (float)sin(e); c->light[2] = (float)(cos(e) * cos(az));
}

typedef struct { void *vol, *crs, *hgt, *stage; } Scene;
static uint8_t *paneBits;
static Scene upload_scene(PMDevice *d, uint64_t *seq) {
    Scene s;
    s.vol = pm_texture3d_create(d, 0, VX, VZ, VY + 48);
    s.crs = pm_texture3d_create(d, 0, 32, 32, 48);
    s.hgt = pm_texture3d_create(d, 1, 512, 512, 0);
    s.stage = pm_buffer_create(d, VOL_BYTES);
    assert(s.vol && s.crs && s.hgt && s.stage);
    memcpy(pm_buffer_contents(s.stage), g_vox, VOL_BYTES);
    PMCopy3D all = copy3d(0, VX, VX * VZ, 0, 0, 0, VX, VZ, VY);
    assert(pm_copy_buffer_to_texture3d_batch(d, s.stage, &all, 1, s.vol) == 1);
    submit_and_wait(d, seq);
    if (paneBits) {
        memcpy(pm_buffer_contents(s.stage), paneBits, VOL_BYTES / 8);
        PMCopy3D arms = copy3d(0, VX, VX * VZ, 0, 0, VY, VX, VZ, VY / 8);
        assert(pm_copy_buffer_to_texture3d_batch(d, s.stage, &arms, 1, s.vol) == 1);
        submit_and_wait(d, seq);
    }
    memcpy(pm_buffer_contents(s.stage), g_coarse, 32 * 32 * 48);
    PMCopy3D call = copy3d(0, 32, 32 * 32, 0, 0, 0, 32, 32, 48);
    assert(pm_copy_buffer_to_texture3d_batch(d, s.stage, &call, 1, s.crs) == 1);
    submit_and_wait(d, seq);
    memcpy(pm_buffer_contents(s.stage), g_height, 512 * 512 * 2);
    PMCopy3D hc = copy3d(0, 1024, 512 * 1024, 0, 0, 0, 512, 512, 1);
    assert(pm_copy_buffer_to_texture3d_batch(d, s.stage, &hc, 1, s.hgt) == 1);
    submit_and_wait(d, seq);
    return s;
}
static void free_scene(Scene *s) { pm_release(s->vol); pm_release(s->crs); pm_release(s->hgt); pm_release(s->stage); }

// The block light dominance and old light luma table (the CPU side of SunPass): the vanilla lightmap function on a daytime lightmap.
static float lm_bright_c(float l) { return l / (4.0f - 3.0f * l); }
static void build_lut(float brightness, uint32_t *lut) {
    const float amb[3] = { 0.06f, 0.06f, 0.08f }, skyc[3] = { 0.78f, 0.88f, 1.0f }, tint[3] = { 1.0f, 0.72f, 0.42f };
    for (int sky = 0; sky < 16; sky++) {
        for (int blk = 0; blk < 16; blk++) {
            float sl = sky / 15.0f, bl = blk / 15.0f, pre[3], bk[3];
            float pm = (2.0f * bl - 1.0f) * (2.0f * bl - 1.0f);
            for (int k = 0; k < 3; k++) {
                bk[k] = (tint[k] + (1.0f - tint[k]) * 0.9f * pm) * lm_bright_c(bl);
                pre[k] = amb[k] + skyc[k] * lm_bright_c(sl) + bk[k];
            }
            float m = fmaxf(pre[0], fmaxf(pre[1], pre[2]));
            if (m > 1.0f) m = 1.0f;
            float mi = 1.0f - m, ms = 1.0f - mi * mi * mi * mi;
            float g = m > 1e-5f ? ms / m : 1.0f;
            float lumPre = 0.299f * pre[0] + 0.587f * pre[1] + 0.114f * pre[2];
            float lumBlk = 0.299f * bk[0] + 0.587f * bk[1] + 0.114f * bk[2];
            float lumOld = lumPre * (1.0f + (g - 1.0f) * brightness);
            float wB = lumPre > 1e-3f ? lumBlk / lumPre : 0.0f;
            if (wB > 1.0f) wB = 1.0f;
            int wi = (int)(wB * 255.0f + 0.5f), li = (int)(fminf(lumOld, 2.55f) * 100.0f + 0.5f);
            lut[sky * 16 + blk] = (uint32_t)wi | ((uint32_t)li << 8);
        }
    }
}
// Leaf masks: slot 0 a generic pattern (about 2/3 solid, texel scale), slot 1 a half solid checker for the dapple test.
static void build_masks(uint32_t *m) {
    memset(m, 0, 256 * 4);
    for (int row = 0; row < 16; row++) {
        for (int col = 0; col < 16; col++) {
            uint32_t h = (uint32_t)(row * 73856093u) ^ (uint32_t)(col * 19349663u);
            h ^= h >> 13; h *= 0x5bd1e995u; h ^= h >> 15;
            if ((h & 7u) < 5u) m[row >> 1] |= 1u << (((row & 1) << 4) + col);
            if (((row >> 1) + (col >> 1)) & 1) m[8 + (row >> 1)] |= 1u << (((row & 1) << 4) + col);
        }
    }
}

// Phase 5 AO mode written into res[3] (0 off, 1 Medium, 2 High). The sun checks here run with AO off; tools/test_shaders_ao.m sets it (PM_SUN_AO in test_perf).
static int g_aoMode = 0;
static void fill_params(const Frame *f, const SunCfg *c, PMVoxDebugParams *vp, PMSunParams *sp) {
    memset(vp, 0, sizeof(*vp));
    memset(sp, 0, sizeof(*sp));
    sp->jit[2] = c->rain; sp->jit[3] = c->rainSeconds;
    memcpy(vp->invProj, f->inv, sizeof(f->inv));
    if (!getenv("PM_SUN_NOJIT")) { sp->jit[0] = f->jit[0]; sp->jit[1] = f->jit[1]; } // PM_SUN_NOJIT: the pass is not told (the old behavior)
    double cfl = floor(f->cam.pos[0]), cfy = floor(f->cam.pos[1]), cfz = floor(f->cam.pos[2]);
    vp->camFrac[0] = (float)(f->cam.pos[0] - cfl); vp->camFrac[1] = (float)(f->cam.pos[1] - cfy); vp->camFrac[2] = (float)(f->cam.pos[2] - cfz);
    vp->camBlock[0] = (int)cfl; vp->camBlock[1] = (int)cfy; vp->camBlock[2] = (int)cfz;
    vp->winMin[0] = g_win[0]; vp->winMin[1] = g_win[1]; vp->winMin[2] = g_win[2];
    vp->dims[0] = f->W; vp->dims[1] = f->H; vp->dims[3] = 256;
    memcpy(vp->filled, g_filled, sizeof(g_filled));
    memcpy(vp->boxes, g_boxes, sizeof(g_boxes));
    memcpy(sp->viewProj, f->vp, sizeof(f->vp));
    memcpy(sp->invViewProj, f->inv, sizeof(f->inv));
    for (int i = 0; i < 3; i++) { sp->light[i] = c->light[i]; sp->lightColor[i] = c->color[i]; }
    sp->light[3] = c->dayness; sp->lightColor[3] = c->floorV;
    // The look constants of SunModel (noon) and the shape of the relight.
    sp->amb[0] = 0.80f * 0.42f; sp->amb[1] = 0.96f * 0.42f; sp->amb[2] = 1.22f * 0.42f; sp->amb[3] = 0.16f * c->dayness;
    sp->shape[0] = 0.85f; sp->shape[1] = 0.60f; sp->shape[2] = 0.15f; sp->shape[3] = 0.5f;
    sp->pen[0] = c->tangent;
    sp->pen[1] = (0.5f * f->H * sqrtf(f->vp[1] * f->vp[1] + f->vp[5] * f->vp[5] + f->vp[9] * f->vp[9])) / (float)c->div;
    sp->pen[2] = 24.0f / (float)c->div;
    sp->res[0] = (float)c->div;
    sp->res[1] = getenv("PM_SUN_MIP") ? 1.0f : 0.0f;
    sp->res[2] = (float)c->htop;
    sp->res[3] = (float)g_aoMode;
    sp->pen[3] = (float)c->taps;
    sp->fog[0] = c->fogEnd * 0.5f; sp->fog[1] = c->fogEnd; sp->fog[2] = c->fogEnd * 0.5f; sp->fog[3] = c->fogEnd;
    sp->cfg[0] = (float)c->flags; sp->cfg[1] = 1.0f; sp->cfg[2] = (float)c->passes; sp->cfg[3] = (float)c->debug;
    sp->fogColor[0] = sp->fogColor[1] = sp->fogColor[2] = 0.5f; sp->fogColor[3] = 0.4f;
    build_lut(c->brightness, sp->lut);
    build_masks(sp->masks);
    if (c->opaqueLeaves) memset(sp->masks, 0xff, sizeof(sp->masks));
    sp->hMin[0] = g_win[0] - 128; sp->hMin[1] = 1; sp->hMin[2] = g_win[2] - 128; sp->hMin[3] = c->top > 0 ? c->top : 384;
    sp->dims[0] = f->W; sp->dims[1] = f->H; sp->dims[2] = (f->W + c->div - 1) / c->div; sp->dims[3] = (f->H + c->div - 1) / c->div;
}

typedef struct { float *rgba; int W, H; } Out;
// Renders the frame's depth and light into a world target, runs the light pass and the sun pass, returns the world color (RGBA float).
static Out run_sun(PMDevice *d, uint64_t *seq, Scene *scene, const Frame *f, const SunCfg *c, const float *rgbIn, int *sunResult, float *gpuMs) {
    int W = f->W, H = f->H, sixteen = c->sixteen;
    MTLPixelFormat format = sixteen ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA8Unorm;
    size_t pixel = sixteen ? 8 : 4;
    MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:W height:H mipmapped:NO];
    cd.storageMode = MTLStorageModePrivate; cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:W height:H mipmapped:NO];
    dd.storageMode = MTLStorageModePrivate; dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    void *color = pm_retain([DEV_MTL(d) newTextureWithDescriptor:cd]);
    void *depth = pm_retain([DEV_MTL(d) newTextureWithDescriptor:dd]);
    void *rb = pm_buffer_create(d, (size_t)W * H * pixel);
    // The world color (with the packed light in alpha) and the depth go in through buffer to texture copies.
    void *cbuf = pm_buffer_create(d, (size_t)W * H * 8);
    void *zbuf = pm_buffer_create(d, (size_t)W * H * 4);
    _Float16 *ch = (_Float16 *)pm_buffer_contents(cbuf);
    dispatch_apply((size_t)H, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t row) {
    for (size_t i = row * W; i < (row + 1) * W; i++) {
        float r = rgbIn ? rgbIn[i * 3] : 0.5f, g = rgbIn ? rgbIn[i * 3 + 1] : 0.5f, b = rgbIn ? rgbIn[i * 3 + 2] : 0.5f;
        float a = 0.0f;
        if (f->depth[i] > 0.0f && f->sky[i] != 255) {
            int blk = f->blk[i];
            int b3 = blk >= 14 ? 7 : (blk * 6 + 6) / 13;
            a = (float)((f->sky[i] << 3) | b3) / 255.0f;
        } else if (f->depth[i] > 0.0f) {
            a = 1.0f; // no light data
        }
        ch[i * 4] = (_Float16)r; ch[i * 4 + 1] = (_Float16)g; ch[i * 4 + 2] = (_Float16)b; ch[i * 4 + 3] = (_Float16)a;
    }
    });
    memcpy(pm_buffer_contents(zbuf), f->depth, (size_t)W * H * 4);
    if (sixteen) {
        pm_copy_buffer_to_texture(d, cbuf, 0, W * 8, H, color, 0, 0, 0, 0, W, H);
    } else {
        // 8-bit world: convert the half floats to RGBA8
        void *c8 = pm_buffer_create(d, (size_t)W * H * 4);
        uint8_t *dst8 = pm_buffer_contents(c8);
        for (size_t i = 0; i < (size_t)W * H * 4; i++) { float v = (float)ch[i]; v = v < 0 ? 0 : (v > 1 ? 1 : v); dst8[i] = (uint8_t)(v * 255.0f + 0.5f); }
        pm_copy_buffer_to_texture(d, c8, 0, W * 4, H, color, 0, 0, 0, 0, W, H);
        pm_release(c8);
    }
    pm_copy_buffer_to_texture(d, zbuf, 0, W * 4, H, depth, 0, 0, 0, 0, W, H);
    assert(pm_shaders_light_pass(d, color, depth, 0) == 1);
    PMVoxDebugParams *vp = calloc(1, sizeof(PMVoxDebugParams));
    PMSunParams *sp = calloc(1, sizeof(PMSunParams));
    fill_params(f, c, vp, sp);
    int r = pm_shaders_sun_pass_lit(d, color, depth, scene->vol, scene->crs, scene->hgt, vp, (int)sizeof(*vp),
        sp, (int)sizeof(*sp), c->blockGrid, -12, 56, -12, c->blockStrength);
    if (sunResult) *sunResult = r;
    if (pm_device_failed(d)) printf("device failed: %s\n", d->error);
    assert(!pm_device_failed(d));
    pm_copy_texture_to_buffer(d, color, 0, 0, 0, 0, W, H, rb, 0, W * pixel);
    submit_and_wait(d, seq);
    (void)gpuMs;
    Out out = { malloc((size_t)W * H * 4 * sizeof(float)), W, H };
    const uint8_t *base = pm_buffer_contents(rb);
    float *rgba = out.rgba;
    dispatch_apply((size_t)H, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t row) {
    for (size_t i = row * W; i < (row + 1) * W; i++) {
        for (int k = 0; k < 4; k++) {
            if (sixteen) rgba[i * 4 + k] = half_to_float(((const uint16_t *)base)[i * 4 + k]);
            else rgba[i * 4 + k] = base[i * 4 + k] / 255.0f;
        }
    }
    });
    free(vp); free(sp);
    pm_release(color); pm_release(depth); pm_release(rb); pm_release(cbuf); pm_release(zbuf);
    return out;
}
static void free_out(Out *o) { free(o->rgba); }
static void assert_finite(const Out *o, const char *what) {
    for (size_t i = 0; i < (size_t)o->W * o->H * 4; i++) CHECK(isfinite(o->rgba[i]), "%s: non-finite value at %zu", what, i);
}

// ---- helpers over frames --------------------------------------------------------------------------------------------------------------

int main(void);
static void test_shadow_vs_reference(PMDevice *d, uint64_t *seq, Scene *scene);

static Cam stage_cam(void) {
    // Camera at (0.5, 80, 30) looking toward -z and down 45 degrees: the whole stage (z -15..15, x -22..14) is visible. yaw 0 = forward (0, 0, -1).
    Cam c = { { 0.5, 80.5, 30.5 }, 0.0, -42.0, 75.0 };
    return c;
}

static void test_shadow_vs_reference(PMDevice *d, uint64_t *seq, Scene *scene) {
    build_stage();
    free_scene(scene);
    *scene = upload_scene(d, seq);
    Frame f; Cam cam = stage_cam();
    make_frame(&f, 480, 320, &cam, 0, 0);
    SunCfg c = default_cfg();
    c.debug = 1;
    set_light_elevation(&c, 35.0, 110.0);
    int r = 0;
    Out o = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
    CHECK(r == 1, "the sun pass reported %d", r);
    assert_finite(&o, "shadow view");
    // Reference visibility per pixel: 1 = lit, 0 = shadowed (blocked), for pixels that receive light (normal facing the sun).
    int W = f.W, H = f.H;
    signed char *ref = calloc((size_t)W * H, 1); // -1 no receiver, 0 shadow, 1 lit
    const double L[3] = { c.light[0], c.light[1], c.light[2] };
    const double *Lp = L;
    const Frame *fp = &f;
    dispatch_apply((size_t)H, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t y) {
    for (int x = 0; x < W; x++) {
        size_t i = y * W + x;
        ref[i] = -1;
        if (fp->depth[i] <= 0.0f || fp->sky[i] == 0) continue;
        const double *N = &fp->nrm[i * 3];
        if (N[0] * Lp[0] + N[1] * Lp[1] + N[2] * Lp[2] <= 0.0) continue;
        if (fp->hit[i * 3 + 1] < 63.9) continue;
        if (fp->hit[i * 3] + g_win[0] < -15.0 && fp->hit[i * 3 + 2] + g_win[2] > 3.0) continue; // the leaf cluster and its shadow: dappled on purpose, the reference treats leaves as solid
        ref[i] = (signed char)(ref_shadow(&fp->hit[i * 3], N, Lp, fp->view[i]) ? 0 : 1);
    }
    });
    long shadowed = 0, lit = 0, checkedShadow = 0, checkedLit = 0, bad = 0;
    for (int y = 4; y < H - 4; y++) for (int x = 4; x < W - 4; x++) {
        size_t i = (size_t)y * W + x;
        if (ref[i] < 0) continue;
        if (ref[i] == 0) shadowed++; else lit++;
        // Only pixels whose whole 9x9 neighborhood agrees (no edge, no depth discontinuity of normals) are compared.
        int agree = 1;
        for (int dy = -4; dy <= 4 && agree; dy++) for (int dx = -4; dx <= 4; dx++) {
            size_t j = (size_t)(y + dy) * W + x + dx;
            if (ref[j] != ref[i] || fabs(f.view[j] - f.view[i]) > 3.0 || fabs(f.nrm[j * 3 + 1] - f.nrm[i * 3 + 1]) > 0.1) { agree = 0; break; }
        }
        if (!agree) continue;
        float v = o.rgba[i * 4];
        if (ref[i] == 0) { checkedShadow++; if (v > 0.1f) { bad++; if (bad < 8) printf("    shadow pixel (%d,%d) world (%.2f %.2f %.2f) vis %.3f\n", x, y, f.hit[i*3]+g_win[0], f.hit[i*3+1], f.hit[i*3+2]+g_win[2], v); } }
        else { checkedLit++; if (v < 0.9f) { bad++; if (bad < 8) printf("    lit pixel (%d,%d) world (%.2f %.2f %.2f) vis %.3f\n", x, y, f.hit[i*3]+g_win[0], f.hit[i*3+1], f.hit[i*3+2]+g_win[2], v); } }
    }
    printf("  %s shadow vs CPU reference: %ld shadowed and %ld lit receivers, %ld + %ld interior pixels compared, %ld mismatches\n", mode_name(d), shadowed, lit,
           checkedShadow, checkedLit, bad);
    CHECK(shadowed > 1500 && lit > 3000 && checkedShadow > 400 && checkedLit > 3000, "scene too small to mean anything");
    CHECK(bad == 0, "%ld interior pixels disagree with the CPU reference", bad);
    // Contact between caster and receiver: the stairs, the slab and the fence are in the scene; each must shade something (the reference counted shadowed
    // receivers near them).
    free_out(&o);
    free(ref);
    free_frame(&f);
}

// Floor receivers: pixels whose hit is on the floor top (normal up, y 64).
static int is_floor(const Frame *f, int i) { return f->depth[i] > 0.0f && f->sky[i] != 0 && f->nrm[i * 3 + 1] > 0.5 && fabs(f->hit[i * 3 + 1] - 64.0) < 1e-6; }

static void put_blue_pane(int x, int wy, int z, int arms) {
    put(x, wy, z, 112 + 11 + 16 * (arms & 7));
    int y = wy - g_win[1];
    if (arms & 8) paneBits[tex_index(x - g_win[0], y >> 3, z - g_win[2])] |= 1 << (y & 7);
}
static void test_glass(PMDevice *d, uint64_t *seq) {
    paneBits = calloc(VOL_BYTES / 8, 1);
    build_flat_floor();
    finish_scene();
    fill_heightmap();
    Scene clear = upload_scene(d, seq);
    Frame f;
    Cam cam = stage_cam();
    make_frame(&f, 480, 320, &cam, 0, 0);
    // Keep the opaque camera depth identical. At 45 degrees the ray advances
    // one block along X per block of height. The pane runs along Z at x=4.5.
    for (int z = -6; z < 6; ++z) {
        for (int x = -3; x < 4; ++x) put(x, 68, z, 96 + 14);
        put_blue_pane(4, 68, z, 12);
    }
    finish_scene();
    Scene window = upload_scene(d, seq);
    for (int ultra = 1; ultra >= 0; --ultra) {
        SunCfg c = default_cfg();
        set_light_elevation(&c, 45, 90);
        c.taps = ultra ? 16 : 12;
        c.passes = 2;
        int a, b;
        Out base = run_sun(d, seq, &clear, &f, &c, NULL, &a, NULL);
        Out lit = run_sun(d, seq, &window, &f, &c, NULL, &b, NULL);
        CHECK(a == 1 && b == 1, "glass pass refused");
        assert_finite(&lit, "glass");
        if (!ultra) {
            CHECK(!memcmp(base.rgba, lit.rgba, (size_t)f.W * f.H * 4 * sizeof(float)), "High changed through glass");
        } else {
            // A second blue pane filters the already red patch. Neutral glass
            // covers a separate strip that received unfiltered sun.
            for (int z = -6; z < 6; ++z) {
                put_blue_pane(2, 70, z, 12);
                for (int x = 7; x < 11; ++x) put(x, 68, z, 95);
            }
            finish_scene();
            Scene extra = upload_scene(d, seq);
            Out stack = run_sun(d, seq, &extra, &f, &c, NULL, &b, NULL);
            CHECK(b == 1, "stacked glass pass refused");
            assert_finite(&stack, "stacked glass");
            int red = 0, blue = 0, outside = 0, dark = 0, stacked = 0;
            for (int i = 0; i < f.W * f.H; ++i) {
                if (!is_floor(&f, i) || fabs(f.hit[i * 3 + 2] + g_win[2]) > 4) continue;
                double x = f.hit[i * 3] + g_win[0];
                const float *u = base.rgba + 4 * i, *v = lit.rgba + 4 * i;
                if (x > -6 && x < -2 && v[0] > v[1] && v[0] > v[2] && u[1] - v[1] > .05) ++red;
                if (fabs(x) < .3 && v[2] > v[0] && v[2] > v[1] && u[0] - v[0] > .05) ++blue;
                if (x > 2 && x < 6 && !memcmp(u, v, 4 * sizeof(float))) ++outside;
                const float *w = stack.rgba + 4 * i;
                if (fabs(x + 4) < .3 && v[0] - w[0] > .05 && w[2] <= v[2] + .001) ++stacked;
                if (x > 3 && x < 5 && v[0] - w[0] > .05 && v[1] - w[1] > .05 && v[2] - w[2] > .05) ++dark;
            }
            printf("  %s Ultra glass: %d red, %d blue pane, %d unchanged outside\n", mode_name(d), red, blue, outside);
            printf("  %s Ultra glass: %d stacked, %d neutral darkened\n", mode_name(d), stacked, dark);
            CHECK(stacked > 20 && dark > 100, "glass did not stack or darken");
            free_out(&stack);
            free_scene(&extra);
            CHECK(red > 100 && blue > 20 && outside > 100, "missing or misplaced glass patch");
        }
        free_out(&base);
        free_out(&lit);
    }
    // A solid roof around a red opening. Subtract the sealed roof so the cool
    // ambient term cannot be mistaken for white light at a faint shadow edge.
    SunCfg c = default_cfg();
    set_light_elevation(&c, 45, 90);
    c.passes = 2;
    c.tangent = 0.10f;
    Out roof[4];
    for (int k = 0; k < 4; k++) {
        build_flat_floor();
        for (int z = -12; z < 12; z++) for (int x = -12; x < 12; x++)
            put(x, 68, z, (x >= -3 && x < 4 && z >= -4 && z < 4) ? (int[]){1, 110, 0, 95}[k] : 1);
        finish_scene();
        Scene framed = upload_scene(d, seq);
        int ok;
        roof[k] = run_sun(d, seq, &framed, &f, &c, NULL, &ok, NULL);
        CHECK(ok == 1, "framed window refused");
        free_scene(&framed);
    }
    int ring = 0, white = 0, black = 0;
    for (int i = 0; i < f.W * f.H; i++) {
        if (!is_floor(&f, i)) continue;
        double x = fabs(f.hit[i*3] + g_win[0] + 4), z = fabs(f.hit[i*3+2] + g_win[2]);
        if (x > 4 || z > 5 || (x < 2 && z < 3)) continue;
        const float *dark = roof[0].rgba + 4*i, *red = roof[1].rgba + 4*i, *clear = roof[2].rgba + 4*i;
        float dr = clear[0] - dark[0], dg = clear[1] - dark[1];
        if (dr < .005f || dg < .005f) continue; // (every lit pixel along the window's edge: the edge is the pixel's own, without a soft rim)
        ring++;
        // At 45 degrees a ray can cross two tinted blocks (0.16 squared).
        if (dr > .05f && roof[3].rgba[4*i] - dark[0] < .01f * dr) black++;
        if (red[1] - dark[1] > .65f * dg && red[0] - dark[0] > .65f * dr) white++;
    }
    printf("  %s red window: %d near-white of %d lit edge pixels\n", mode_name(d), white, ring);
    printf("  %s tinted window: %d black edge pixels\n", mode_name(d), black);
    CHECK(!black, "tinted glass blocked the edge retrace");
    CHECK(ring > 10 && !white, "white fringe or missing window edge");
    for (int k = 0; k < 4; k++) free_out(&roof[k]);
    // Send rays along X through the north and south halves of a pane.
    // Adding the west arm to a north arm must not create a south arm.
    free_frame(&f);
    build_flat_floor();
    finish_scene();
    cam = (Cam){ {0.5, 67.5, 1.5}, 0, -85, 75 };
    make_frame(&f, 480, 320, &cam, 0, 0);
    int masks[] = {4, 8, 5, 0};
    for (int k = 0; k < 4; k++) {
        build_flat_floor();
        memset(paneBits, 0, VOL_BYTES / 8);
        for (int z = -10; z < 10; z++) put_blue_pane(4, 68, z, masks[k]);
        finish_scene();
        Scene row = upload_scene(d, seq);
        int ok;
        Out plain = run_sun(d, seq, &clear, &f, &c, NULL, &ok, NULL);
        Out pane = run_sun(d, seq, &row, &f, &c, NULL, &ok, NULL);
        int hit = 0, miss = 0, wrong = 0;
        for (int i = 0; i < f.W * f.H; i++) {
            if (!is_floor(&f, i) || fabs(f.hit[i*3] + g_win[0]) > .3) continue;
            double z = f.hit[i*3+2] + g_win[2], dz = z - floor(z);
            if (fabs(z) > 9 || fabs(dz - .5) < .17 || fabs(dz - .5) > .33) continue;
            bool expected = (masks[k] & (dz < .5 ? 4 : 8)) != 0;
            float diff = plain.rgba[4*i] - pane.rgba[4*i];
            if (expected) hit++; else miss++;
            if (expected != (diff > .05f)) wrong++;
        }
        printf("  %s pane mask %d: %d hits, %d misses, %d wrong\n", mode_name(d), masks[k], hit, miss, wrong);
        CHECK(miss > 5 && (!masks[k] || hit > 5) && !wrong, "incorrect pane arm");
        free_out(&plain);
        free_out(&pane);
        free_scene(&row);
    }
    // A diagonal ray with x-z = 0.3 spans both post axes but misses the square.
    build_flat_floor();
    put_blue_pane(4, 68, 4, 0);
    finish_scene();
    Scene post = upload_scene(d, seq);
    set_light_elevation(&c, 35.26438968, 45);
    int ok;
    Out plain = run_sun(d, seq, &clear, &f, &c, NULL, &ok, NULL);
    Out diagonal = run_sun(d, seq, &post, &f, &c, NULL, &ok, NULL);
    int through = 0, beside = 0;
    for (int i = 0; i < f.W * f.H; i++) {
        if (!is_floor(&f, i)) continue;
        double x = f.hit[i*3] + g_win[0], z = f.hit[i*3+2] + g_win[2];
        if (fabs(x) > .3 || fabs(z) > .3) continue;
        float diff = plain.rgba[4*i] - diagonal.rgba[4*i];
        if (fabs(x-z) < .035) { through++; CHECK(diff > .05f, "missed diagonal post"); }
        if (fabs(x-z) > .25) { beside++; CHECK(diff < .005f, "false diagonal post hit"); }
    }
    CHECK(through > 10 && beside > 10, "missing diagonal rays");
    printf("  %s diagonal post: %d through, %d beside\n", mode_name(d), through, beside);
    free_out(&plain);
    free_out(&diagonal);
    free_scene(&post);
    // Gate re-entry: after many frames with no glass in view, bringing glass
    // back into view must transmit colored light on the very first frame.
    {
        Frame fView, fAway;
        Cam camView = stage_cam();
        Cam camAway = { {-40.0, 67.5, -40.0}, 0, -85, 75 };
        make_frame(&fView, 480, 320, &camView, 0, 0);
        make_frame(&fAway, 480, 320, &camAway, 0, 0);
        SunCfg rc = default_cfg();
        set_light_elevation(&rc, 45, 90);
        rc.taps = 16;
        rc.passes = 2;
        Out baseView = run_sun(d, seq, &clear, &fView, &rc, NULL, &ok, NULL);
        CHECK(ok == 1, "re-entry base refused");
        // 130 frames looking away on the volume that holds glass.
        for (int n = 0; n < 130; n++) {
            Out away = run_sun(d, seq, &window, &fAway, &rc, NULL, &ok, NULL);
            CHECK(ok == 1, "re-entry away refused");
            free_out(&away);
        }
        Out first = run_sun(d, seq, &window, &fView, &rc, NULL, &ok, NULL);
        CHECK(ok == 1, "re-entry first refused");
        int red = 0;
        for (int i = 0; i < fView.W * fView.H; ++i) {
            if (!is_floor(&fView, i) || fabs(fView.hit[i * 3 + 2] + g_win[2]) > 4) continue;
            double x = fView.hit[i * 3] + g_win[0];
            const float *u = baseView.rgba + 4 * i, *v = first.rgba + 4 * i;
            if (x > -6 && x < -2 && v[0] > v[1] && v[0] > v[2] && u[1] - v[1] > .05) ++red;
        }
        printf("  %s glass gate re-entry: %d red on first frame\n", mode_name(d), red);
        CHECK(red > 100, "glass gate missed first re-entry frame");
        free_out(&first);
        free_out(&baseView);
        free_frame(&fAway);
        free_frame(&fView);
    }
    free(paneBits);
    paneBits = NULL;
    free_frame(&f);
    free_scene(&window);
    free_scene(&clear);
}

static void test_acne(PMDevice *d, uint64_t *seq) {
    build_flat_floor();
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    Frame f;
    Cam cam = { { 0.5, 90.5, 0.5 }, 0.0, -38.0, 80.0 };
    make_frame(&f, 480, 320, &cam, 0, 0);
    const double elev[4] = { 2.0, 3.0, 6.0, 15.0 };
    for (int k = 0; k < 4; k++) {
        for (int az = 0; az < 2; az++) {
            SunCfg c = default_cfg();
            c.debug = 1;
            set_light_elevation(&c, elev[k], az == 0 ? 30.0 : 200.0);
            int r = 0;
            Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
            CHECK(r == 1, "sun pass result %d", r);
            assert_finite(&o, "acne");
            long n = 0; float minVis = 2.0f; double worstX = 0, worstZ = 0;
            for (int i = 0; i < f.W * f.H; i++) {
                if (!is_floor(&f, i)) continue;
                if (fabs(f.hit[i * 3] + g_win[0]) > 60.0 || fabs(f.hit[i * 3 + 2] + g_win[2]) > 60.0) continue; // the far hill is a legitimate blocker beyond that
                n++;
                if (o.rgba[i * 4] < minVis) { minVis = o.rgba[i * 4]; worstX = f.hit[i * 3] + g_win[0]; worstZ = f.hit[i * 3 + 2] + g_win[2]; }
            }
            CHECK(n > 20000, "too few floor pixels (%ld)", n);
            CHECK(minVis > 0.985f, "acne: the flat floor at sun elevation %.0f has a pixel with visibility %.3f at (%.2f, %.2f)", elev[k], minVis, worstX, worstZ);
            free_out(&o);
        }
    }
    printf("  %s no acne on a flat floor at 2, 3, 6 and 15 degrees (two azimuths): every floor pixel stays lit\n", mode_name(d));
    free_frame(&f);
    free_scene(&scene);
}

static void test_peter_panning(PMDevice *d, uint64_t *seq, Scene *scene, const Frame *f) {
    // The wall (x 8..10, z -6..6, top y 68) seen from the west. Sun from +x at 35 degrees: the floor at its west foot is shadowed and must be dark right up to
    // the wall. Sun from -x: the same strip is the sun side and must be lit right up to the wall.
    long nDark = 0, darkOk = 0, nLit = 0, litOk = 0;
    for (int side = 0; side < 2; side++) {
        SunCfg c = default_cfg();
        c.debug = 1;
        set_light_elevation(&c, 35.0, side == 0 ? 90.0 : 270.0);
        int r = 0;
        Out o = run_sun(d, seq, scene, f, &c, NULL, &r, NULL);
        CHECK(r == 1, "sun pass result %d", r);
        for (int i = 0; i < f->W * f->H; i++) {
            if (!is_floor(f, i)) continue;
            double hx = f->hit[i * 3] + g_win[0], hz = f->hit[i * 3 + 2] + g_win[2];
            if (hz < -4.0 || hz > 4.0 || hx < 7.7 || hx > 7.99) continue;
            if (side == 0) { nDark++; darkOk += o.rgba[i * 4] < 0.4f; } else { nLit++; litOk += o.rgba[i * 4] > 0.85f; }
        }
        free_out(&o);
    }
    printf("  %s peter-panning: %ld/%ld pixels at the wall foot are dark on the shadow side, %ld/%ld lit on the sun side\n", mode_name(d), darkOk, nDark, litOk, nLit);
    CHECK(nDark > 10 && darkOk * 100 >= nDark * 95, "the shadow does not touch the wall (%ld of %ld dark)", darkOk, nDark);
    CHECK(nLit > 10 && litOk * 100 >= nLit * 95, "the sun side of the wall is darkened (%ld of %ld lit)", litOk, nLit);
}

static void test_unknown(PMDevice *d, uint64_t *seq) {
    build_flat_floor();
    for (int z = -6; z <= 6; z++) for (int y = 64; y <= 67; y++) { put(8, y, z, 1); put(9, y, z, 1); }
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    Frame f;
    Cam cam = { { 0.5, 80.5, 30.5 }, 0.0, -42.0, 75.0 };
    make_frame(&f, 480, 320, &cam, 0, 0);
    SunCfg c = default_cfg();
    c.debug = 1;
    c.flags = 1;
    set_light_elevation(&c, 30.0, 90.0);
    // Unknown columns are not empty air: their rays go on in the heightmap, so the wall's shadow stays while its voxels load. Only a column the heightmap
    // does not know either (pass 2) casts nothing.
    double meanKnown = 0, meanUnknown = 0, meanNoHeight = 0; long n = 0;
    for (int pass = 0; pass < 3; pass++) {
        if (pass == 1) { set_column_known(0, -1, 0); set_column_known(0, 0, 0); }
        if (pass == 2) {
            for (int wz = -16; wz < 16; wz++) for (int wx = 0; wx < 16; wx++) g_height[(wz & 511) * 512 + (wx & 511)] = 0;
            free_scene(&scene);
            scene = upload_scene(d, seq);
        }
        int r = 0;
        Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
        CHECK(r == 1, "sun pass result %d", r);
        long cnt = 0; double sum = 0;
        for (int i = 0; i < f.W * f.H; i++) {
            if (!is_floor(&f, i)) continue;
            double hx = f.hit[i * 3] + g_win[0], hz = f.hit[i * 3 + 2] + g_win[2];
            if (hx > 3.0 && hx < 7.0 && hz > -3.0 && hz < 3.0) { cnt++; sum += o.rgba[i * 4]; }
        }
        CHECK(cnt > 200, "too few pixels in the shadow region (%ld)", cnt);
        if (pass == 0) meanKnown = sum / cnt; else if (pass == 1) meanUnknown = sum / cnt; else meanNoHeight = sum / cnt;
        n = cnt;
        free_out(&o);
    }
    set_column_known(0, -1, 1); set_column_known(0, 0, 1);
    printf("  %s unknown columns keep the heightmap's shadow: the wall's shadow region (%ld px) has mean visibility %.3f known, %.3f unknown and %.3f without heights\n", mode_name(d), n, meanKnown, meanUnknown, meanNoHeight);
    CHECK(meanKnown < 0.1 && meanUnknown < 0.1 && meanNoHeight > 0.97, "known %.3f unknown %.3f without heights %.3f", meanKnown, meanUnknown, meanNoHeight);
    free_frame(&f);
    free_scene(&scene);
}

static void test_heightmap_at(PMDevice *d, uint64_t *seq, int winX, const char *what) {
    g_win[0] = winX;
    build_flat_floor();
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    double ox = (double)winX + 128.0; // world x of the old origin: every coordinate below is relative to it
    Frame f;
    Cam cam = { { ox + 25.5, 140.5, 0.5 }, 90.0, -80.0, 100.0 };
    make_frame(&f, 480, 320, &cam, 0, 0);
    SunCfg c = default_cfg();
    c.debug = 1;
    c.flags = 1;
    set_light_elevation(&c, 10.0, 90.0);
    int r = 0;
    Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
    CHECK(r == 1, "sun pass result %d", r);
    long nS = 0, okS = 0, nL = 0, okL = 0;
    for (int i = 0; i < f.W * f.H; i++) {
        if (!is_floor(&f, i)) continue;
        double hx = f.hit[i * 3] + g_win[0] - ox, hz = f.hit[i * 3 + 2] + g_win[2];
        if (hx > 60.0 && hx < 120.0 && hz > -30.0 && hz < 30.0) { nS++; okS += o.rgba[i * 4] < 0.15f; }
        if (hx > 30.0 && hx < 120.0 && (hz < -70.0 || hz > 70.0)) { nL++; okL += o.rgba[i * 4] > 0.95f; }
    }
    printf("  %s heightmap beyond the volume (%s): %ld/%ld pixels under the far hill's shadow are dark, %ld/%ld far from it are lit\n", mode_name(d), what, okS, nS, okL, nL);
    CHECK(nS > 200 && okS * 100 >= nS * 98 && nL > 200 && okL * 100 >= nL * 98, "heightmap shadow wrong (%s)", what);
    free_out(&o);
    free_frame(&f);
    free_scene(&scene);
    g_win[0] = -128;
}
static void test_heightmap(PMDevice *d, uint64_t *seq) {
    test_heightmap_at(d, seq, -128, "near the origin");
    test_heightmap_at(d, seq, 29999872, "at X 29,999,872");
}

// Heightmap top: the stored value is the first free layer + 1. A distant 2 block high bump (blocks at y 64 and 65, so the first free layer is 66) must shade a ray
// that passes at y 65.5 and must not shade one that passes at y 66.6; a tiny sun elevation makes the ray nearly level.
static void test_heightmap_top(PMDevice *d, uint64_t *seq) {
    build_flat_floor();
    finish_scene();
    fill_heightmap();
    for (int wz = g_win[2] - 128; wz < g_win[2] - 128 + 512; wz++) for (int wx = g_win[0] + 276; wx < g_win[0] + 296; wx++)
        g_height[(wz & 511) * 512 + (wx & 511)] = 67; // first free layer 66 (stored + 1)
    for (int wz = g_win[2] + 88; wz < g_win[2] + 168; wz++) for (int wx = g_win[0] + 288; wx < g_win[0] + 328; wx++) g_height[(wz & 511) * 512 + (wx & 511)] = 65; // no far hill here
    Scene scene = upload_scene(d, seq);
    Frame f;
    Cam cam = { { 0.5, 100.5, 0.5 }, 90.0, -75.0, 100.0 };
    make_frame(&f, 480, 320, &cam, 0, 0);
    int lowShaded = 0, highShaded = 0, hillSeen = 0, hillCut = 0;
    for (int k = 0; k < 4; k++) {
        SunCfg c = default_cfg();
        c.debug = 1; c.flags = 1;
        if (k >= 2) c.top = 65; // the voxel volume's own highest block is below the far hill
        if (k == 2) c.htop = 100; // the heightmap's cap is separate and above it
        // Receivers at the floor top y 64 (+ bias 0.015 .. 0.04): the ray reaches y 65.5 (k 0) or y 66.6 (k 1) at the bump (about 150 blocks out).
        double elevation = atan((k == 0 || k >= 2 ? 65.0 - 64.02 : 66.6 - 64.02) / 150.0) * 180.0 / M_PI;
        set_light_elevation(&c, elevation, 90.0);
        int r = 0;
        Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
        CHECK(r == 1, "sun pass result %d", r);
        long n = 0, dark = 0;
        for (int i = 0; i < f.W * f.H; i++) {
            if (!is_floor(&f, i)) continue;
            double hx = f.hit[i * 3] + g_win[0], hz = f.hit[i * 3 + 2] + g_win[2];
            if (hx < -5.0 || hx > 15.0 || hz < -20.0 || hz > 20.0) continue;
            n++; dark += o.rgba[i * 4] < 0.3f;
        }
        int blocked = n > 0 && dark * 10 >= n * 8;
        if (k == 0) lowShaded = blocked; else if (k == 1) highShaded = blocked; else if (k == 2) hillSeen = blocked; else hillCut = blocked;
        free_out(&o);
    }
    CHECK(lowShaded && !highShaded, "heightmap top: low ray blocked %d, high ray blocked %d", lowShaded, highShaded);
    CHECK(hillSeen && !hillCut, "heightmap cap apart from the voxel top: far hill with its own cap blocks %d, with the voxel cap only %d", hillSeen, hillCut);
    printf("  %s heightmap top: a ray under the first free layer is blocked (%d), a ray above it passes (%d)\n", mode_name(d), lowShaded, !highShaded);
    free_frame(&f);
    free_scene(&scene);
}

static void test_jitter(PMDevice *d, uint64_t *seq, Scene *scene) {
    Cam cam = stage_cam();
    const double jit[4][2] = { { 0.0, 0.0 }, { 0.35, 0.2 }, { -0.3, 0.4 }, { 0.1, -0.45 } };
    double edge[4][64];
    int count[4] = { 0 };
    // Temporal flicker: a floor pixel must show the same visibility under every jitter as in the unjittered frame (MetalFX sees a flip as real change).
    float *base = NULL;
    int flips = 0, floorPx = 0;
    for (int j = 0; j < 4; j++) {
        Frame f;
        make_frame(&f, 480, 320, &cam, jit[j][0], jit[j][1]);
        SunCfg c = default_cfg();
        c.debug = 1;
        c.flags = 3;
        set_light_elevation(&c, 35.0, 90.0);
        int r = 0;
        Out o = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        CHECK(r == 1, "sun pass result %d", r);
        // The shadow of the wall ends (sun from +x, the wall top is 68, floor 64): the lit/dark border on the floor is at world x = 8 - 4 / tan(35 degrees).
        // Per image row the crossing of visibility 0.5 is located by interpolation; rows are matched across jitters by their row index.
        int found = 0;
        for (int y = 0; y < f.H && found < 64; y++) {
            double cross = 0; int got = 0;
            for (int x = 1; x < f.W - 1; x++) {
                int i = y * f.W + x, i2 = i + 1;
                if (!is_floor(&f, i) || !is_floor(&f, i2)) continue;
                double hz = f.hit[i * 3 + 2] + g_win[2], hx = f.hit[i * 3] + g_win[0];
                if (hz < -3.0 || hz > 3.0 || hx < -1.0 || hx > 7.0) continue;
                float v0 = o.rgba[i * 4], v1 = o.rgba[i2 * 4];
                if ((v0 < 0.5f) != (v1 < 0.5f)) {
                    double t = (0.5 - v0) / (v1 - v0);
                    cross = (f.hit[i * 3] + g_win[0]) + ((f.hit[i2 * 3] + g_win[0]) - (f.hit[i * 3] + g_win[0])) * t;
                    got++;
                }
            }
            if (got == 1) edge[j][found++] = cross;
        }
        count[j] = found;
        if (j == 0) {
            base = malloc((size_t)f.W * f.H * sizeof(float));
            for (int i = 0; i < f.W * f.H; i++) base[i] = is_floor(&f, i) ? o.rgba[i * 4] : -1.0f;
        } else {
            for (int i = 0; i < f.W * f.H; i++) {
                if (base[i] < 0.0f || !is_floor(&f, i)) continue;
                floorPx++;
                if (fabsf(o.rgba[i * 4] - base[i]) > 0.25f) flips++;
            }
        }
        CHECK(found >= 8, "found only %d edge rows", found);
        free_out(&o);
        free_frame(&f);
    }
    double analytic = 8.0 - 4.0 / tan(35.0 * M_PI / 180.0);
    double mean[4], maxSpread = 0.0, maxErr = 0.0;
    for (int j = 0; j < 4; j++) {
        double s = 0;
        for (int k = 0; k < count[j]; k++) { s += edge[j][k]; maxErr = fmax(maxErr, fabs(edge[j][k] - analytic)); }
        mean[j] = s / count[j];
    }
    for (int j = 1; j < 4; j++) maxSpread = fmax(maxSpread, fabs(mean[j] - mean[0]));
    printf("  %s jitter: shadow edge at world x %.2f (analytic %.2f), mean spread over 4 sub-pixel jitters %.3f, worst row error %.3f\n", mode_name(d), mean[0], analytic,
           maxSpread, maxErr);
    CHECK(maxSpread < 0.1, "the shadow edge moves by %.3f blocks under jitter", maxSpread);
    printf("  %s jitter: %d of %d floor pixels change visibility by more than 0.25 against the unjittered frame\n", mode_name(d), flips, floorPx);
    CHECK(flips * 1000 <= floorPx, "%d of %d floor pixels flip under jitter (Temporal flicker)", flips, floorPx);
    free(base);
    CHECK(fabs(mean[0] - analytic) < 0.3, "the shadow edge is %.3f blocks from the analytic position", fabs(mean[0] - analytic));
}

// A red light in otherwise neutral cave air. Off and Medium must ignore even a bound grid.
static void test_block_light(PMDevice *d, uint64_t *seq, Scene *scene) {
    Cam cam = { { -4.5, 66.5, 3.5 }, 0.0, -23.0, 85.0 };
    Frame f;
    make_frame(&f, 480, 320, &cam, 0, 0);
    memset(f.sky, 0, f.W * f.H);
    memset(f.blk, 8, f.W * f.H);
    for (int n = 24; n <= 32; n += 8) {
        SunCfg c = default_cfg();
        c.taps = n == 32 ? 16 : 12;
        int r = 0;
        Out base = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        c.blockGrid = pm_texture3d_create(d, 3, n, n*n, 0);
        void *src = pm_buffer_create(d, n*n*n*4);
        uint32_t *cells = pm_buffer_contents(src);
        for (int i = 0; i < n*n*n; i++) cells[i] = 0xffu;
        PMCopy3D desc = copy3d(0, n*4, n*n*n*4, 0, 0, 0, n, n*n, 1);
        CHECK(pm_copy_buffer_to_texture3d_batch(d, src, &desc, 1, c.blockGrid) == 1, "color upload");
        Out off = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        CHECK(!memcmp(base.rgba, off.rgba, f.W*f.H*4*sizeof(float)), "color off changed cave");
        c.blockStrength = 60;
        Out on = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        assert_finite(&on, "colored light");
        int tinted = 0;
        for (int i = 0; i < f.W*f.H; i++) {
            if (f.depth[i] > 0 && on.rgba[4*i] > base.rgba[4*i] + 0.02 && on.rgba[4*i+1] < base.rgba[4*i+1]) tinted++;
        }
        CHECK(tinted > 1000, "red light did not tint nearby cave surfaces (%d)", tinted);
        // The default stays on the linear part of the slider. Above it,
        // increase colour separation without increasing the brightness slope.
        double contrast[4] = {0}, luma[4] = {0}, maxLift = 0;
        const int strengths[] = {30, 60, 80, 100};
        for (int k = 0; k < 4; k++) {
            c.blockStrength = strengths[k];
            Out sample = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
            CHECK(r == 1, "slider render failed");
            for (int i = 0; i < f.W*f.H; i++) {
                if (on.rgba[4*i] <= base.rgba[4*i] + 0.02) continue;
                float *a = sample.rgba + 4*i, *b = base.rgba + 4*i;
                contrast[k] += (a[0]-b[0]) - (a[1]-b[1]);
                double lift = 0.25*(a[0]-b[0]) + 0.55*(a[1]-b[1]) + 0.20*(a[2]-b[2]);
                luma[k] += lift;
                if (k == 1) maxLift = fmax(maxLift, lift);
            }
            free_out(&sample);
        }
        double previousLift = 0.25 * 0.187 * 0.60 * (n == 24 ? 0.68 : 1.0);
        CHECK(fabs(maxLift - 1.12 * previousLift) < 0.001, "unexpected red light lift %.5f", maxLift);
        CHECK(fabs(contrast[0] / contrast[1] - 0.5) < 0.01, "low slider response changed");
        CHECK(contrast[2] > contrast[1] * 1.34 && contrast[3] > contrast[2], "missing upper slider colour control");
        CHECK(fabs(luma[3] / luma[1] - 100.0/60.0) < 0.02, "extra colour changed light intensity");
        // Only the colored vein on an ore face glows; neutral rock stays untouched.
        float *rgb = calloc(f.W*f.H*3, sizeof(float));
        for (int i = 0; i < f.W*f.H; i++) rgb[3*i] = 0.12f;
        int savedStrength = c.blockStrength;
        c.blockStrength = 0;
        Out plain = run_sun(d, seq, scene, &f, &c, rgb, &r, NULL);
        c.blockStrength = savedStrength;
        for (int i = 0; i < n*n*n; i++) cells[i] = 0xff0000ffu;
        CHECK(pm_copy_buffer_to_texture3d_batch(d, src, &desc, 1, c.blockGrid) == 1, "ore upload");
        Out ore = run_sun(d, seq, scene, &f, &c, rgb, &r, NULL);
        double accent = 0;
        for (int i = 0; i < f.W*f.H; i++) accent = fmax(accent, ore.rgba[4*i] - plain.rgba[4*i]);
        CHECK(fabs(accent - 0.672 * (n == 24 ? 0.68 : 1.0)) < 0.002, "ore highlight %.5f", accent);
        // Neutral rock on an ore face must not be tinted by the ore's own glow.
        c.blockStrength = 0;
        Out rockOff = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        c.blockStrength = savedStrength;
        Out rockOre = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        double rockDiff = 0;
        for (int i = 0; i < f.W*f.H; i++) {
            for (int k = 0; k < 3; k++) rockDiff = fmax(rockDiff, fabs(rockOre.rgba[4*i+k] - rockOff.rgba[4*i+k]));
        }
        CHECK(rockDiff < 0.001, "ore base rock was tinted %.5f", rockDiff);
        // Warm/pastel ore veins (iron, copper, gold) must still glow under neutral,
        // moonlight, and torchlight; moonlight-tinted stone on lapis/diamond must stay dark.
        if (n == 32) {
            const struct { const char *name; uint32_t mat; float vein[3]; } warmOres[3] = {
                { "iron",   0xffaccfffu, { 0.85f, 0.68f, 0.58f } },
                { "copper", 0xff6093ffu, { 0.88f, 0.48f, 0.33f } },
                { "gold",   0xff30c5ffu, { 0.98f, 0.82f, 0.28f } },
            };
            const struct { const char *name; uint8_t sky, blk; float light[3]; int moon; } conds[3] = {
                { "neutral",   0,  0, { 0.50f, 0.50f, 0.50f }, 0 },
                { "torch",     0, 12, { 1.00f, 0.80f, 0.58f }, 0 },
                { "moonlight", 15, 0, { 0.22f, 0.28f, 0.44f }, 1 },
            };
            SunCfg savedCfg = c;
            for (int oi = 0; oi < 3; oi++) {
                for (int i = 0; i < n*n*n; i++) cells[i] = warmOres[oi].mat;
                CHECK(pm_copy_buffer_to_texture3d_batch(d, src, &desc, 1, c.blockGrid) == 1, "warm ore upload");
                for (int ci = 0; ci < 3; ci++) {
                    memset(f.sky, conds[ci].sky, f.W*f.H);
                    memset(f.blk, conds[ci].blk, f.W*f.H);
                    c = savedCfg;
                    c.dayness = 0.0f;
                    if (conds[ci].moon) {
                        c.color[0] = 0.066f; c.color[1] = 0.082f; c.color[2] = 0.12f;
                        c.floorV = 0.75f;
                    } else {
                        c.color[0] = c.color[1] = c.color[2] = 0.0f;
                        c.floorV = 0.0f;
                    }
                    for (int i = 0; i < f.W*f.H; i++) {
                        rgb[3*i]   = warmOres[oi].vein[0] * conds[ci].light[0];
                        rgb[3*i+1] = warmOres[oi].vein[1] * conds[ci].light[1];
                        rgb[3*i+2] = warmOres[oi].vein[2] * conds[ci].light[2];
                    }
                    c.blockStrength = 0;
                    Out wOff = run_sun(d, seq, scene, &f, &c, rgb, &r, NULL);
                    c.blockStrength = savedStrength;
                    Out wOn = run_sun(d, seq, scene, &f, &c, rgb, &r, NULL);
                    double lift = 0;
                    for (int i = 0; i < f.W*f.H; i++) lift = fmax(lift, wOn.rgba[4*i] - wOff.rgba[4*i]);
                    CHECK(lift > 0.02, "%s ore vein dead under %s (lift %.5f)", warmOres[oi].name, conds[ci].name, lift);
                    free_out(&wOff); free_out(&wOn);
                }
            }
            // Moonlight-tinted neutral stone on lapis and diamond ore must stay un-tinted.
            const struct { const char *name; uint32_t mat; } coolOres[2] = {
                { "lapis",   0xffff8a47u },
                { "diamond", 0xffffdf37u },
            };
            memset(f.sky, 15, f.W*f.H);
            memset(f.blk, 0, f.W*f.H);
            c = savedCfg;
            c.dayness = 0.0f;
            c.color[0] = 0.066f; c.color[1] = 0.082f; c.color[2] = 0.12f;
            c.floorV = 0.75f;
            for (int i = 0; i < f.W*f.H; i++) { rgb[3*i] = 0.11f; rgb[3*i+1] = 0.14f; rgb[3*i+2] = 0.22f; }
            for (int oi = 0; oi < 2; oi++) {
                for (int i = 0; i < n*n*n; i++) cells[i] = coolOres[oi].mat;
                CHECK(pm_copy_buffer_to_texture3d_batch(d, src, &desc, 1, c.blockGrid) == 1, "cool ore upload");
                c.blockStrength = 0;
                Out mOff = run_sun(d, seq, scene, &f, &c, rgb, &r, NULL);
                c.blockStrength = savedStrength;
                Out mOn = run_sun(d, seq, scene, &f, &c, rgb, &r, NULL);
                double mDiff = 0;
                for (int i = 0; i < f.W*f.H; i++) {
                    for (int k = 0; k < 3; k++) mDiff = fmax(mDiff, fabs(mOn.rgba[4*i+k] - mOff.rgba[4*i+k]));
                }
                CHECK(mDiff < 0.002, "moonlight stone on %s ore was tinted %.5f", coolOres[oi].name, mDiff);
                free_out(&mOff); free_out(&mOn);
            }
            c = savedCfg;
            memset(f.sky, 0, f.W*f.H);
            memset(f.blk, 8, f.W*f.H);
        }
        free(rgb);
        free_out(&plain);
        free_out(&ore);
        free_out(&rockOff);
        free_out(&rockOre);
        c.div = 4;
        Out medium = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        CHECK(!memcmp(base.rgba, medium.rgba, f.W*f.H*4*sizeof(float)), "Medium accepted colored light");
        printf("  %s block light %d: %d tinted, Off and Medium unchanged\n", mode_name(d), n, tinted);
        // A lava-lit wall crosses the 13 -> 14 packing boundary. Level 14
        // shares the same code as lava itself, but the wall must stay warm.
        c.div = 2;
        for (int i = 0; i < n*n*n; i++) cells[i] = 0x402573ffu;
        CHECK(pm_copy_buffer_to_texture3d_batch(d, src, &desc, 1, c.blockGrid) == 1, "lava light upload");
        memset(f.blk, 13, f.W*f.H);
        Out warm = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        memset(f.blk, 14, f.W*f.H);
        Out near = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        int wall = 0;
        for (int i = 0; i < f.W*f.H; i++) {
            if (warm.rgba[4*i] - warm.rgba[4*i+2] < 0.1) continue;
            wall++;
            CHECK(fabs(near.rgba[4*i] - warm.rgba[4*i]) < 0.002, "lava tint cut out at level 14");
        }
        CHECK(wall > 1000, "missing lava-lit wall");
        // With AO enabled, the 13 -> 14 boundary must stay continuous in creases too.
        g_aoMode = 2;
        memset(f.blk, 13, f.W*f.H);
        Out warmAo = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        memset(f.blk, 14, f.W*f.H);
        Out nearAo = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        g_aoMode = 0;
        double aoJump = 0;
        for (int i = 0; i < f.W*f.H; i++) {
            if (warmAo.rgba[4*i] - warmAo.rgba[4*i+2] < 0.1) continue;
            aoJump = fmax(aoJump, fabs(nearAo.rgba[4*i] - warmAo.rgba[4*i]));
        }
        CHECK(aoJump < 0.005, "lava AO crease jump at level 13 -> 14 (%.5f)", aoJump);
        free_out(&warmAo); free_out(&nearAo);
        // Untagged receivers must keep the same tint at level 14.
        for (int i = 0; i < n*n*n; i++) cells[i] = 0x002573ffu;
        CHECK(pm_copy_buffer_to_texture3d_batch(d, src, &desc, 1, c.blockGrid) == 1, "receiver upload");
        Out partial = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        CHECK(!memcmp(partial.rgba, near.rgba, f.W*f.H*4*sizeof(float)), "receiver lost tint at level 14");
        free_out(&partial);
        // Only tagged emitters keep vanilla RGB.
        for (int i = 0; i < n*n*n; i++) cells[i] = 0x802573ffu;
        CHECK(pm_copy_buffer_to_texture3d_batch(d, src, &desc, 1, c.blockGrid) == 1, "lava source upload");
        memset(f.blk, 15, f.W*f.H);
        Out lava = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        c.blockStrength = 0;
        Out reference = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        CHECK(!memcmp(lava.rgba, reference.rgba, f.W*f.H*4*sizeof(float)), "lava tinted itself");
        printf("  %s lava: %d wall pixels continuous, source unchanged\n", mode_name(d), wall);
        free_out(&warm); free_out(&near); free_out(&lava); free_out(&reference);
        memset(f.blk, 8, f.W*f.H);
        free_out(&base); free_out(&off); free_out(&on); free_out(&medium);
        pm_release(src); pm_release(c.blockGrid);
    }
    free_frame(&f);
}

static void test_rain_tier(PMDevice *d, uint64_t *seq, Scene *scene, int taps) {
    Frame f; Cam cam = { { -4.5, 66.5, 3.5 }, 0.0, -23.0, 85.0 };
    make_frame(&f, 960, 640, &cam, 0, 0);
    SunCfg c = default_cfg(); c.taps = taps;
    int r = 0;
    Out dry = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
    // Mark only the negative X half as rainy. Shadow heights must survive the extra bit.
    for (int z = 0; z < 512; z++) for (int x = 256; x < 512; x++) {
        if (g_height[z * 512 + x]) g_height[z * 512 + x] |= 0x8000;
    }
    Scene marked = upload_scene(d, seq);
    for (int i = 0; i < 512 * 512; i++) g_height[i] &= 0x7fff;
    Out clear = run_sun(d, seq, &marked, &f, &c, NULL, &r, NULL);
    CHECK(!memcmp(clear.rgba, dry.rgba, f.W * f.H * 4 * sizeof(float)), "rain bit changed clear weather");
    c.rain = 1;
    Out wet = run_sun(d, seq, &marked, &f, &c, NULL, &r, NULL);
    c.rainSeconds = 0.19f;
    Out later = run_sun(d, seq, &marked, &f, &c, NULL, &r, NULL);
    assert_finite(&wet, "rain");
    int changed = 0, animated = 0, leaks = 0, covered = 0;
    for (int i = 0; i < f.W * f.H; i++) {
        if (!is_floor(&f, i)) continue;
        double *q = &f.hit[i * 3];
        int x = (int)floor(q[0]) + g_win[0], z = (int)floor(q[2]) + g_win[2];
        double top = g_height[(z & 511) * 512 + (x & 511)] - 1.0;
        int diff = memcmp(wet.rgba + 4*i, dry.rgba + 4*i, 3 * sizeof(float)) != 0;
        if (x >= 0 || top > q[1] + 0.1) {
            covered += x < 0;
            leaks += diff;
        } else {
            changed += diff;
            animated += memcmp(wet.rgba + 4*i, later.rgba + 4*i, 3 * sizeof(float)) != 0;
        }
    }
    printf("  %s rain (%d taps): %d wet, %d animated, %d covered, %d leaks\n", mode_name(d), taps, changed, animated, covered, leaks);
    CHECK(r && changed > 100 && animated > 0 && covered > 0 && !leaks, "rain exposure or animation");
    // Change only the colour of the geometry above the floor. A sky tint
    // alone cannot carry that change to the floor, a reflected ray can.
    size_t count = (size_t)f.W * f.H;
    float *rgb = malloc(count * 3 * sizeof(float));
    for (size_t i = 0; i < count; ++i) {
        bool above = f.depth[i] > 0 && f.hit[i * 3 + 1] > 64.05;
        rgb[3*i] = above ? 1.0f : 0.5f;
        rgb[3*i+1] = rgb[3*i+2] = above ? 0.0f : 0.5f;
    }
    Out red = run_sun(d, seq, &marked, &f, &c, rgb, &r, NULL);
    free(rgb);
    int reflected = 0;
    for (int i = 0; i < f.W * f.H; ++i) {
        if (is_floor(&f, i) && red.rgba[4*i] > later.rgba[4*i] + 0.004f && red.rgba[4*i+1] < later.rgba[4*i+1] - 0.004f) reflected++;
    }
    CHECK(reflected > 50, "missing scene reflection: %d floor pixels", reflected);
    free_out(&red);
    // Emissive texels must not darken or acquire a cold highlight.
    memset(f.blk, 15, count);
    Out brightWet = run_sun(d, seq, &marked, &f, &c, NULL, &r, NULL);
    c.rain = 0;
    Out brightDry = run_sun(d, seq, &marked, &f, &c, NULL, &r, NULL);
    CHECK(!memcmp(brightDry.rgba, brightWet.rgba, count * 4 * sizeof(float)), "rain changed emissive lighting");
    free_out(&brightWet); free_out(&brightDry);
    free_out(&dry); free_out(&clear); free_out(&wet); free_out(&later);
    free_scene(&marked); free_frame(&f);
}

static void test_rain(PMDevice *d, uint64_t *seq, Scene *scene) {
    test_rain_tier(d, seq, scene, 12);
    test_rain_tier(d, seq, scene, 16);
}

static void test_relight(PMDevice *d, uint64_t *seq, Scene *scene, int scale) {
    Frame f; Cam cam = stage_cam();
    make_frame(&f, 480 * scale, 320 * scale, &cam, 0, 0);
    SunCfg c = default_cfg();
    set_light_elevation(&c, 35.0, 90.0);
    test_peter_panning(d, seq, scene, &f);
    const double L[3] = { c.light[0], c.light[1], c.light[2] };
    int W = f.W, H = f.H;
    signed char *cls = calloc((size_t)W * H, 1); // 1 lit floor, 2 shadowed floor, 0 other
    for (int i = 0; i < W * H; i++) {
        if (!is_floor(&f, i)) continue;
        double hx = f.hit[i * 3] + g_win[0], hz = f.hit[i * 3 + 2] + g_win[2];
        if (hz < -5.0 || hz > 5.0 || hx < -14.0 || hx > 14.0) continue;
        cls[i] = ref_shadow(&f.hit[i * 3], &f.nrm[i * 3], L, f.view[i]) ? 2 : 1;
    }
    // Keep interior pixels (the 7x7 neighborhood agrees).
    signed char *in = calloc((size_t)W * H, 1);
    for (int y = 3; y < H - 3; y++) for (int x = 3; x < W - 3; x++) {
        int i = y * W + x;
        if (!cls[i]) continue;
        int ok = 1;
        for (int dy = -3; dy <= 3 && ok; dy++) for (int dx = -3; dx <= 3; dx++) if (cls[(y + dy) * W + x + dx] != cls[i]) { ok = 0; break; }
        in[i] = ok ? cls[i] : 0;
    }
    double shade0[3] = { 0 };
    for (int variant = 0; variant < 4; variant++) {
        Frame g = f;
        g.sky = malloc((size_t)W * H); g.blk = malloc((size_t)W * H);
        memcpy(g.sky, f.sky, (size_t)W * H); memcpy(g.blk, f.blk, (size_t)W * H);
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            int i = y * W + x;
            if (variant == 1 && in[i] == 2) g.blk[i] = 8;
            if (variant == 2 && f.depth[i] > 0.0f && f.hit[i * 3] + g_win[0] < -2.0) g.sky[i] = 0;
            if (variant == 3 && f.depth[i] > 0.0f && f.hit[i * 3] + g_win[0] >= -2.0) g.sky[i] = 255;
        }
        int r = 0;
        Out o = run_sun(d, seq, scene, &g, &c, NULL, &r, NULL);
        CHECK(r == 1, "sun pass result %d", r);
        assert_finite(&o, "relight");
        double sumLit[3] = { 0 }, sumSh[3] = { 0 }; long nLit = 0, nSh = 0, changed = 0, sealed = 0;
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            int i = y * W + x;
            const float *p = &o.rgba[i * 4];
            if (variant == 2 && f.depth[i] > 0.0f && f.hit[i * 3] + g_win[0] < -2.5) { sealed++; changed += fabsf(p[0] - 0.5f) > 0.004f || fabsf(p[1] - 0.5f) > 0.004f || fabsf(p[2] - 0.5f) > 0.004f; }
            if ((variant == 2 || variant == 3) && f.hit[i * 3] + g_win[0] < -1.5) continue;
            if (in[i] == 1) { nLit++; for (int k = 0; k < 3; k++) sumLit[k] += p[k]; }
            if (in[i] == 2) { nSh++; for (int k = 0; k < 3; k++) sumSh[k] += p[k]; }
        }
        if (variant == 0) {
            CHECK(nLit > 100 && nSh > 100, "classes too small %ld %ld", nLit, nSh);
            for (int k = 0; k < 3; k++) { sumLit[k] /= nLit; sumSh[k] /= nSh; shade0[k] = sumSh[k]; }
            printf("  %s relight, open sky: sunlit floor (%.3f %.3f %.3f) is about the input 0.5 and warmer than the blue shadow (%.3f %.3f %.3f), lit : shadow about 2.5 to 3\n",
                   mode_name(d), sumLit[0], sumLit[1], sumLit[2], sumSh[0], sumSh[1], sumSh[2]);
            double lumL = 0.299 * sumLit[0] + 0.587 * sumLit[1] + 0.114 * sumLit[2], lumS = 0.299 * sumSh[0] + 0.587 * sumSh[1] + 0.114 * sumSh[2];
            CHECK(lumL > 0.3 && lumL < 0.65 && sumLit[0] / sumLit[2] > sumSh[0] / sumSh[2] + 0.15, "sunlit floor is not near the input and warmer than the shadow: %.3f %.3f %.3f", sumLit[0], sumLit[1], sumLit[2]);
            CHECK(lumL / lumS > 2.0 && lumL / lumS < 3.6 && sumSh[2] > sumSh[0] * 1.2, "shadow is not blue and 2 to 3.6 times darker: %.3f %.3f %.3f (ratio %.2f)", sumSh[0], sumSh[1], sumSh[2], lumL / lumS);
        } else if (variant == 1) {
            for (int k = 0; k < 3; k++) sumSh[k] /= nSh;
            printf("  %s relight, torch (block 8) inside the shadow: (%.3f %.3f %.3f) against (%.3f %.3f %.3f) without it, warm\n", mode_name(d), sumSh[0], sumSh[1], sumSh[2], shade0[0], shade0[1], shade0[2]);
            CHECK(nSh > 100 && sumSh[0] / sumSh[2] > shade0[0] / shade0[2] + 0.1 && sumSh[0] > 1.25 * shade0[0], "torch light is not kept (warmer, brighter) under shadow: %.3f %.3f %.3f", sumSh[0], sumSh[1], sumSh[2]);
        } else if (variant == 2) {
            printf("  %s relight, sky light 0 west of x -2: %ld pixels, %ld changed (must be 0); the open half is relit\n", mode_name(d), sealed, changed);
            CHECK(sealed > 3000 && changed == 0, "sky light 0 changed %ld of %ld pixels", changed, sealed);
            CHECK(nLit > 30 && fabs(sumLit[0] / nLit - 0.5) > 0.03, "the open half was not relit (%ld lit pixels, mean %.3f)", nLit, nLit ? sumLit[0] / nLit : 0.0);
        } else {
            long litSame = 0, litN = 0, shDark = 0, shN = 0;
            for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
                int i = y * W + x;
                if (in[i] && f.hit[i * 3] + g_win[0] < -1.5) continue;
                if (in[i] == 1) { litN++; litSame += fabsf(o.rgba[i * 4] - 0.5f) < 0.08f; }
                if (in[i] == 2) { shN++; shDark += o.rgba[i * 4] < 0.5f; }
            }
            printf("  %s relight, no light data: %ld/%ld lit pixels near the input, %ld/%ld shadowed pixels darker\n", mode_name(d), litSame, litN, shDark, shN);
            CHECK(litN > 30 && shN > 30, "the no-data half does not hold enough floor (%ld %ld)", litN, shN);
            CHECK(shDark * 100 >= shN * 98, "entity shadow wrong");
        }
        free_out(&o);
        free(g.sky); free(g.blk);
    }
    free(cls); free(in);
    {
        SunCfg n = default_cfg(); n.debug = 2;
        int r = 0;
        Out o = run_sun(d, seq, scene, &f, &n, NULL, &r, NULL);
        long cnt = 0, ok = 0;
        for (int i = 0; i < f.W * f.H; i++) {
            if (!is_floor(&f, i)) continue;
            cnt++; ok += fabsf(o.rgba[i * 4] - 0.5f) < 0.02f && fabsf(o.rgba[i * 4 + 1] - 1.0f) < 0.02f && fabsf(o.rgba[i * 4 + 2] - 0.5f) < 0.02f;
        }
        printf("  %s normals view: %ld/%ld floor pixels read (0, 1, 0)\n", mode_name(d), ok, cnt);
        CHECK(cnt > 10000 && ok * 100 >= cnt * 99, "floor normals wrong");
        free_out(&o);
    }
    {
        SunCfg lc = default_cfg(); lc.debug = 1; lc.flags = 1;
        set_light_elevation(&lc, 40.0, 200.0);
        int r = 0;
        Out o = run_sun(d, seq, scene, &f, &lc, NULL, &r, NULL);
        const double LL[3] = { lc.light[0], lc.light[1], lc.light[2] };
        long n = 0, lit = 0, dark = 0; double sum = 0;
        for (int i = 0; i < f.W * f.H; i++) {
            if (!is_floor(&f, i)) continue;
            double ro[3];
            for (int a = 0; a < 3; a++) ro[a] = f.hit[i * 3 + a] + (a == 1 ? 0.02 : 0.0);
            RefHit h = ref_trace(ro, LL, 400.0);
            if (!h.hit || h.id != 2) continue;
            n++; sum += o.rgba[i * 4];
            lit += o.rgba[i * 4] > 0.7f; dark += o.rgba[i * 4] < 0.3f;
        }
        printf("  %s leaves: %ld floor pixels under the leaf cluster, mean visibility %.2f, %ld lit and %ld dark (dappled)\n", mode_name(d), n, n ? sum / n : 0.0, lit, dark);
        CHECK(n > 100 && lit >= 1 && dark * 5 >= n && sum / n > 0.1 && sum / n < 0.6, "the leaves do not dapple (n %ld lit %ld dark %ld)", n, lit, dark);
        free_out(&o);
    }
    free_frame(&f);
}

// Leaf shadows come from the texture mask: a one block thick leaf layer (variant 64, the checker mask of slot 1) above the floor, sun at 30 degrees, seen from above;
// the visibility of each floor pixel must equal the CPU evaluation of the two mask lookups (entry and exit plane), apart from the penumbra at texel borders.
static int ref_leaf_mask(int slot, double u, double v) {
    int ix = (int)(u * 16.0), iy = (int)(v * 16.0);
    if (ix < 0) ix = 0; if (ix > 15) ix = 15; if (iy < 0) iy = 0; if (iy > 15) iy = 15;
    uint32_t m[256]; build_masks(m);
    return (m[slot * 8 + (iy >> 1)] >> (((iy & 1) << 4) + ix)) & 1;
}
static void test_flat_cover(PMDevice *d, uint64_t *seq) {
    build_flat_floor();
    for (int x = -12; x <= 12; x++) for (int z = -18; z <= -2; z++) put(x, 64, z, 27);
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    SunCfg c = default_cfg();
    set_light_elevation(&c, 7, 90);
    c.debug = 2;
    c.passes = 2;
    int bad = 0, count = 0, r = 0;
    for (int j = 0; j < 3; j++) {
        Cam cam = {{0.5 + 0.07*j, 65.6, 0}, 0, -10, 55};
        Frame f;
        g_flatCover = 1;
        make_frame(&f, 960, 540, &cam, 0, 0);
        g_flatCover = 0;
        Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
        for (int i = 0; i < f.W*f.H; i++) {
            if (fabs(f.hit[i*3+1] + g_win[1] - (64 + 1.0/64)) > 1e-6) continue;
            count++;
            if (o.rgba[4*i+1] < 0.99) bad++;
        }
        free_out(&o);
        free_frame(&f);
    }
    printf("  %s flat cover wrong normals %d/%d\n", mode_name(d), bad, count);
    CHECK(count > 10000 && !bad, "sunset flat cover changed face");
    free_scene(&scene);
}

static void test_leaf_wind(PMDevice *d, uint64_t *seq) {
    build_flat_floor();
    for (int x = 31; x <= 37; x++) for (int z = -3; z <= 3; z++) put(x, 65, z, 64);
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    Frame f;
    Cam cam = { { 29.5, 72.0, 6.0 }, 0.0, -55.0, 35.0 };
    make_frame(&f, 960, 640, &cam, 0, 0);
    SunCfg c = default_cfg();
    c.debug = 1;
    set_light_elevation(&c, 30.0, 90.0);
    int W = f.W, H = f.H, r = 0;
    // Keep the entire scene and camera fixed. Only the terrain wind block
    // changes. Both trace paths must move the dapple and ignore stale wind.
    uint8_t leaf = 128;
    CHECK(pm_wave_grid(d, &leaf, 1, 1), "wind grid");
    for (int tier = 1; tier <= 2; tier++) {
        g_aoMode = tier;
        c.div = tier == 1 ? 4 : 2;
        c.flags = 1 | 4 | 16;
        Out frames[6];
        for (int j = 0; j < 6; j++) {
            float t = (j & 1) ? 0.6f : 0.0f;
            float phase = -2.0f * M_PI * t / 4096.0f;
            float params[] = {1100*phase, 2250*phase, 3900*phase, 420*phase,
                              j < 2 ? 0.0f : j < 4 ? 0.5f : 1.5f, 1, 0, 0, 29.5f, 0, 6, 0};
            CHECK(pm_wave_params(d, params), "wind params");
            frames[j] = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
            CHECK(r == 1, "wind pass");
        }
        double change[3] = {0};
        int count = 0;
        for (int i = 0; i < W * H; i++) {
            if (!is_floor(&f, i)) continue;
            for (int k = 0; k < 3; k++)
                change[k] += fabs(frames[2*k].rgba[4*i] - frames[2*k+1].rgba[4*i]);
            count++;
        }
        printf("  %s wind tier %d: mean visibility change off %.5f, half %.5f, strong %.5f\n",
               mode_name(d), tier, change[0]/count, change[1]/count, change[2]/count);
        CHECK(change[0] == 0 && change[1] > 0.001 * count && change[2] > change[1], "wind response");
        c.flags &= ~16;
        Out still = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
        for (int i = 0; i < W * H; i++) if (is_floor(&f, i))
            CHECK(still.rgba[4*i] == frames[0].rgba[4*i], "stale wind moved floor shadow");
        free_out(&still);
        for (int j = 0; j < 6; j++) free_out(&frames[j]);
    }
    // Opaque leaves remove every hole in the mask. Only movement of the
    // canopy boundary can change the shadow on this strip of floor.
    c.opaqueLeaves = 1;
    c.flags = 7 | 16;
    c.passes = 2;
    c.taps = 16;
    c.debug = 0;
    set_light_elevation(&c, 60.0, 90.0);
    for (int solid = 0; solid <= 1; solid++) {
        if (solid) {
            free_scene(&scene);
            build_flat_floor();
            for (int x = 31; x <= 37; x++) for (int z = -3; z <= 3; z++) put(x, 65, z, 1);
            finish_scene();
            fill_heightmap();
            scene = upload_scene(d, seq);
        }
        double edge[2] = {0};
        int soft[2] = {0};
        for (int k = 0; k < 2; k++) {
            // Opposite gusts at the leading edge, centred on x=31, z=0.
            float p = (k ? 1 : -1) * M_PI_2;
            float q = 31.0 * 2 * M_PI / 256;
            float params[] = {p-5*q, p-11*q, p+3*q, M_PI_2-2*q, 1, 1, 0, 0, 29.5f, 0, 6, 0};
            CHECK(pm_wave_params(d, params), "edge wind params");
            Out frame = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
            int count = 0;
            for (int i = 0; i < W * H; i++) {
                if (!is_floor(&f, i)) continue;
                double x = f.hit[i*3] + g_win[0], z = f.hit[i*3+2] + g_win[2];
                if (fabs(x - (31.0 - 2.0 / sqrt(3.0))) < 0.15 && fabs(z) < 1.0) {
                    edge[k] += frame.rgba[4*i];
                    if (frame.rgba[4*i] > 0.25 && frame.rgba[4*i] < 0.49) soft[k]++;
                    count++;
                }
            }
            CHECK(r && count > 100, "canopy edge coverage %d", count);
            edge[k] /= count;
            free_out(&frame);
        }
        // The intermediate tones should move with the edge, not disappear
        // when the moving canopy crosses the original static voxel boundary.
        if (!solid) {
            printf("  %s penumbra pixels %d -> %d\n", mode_name(d), soft[0], soft[1]);
            CHECK(soft[0] > 100 && abs(soft[0] - soft[1]) < 0.15 * soft[0], "wind clipped the penumbra");
        }
        printf("  %s %s edge: %.5f -> %.5f\n", mode_name(d), solid ? "solid" : "opaque canopy", edge[0], edge[1]);
        if (solid) { CHECK(fabs(edge[1] - edge[0]) < 0.00001, "wind displaced a solid shadow"); }
        else { CHECK(edge[1] > edge[0] + 0.015, "outer shadow did not follow leaf wind"); }
    }
    g_aoMode = 0;
    pm_wave_params(d, NULL);
    pm_wave_grid(d, NULL, 0, 0);
    free_frame(&f);
    free_scene(&scene);
}

static void test_leaf_texture(PMDevice *d, uint64_t *seq) {
    build_flat_floor();
    for (int x = 31; x <= 37; x++) for (int z = -3; z <= 3; z++) put(x, 65, z, 64);
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    Frame f;
    Cam cam = { { 31.5, 72.0, 6.0 }, 0.0, -55.0, 70.0 };
    make_frame(&f, 480, 320, &cam, 0, 0);
    SunCfg c = default_cfg();
    c.debug = 1; c.flags = 1; c.tangent = 0.0005f;
    set_light_elevation(&c, 30.0, 90.0);
    int r = 0;
    Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
    CHECK(r == 1, "sun pass result %d", r);
    assert_finite(&o, "leaf texture");
    const double L[3] = { c.light[0], c.light[1], c.light[2] };
    int W = f.W, H = f.H;
    signed char *ref = calloc((size_t)W * H, 1); // 1 lit, 2 dappled dark
    for (int i = 0; i < W * H; i++) {
        if (!is_floor(&f, i)) continue;
        double wx = f.hit[i * 3] + g_win[0], wz = f.hit[i * 3 + 2] + g_win[2];
        if (wx > 30.8 || wx < 26.0 || fabs(wz) > 12.0) continue;
        // Plane crossings of the ray inside the leaf layer y 65..66: the two horizontal planes and every x face in between (the sun is along x).
        double y0 = f.hit[i * 3 + 1];
        double tA = (65.0 - y0) / L[1], tB = (66.0 - y0) / L[1];
        double ev[32]; int axis[32]; int ne = 0;
        ev[ne] = tA; axis[ne++] = 1; ev[ne] = tB; axis[ne++] = 1;
        double x1 = wx + L[0] * tA, x2 = wx + L[0] * tB;
        for (int xi = (int)floor(fmin(x1, x2)) + 1; xi <= (int)floor(fmax(x1, x2)); xi++) { ev[ne] = ((double)xi - wx) / L[0]; axis[ne++] = 0; }
        int solid = 0;
        for (int e = 0; e < ne; e++) {
            double qx = wx + L[0] * ev[e], qy = y0 + L[1] * ev[e], qz = wz + L[2] * ev[e];
            int leafA, leafB;
            if (axis[e] == 1) {
                int vx = (int)floor(qx), vz = (int)floor(qz);
                int inside = vx >= 31 && vx <= 37 && vz >= -3 && vz <= 3;
                leafA = inside && e == 0; leafB = inside && e == 1;   // entry plane of the layer's lower face, exit plane of its upper face
                if (!(leafA || leafB)) continue;
                solid |= ref_leaf_mask(1, qx - floor(qx), qz - floor(qz));
            } else {
                int vz = (int)floor(qz);
                int ia = (int)floor(qx - 0.5) >= 31 && (int)floor(qx - 0.5) <= 37 && vz >= -3 && vz <= 3;
                int ib = (int)floor(qx + 0.5) >= 31 && (int)floor(qx + 0.5) <= 37 && vz >= -3 && vz <= 3;
                if (!(ia || ib)) continue;
                solid |= ref_leaf_mask(1, qz - floor(qz), 1.0 - (qy - floor(qy)));
            }
        }
        ref[i] = solid ? 2 : 1;
        if (getenv("PM_DEBUG_LEAF") && i % 997 == 0) printf("   px %d wx %.2f wz %.2f y %.2f solid %d vis %.2f\n", i, wx, wz, f.hit[i * 3 + 1], solid, o.rgba[i * 4]);
    }
    long compared = 0, bad = 0, darkN = 0, litN = 0;
    for (int y = 3; y < H - 3; y++) for (int x = 3; x < W - 3; x++) {
        int i = y * W + x;
        if (!ref[i]) continue;
        int agree = 1;
        for (int dy = -2; dy <= 2 && agree; dy++) for (int dx = -2; dx <= 2; dx++) if (ref[(y + dy) * W + x + dx] != ref[i]) { agree = 0; break; }
        if (!agree) continue;
        compared++;
        float v = o.rgba[i * 4];
        if (ref[i] == 2) { darkN++; if (v > 0.3f) bad++; } else { litN++; if (v < 0.85f) bad++; }
    }
    printf("  %s leaf texture: %ld interior floor pixels (%ld dark, %ld lit by the mask) compared with the CPU mask lookups, %ld mismatches\n", mode_name(d), compared, darkN, litN, bad);
    CHECK(darkN > 300 && litN > 300, "the mask pattern is not visible (%ld dark, %ld lit)", darkN, litN);
    CHECK(bad * 100 <= compared, "the shadow does not follow the leaf texture (%ld of %ld pixels)", bad, compared);
    free(ref); free_out(&o); free_frame(&f); free_scene(&scene);
}

// The relight corrects the surface part of the framebuffer only: with the world color 0.5 everywhere and the fog color 0.5, out - 0.5 must scale with (1 - fog).
static void test_fog(PMDevice *d, uint64_t *seq, Scene *scene) {
    Frame f; Cam cam = stage_cam();
    make_frame(&f, 480, 320, &cam, 0, 0);
    SunCfg c0 = default_cfg(), c1 = default_cfg();
    set_light_elevation(&c0, 35.0, 90.0); set_light_elevation(&c1, 35.0, 90.0);
    c1.fogEnd = 70.0f;
    int r = 0;
    Out a = run_sun(d, seq, scene, &f, &c0, NULL, &r, NULL);
    Out b = run_sun(d, seq, scene, &f, &c1, NULL, &r, NULL);
    double o[3] = { cam.pos[0] - g_win[0], cam.pos[1] - g_win[1], cam.pos[2] - g_win[2] };
    long n = 0, ok = 0; double worst = 0;
    for (int i = 0; i < f.W * f.H; i++) {
        if (!is_floor(&f, i)) continue;
        double dx = f.hit[i * 3] - o[0], dy = f.hit[i * 3 + 1] - o[1], dz = f.hit[i * 3 + 2] - o[2];
        double dist = sqrt(dx * dx + dy * dy + dz * dz), fogF = fmin(fmax((dist - 35.0) / 35.0, 0.0), 1.0);
        if (fogF < 0.1 || fogF > 0.9) continue;
        double da = a.rgba[i * 4] - 0.5, db = b.rgba[i * 4] - 0.5;
        if (fabs(da) < 0.03) continue;
        n++;
        double err = fabs(db - (1.0 - fogF) * da);
        worst = fmax(worst, err);
        ok += err < 0.02;
    }
    printf("  %s fog: %ld relit floor pixels in the fog band, %ld keep the fog part untouched (worst error %.4f)\n", mode_name(d), n, ok, worst);
    CHECK(n > 300 && ok * 100 >= n * 98, "the fog contribution was changed by the relight");
    free_out(&a); free_out(&b);
    free_frame(&f);
}

// A thin sunlit pillar in front of a shaded floor: its pixels never inherit the shadow of the floor behind them.
// A thin lit pillar in front of a shadowed background, at every shadow resolution and at a frame size where the pillar is narrower than a shadow texel group:
// its face must keep the sunlit value (no borrowed shadow of the background).
static void test_thin(PMDevice *d, uint64_t *seq) {
    build_stage();
    for (int y = 64; y <= 80; y++) put(-6, y, 0, 1);
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    Cam cam = stage_cam();
    static const int sizes[3][2] = { { 480, 320 }, { 240, 160 }, { 160, 96 } };
    for (int div = 2; div <= 4; div += 2) {
        for (int k = 0; k < 3; k++) {
            Frame f;
            make_frame(&f, sizes[k][0], sizes[k][1], &cam, 0, 0);
            SunCfg c = default_cfg();
            c.debug = 1; c.flags = 1; c.div = div;
            set_light_elevation(&c, 35.0, 20.0); // from the camera side: the pillar's +z face is lit
            int r = 0;
            Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
            long n = 0, bad = 0;
            for (int i = 0; i < f.W * f.H; i++) {
                if (f.depth[i] <= 0.0f) continue;
                double hx = f.hit[i * 3] + g_win[0], hy = f.hit[i * 3 + 1], hz = f.hit[i * 3 + 2] + g_win[2];
                if (hy > 66.0 && hx > -6.01 && hx < -4.99 && fabs(hz - 1.0) < 0.01 && f.nrm[i * 3 + 2] > 0.5) { n++; bad += o.rgba[i * 4] < 0.9f; }
            }
            printf("  %s thin pillar (%dx%d, shadow divisor %d): %ld pixels on its sunlit face, %ld darkened\n", mode_name(d), f.W, f.H, div, n, bad);
            CHECK(n > 10 && bad == 0, "the pillar inherits a shadow (%ld of %ld, %dx%d divisor %d)", bad, n, f.W, f.H, div);
            free_out(&o); free_frame(&f);
        }
    }
    free_scene(&scene);
}

// The shadow of a lone leaf block on open ground, some blocks below it, seen from far above: whatever the coarse texels hit, it must not lose pieces as the camera moves.
static void test_lone_leaf_shadow(PMDevice *d, uint64_t *seq) {
    const double reach[6] = { 4.0, 7.0, 9.0, 11.0, 13.0, 20.0 };
    for (int div = 4; div >= 2; div -= 2) for (int jit = 0; jit <= 1; jit++) for (int k = 0; k < 6; k++) {
        build_stage();
        memset(g_vox, 0, VOL_BYTES);
        for (int z = -100; z < 100; z++) for (int x = -100; x < 100; x++) put(x, 63, z, 1);
        SunCfg c = default_cfg();
        c.debug = 1; c.flags = 1; c.div = div;
        set_light_elevation(&c, 40.0, 110.0);
        int h = (int)floor(reach[k] * c.light[1] + 0.5);
        put(0, 64 + h, 0, 2);
        finish_scene();
        fill_heightmap();
        Scene scene = upload_scene(d, seq);
        double mid = (h + 0.5) / c.light[1], cx = 0.5 - c.light[0] * mid, cz = 0.5 - c.light[2] * mid;
        double sum = 0.0, dev = 0.0, prev = -1.0; long n = 0, lit = 0;
        for (int i = 0; i < 24; i++) {
            Cam cam = { { cx + 0.5 + 0.037 * i, 64.0 + 52.0, cz + 30.0 - 0.11 * i }, 0.0, -60.0, 70.0 };
            Frame f;
            make_frame(&f, 640, 400, &cam, jit ? fmod(i * 0.5, 1.0) - 0.25 : 0.0, jit ? fmod(i / 3.0, 1.0) - 0.33 : 0.0);
            int r = 0;
            Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
            double s = 0.0; long m = 0;
            for (int q = 0; q < f.W * f.H; q++) {
                if (f.depth[q] <= 0.0f || f.nrm[q * 3 + 1] < 0.5f) continue;
                double x = f.hit[q * 3] + g_win[0] - cx, z = f.hit[q * 3 + 2] + g_win[2] - cz;
                if (fabs(f.hit[q * 3 + 1] - 64.0) > 0.01 || fabs(x) > 0.3 || fabs(z) > 0.3) continue;
                s += o.rgba[q * 4]; m++; lit += o.rgba[q * 4] > 0.75f;
            }
            if (m) { s /= m; sum += s; if (prev >= 0.0) dev = fmax(dev, fabs(s - prev)); prev = s; n += m; }
            free_out(&o); free_frame(&f);
        }
        printf("  %s lone leaf shadow, %s, %s, %.0f blocks below: mean light %.3f, largest step %.3f, %ld of %ld lit\n", mode_name(d), div == 4 ? "Medium" : "High", jit ? "jitter" : "no jitter", reach[k], sum / 24.0, dev, lit, n);
        CHECK(n > 100 && lit * 5 < n, "a leaf shadow loses pieces (%ld of %ld lit)", lit, n);
        free_scene(&scene);
    }
}

// A leaf layer above a solid slab: the floor under the slab stays fully dark whatever the leaf texture lets through (the leaf floor applies to foliage alone).
static void test_leaf_behind_solid(PMDevice *d, uint64_t *seq) {
    build_stage();
    for (int z = -12; z <= 2; z++) for (int x = -8; x <= 8; x++) put(x, 67, z, 2);
    for (int z = -12; z <= -2; z++) for (int x = -4; x <= 4; x++) put(x, 69, z, 1);
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    Frame f; Cam cam = stage_cam();
    make_frame(&f, 480, 320, &cam, 0, 0);
    SunCfg c = default_cfg();
    c.debug = 1; c.flags = 1;
    set_light_elevation(&c, 35.0, 200.0); // from behind the blockers (seen from the camera), so the shadowed floor stays visible
    float L[3] = { c.light[0], c.light[1], c.light[2] };
    int r = 0;
    Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
    double worst = 0.0;
    long n = 0, bad = 0;
    for (int i = 0; i < f.W * f.H; i++) {
        if (f.depth[i] <= 0.0f || f.nrm[i * 3 + 1] < 0.5f) continue;
        double hx = f.hit[i * 3] + g_win[0], hy = f.hit[i * 3 + 1], hz = f.hit[i * 3 + 2] + g_win[2];
        if (hy > 66.0) continue;
        double t = (69.5 - hy) / L[1];
        double qx = hx + L[0] * t, qz = hz + L[2] * t;
        double t2 = (67.5 - hy) / L[1];
        double lx = hx + L[0] * t2, lz = hz + L[2] * t2;
        if (qx > -3.0 && qx < 4.0 && qz > -11.0 && qz < -2.0 && lx > -7.0 && lx < 8.0 && lz > -11.0 && lz < 2.0) { n++; bad += o.rgba[i * 4] > 0.03f; worst = fmax(worst, o.rgba[i * 4]); }
    }
    printf("  %s leaf layer above a solid slab: %ld floor pixels behind both, %ld not fully dark, brightest %.3f\n", mode_name(d), n, bad, worst);
    CHECK(n > 100 && bad == 0, "foliage hides a solid blocker (%ld of %ld)", bad, n);
    free_out(&o); free_frame(&f); free_scene(&scene);
}

// Medium (quarter resolution, 12 taps) and Ultra (half resolution, 16 taps) must have the same tone: the mean relight factor of the lit,
// penumbra and shadowed pixels agrees (the filter only moves edges, it must not lift or darken a class).
static void test_tone_presets(PMDevice *d, uint64_t *seq, Scene *scene) {
    build_stage();
    free_scene(scene);
    *scene = upload_scene(d, seq);
    Frame f; Cam cam = stage_cam();
    make_frame(&f, 480, 320, &cam, 0, 0);
    double meanR[2][3] = {{0}}; long cnt[2][3] = {{0}};
    for (int preset = 0; preset < 2; preset++) {
        SunCfg c = default_cfg();
        set_light_elevation(&c, 40.0, 30.0);
        c.div = preset == 0 ? 4 : 2; c.taps = preset == 0 ? 12 : 16; c.passes = 2;
        int r = 0;
        c.debug = 1;
        Out ov = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        c.debug = 3;
        Out oR = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        for (int i = 0; i < f.W * f.H; i++) {
            if (f.depth[i] <= 0.0f) continue;
            float v = ov.rgba[i * 4];
            int cls = v > 0.95f ? 0 : (v < 0.05f ? 2 : 1);
            if (cls == 1) continue; // edges differ by design; the tone of the settled classes must not
            meanR[preset][cls] += oR.rgba[i * 4 + 1] * 2.0; cnt[preset][cls]++;
        }
        free_out(&ov); free_out(&oR);
    }
    for (int cls = 0; cls < 3; cls += 2) {
        double a = meanR[0][cls] / (double)(cnt[0][cls] ? cnt[0][cls] : 1), b = meanR[1][cls] / (double)(cnt[1][cls] ? cnt[1][cls] : 1);
        printf("  %s tone, %s pixels: relight factor Medium %.3f, High %.3f (%ld, %ld pixels)\n", mode_name(d), cls == 0 ? "lit" : "shadowed", a, b, cnt[0][cls], cnt[1][cls]);
        CHECK(cnt[0][cls] > 500 && cnt[1][cls] > 500, "tone classes too small");
        CHECK(fabs(a - b) < 0.04, "Medium and High differ in tone for %s pixels: %.3f against %.3f", cls == 0 ? "lit" : "shadowed", a, b);
    }
    free_frame(&f);
}

static void test_garbage(PMDevice *d, uint64_t *seq, Scene *scene) {
    Frame f; Cam cam = stage_cam();
    make_frame(&f, 160, 96, &cam, 0, 0);
    rng_state = 4242u;
    for (int i = 0; i < f.W * f.H; i++) {
        switch (rnd() % 9) {
            case 0: f.depth[i] = 0.0f; break;
            case 1: f.depth[i] = 1.0f; break;
            case 2: f.depth[i] = 1e-30f; break;
            case 3: f.depth[i] = 1e30f; break;
            case 4: f.depth[i] = NAN; break;
            case 5: f.depth[i] = INFINITY; break;
            case 6: f.depth[i] = -0.5f; break;
            default: f.depth[i] = (float)rndf() * 0.5f; break;
        }
        f.sky[i] = (uint8_t)(rnd() % 3 == 0 ? 255 : rnd() % 16);
        f.blk[i] = (uint8_t)(rnd() % 16);
    }
    SunCfg c = default_cfg();
    for (int variant = 0; variant < 4; variant++) {
        c.debug = variant;
        c.fogEnd = variant == 1 ? 3.0f : 1.0e6f;
        c.brightness = variant == 2 ? 5.0f : 0.5f;
        int r = 0;
        Out o = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        CHECK(r == 1, "sun pass result %d", r);
        assert_finite(&o, "garbage depth");
        // Rejected samples (depth not in (0, 1], by bit test) must come out exactly as the input; the counts are printed so a fast and a safe build (PM_SUN_SAFE) can be compared line by line.
        long badRej = 0, nRej = 0, nChanged = 0;
        for (int i = 0; i < f.W * f.H; i++) {
            uint32_t zb; memcpy(&zb, &f.depth[i], 4);
            bool valid = zb != 0u && zb <= 0x3f800000u;
            if (!valid && (fabsf(o.rgba[i * 4] - 0.5f) > 1.0e-3f || fabsf(o.rgba[i * 4 + 1] - 0.5f) > 1.0e-3f)) badRej++;
            if (!valid) nRej++;
            if (valid && fabsf(o.rgba[i * 4 + 1] - 0.5f) > 0.02f) nChanged++;
        }
        CHECK(badRej == 0, "garbage variant %d: %ld rejected samples were changed", variant, badRej);
        printf("  garbage variant %d: %ld rejected samples all unchanged, %ld valid pixels changed (green channel)\n", variant, nRej, nChanged);
        if (getenv("PM_GARBAGE_DUMP") && d->m4 == 0) {
            char nm[600]; snprintf(nm, sizeof nm, "%s.%d", getenv("PM_GARBAGE_DUMP"), variant);
            FILE *fp = fopen(nm, "wb");
            if (fp) { for (int i = 0; i < f.W * f.H * 4; i++) fputc((int)lrintf(fminf(fmaxf(o.rgba[i], 0.0f), 1.0f) * 255.0f), fp); fclose(fp); }
        }
        free_out(&o);
    }
    c = default_cfg(); c.sixteen = 0;
    Frame g; make_frame(&g, 160, 96, &cam, 0, 0);
    int r = 0;
    Out o8 = run_sun(d, seq, scene, &g, &c, NULL, &r, NULL);
    CHECK(r == 1, "RGBA8 sun pass result %d", r);
    long changed = 0;
    for (int i = 0; i < g.W * g.H; i++) if (g.depth[i] > 0.0f && fabsf(o8.rgba[i * 4] - 0.5f) > 0.02f) changed++;
    CHECK(changed > 500, "the RGBA8 relight changed only %ld pixels", changed);
    free_out(&o8);
    free_frame(&g);
    PMVoxDebugParams *vp = calloc(1, sizeof(PMVoxDebugParams));
    PMSunParams *sp = calloc(1, sizeof(PMSunParams));
    SunCfg c2 = default_cfg();
    fill_params(&f, &c2, vp, sp);
    MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:f.W height:f.H mipmapped:NO];
    cd.storageMode = MTLStorageModePrivate; cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:f.W height:f.H mipmapped:NO];
    dd.storageMode = MTLStorageModePrivate; dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    void *color = pm_retain([DEV_MTL(d) newTextureWithDescriptor:cd]);
    void *depth = pm_retain([DEV_MTL(d) newTextureWithDescriptor:dd]);
    assert(pm_shaders_light_pass(d, color, depth, 0) == 1);
    CHECK(pm_shaders_sun_pass(d, color, depth, scene->vol, scene->crs, scene->hgt, vp, 12, sp, (int)sizeof(*sp)) == 0, "a wrong voxel block size must be refused");
    CHECK(pm_shaders_sun_pass(d, color, depth, scene->vol, scene->crs, scene->hgt, vp, (int)sizeof(*vp), sp, 12) == 0, "a wrong sun block size must be refused");
    CHECK(pm_shaders_sun_pass(d, color, depth, scene->crs, scene->crs, scene->hgt, vp, (int)sizeof(*vp), sp, (int)sizeof(*sp)) == 0, "a wrong volume must be refused");
    CHECK(pm_shaders_sun_pass(d, color, depth, scene->vol, scene->crs, scene->vol, vp, (int)sizeof(*vp), sp, (int)sizeof(*sp)) == 0, "a wrong heightmap must be refused");
    sp->dims[0] = f.W + 1;
    CHECK(pm_shaders_sun_pass(d, color, depth, scene->vol, scene->crs, scene->hgt, vp, (int)sizeof(*vp), sp, (int)sizeof(*sp)) == 0, "a size mismatch must be refused");
    CHECK(pm_shaders_sun_pass(d, NULL, depth, scene->vol, scene->crs, scene->hgt, vp, (int)sizeof(*vp), sp, (int)sizeof(*sp)) == 0, "a null color must be refused");
    submit_and_wait(d, seq);
    printf("  %s garbage depth (NaN, inf, negative, tiny, huge), absurd fog and brightness, the RGBA8 world and refused calls: finite output, nothing encoded on refusal\n",
           mode_name(d));
    free(vp); free(sp);
    (void)0; // color and depth stay alive on purpose: releasing them here makes the next Metal 4 submit fail in this harness (not reproduced in the engine paths)
    free_frame(&f);
}

// ---- performance: 2560 x 1440 on a random terrain with trees ---------------------------------------------------------------------------

static double g_base = 64.0;
static double terrain_h(int wx, int wz) {
    return g_base + 9.0 * sin(wx * 0.045) * cos(wz * 0.06) + 4.0 * sin(0.11 * wx + 0.09 * wz);
}
static int g_imageMismatch;
static void test_perf(PMDevice *d, uint64_t *seq) {
    // Realistic by default (PM_SUN_SIMPLE=1 gives the old synthetic scene): the ground sits at volume y 128 like the real Overworld, the shape table is exercised (slabs,
    // stairs, posts), grass-like thin casters cover a share of the ground, the frame is ray cast at the full size (every pixel has its own depth, so silhouettes defeat the
    // shadow texel fast paths) and the light data varies (open sky, under canopy, torch light, entities without light data).
    int realistic = getenv("PM_SUN_SIMPLE") == NULL;
    g_base = realistic ? 128.0 : 64.0;
    memset(g_vox, 0, VOL_BYTES);
    for (int wz = -125; wz < 125; wz++) for (int wx = -125; wx < 125; wx++) {
        int h = (int)terrain_h(wx, wz);
        for (int y = (int)g_base - 24; y <= h; y++) put(wx, y, wz, 1);
    }
    rng_state = 777u;
    int trees = getenv("PM_SUN_TREES") ? atoi(getenv("PM_SUN_TREES")) : 400;
    for (int t = 0; t < trees; t++) {
        int tx = (int)(rndf() * 220.0) - 110, tz = (int)(rndf() * 220.0) - 110;
        int base = (int)terrain_h(tx, tz) + 1;
        for (int y = 0; y < 6; y++) put(tx, base + y, tz, 1);
        for (int dy = -2; dy <= 3; dy++) for (int dz = -3; dz <= 3; dz++) for (int dx = -3; dx <= 3; dx++) {
            if (dx * dx + dz * dz + dy * dy * 2 > 10) continue;
            if (!get(tx + dx, base + 5 + dy, tz + dz)) put(tx + dx, base + 5 + dy, tz + dz, 2);
        }
    }
    if (realistic) {
        for (int wz = -125; wz < 125; wz++) for (int wx = -125; wx < 125; wx++) {
            int r = (int)(rnd() % 100), h = (int)terrain_h(wx, wz);
            if (get(wx, h + 1, wz)) continue;
            if (r < 5) put(wx, h + 1, wz, 3 + (int)(rnd() % 60));
            else if (r < 30) put(wx, h + 1, wz, 62);
        }
        // Grass (id 26, empty for the shadow trace, drawn as crossed cutout quads by the CPU ray cast) on a share of the free ground cells, cutout leaves
        // (PM_SUN_GRASS_PCT, default 40; PM_SUN_NO_PLANTS=1 gives the phase 5 bench without plant and leaf silhouettes)
        g_plantQuads = getenv("PM_SUN_NO_PLANTS") == NULL;
        int gp = getenv("PM_SUN_GRASS_PCT") ? atoi(getenv("PM_SUN_GRASS_PCT")) : 40;
        if (g_plantQuads) for (int wz = -125; wz < 125; wz++) for (int wx = -125; wx < 125; wx++) {
            int h = (int)terrain_h(wx, wz);
            if ((int)(rnd() % 100) < gp && !get(wx, h + 1, wz)) put(wx, h + 1, wz, 26);
        }
    }
    if (getenv("PM_SUN_GRASS")) { // thin plant-like casters (a 1/2 block object, 1 high) on a share of the ground cells: many tiny depth discontinuities as in real grass
        int pct = atoi(getenv("PM_SUN_GRASS"));
        for (int wz = -125; wz < 125; wz++) for (int wx = -125; wx < 125; wx++) {
            if ((int)(rnd() % 100) >= pct) continue;
            int h = (int)terrain_h(wx, wz);
            if (!get(wx, h + 1, wz)) put(wx, h + 1, wz, 62);
        }
    }
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    Cam cam = { { 0.5, terrain_h(0, 0) + 4.0, 0.5 }, 35.0, -12.0, 70.0 };
    Frame small;
    int BIG = getenv("PM_SUN_BIG") != NULL; // 2940x1846, the render size seen on the M5
    int W = BIG ? 2940 : 2560, H = BIG ? 1846 : 1440;
    Frame f; memset(&f, 0, sizeof(f));
    if (realistic) {
        memset(&small, 0, sizeof(small));
        make_frame(&f, W, H, &cam, 0, 0);
        // varied light data: open sky, shade under canopy (sky 4..14), torch light, entities (no light data) in blocks of pixels
        for (size_t i = 0; i < (size_t)W * H; i++) {
            if (f.depth[i] <= 0.0f) continue;
            int x = (int)(i % (size_t)W), y = (int)(i / (size_t)W);
            // The light data comes in screen patches of 40 x 40 pixels (as in a real frame, where neighbours share their light); PM_SUN_NOISY_LIGHT=1 gives the
            // phase 5 bench's per pixel random light
            uint32_t h = !getenv("PM_SUN_NOISY_LIGHT") ? (uint32_t)((y / 40) * 1009 + x / 40) * 2654435761u : (uint32_t)i * 2654435761u; h ^= h >> 15;
            f.sky[i] = (h % 100) < 25 ? (uint8_t)(4 + (h >> 8) % 11) : 15;
            f.blk[i] = (h >> 16) % 100 < 6 ? (uint8_t)(1 + (h >> 20) % 14) : 0;
            if (((x / 64) + (y / 96)) % 17 == 0) f.sky[i] = 255;
            else if (getenv("PM_SUN_CAVE")) f.sky[i] = (uint8_t)((h >> 4) % 5); // a cave: sky light 0..4 everywhere (torch light and entities as above)
        }
    } else {
        make_frame(&small, BIG ? 1470 : 1280, BIG ? 923 : 720, &cam, 0, 0);
        f.W = W; f.H = H; f.cam = cam;
        f.depth = malloc((size_t)W * H * 4); f.sky = malloc((size_t)W * H); f.blk = calloc((size_t)W * H, 1);
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            size_t i = (size_t)y * W + x, j = (size_t)(y / 2) * small.W + x / 2;
            f.depth[i] = small.depth[j]; f.sky[i] = small.sky[j];
        }
        double vpD[16], invD[16];
        build_camera_matrices(&f, 0, 0, vpD, invD);
        for (int i = 0; i < 16; i++) { f.vp[i] = (float)vpD[i]; f.inv[i] = (float)invD[i]; }
    }
    if (getenv("PM_SUN_FAR")) {
        // PM_SUN_FAR=1: the same frame with the voxel window moved to z 0..256, so every visible receiver lies beyond the volume and takes the heightmap walk
        // (an upper bound of the cost of far terrain; the heightmap holds the terrain everywhere, trees and shapes only inside the window).
        free_scene(&scene);
        memset(g_vox, 0, VOL_BYTES);
        g_win[2] = 0;
        for (int wz = 0; wz < 125; wz++) for (int wx = -125; wx < 125; wx++) {
            int h = (int)terrain_h(wx, wz);
            for (int y = (int)g_base - 24; y <= h; y++) put(wx, y, wz, 1);
        }
        finish_scene();
        for (int wz = g_win[2] - 128; wz < g_win[2] - 128 + 512; wz++) for (int wx = g_win[0] - 128; wx < g_win[0] - 128 + 512; wx++)
            g_height[(wz & 511) * 512 + (wx & 511)] = (uint16_t)((int)terrain_h(wx, wz) + 2);
        scene = upload_scene(d, seq);
    }
    SunCfg c = default_cfg();
    const char *preset = getenv("PM_SUN_PRESET"); // medium or high: the game's settings (and AO mode) for that preset
    if (preset && !strcmp(preset, "medium")) { c.div = 4; c.taps = 12; c.passes = 2; }
    if (preset && !strcmp(preset, "high")) { c.div = 2; c.taps = 12; c.passes = 2; }  // High: half resolution, 12 taps
    if (preset && !strcmp(preset, "ultra")) { c.div = 2; c.taps = 16; c.passes = 2; } // Ultra: today's old High
    if (getenv("PM_SUN_TAPS")) c.taps = atoi(getenv("PM_SUN_TAPS"));
    if (getenv("PM_SUN_DIV")) c.div = atoi(getenv("PM_SUN_DIV"));
    if (getenv("PM_SUN_PASSES")) c.passes = atoi(getenv("PM_SUN_PASSES"));
    c.top = getenv("PM_SUN_TOP") ? atoi(getenv("PM_SUN_TOP")) : (int)g_base + 33;   // the highest column (77) plus the 20 block margin the Java side adds
    set_light_elevation(&c, getenv("PM_SUN_ELEV") ? atof(getenv("PM_SUN_ELEV")) : 35.0, 45.0);
    PMVoxDebugParams *vp = calloc(1, sizeof(PMVoxDebugParams));
    PMSunParams *sp = calloc(1, sizeof(PMSunParams));
    fill_params(&f, &c, vp, sp);
    sp->res[1] = 1.0f; sp->res[2] = (float)c.top; // leaf coverage on and the heightmap cut as the game sends them
    if (preset) sp->res[3] = !strcmp(preset, "medium") ? 1.0f : 2.0f;
    if (getenv("PM_SUN_AO")) sp->res[3] = (float)atoi(getenv("PM_SUN_AO")); // phase 5 AO: 1 Medium, 2 High
    if (getenv("PM_SUN_PERF_JIT")) { sp->jit[0] = 0.25f / W; sp->jit[1] = -0.5f / H; } // the cost of a MetalFX Temporal frame
    // PM_SUN_RGBA8=1 measures an 8-bit world target (the light data then goes in through an RGBA8 copy; no image compare)
    int rgba8 = getenv("PM_SUN_RGBA8") != NULL;
    MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:rgba8 ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatRGBA16Float width:W height:H mipmapped:NO];
    cd.storageMode = MTLStorageModePrivate; cd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:W height:H mipmapped:NO];
    dd.storageMode = MTLStorageModePrivate; dd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    void *color = pm_retain([DEV_MTL(d) newTextureWithDescriptor:cd]);
    void *depth = pm_retain([DEV_MTL(d) newTextureWithDescriptor:dd]);
    void *cbuf = pm_buffer_create(d, (size_t)W * H * 8);
    void *zbuf = pm_buffer_create(d, (size_t)W * H * 4);
    _Float16 *ch = pm_buffer_contents(cbuf);
    for (size_t i = 0; i < (size_t)W * H; i++) {
        ch[i * 4] = ch[i * 4 + 1] = ch[i * 4 + 2] = (_Float16)0.5f;
        if (f.depth[i] <= 0.0f) { ch[i * 4 + 3] = (_Float16)0.0f; continue; }
        if (f.sky[i] == 255) { ch[i * 4 + 3] = (_Float16)1.0f; continue; }
        int blk = f.blk[i], b3 = blk >= 14 ? 7 : (blk * 6 + 6) / 13;
        ch[i * 4 + 3] = (_Float16)((float)((f.sky[i] << 3) | b3) / 255.0f);
    }
    memcpy(pm_buffer_contents(zbuf), f.depth, (size_t)W * H * 4);
    if (rgba8) { // repack the half floats as RGBA8 in place (the buffer is twice as large as needed)
        uint8_t *b8 = pm_buffer_contents(cbuf);
        for (size_t i = 0; i < (size_t)W * H * 4; i++) { float v = (float)ch[i]; b8[i] = (uint8_t)((v < 0 ? 0 : (v > 1 ? 1 : v)) * 255.0f + 0.5f); }
    }
    pm_copy_buffer_to_texture(d, cbuf, 0, W * (rgba8 ? 4 : 8), H, color, 0, 0, 0, 0, W, H);
    pm_copy_buffer_to_texture(d, zbuf, 0, W * 4, H, depth, 0, 0, 0, 0, W, H);
    submit_and_wait(d, seq);
    // The light pass restores the alpha it consumed, so every sample starts from the original color with the packed light in alpha (restored outside the timed
    // region); otherwise only the first frame would see light data and the rest would take the no-light-data path.
#define RESTORE_COLOR() do { pm_copy_buffer_to_texture(d, cbuf, 0, W * (rgba8 ? 4 : 8), H, color, 0, 0, 0, 0, W, H); submit_and_wait(d, seq); } while (0)
    for (int i = 0; i < 3; i++) {
        RESTORE_COLOR();
        assert(pm_shaders_light_pass(d, color, depth, 0) == 1);
        assert(pm_shaders_sun_pass(d, color, depth, scene.vol, scene.crs, scene.hgt, vp, (int)sizeof(*vp), sp, (int)sizeof(*sp)) == 1);
        submit_and_wait(d, seq);
    }
    const int N = getenv("PM_SUN_N") ? atoi(getenv("PM_SUN_N")) : 20;
    double lightOnly = 0, tms[4] = { 0 };
    const int fl[4] = { 0, 1, 3, 7 };
    for (int pass = 0; pass < 5; pass++) {
        if (pass > 0) { sp->cfg[0] = (float)fl[pass - 1]; }
        double total = 0;
        for (int i = 0; i < N; i++) {
            RESTORE_COLOR();
            double t0 = CACurrentMediaTime();
            assert(pm_shaders_light_pass(d, color, depth, 0) == 1);
            if (pass > 0) assert(pm_shaders_sun_pass(d, color, depth, scene.vol, scene.crs, scene.hgt, vp, (int)sizeof(*vp), sp, (int)sizeof(*sp)) == 1);
            submit_and_wait(d, seq);
            total += CACurrentMediaTime() - t0;
        }
        double ms = total * 1000.0 / N;
        if (pass == 0) lightOnly = ms; else tms[pass - 1] = ms;
    }
    printf("  %s 2560x1440 random terrain with 400 trees, wall time per frame including submit and wait: light pass alone %.2f ms; sun pass added: no trace/contact/relight flags %.2f, trace %.2f, trace+contact %.2f, all %.2f ms\n",
           mode_name(d), lightOnly, tms[0] - lightOnly, tms[1] - lightOnly, tms[2] - lightOnly, tms[3] - lightOnly);
    int timing = pm_pass_timing_enable(d);
    if (timing) {
        sp->cfg[0] = getenv("PM_SUN_FLAGS") ? (float)atoi(getenv("PM_SUN_FLAGS")) : 7.0f;
        if (getenv("PM_SUN_DEBUG")) sp->cfg[3] = (float)atoi(getenv("PM_SUN_DEBUG"));
        char *buf = calloc(1, 1 << 16);
        for (int i = 0; i < 3; i++) {
            RESTORE_COLOR();
            assert(pm_shaders_light_pass(d, color, depth, 0) == 1);
            assert(pm_shaders_sun_pass(d, color, depth, scene.vol, scene.crs, scene.hgt, vp, (int)sizeof(*vp), sp, (int)sizeof(*sp)) == 1);
            submit_and_wait(d, seq);
        }
        pm_pass_timing_reset(d);
        pm_take_pass_timing(d, buf, 1 << 16);
        for (int i = 0; i < N; i++) {
            RESTORE_COLOR();
            assert(pm_shaders_light_pass(d, color, depth, 0) == 1);
            assert(pm_shaders_sun_pass(d, color, depth, scene.vol, scene.crs, scene.hgt, vp, (int)sizeof(*vp), sp, (int)sizeof(*sp)) == 1);
            submit_and_wait(d, seq);
        }
        usleep(200000);
        memset(buf, 0, 1 << 16);
        pm_take_pass_timing(d, buf, 1 << 16);
        printf("  %s GPU time per pass (all flags):\n", mode_name(d));
        char *save = NULL;
        double sumSpan = 0.0, filterSpan = 0.0, relightSpan = 0.0;
        for (char *line = strtok_r(buf, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
            char name[96]; unsigned long long cnt, vns, fns, sns;
            if (sscanf(line, "%95[^\t]\t%llu\t%llu\t%llu\t%llu", name, &cnt, &vns, &fns, &sns) == 5 && cnt > 0 && strstr(name, "Pure Metal")) {
                printf("    %-34s x%-3llu fragment %.3f ms  span %.3f ms\n", name, cnt, (double)fns / 1e6 / cnt, (double)sns / 1e6 / cnt);
                if (strstr(name, "sun filter")) filterSpan = (double)sns / 1e6 / cnt;
                if (strstr(name, "sun relight")) relightSpan = (double)sns / 1e6 / cnt;
                if (strstr(name, "sun ") || strstr(name, "light") || strstr(name, "Pure Metal ao")) sumSpan += (double)sns / 1e6 / (double)N;
            }
        }
        // The reported span of a pass is its own (exclusive) duration, not the time since an earlier start: the spans of one frame add up to no more than the frame's
        // wall time, and the cheap filter pass and the expensive relight pass report clearly different times.
        double wallFrame = tms[3];
        printf("  %s pass spans of one frame sum to %.2f ms against %.2f ms wall (sun passes with the light pass); filter %.3f, relight %.3f\n", mode_name(d), sumSpan, wallFrame, filterSpan, relightSpan);
        // GPU span timings are noisy: warnings only, so the image compare below always runs.
        if (!(sumSpan <= wallFrame * 1.15 + 0.3)) printf("  WARNING: pass spans look cumulative: %.2f ms of spans in a %.2f ms frame\n", sumSpan, wallFrame);
        if (!(filterSpan > 0.0 && relightSpan > 1.5 * filterSpan)) printf("  WARNING: pass spans do not tell a cheap pass (%.3f) from an expensive one (%.3f)\n", filterSpan, relightSpan);
        free(buf);
    } else {
        printf("  %s GPU pass counters unavailable\n", mode_name(d));
    }
    // Image compare (speed work must not change the picture): PM_SUN_DUMP=prefix writes the final world color (RGBA16F) and the visibility and AO debug views of
    // one frame of this bench; PM_SUN_REF=prefix compares them with the files of another build (tools/test_shaders_speed_compare.sh builds both).
    CHECK(!(rgba8 && getenv("PM_SUN_REF")), "PM_SUN_REF needs the RGBA16F world (unset PM_SUN_RGBA8)");
    if (!rgba8 && (getenv("PM_SUN_DUMP") || getenv("PM_SUN_REF"))) {
        const int views[3] = { 0, 1, 4 };
        const char *vname[3] = { "color", "vis", "ao" };
        void *rb = pm_buffer_create(d, (size_t)W * H * 8);
        for (int k = 0; k < 3; k++) {
            if (views[k] == 4 && sp->res[3] < 0.5f) continue;
            sp->cfg[0] = 7.0f; sp->cfg[3] = (float)views[k];
            RESTORE_COLOR();
            assert(pm_shaders_light_pass(d, color, depth, 0) == 1);
            assert(pm_shaders_sun_pass(d, color, depth, scene.vol, scene.crs, scene.hgt, vp, (int)sizeof(*vp), sp, (int)sizeof(*sp)) == 1);
            pm_copy_texture_to_buffer(d, color, 0, 0, 0, 0, W, H, rb, 0, W * 8);
            submit_and_wait(d, seq);
#ifdef PM_SUN_SPEC_REPORT
            // The compared build must run the optimized pipelines: the game's frame (view 0) uses the specialized filter (12 or 16 taps) and relight.
            if (getenv("PM_SUN_REF") && views[k] == 0) {
                printf("  %s specialized pipelines: filter %d, relight %d\n", mode_name(d), d->shSunSpecUsed & 1, (d->shSunSpecUsed >> 1) & 1);
                CHECK(d->shSunSpecUsed == 3, "the specialized filter or relight was not used (%d): the compare would test the generic pipelines", d->shSunSpecUsed);
            }
#endif
            const uint16_t *px = pm_buffer_contents(rb);
            char nm[1024];
            snprintf(nm, sizeof nm, "%s.%s.%s", getenv("PM_SUN_DUMP") ? getenv("PM_SUN_DUMP") : getenv("PM_SUN_REF"), d->m4 ? "m4" : "m3", vname[k]);
            if (getenv("PM_SUN_DUMP")) {
                FILE *fo = fopen(nm, "wb");
                CHECK(fo != NULL, "cannot write %s", nm);
                if (fo) { fwrite(px, 8, (size_t)W * H, fo); fclose(fo); }
                continue;
            }
            uint16_t *ref = malloc((size_t)W * H * 8);
            FILE *fi = fopen(nm, "rb");
            size_t got = fi ? fread(ref, 8, (size_t)W * H, fi) : 0;
            if (fi) fclose(fi);
            CHECK(got == (size_t)W * H, "reference %s missing or short", nm);
            if (got == (size_t)W * H) {
                if (realistic) {
                    size_t plants = 0, other = 0;
                    for (size_t i = 0; i < (size_t)W * H; ++i) {
                        if (!memcmp(px + 4*i, ref + 4*i, 8)) continue;
                        if (f.material[i] == 26 || f.material[i] == 27) plants++;
                        else {
                            if (other < 3) printf("    changed material %u at %zu,%zu hit %.5f %.5f %.5f\n", f.material[i], i%W, i/W, f.hit[3*i], f.hit[3*i+1], f.hit[3*i+2]);
                            other++;
                        }
                    }
                    printf("  %s %s changed pixels: %zu plants, %zu other\n", mode_name(d), vname[k], plants, other);
                }
                double maxAbs = 0.0; size_t diffHalf = 0, diff8 = 0, n8x = 0, nonFinite = 0;
                // PM_SUN_REF_MAXW=w compares only pixels nearer than view depth w (a change meant for far pixels must leave the near range as it was).
                double maxW = getenv("PM_SUN_REF_MAXW") && realistic ? atof(getenv("PM_SUN_REF_MAXW")) : 0.0;
                for (size_t i = 0; i < (size_t)W * H * 4; i++) {
                    if ((i & 3) == 3) continue; // alpha is not written by the sun pass
                    if (maxW > 0.0 && !(f.depth[i >> 2] > 0.0f && f.view[i >> 2] < maxW)) continue;
                    if (px[i] == ref[i]) continue;
                    static int nWhere = 0;
                    if (getenv("PM_SUN_REF_WHERE") && nWhere < 12 && fabs(half_to_float(px[i]) - half_to_float(ref[i])) > atof(getenv("PM_SUN_REF_WHERE"))) {
                        nWhere++;
                        size_t q = i >> 2; int x = (int)(q % (size_t)W), y = (int)(q / (size_t)W); double wmax = 0;
                        for (int dy = -8; dy <= 8; dy++) for (int dx = -8; dx <= 8; dx++) { int xx = x + dx, yy = y + dy; if (xx >= 0 && yy >= 0 && xx < W && yy < H) wmax = fmax(wmax, f.depth[(size_t)yy * W + xx] > 0 ? f.view[(size_t)yy * W + xx] : 1e9); }
                        printf("    diff at %d %d w %.2f, max w within 8 px %.2f, %.4f vs %.4f\n", x, y, f.view[q], wmax, half_to_float(px[i]), half_to_float(ref[i]));
                    }
                    diffHalf++;
                    float a = half_to_float(px[i]), b = half_to_float(ref[i]);
                    if (!isfinite(a) || !isfinite(b)) { nonFinite++; continue; } // a NaN would pass the distance tests below
                    double e = fabs((double)a - (double)b);
                    if (e > maxAbs) maxAbs = e;
                    float ca = a < 0 ? 0 : (a > 1 ? 1 : a), cb = b < 0 ? 0 : (b > 1 ? 1 : b);
                    int qa = (int)lrintf(ca * 255.0f), qb = (int)lrintf(cb * 255.0f);
                    if (qa != qb) { diff8++; if (abs(qa - qb) > 1) n8x++; }
                }
                printf("  %s image compare %-5s: %zu of %zu channels differ, max abs %.6f, %zu differ after 8-bit rounding (%zu by more than one step)\n",
                       mode_name(d), vname[k], diffHalf, (size_t)W * H * 3, maxAbs, diff8, n8x);
                // The 8-bit resolve adds a triangular dither of one step, so a difference far below one step (1/255) is invisible; two steps never pass.
                double tolAbs = getenv("PM_SUN_REF_TOL") ? atof(getenv("PM_SUN_REF_TOL")) : 0.0;
                CHECK(nonFinite == 0, "image %s: %zu differing channels are not finite in this build or the reference", vname[k], nonFinite);
                // Report every view on both backends before failing a strict comparison.
                if (n8x || maxAbs > tolAbs) g_imageMismatch = 1;
            }
            free(ref);
        }
        pm_release(rb);
    }
    free(vp); free(sp);
    pm_release(color); pm_release(depth); pm_release(cbuf); pm_release(zbuf);
    free_frame(&small);
    if (realistic) free_frame(&f); else { free(f.depth); free(f.sky); free(f.blk); }
    free_scene(&scene);
    g_win[2] = -128;
    g_plantQuads = 0; // the other tests (and the next device's) ray cast plain voxels
}

// Phase 7 cloud shadows in the relight (the specialized pipelines with function constant 14): a staged shadow map of transmittance 0 at strength 0.8 darkens the
// lit floor (direct light x 0.2) and leaves the shadowed floor (no direct light) as it was; without a staged map the relight is the plain one.
#ifdef PM_HAS_CLOUDS
static void test_cloud_shadow(PMDevice *d, uint64_t *seq, Scene *scene) {
    Frame f; Cam cam = stage_cam();
    make_frame(&f, 480, 320, &cam, 0, 0);
    SunCfg c = default_cfg();
    set_light_elevation(&c, 35.0, 90.0);
    const double L[3] = { c.light[0], c.light[1], c.light[2] };
    int W = f.W, H = f.H;
    int r = 0;
    Out a = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
    CHECK(r == 1, "sun pass result %d", r);
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float width:256 height:256 mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    void *map = pm_retain([DEV_MTL(d) newTextureWithDescriptor:td]);
    void *zero = pm_buffer_create(d, 256 * 256 * 2);
    memset(pm_buffer_contents(zero), 0, 256 * 256 * 2);
    pm_copy_buffer_to_texture(d, zero, 0, 256 * 2, 256, map, 0, 0, 0, 0, 256, 256);
    submit_and_wait(d, seq);
    void *old = d->shCloudShadowMap;
    PMCloudParams saved = d->shCloud;
    d->shCloudShadowMap = map;
    memset(&d->shCloud, 0, sizeof(d->shCloud));
    d->shCloud.slab[0] = 100.0f;
    d->shCloud.shadow[0] = -512.0f; d->shCloud.shadow[1] = -512.0f; d->shCloud.shadow[2] = 1.0f / 1024.0f; d->shCloud.shadow[3] = 0.8f;
    for (int i = 0; i < 3; i++) d->shCloud.shadowL[i] = (float)L[i];
    d->shCloudShadowReady = 1;
    d->shSunSpecUsed = 0;
    Out b = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
    CHECK(r == 1, "sun pass result with cloud shadows %d", r);
    CHECK(d->shSunSpecUsed & 4, "the cloud shadow relight pipeline was not used");
    assert_finite(&b, "cloud shadow relight");
    d->shCloudShadowReady = 0;
    d->shCloudShadowMap = old;
    d->shCloud = saved;
    double lit[2] = { 0 }, sh[2] = { 0 }; long nl = 0, ns = 0;
    for (int y = 3; y < H - 3; y++) for (int x = 3; x < W - 3; x++) {
        int i = y * W + x;
        if (!is_floor(&f, i)) continue;
        double hx = f.hit[i * 3] + g_win[0], hz = f.hit[i * 3 + 2] + g_win[2];
        if (hz < -5.0 || hz > 5.0 || hx < -14.0 || hx > 14.0) continue;
        double la = a.rgba[i * 4] + a.rgba[i * 4 + 1] + a.rgba[i * 4 + 2], lb = b.rgba[i * 4] + b.rgba[i * 4 + 1] + b.rgba[i * 4 + 2];
        if (ref_shadow(&f.hit[i * 3], &f.nrm[i * 3], L, f.view[i])) { sh[0] += la; sh[1] += lb; ns++; } else { lit[0] += la; lit[1] += lb; nl++; }
    }
    printf("  %s cloud shadow relight: lit floor %.4f -> %.4f (%ld px), shadowed floor %.4f -> %.4f (%ld px)\n", mode_name(d), lit[0] / nl, lit[1] / nl, nl,
           sh[0] / fmax(ns, 1), sh[1] / fmax(ns, 1), ns);
    CHECK(nl > 1000 && lit[1] < lit[0] * 0.9, "cloud shadows do not darken the lit floor");
    CHECK(ns == 0 || fabs(sh[1] - sh[0]) <= 0.02 * sh[0], "cloud shadows changed the shadowed floor");
    pm_release(map); pm_release(zero);
    free(a.rgba); free(b.rgba);
}
#endif

// Translate the rendered leaf cube relative to its unchanged voxel. Its three visible faces
// keep their original orientation throughout the sway, including the pixels along the creases.
static void test_waving_leaf_edges(PMDevice *d, uint64_t *seq) {
    memset(g_vox, 0, VOL_BYTES);
    put(0, 65, 0, 2);
    finish_scene();
    Scene scene = upload_scene(d, seq);
    Cam cam = { { 1.7, 66.7, 3.2 }, -28, -24, 38 };
    Frame f;
    make_frame(&f, 256, 200, &cam, 0, 0);
    SunCfg c = default_cfg();
    c.div = 2;
    c.debug = 2;
    c.flags |= 16;
    for (int phase = -1; phase <= 1; phase++) {
        f.cam = cam;
        f.cam.pos[0] += phase * 0.045;
        f.cam.pos[1] += phase * 0.012;
        f.cam.pos[2] += phase * 0.022;
        int res = 0, wrong = 0, count = 0;
        Out out = run_sun(d, seq, &scene, &f, &c, NULL, &res, NULL);
        for (int i = 0; i < f.W * f.H; i++) {
            if (!f.depth[i]) continue;
            count++;
            for (int k = 0; k < 3; k++) {
                if (fabs(out.rgba[i * 4 + k] - (0.5 + 0.5 * f.nrm[i * 3 + k])) > 0.1) { wrong++; break; }
            }
        }
        printf("  %s waving leaf shift %d: %d wrong-face pixels of %d\n", mode_name(d), phase, wrong, count);
        CHECK(res == 1 && count > 10000 && wrong <= (phase ? count / 1000 : 0), "waving leaf edge picked the wrong face");
        free_out(&out);
    }
    free_frame(&f);
    free_scene(&scene);
}

// Look through cutout holes at the shared face of two leaf blocks. Move the depth
// surface across the shared voxel plane while tracking the same pixels on screen.
static void test_waving_leaf_layers(PMDevice *d, uint64_t *seq) {
    memset(g_vox, 0, VOL_BYTES);
    put(0, 65, 0, 2);
    put(0, 65, 1, 2);
    finish_scene();
    uint32_t mask[256];
    build_masks(mask);
    g_leafCutMask = mask;
    g_plantQuads = 1;
    Cam cam = { { 1.15, 65.7, 3.8 }, -13, -4, 37 };
    Frame f;
    make_frame(&f, 320, 240, &cam, 0, 0);
    g_leafCutMask = NULL;
    g_plantQuads = 0;
    Scene scene = upload_scene(d, seq);
    SunCfg c = default_cfg();
    c.flags |= 16;
    c.debug = 1;
    int res = 0;
    Out rest = run_sun(d, seq, &scene, &f, &c, NULL, &res, NULL);
    CHECK(res == 1, "leaf layer baseline did not render");
    for (int phase = -1; phase <= 1; phase += 2) {
        f.cam.pos[2] = cam.pos[2] + phase * 0.025;
        Out moved = run_sun(d, seq, &scene, &f, &c, NULL, &res, NULL);
        int count = 0, changed = 0, interior = 0, interiorChanged = 0;
        for (int i = 0; i < f.W * f.H; i++) {
            const double *hit = f.hit + 3 * i;
            if (!f.depth[i] || fabs(hit[2] + g_win[2] - 1.0) > 1e-6) continue;
            bool pop = fabs(rest.rgba[4 * i] - moved.rgba[4 * i]) > 0.10;
            count++;
            changed += pop;
            // Keep the shared-plane result separate from the independent face-orientation ambiguity at corners.
            if (fabs(hit[0] - round(hit[0])) > 0.10 && fabs(hit[1] - round(hit[1])) > 0.10) {
                interior++;
                interiorChanged += pop;
            }
        }
        printf("  %s waving inner leaf face shift %d: %d / %d pixels changed visibility by >0.10 (%d / %d in the interior)\n",
               mode_name(d), phase, changed, count, interiorChanged, interior);
        CHECK(res == 1 && interior > 100 && interiorChanged == 0, "waving inner leaf face lost its blocker");
        free_out(&moved);
    }
    free_out(&rest);
    free_scene(&scene);
    free_frame(&f);
}

// ---- far terraces: shadow stability with camera distance -------------------------------------------------------------------------------
// A terraced hillside (1 block risers, 2 block treads, curving along x) rises away from the camera toward the sun, which stands low behind it: every tread is mostly
// in the shadow of the riser above it with a thin lit strip at its front edge (the in-game report: moving stripes while flying toward and away, and shadows that come
// and go with distance). The camera flies back along +z with the game's voxel window (8 chunks around the camera chunk), so the hill leaves the volume on the way
// and only the heightmap knows it. The frame is 960 x 600 at the pixel angle of 2940 x 1846 at fovy 70. Measured on the visibility view (after the filter):
// the mean visibility of the hill against the exact average of the same pixels (a CPU column walk of the heightfield) and the largest jump of that mean between
// two steps (the volume and heightmap handoff, checked). Shimmer (printed, not checked yet): the change of the visibility of the same world point between steps
// (the previous frame's pixel that saw it), the share that changes by more than 0.25 against exact point samples, the same for the final luminance of a grey
// world, and the change of the means of 4 x 4 block world patches (slow moire bands) against the exact patch means. PM_SUN_TERRACE_PGM=prefix writes the
// visibility view of the first two steps; PM_SUN_DIV and PM_SUN_PASSES override the Ultra settings.
static int g_terrZ0 = -40;
// A snow layer on a swaying leaf block moves with it, off the voxel and 1/16 grids (the voxels stay). Its top must stay one face: the face recovery for snow
// and slab edges once drew every 1/16 grid line and block border on it while the wind moved it.
static void test_swaying_snow(PMDevice *d, uint64_t *seq) {
    memset(g_vox, 0, VOL_BYTES);
    for (int x = -3; x <= 3; x++) for (int z = -3; z <= 3; z++) { put(x, 65, z, 2); put(x, 66, z, 3); }
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    long worst = 0, count = 0;
    for (int far = 0; far < 2; far++) {
        Cam cam = { { far ? 4.3 : 1.7, far ? 76.2 : 69.1, far ? 9.4 : 4.2 }, -24, -42, 50 };
        Frame f;
        make_frame(&f, 480, 320, &cam, 0, 0);
        SunCfg c = default_cfg();
        c.div = 2; c.taps = 16; c.passes = 2; c.debug = 2; c.flags |= 16;
        for (int phase = -8; phase <= 8; phase++) {
            f.cam = cam;
            f.cam.pos[0] += phase * 0.0061;
            f.cam.pos[1] += phase * 0.0017;
            f.cam.pos[2] += phase * 0.0029;
            int res = 0;
            Out out = run_sun(d, seq, &scene, &f, &c, NULL, &res, NULL);
            long wrong = 0; count = 0;
            for (int i = 0; i < f.W * f.H; i++) {
                if (!f.depth[i] || f.material[i] != 3 || f.nrm[i * 3 + 1] < 0.5) continue;
                count++;
                if (out.rgba[i * 4 + 1] < 0.9f) wrong++;
            }
            if (wrong > worst) worst = wrong;
            if (getenv("PM_SUN_SNOW_VERBOSE")) printf("    far %d phase %d: %ld of %ld\n", far, phase, wrong, count);
            free_out(&out);
            CHECK(res == 1 && count > 5000, "swaying snow: no snow in view");
        }
        free_frame(&f);
    }
    printf("  %s swaying snow on leaves: at most %ld snow top pixels take another face\n", mode_name(d), worst);
    CHECK(worst <= 60, "swaying snow: %ld top pixels take another face", worst);
    free_scene(&scene);
}
static int terrace_stalk(int wx, int wz);
static int g_terrStalks;
static int terrace_h_at(int wx, int wz) {
    double s = (double)(g_terrZ0 - wz) + 5.0 * sin(wx * 0.06) + 3.0 * sin(wx * 0.17 + 1.0);
    int st = terrace_stalk(wx, wz) ? 4 : 0;
    if (s < 0.0) return 128 + st;
    if (s > 50.0) s = 50.0;
    return 128 + (int)floor(s / 2.0) + st;
}
// The same from a table: the exact visibility walks ask for millions of columns.
static int terrace_h(int wx, int wz) {
    static int16_t *table;
    static int z0, stalks;
    if (wx < -512 || wx >= 512 || wz < -512 || wz >= 512) return terrace_h_at(wx, wz);
    if (!table || z0 != g_terrZ0 || stalks != g_terrStalks) {
        if (!table) table = malloc(1024 * 1024 * sizeof(int16_t));
        for (int z = 0; z < 1024; z++) for (int x = 0; x < 1024; x++) table[z * 1024 + x] = (int16_t)terrace_h_at(x - 512, z - 512);
        z0 = g_terrZ0; stalks = g_terrStalks;
    }
    return table[(wz + 512) * 1024 + wx + 512];
}
// Exact visibility of a world point on the heightfield (top block of column (x, z) is terrace_h): the ray toward the sun is blocked when it enters a column below its top.
static int terrace_lit(const double P[3], const double N[3], const double L[3]) {
    double o[3] = { P[0] + N[0] * 1e-4 + L[0] * 1e-4, P[1] + N[1] * 1e-4 + L[1] * 1e-4, P[2] + N[2] * 1e-4 + L[2] * 1e-4 };
    if (N[0] * L[0] + N[1] * L[1] + N[2] * L[2] <= 0.0) return 0;
    int cx = (int)floor(o[0]), cz = (int)floor(o[2]);
    if (o[1] < terrace_h(cx, cz) + 1.0) return 0;
    double dx = fabs(L[0]) < 1e-9 ? 1e-9 : L[0], dz = fabs(L[2]) < 1e-9 ? 1e-9 : L[2];
    int sx = dx > 0 ? 1 : -1, sz = dz > 0 ? 1 : -1;
    double tx = ((cx + (sx > 0)) - o[0]) / dx, tz = ((cz + (sz > 0)) - o[2]) / dz, ddx = fabs(1.0 / dx), ddz = fabs(1.0 / dz);
    for (int i = 0; i < 4000; i++) {
        double t;
        if (tx < tz) { t = tx; cx += sx; tx += ddx; } else { t = tz; cz += sz; tz += ddz; }
        double y = o[1] + L[1] * t;
        if (y >= 158.0) return 1; // above the highest column (terrace_h_at: 128 + 25 + 4, and its top)
        if (y < terrace_h(cx, cz) + 1.0) return 0;
    }
    return 1;
}
// Tree shaped casters (solid trunk 5 tall, a 5 x 5 x 2 crown and a 3 x 3 top) on the flat ground in front of the hill and on its lower steps (moving shadow flicker).
static int g_terrTrees = 0, g_terrGrass = 0;
static const int g_treeX[5] = { -26, -14, -2, 10, 22 }, g_treeZ[4] = { -30, -12, 6, -52 };
static void terrace_trees(int winX, int winZ) {
    for (int a = 0; a < 5; a++) for (int b = 0; b < 4; b++) {
        int tx = g_treeX[a] + (b & 1) * 5, tz = g_treeZ[b], base = terrace_h(tx, tz) + 1;
        if (tx < winX || tx >= winX + 256 || tz < winZ || tz >= winZ + 256) continue;
        for (int y = 0; y < 5; y++) put(tx, base + y, tz, 1);
        for (int y = 4; y <= 6; y++) for (int dz = -2; dz <= 2; dz++) for (int dx = -2; dx <= 2; dx++) {
            if (y == 6 && (abs(dx) > 1 || abs(dz) > 1)) continue;
            if (y < 6 && abs(dx) == 2 && abs(dz) == 2) continue;
            put(tx + dx, base + y, tz + dz, 1);
        }
    }
    finish_scene();
}
static void terrace_volume(int winX, int winZ) {
    g_win[0] = winX; g_win[2] = winZ;
    memset(g_vox, 0, VOL_BYTES);
    for (int wz = winZ; wz < winZ + 256; wz++) for (int wx = winX; wx < winX + 256; wx++) {
        int h = terrace_h(wx, wz);
        for (int y = 104; y <= h; y++) put(wx, y, wz, 1);
        if (g_terrGrass && ((wx * 7919u ^ wz * 12547u) % 10u) < 3u) put(wx, h + 1, wz, 26);
    }
    finish_scene();
    for (int wz = winZ - 128; wz < winZ - 128 + 512; wz++) for (int wx = winX - 128; wx < winX - 128 + 512; wx++)
        g_height[(wz & 511) * 512 + (wx & 511)] = (uint16_t)(terrace_h(wx, wz) + 2); // first free layer + 1
    if (g_terrTrees) terrace_trees(winX, winZ);
}
typedef struct { double avgBlock, worstJump, worstBias, meanIn, meanOut, truthIn, truthOut; long flips, samples, topN, topFlips, truthFlips, lumFlips, patchN, errN[2][2]; double err[2][2], lumChange, lumMean, patchVis, patchLum, patchTruth; } TerraceStats;
// The far slide (test_far_terraces): the camera 140 blocks before the hill's foot (all of it beyond the volume) moving a part of a pixel per step. 1: Medium, 2: Ultra.
static int g_terrSlide = 0;
static TerraceStats run_terraces(PMDevice *d, uint64_t *seq, double elev, int jitter, int verbose) {
    TerraceStats st; memset(&st, 0, sizeof(st));
    const int W = 960, H = 600;
    const double zoom = getenv("PM_SUN_TERRACE_ZOOM") ? atof(getenv("PM_SUN_TERRACE_ZOOM")) : 1.0; // _ZOOM: pixels per block against the game's 70 degree view at 1846 rows
    const double fovy = 2.0 * atan(tan(35.0 * M_PI / 180.0) * H / 1846.0 / zoom) * 180.0 / M_PI;
    SunCfg c = default_cfg();
    c.div = 2; c.taps = 16; c.passes = 2; // Ultra
    if (g_terrSlide == 1) { c.div = 4; c.taps = 12; c.passes = 2; }
    if (getenv("PM_SUN_DIV")) c.div = atoi(getenv("PM_SUN_DIV"));
    if (getenv("PM_SUN_PASSES")) c.passes = atoi(getenv("PM_SUN_PASSES"));
    if (getenv("PM_SUN_TAPS")) c.taps = atoi(getenv("PM_SUN_TAPS"));
    // PM_SUN_TERRACE_AO (the AO mode: 1 Medium, 2 High), _AZ (sun azimuth), _DZ and _DX (camera move per step in blocks; small values slide the hill by a part of
    // a pixel), _Z (camera distance from the hill's foot): the far hill as a preset shows it. PM_SUN_TERRACE_ELEV runs that one sun height only.
    const int aoWas = g_aoMode;
    if (g_terrSlide == 1) g_aoMode = 1;
    if (getenv("PM_SUN_TERRACE_AO")) g_aoMode = atoi(getenv("PM_SUN_TERRACE_AO"));
    c.debug = 1; c.flags = 3; c.top = 180; c.htop = 180;
    set_light_elevation(&c, elev, getenv("PM_SUN_TERRACE_AZ") ? atof(getenv("PM_SUN_TERRACE_AZ")) : 150.0);
    double L[3] = { c.light[0], c.light[1], c.light[2] };
    const int steps = getenv("PM_SUN_TERRACE_STEPS") ? atoi(getenv("PM_SUN_TERRACE_STEPS")) : (g_terrSlide ? 48 : 128);
    const double z0 = g_terrZ0 + (getenv("PM_SUN_TERRACE_Z") ? atof(getenv("PM_SUN_TERRACE_Z")) : (g_terrSlide ? 140.0 : 70.0)), dz = getenv("PM_SUN_TERRACE_DZ") ? atof(getenv("PM_SUN_TERRACE_DZ")) : (g_terrSlide ? 0.02 : 0.5);
    const double dxStep = getenv("PM_SUN_TERRACE_DX") ? atof(getenv("PM_SUN_TERRACE_DX")) : (g_terrSlide ? 0.013 : 0.0); // camera from 70 to 134 blocks before the hill's foot: the hill leaves the volume window by window on the way
    float *prev = NULL, *prevHit = NULL, *prevT = NULL, *prevL = NULL, prevVp[16];
    double prevPV[260], prevPN[260], prevPL[260], prevPT[260];
    double prevCam[3] = { 0, 0, 0 };
    double sumBlock = 0.0; long nBlock = 0;
    double prevMean = -1.0, sIn = 0, tIn = 0, sOut = 0, tOut = 0; int nIn = 0, nOut = 0;
    int curWin = 1 << 30;
    Scene scene; memset(&scene, 0, sizeof(scene));
    uint8_t *gameVox0 = g_vox;
    uint8_t *renderVox = malloc(VOL_BYTES);
    g_vox = renderVox;
    terrace_volume(-128, g_terrZ0 - 56);
    g_vox = gameVox0;
    for (int k = 0; k < steps; k++) {
        double camZ = z0 + dz * k;
        Cam cam = { { 0.5 + dxStep * k, 196.5, camZ }, 0.0, -20.0, fovy };
        int winZ = (((int)floor(camZ) >> 4) - 8) * 16;
        // The depth comes from a window holding the whole hill and the camera (built once); the sun pass then sees the game's window.
        uint8_t *gameVox = g_vox;
        g_vox = renderVox; g_win[0] = -128; g_win[2] = g_terrZ0 - 56;
        Frame f;
        double jx = 0.0, jy = 0.0;
        if (jitter) { jx = ((k * 5) % 8) / 8.0 - 0.4375; jy = ((k * 3) % 8) / 8.0 - 0.4375; }
        make_frame(&f, W, H, &cam, jx, jy);
        int rwz = g_win[2];
        g_vox = gameVox; g_win[2] = curWin;
        if (winZ != curWin) { terrace_volume(-128, winZ); if (scene.vol) free_scene(&scene); scene = upload_scene(d, seq); curWin = winZ; }
        int r = 0;
        Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
        CHECK(r == 1, "sun pass result %d", r);
        // The final color (the relight of a uniform grey world) for the luminance change.
        SunCfg cc = c; cc.debug = 0; cc.flags = 7;
        Out oc = run_sun(d, seq, &scene, &f, &cc, NULL, &r, NULL);
        float *lum = malloc((size_t)W * H * sizeof(float));
        for (int i = 0; i < W * H; i++) lum[i] = 0.299f * oc.rgba[i * 4] + 0.587f * oc.rgba[i * 4 + 1] + 0.114f * oc.rgba[i * 4 + 2];
        free_out(&oc);
        float *vis = malloc((size_t)W * H * sizeof(float)), *tv = malloc((size_t)W * H * sizeof(float));
        double sumV = 0, sumT = 0; long n = 0;
        double patchV[260] = { 0 }, patchN[260] = { 0 }, patchL[260] = { 0 }, patchT[260] = { 0 };
        int farEdge = g_terrZ0 - 50;
        (void)terrace_h(0, 0); // fills the height table before the rows run in parallel
        const Frame *fp = &f;
        const float *visIn = o.rgba;
        const double *Lp = L;
        dispatch_apply((size_t)H, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t row) {
            for (int i = (int)row * W; i < ((int)row + 1) * W; i++) {
                vis[i] = -1.0f; tv[i] = -1.0f;
                if (fp->depth[i] <= 0.0f) continue;
                double P[3] = { fp->hit[i * 3] - 128.0, fp->hit[i * 3 + 1], fp->hit[i * 3 + 2] + rwz };
                if (P[2] > g_terrZ0 + 0.5 || P[2] < farEdge || fabs(P[0]) > 40.0) continue;
                if (P[1] < 128.5) continue;
                vis[i] = visIn[i * 4];
                const double Nn[3] = { fp->nrm[i * 3], fp->nrm[i * 3 + 1], fp->nrm[i * 3 + 2] };
                tv[i] = (float)terrace_lit(P, Nn, Lp);
            }
        });
        for (int i = 0; i < W * H; i++) {
            if (tv[i] < 0.0f) continue;
            double P[3] = { f.hit[i * 3] - 128.0, f.hit[i * 3 + 1], f.hit[i * 3 + 2] + rwz };
            { int bx = (int)floor((P[0] + 40.0) / 4.0), bz = (int)floor((P[2] - farEdge) / 4.0); if (bx >= 0 && bx < 20 && bz >= 0 && bz < 13) { int b = bz * 20 + bx; patchV[b] += vis[i]; patchN[b] += 1.0; patchL[b] += lum[i]; patchT[b] += tv[i]; } }
            sumV += vis[i]; sumT += tv[i]; n++;
            int traced = (i % W) % c.div == 0 && (i / W) % c.div == 0, top = f.nrm[i * 3 + 1] > 0.5;
            st.errN[traced][top]++; st.err[traced][top] += fabs(vis[i] - tv[i]);
        }
        if (getenv("PM_SUN_TERRACE_PGM") && k < 2 && !jitter && elev > 25.0) { // PM_SUN_TERRACE_PGM=prefix: the visibility view of the first two steps as PGM files
            char path[512];
            snprintf(path, sizeof(path), "%s%d.pgm", getenv("PM_SUN_TERRACE_PGM"), k);
            FILE *pf = fopen(path, "wb");
            if (pf) {
                fprintf(pf, "P5 %d %d 255\n", W, H);
                for (int y = H - 1; y >= 0; y--) for (int x = 0; x < W; x++) { float v = o.rgba[(y * W + x) * 4]; fputc((int)(fminf(fmaxf(v, 0.0f), 1.0f) * 255.0f + 0.5f), pf); }
                fclose(pf);
            }
            snprintf(path, sizeof(path), "%sexact%d.pgm", getenv("PM_SUN_TERRACE_PGM"), k); // the exact point samples (grey: not on the hill)
            pf = fopen(path, "wb");
            if (pf) {
                fprintf(pf, "P5 %d %d 255\n", W, H);
                for (int y = H - 1; y >= 0; y--) for (int x = 0; x < W; x++) { float v = tv[y * W + x]; fputc(v < 0.0f ? 96 : (int)(v * 255.0f + 0.5f), pf); }
                fclose(pf);
            }
        }
        double mean = n ? sumV / n : 0, truth = n ? sumT / n : 0;
        // which part of the hill is in the volume
        int hillIn = (g_terrZ0 - 50) >= winZ;
        if (hillIn) { sIn += mean; tIn += truth; nIn++; } else { sOut += mean; tOut += truth; nOut++; }
        st.worstBias = fmax(st.worstBias, fabs(mean - truth));
        if (prevMean >= 0) st.worstJump = fmax(st.worstJump, fabs(mean - prevMean));
        if (verbose) printf("    cam z %.1f win z %d hill px %ld mean %.3f exact %.3f%s\n", camZ, winZ, n, mean, truth, hillIn ? "" : " (hill partly beyond the volume)");
        prevMean = mean;
        // Shimmer: the change of the visibility of the same world point (the previous frame's pixel that saw it, reprojected) from one step to the next.
        float *hitW = malloc((size_t)W * H * 3 * sizeof(float));
        for (int i = 0; i < W * H; i++) { hitW[i * 3] = (float)(f.hit[i * 3] - 128.0); hitW[i * 3 + 1] = (float)f.hit[i * 3 + 1]; hitW[i * 3 + 2] = (float)(f.hit[i * 3 + 2] + rwz); }
        if (prev) {
            for (int i = 0; i < W * H; i++) {
                if (vis[i] < 0) continue;
                double Pr[3] = { hitW[i * 3] - prevCam[0], hitW[i * 3 + 1] - prevCam[1], hitW[i * 3 + 2] - prevCam[2] }, cl[4];
                for (int r2 = 0; r2 < 4; r2++) cl[r2] = prevVp[r2] * Pr[0] + prevVp[4 + r2] * Pr[1] + prevVp[8 + r2] * Pr[2] + prevVp[12 + r2];
                if (cl[3] <= 0.0) continue;
                int px = (int)floor((cl[0] / cl[3] + 1.0) * 0.5 * W), py = (int)floor((cl[1] / cl[3] + 1.0) * 0.5 * H);
                if (px < 0 || py < 0 || px >= W || py >= H) continue;
                int j = py * W + px;
                if (prev[j] < 0) continue;
                double e0 = prevHit[j * 3] - hitW[i * 3], e1 = prevHit[j * 3 + 1] - hitW[i * 3 + 1], e2 = prevHit[j * 3 + 2] - hitW[i * 3 + 2];
                if (e0 * e0 + e1 * e1 + e2 * e2 > 0.1 * 0.1) continue;
                double dv = fabs(vis[i] - prev[j]);
                double dl = fabs(lum[i] - prevL[j]);
                st.lumChange += dl; st.lumMean += lum[i];
                if (dl > 0.1 * fmax(lum[i], 0.05)) st.lumFlips++;
                sumBlock += dv; nBlock++;
                if (dv > 0.25) st.flips++;
                if (fabs(tv[i] - prevT[j]) > 0.25) st.truthFlips++;
                if (f.nrm[i * 3 + 1] > 0.5) { st.topN++; if (dv > 0.25) st.topFlips++; }
            }
            free(prev);
            free(prevHit);
            free(prevT);
            free(prevL);
        }
        // World patches of 4 x 4 blocks: the change of their mean visibility and luminance between steps (moire is a slow pattern moving over the hill).
        if (k > 0) for (int b = 0; b < 260; b++) {
            if (patchN[b] < 30 || prevPN[b] < 30) continue;
            st.patchVis += fabs(patchV[b] / patchN[b] - prevPV[b] / prevPN[b]);
            st.patchLum += fabs(patchL[b] / patchN[b] - prevPL[b] / prevPN[b]);
            st.patchTruth += fabs(patchT[b] / patchN[b] - prevPT[b] / prevPN[b]);
            st.patchN++;
        }
        memcpy(prevPV, patchV, sizeof(patchV)); memcpy(prevPN, patchN, sizeof(patchN)); memcpy(prevPL, patchL, sizeof(patchL)); memcpy(prevPT, patchT, sizeof(patchT));
        prevHit = hitW;
        prevT = tv;
        prevL = lum;
        for (int q = 0; q < 16; q++) prevVp[q] = f.vp[q];
        for (int q = 0; q < 3; q++) prevCam[q] = f.cam.pos[q];
        prev = vis;
        free_out(&o);
        free_frame(&f);
    }
    free(prev);
    free(prevHit);
    free(prevT);
    free(prevL);
    free(renderVox);
    free_scene(&scene);
    st.avgBlock = nBlock ? sumBlock / nBlock : 0;
    st.samples = nBlock;
    st.meanIn = nIn ? sIn / nIn : -1; st.truthIn = nIn ? tIn / nIn : -1;
    st.meanOut = nOut ? sOut / nOut : -1; st.truthOut = nOut ? tOut / nOut : -1;
    g_win[0] = -128; g_win[1] = 0; g_win[2] = -128;
    g_aoMode = aoWas;
    return st;
}
// Before the fix (7bbd71e), sun 30 degrees: in the volume 0.130, beyond it 0.239 (exact 0.116), worst step jump 0.098 (the hill brightened by about 0.1 each time
// the window moved past another chunk of it: the heightmap walk skipped the first 2.5 + 0.02 x distance blocks and let rays pass 1.35 below a column's top).
static void test_far_terraces(PMDevice *d, uint64_t *seq) {
    const double elevs[3] = { 30.0, 30.0, 18.0 };
    const int jit[3] = { 0, 1, 0 };
    for (int k = 0; k < (getenv("PM_SUN_TERRACE_ELEV") ? 1 : 3); k++) {
        const double elev = getenv("PM_SUN_TERRACE_ELEV") ? atof(getenv("PM_SUN_TERRACE_ELEV")) : elevs[k];
        TerraceStats s = run_terraces(d, seq, elev, jit[k], getenv("PM_SUN_TERRACE_VERBOSE") != NULL);
        printf("  %s far terraces, sun %.0f deg%s: world point change per step %.4f, %.2f %% flip by more than 0.25 (tops %.2f %% of %ld; exact point samples %.2f %%); hill mean in the volume %.3f (exact %.3f), beyond it %.3f (exact %.3f); worst step jump %.3f, worst bias %.3f; final luminance change %.4f of mean %.3f, %.2f %% change by more than 10 %%; 4x4 block patches: visibility change %.4f (exact %.4f), luminance change %.4f\n",
               mode_name(d), elev, jit[k] ? ", jittered" : "", s.avgBlock, s.samples ? 100.0 * s.flips / s.samples : 0.0, s.topN ? 100.0 * s.topFlips / s.topN : 0.0, s.topN, s.samples ? 100.0 * s.truthFlips / s.samples : 0.0, s.meanIn, s.truthIn, s.meanOut, s.truthOut, s.worstJump, s.worstBias,
               s.samples ? s.lumChange / s.samples : 0.0, s.samples ? s.lumMean / s.samples : 0.0, s.samples ? 100.0 * s.lumFlips / s.samples : 0.0,
               s.patchN ? s.patchVis / s.patchN : 0.0, s.patchN ? s.patchTruth / s.patchN : 0.0, s.patchN ? s.patchLum / s.patchN : 0.0);
        if (getenv("PM_SUN_TERRACE_VERBOSE")) printf("    mean distance from the exact point sample: traced pixels tops %.4f sides %.4f, other pixels tops %.4f sides %.4f\n",
            s.err[1][1] / fmax(s.errN[1][1], 1), s.err[1][0] / fmax(s.errN[1][0], 1), s.err[0][1] / fmax(s.errN[0][1], 1), s.err[0][0] / fmax(s.errN[0][0], 1));
        // The same hill shades the same inside the volume and beyond it (heightmap), and does not jump when the window moves.
        CHECK(fabs(s.meanOut - s.meanIn) < 0.03 && s.worstBias < 0.06, "far terraces: hill mean %.3f in the volume, %.3f beyond it (exact %.3f / %.3f)", s.meanIn, s.meanOut, s.truthIn, s.truthOut);
        if (!jit[k]) CHECK(s.worstJump < 0.03, "far terraces: the hill's mean visibility jumps by %.3f between two camera steps", s.worstJump);
    }
    // The far slide: the hill beyond the volume, the camera moving a part of a pixel per step. Its treads are lit along a strip one or two pixels wide, thinner
    // than a shadow texel. Before the fix every texel traced one point of its tread and the strip came and went as the grid slid: 2.66 % of the tread points
    // changed by more than 0.25 per step on Medium and 2.07 % on Ultra, against 0.63 % for exact point samples (the same hill inside the volume: 1.0 and 1.2 %).
    // Now 1.47 and 0.52 %. Skipped when the environment overrides the run.
    if (!getenv("PM_SUN_TERRACE_ELEV") && !getenv("PM_SUN_DIV")) for (int m = 1; m <= 2; m++) {
        g_terrSlide = m;
        TerraceStats s = run_terraces(d, seq, 30.0, 0, 0);
        g_terrSlide = 0;
        double tops = s.topN ? 100.0 * s.topFlips / s.topN : 0.0;
        printf("  %s far slide, %s: %.2f %% of the tread points change by more than 0.25 per step (exact point samples %.2f %% of all points); hill mean %.3f (exact %.3f); final luminance change %.4f, %.2f %% change by more than 10 %%\n",
               mode_name(d), m == 1 ? "Medium" : "Ultra", tops, s.samples ? 100.0 * s.truthFlips / s.samples : 0.0, s.meanOut, s.truthOut, s.samples ? s.lumChange / s.samples : 0.0, s.samples ? 100.0 * s.lumFlips / s.samples : 0.0);
        CHECK(tops < (m == 1 ? 2.0 : 1.2), "far slide: %.2f %% of the tread points of a hill beyond the volume flicker", tops);
        CHECK(fabs(s.meanOut - s.truthOut) < 0.04, "far slide: hill mean %.3f, exact %.3f", s.meanOut, s.truthOut);
    }
}

// The same ground inside the voxel window and beyond it, seen by the same camera: every lighting step must agree, or the window shows as a straight edge that
// moves 16 blocks at a time with the player. cover: the box table id on top of every column (0 none, 3 one snow layer, 6 a slab). PM_SUN_EDGE_ONLY=1 runs only this.
static int g_edgeFlat = 0;
static int edge_h(int wx, int wz) { return g_edgeFlat ? 140 : terrace_h(wx, wz); }
static void edge_volume(int winZ, int cover) {
    g_win[0] = -128; g_win[2] = winZ;
    memset(g_vox, 0, VOL_BYTES);
    for (int wz = winZ; wz < winZ + 256; wz++) for (int wx = -128; wx < 128; wx++) {
        int h = edge_h(wx, wz);
        for (int y = 104; y <= h; y++) put(wx, y, wz, 1);
        if (cover) put(wx, h + 1, wz, cover);
    }
    finish_scene();
    for (int wz = winZ - 128; wz < winZ + 384; wz++) for (int wx = -256; wx < 256; wx++)
        g_height[(wz & 511) * 512 + (wx & 511)] = (uint16_t)(edge_h(wx, wz) + 2 + (cover > 3 ? 1 : 0)); // like the game: the heightmap skips a thin snow layer
}
static void test_window_edge(PMDevice *d, uint64_t *seq) {
    const int covers[3] = { 0, 3, 6 };
    const char *names[3] = { "full blocks", "snow layer", "slab" };
    const int W = 960, H = 600;
    int bad = 0;
    for (int flat = 0; flat < 2; flat++) for (int az = 0; az < 2 - flat; az++) for (int k = 0; k < 3; k++) for (int e = 0; e < 3; e++) {
        g_edgeFlat = flat;
        const double elev = e == 0 ? 20.0 : (e == 1 ? 35.0 : 60.0);
        const int inZ = g_terrZ0 - 56, outZ = g_terrZ0 + 16;
        uint8_t *vox = g_vox;
        edge_volume(inZ, covers[k]);
        Cam cam = { { 0.5, 196.5, g_terrZ0 + 90.0 }, 0.0, -20.0, 2.0 * atan(tan(35.0 * M_PI / 180.0) * H / 1846.0) * 180.0 / M_PI };
        Frame f; make_frame(&f, W, H, &cam, 0, 0);
        Scene in = upload_scene(d, seq);
        SunCfg c = default_cfg();
        c.div = 2; c.taps = 16; c.passes = 2; c.top = c.htop = 180;
        set_light_elevation(&c, elev, az ? 150.0 : 30.0);
        double mean[2][4][2] = { 0 }; long n[2] = { 0 };
        Out o[2][4];
        const int dbg[4] = { 1, 2, 3, 0 }, flg[4] = { 3, 7, 7, 7 };
        int r = 0;
        for (int m = 0; m < 4; m++) { c.debug = dbg[m]; c.flags = flg[m]; o[0][m] = run_sun(d, seq, &in, &f, &c, NULL, &r, NULL); }
        edge_volume(outZ, covers[k]);
        Scene out = upload_scene(d, seq);
        for (int m = 0; m < 4; m++) { c.debug = dbg[m]; c.flags = flg[m]; o[1][m] = run_sun(d, seq, &out, &f, &c, NULL, &r, NULL); }
        for (int i = 0; i < W * H; i++) {
            if (f.depth[i] <= 0.0f) continue;
            double z = f.hit[i * 3 + 2] + inZ, x = f.hit[i * 3] - 128.0;
            if (z > outZ - 4 || z < inZ + 12 || fabs(x) > 60.0) continue;
            int side = f.nrm[i * 3 + 1] > 0.5 ? 0 : 1;
            n[side]++;
            for (int w = 0; w < 2; w++) for (int m = 0; m < 4; m++) mean[side][m][w] += o[w][m].rgba[i * 4 + 1];
        }
        for (int side = 0; side < 2; side++) if (n[side] > 500) {
            double *v = mean[side][0], *nr = mean[side][1], *R = mean[side][2], *col = mean[side][3];
            printf("  %s window edge, %s %s, sun %.0f%s, %s (%ld px): visibility %.3f in, %.3f beyond; normal %.3f / %.3f; ratio %.3f / %.3f; color %.3f / %.3f\n", mode_name(d),
                   flat ? "flat" : "hill", names[k], elev, az ? " behind" : "", side ? "sides" : "tops", n[side], v[0] / n[side], v[1] / n[side], nr[0] / n[side], nr[1] / n[side],
                   R[0] / n[side], R[1] / n[side], col[0] / n[side], col[1] / n[side]);
            if (fabs(col[0] - col[1]) >= 0.06 * fmax(col[0], col[1])) { bad++; printf("    ^ differs by %.1f %%\n", 100.0 * (col[1] / col[0] - 1.0)); }
        }
        for (int w = 0; w < 2; w++) for (int m = 0; m < 4; m++) free_out(&o[w][m]);
        free_scene(&in); free_scene(&out); free_frame(&f);
        g_vox = vox;
    }
    CHECK(bad == 0, "window edge: %d cases change brightness where the voxel window ends", bad);
    g_edgeFlat = 0;
    g_win[0] = -128; g_win[1] = 0; g_win[2] = -128;
}

// Grass plants on a terraced hillside, once inside the voxel shadow window and once beyond it (heightmap only,
// which omits plants), plus a camera stepping forward across the chunk boundary where the window moves over them.
static void plant_edge_volume(int winZ) {
    g_win[0] = -128; g_win[2] = winZ;
    memset(g_vox, 0, VOL_BYTES);
    for (int wz = winZ; wz < winZ + 256; wz++) for (int wx = -128; wx < 128; wx++) {
        int h = terrace_h(wx, wz);
        for (int y = 104; y <= h; y++) put(wx, y, wz, 1);
        if (((wx + wz) & 1) == 0) put(wx, h + 1, wz, 26);
    }
    finish_scene();
    for (int wz = winZ - 128; wz < winZ + 384; wz++) for (int wx = -256; wx < 256; wx++)
        g_height[(wz & 511) * 512 + (wx & 511)] = (uint16_t)(terrace_h(wx, wz) + 2);
}
// The window has just moved a chunk and its new strip is still loading (a few frames): the hillside in it must look as it did just before the move, not fully lit.
static void test_loading_strip(PMDevice *d, uint64_t *seq) {
    const int W = 960, H = 600, winZ = g_terrZ0 - 40, farZ = g_terrZ0 - 56;
    for (int e = 0; e < 2; e++) {
        g_edgeFlat = 0;
        edge_volume(farZ, 0);
        Cam cam = { { 0.5, 196.5, g_terrZ0 + 90.0 }, 0.0, -20.0, 2.0 * atan(tan(35.0 * M_PI / 180.0) * H / 1846.0) * 180.0 / M_PI };
        Frame f; make_frame(&f, W, H, &cam, 0, 0);
        SunCfg c = default_cfg();
        c.div = 2; c.taps = 16; c.passes = 2; c.top = c.htop = 180; c.debug = 1; c.flags = 3;
        set_light_elevation(&c, e ? 35.0 : 20.0, 150.0);
        double mean[4] = { 0 }; long n = 0;
        for (int k = 0; k < 4; k++) { // before the move, no column loaded, half of them loaded, all loaded
            edge_volume(k == 0 ? winZ + 16 : winZ, 0);
            Scene sc = upload_scene(d, seq);
            for (int cx = -8; cx < 8; cx++) if (k == 1 || (k == 2 && (cx & 1))) set_column_known(cx, winZ >> 4, 0);
            int r = 0;
            Out o = run_sun(d, seq, &sc, &f, &c, NULL, &r, NULL);
            for (int cx = -8; cx < 8; cx++) set_column_known(cx, winZ >> 4, 1);
            n = 0;
            for (int i = 0; i < W * H; i++) {
                double z = f.hit[i * 3 + 2] + farZ, x = f.hit[i * 3] - 128.0;
                if (f.depth[i] <= 0.0f || z < winZ + 1 || z > winZ + 15 || fabs(x) > 60.0) continue;
                mean[k] += o.rgba[i * 4 + 1]; n++;
            }
            free_out(&o); free_scene(&sc);
        }
        for (int k = 0; k < 4; k++) mean[k] /= n;
        printf("  %s loading strip, sun %d (%ld px): visibility %.3f before the window moves, %.3f loading, %.3f half loaded, %.3f loaded\n", mode_name(d), e ? 35 : 20, n, mean[0], mean[1], mean[2], mean[3]);
        CHECK(n > 5000 && fabs(mean[1] - mean[0]) < 0.02 && fabs(mean[2] - mean[0]) < 0.02, "loading strip: the new strip blinks (%.3f before, %.3f loading, %.3f half loaded)", mean[0], mean[1], mean[2]);
        free_frame(&f);
    }
    g_win[0] = -128; g_win[1] = 0; g_win[2] = -128;
}
// A camera crossing a chunk border over rolling hills with trees and rock pillars: every window state the Java side (VoxelWindow, VoxelFeed, HeightWindow) can
// produce on the way (before the move; the new strips zeroed and unknown; filled nearest first; only a corner column missing; all filled) is traced with the same
// camera, and no far pixel may be brighter than it is both before the move and after the loading ends (a flash of light). The corner column is in two strips: it
// once took the loaded strip beside the new one out of the volume too, and that strip's shadows changed and came back at every crossing (seen looking sideways).
// PM_SUN_CROSS_ONLY=1 runs only this, PM_SUN_CROSS_CASE=n one case, PM_SUN_CROSS_VERBOSE=1..3 prints the suns that flash, every sun, sample pixels.
static int16_t *g_crossTop;
static int cross_ground(int x, int z) { return 124 + (int)floor(9.0 * sin(x * 0.047) * cos(z * 0.039) + 5.0 * sin(x * 0.013 + z * 0.021) + 3.0 * sin(z * 0.11)); }
static uint32_t cross_hash(int x, int z) { uint32_t h = (uint32_t)x * 374761393u + (uint32_t)z * 668265263u; h = (h ^ (h >> 13)) * 1274126177u; return h ^ (h >> 16); }
static int cross_kind(int x, int z) { uint32_t h = cross_hash(x, z); return h % 61u == 0u ? 1 : (h % 1499u == 1u ? 2 : 0); }
static void cross_put(int wx, int wy, int wz, int id) {
    int lx = wx - g_win[0], lz = wz - g_win[2];
    if (lx < 0 || lx >= 256 || lz < 0 || lz >= 256) return;
    size_t i = tex_index(lx, wy, lz);
    if (id == 1 || g_vox[i] == 0) g_vox[i] = (uint8_t)id;
}
// unknownX / unknownZ: bit i = chunk i of the low x / low z strip is not loaded yet (its texture slot is zero and its filled bit clear).
static void cross_world(int winX, int winZ, unsigned unknownX, unsigned unknownZ, int hzeroX, int hzeroZ) {
    if (!g_crossTop) {
        g_crossTop = malloc(1024 * 1024 * sizeof(int16_t));
        for (int z = -512; z < 512; z++) for (int x = -512; x < 512; x++) g_crossTop[(z + 512) * 1024 + x + 512] = (int16_t)cross_ground(x, z);
        for (int z = -508; z < 508; z++) for (int x = -508; x < 508; x++) {
            int k = cross_kind(x, z), g = cross_ground(x, z);
            if (k == 1) { int16_t *t = &g_crossTop[(z + 512) * 1024 + x + 512]; if (*t < g + 5) *t = (int16_t)(g + 5); }
            if (k == 2) for (int dz = -1; dz <= 1; dz++) for (int dx = -1; dx <= 1; dx++) { int16_t *t = &g_crossTop[(z + dz + 512) * 1024 + x + dx + 512]; if (*t < g + 14) *t = (int16_t)(g + 14); }
        }
    }
    g_win[0] = winX; g_win[1] = 0; g_win[2] = winZ;
    memset(g_vox, 0, VOL_BYTES);
    for (int wz = winZ; wz < winZ + 256; wz++) for (int wx = winX; wx < winX + 256; wx++) {
        int g = cross_ground(wx, wz);
        for (int y = 96; y <= g; y++) put(wx, y, wz, 1);
    }
    for (int wz = winZ - 3; wz < winZ + 259; wz++) for (int wx = winX - 3; wx < winX + 259; wx++) {
        int k = cross_kind(wx, wz), g = cross_ground(wx, wz);
        if (k == 1) {
            for (int y = g + 1; y <= g + 5; y++) cross_put(wx, y, wz, 1);
            for (int y = g + 4; y <= g + 7; y++) { int r = y <= g + 5 ? 2 : 1; for (int dz = -r; dz <= r; dz++) for (int dx = -r; dx <= r; dx++) cross_put(wx + dx, y, wz + dz, 2); }
        } else if (k == 2) {
            for (int dz = -1; dz <= 1; dz++) for (int dx = -1; dx <= 1; dx++) for (int y = g - 2; y <= g + 14; y++) cross_put(wx + dx, y, wz + dz, 1);
        }
    }
    for (int i = 0; i < 16; i++) {
        if (unknownZ >> i & 1) for (int y = 0; y < VY; y++) for (int lz = 0; lz < 16; lz++) memset(&g_vox[tex_index(i * 16, y, lz)], 0, 16);
        if (unknownX >> i & 1) for (int y = 0; y < VY; y++) for (int lz = 0; lz < 16; lz++) memset(&g_vox[tex_index(0, y, i * 16 + lz)], 0, 16);
    }
    finish_scene();
    for (int i = 0; i < 16; i++) {
        if (unknownZ >> i & 1) set_column_known((winX >> 4) + i, winZ >> 4, 0);
        if (unknownX >> i & 1) set_column_known(winX >> 4, (winZ >> 4) + i, 0);
    }
    for (int wz = winZ - 128; wz < winZ + 384; wz++) for (int wx = winX - 128; wx < winX + 384; wx++) {
        int zero = (hzeroZ && wz < winZ - 112) || (hzeroX && wx < winX - 112); // the heightmap strip the window just reached: zeroed, its values come a few frames later
        g_height[(wz & 511) * 512 + (wx & 511)] = zero ? 0 : (uint16_t)(g_crossTop[(wz + 512) * 1024 + wx + 512] + 2);
    }
}
#define CROSS_STATES 5
typedef struct { long far, bright, dark, band, bandBright; double mean[CROSS_STATES], worst; } CrossStat;
static long test_window_cross_case(PMDevice *d, uint64_t *seq, int diag, double yaw, int high, int verbose) {
    const int W = 960, H = 600;
    const double camX = diag ? -0.01 : 8.5, camZ = -0.01;
    // The camera is in chunk (0 or -1 after a diagonal move, -1): the window was at -128, -128 before the move.
    const int win0X = -128, win0Z = -128, win1X = diag ? -144 : -128, win1Z = -144;
    // Nearest first: the columns next to the camera's own row or column load first.
    const unsigned none = 0xFFFFu, half = 0xF00Fu, one = 0x0001u;
    const unsigned unk[CROSS_STATES] = { 0u, none, half, one, 0u };
    Scene sc[CROSS_STATES]; uint32_t filled[CROSS_STATES][8];
    for (int k = 0; k < CROSS_STATES; k++) {
        cross_world(k == 0 ? win0X : win1X, k == 0 ? win0Z : win1Z, diag ? unk[k] : 0u, unk[k], diag && (k == 1 || k == 2), k == 1 || k == 2);
        sc[k] = upload_scene(d, seq);
        memcpy(filled[k], g_filled, sizeof(g_filled));
    }
    double yr = yaw * M_PI / 180.0;
    const int fwX = win1X + (int)lround(104.0 * sin(yr) / 16.0) * 16, fwZ = -128 + (int)lround(-104.0 * cos(yr) / 16.0) * 16;
    cross_world(fwX, fwZ, 0u, 0u, 0, 0);
    Cam cam = { { camX, cross_ground((int)floor(camX), -1) + (high ? 30.62 : 2.62), camZ }, yaw, high ? -18.0 : -4.0, 60.0 };
    Frame f; make_frame(&f, W, H, &cam, 0, 0);
    long total = 0;
    for (int mode = 0; mode < 2; mode++) for (int e = 0; e < 3; e++) for (int a = 0; a < 8; a++) {
        SunCfg c = default_cfg();
        c.div = 2; c.taps = 16; c.passes = 2; c.top = c.htop = 200;
        c.debug = mode ? 0 : 1; c.flags = mode ? 7 : 3;
        const double elev = e == 0 ? 10.0 : (e == 1 ? 25.0 : 45.0), az = 20.0 + 45.0 * a;
        set_light_elevation(&c, elev, az);
        Out o[CROSS_STATES];
        for (int k = 0; k < CROSS_STATES; k++) {
            g_win[0] = k == 0 ? win0X : win1X; g_win[2] = k == 0 ? win0Z : win1Z;
            memcpy(g_filled, filled[k], sizeof(g_filled));
            int r = 0;
            o[k] = run_sun(d, seq, &sc[k], &f, &c, NULL, &r, NULL);
        }
        CrossStat s; memset(&s, 0, sizeof(s));
        long hist[8] = { 0 };
        for (int i = 0; i < W * H; i++) {
            if (f.depth[i] <= 0.0f) continue;
            double x = f.hit[i * 3] + fwX - camX, z = f.hit[i * 3 + 2] + fwZ - camZ, dist = sqrt(x * x + z * z);
            if (dist < 40.0) continue;
            double v[CROSS_STATES];
            for (int k = 0; k < CROSS_STATES; k++) v[k] = mode ? (o[k].rgba[i * 4] + o[k].rgba[i * 4 + 1] + o[k].rgba[i * 4 + 2]) / 3.0 : o[k].rgba[i * 4 + 1];
            double hi = fmax(v[0], v[4]), lo = fmin(v[0], v[4]), tol = mode ? 0.04 : 0.2;
            int band = dist >= 96.0 && dist < 150.0;
            s.far++; s.band += band;
            for (int k = 0; k < CROSS_STATES; k++) if (band) s.mean[k] += v[k];
            double up = fmax(fmax(v[1], v[2]), v[3]) - hi, down = lo - fmin(fmin(v[1], v[2]), v[3]);
            if (up > tol && verbose > 2 && s.bright % 97 == 0) printf("      px world %.1f %.1f %.1f n %.0f %.0f %.0f: %.2f %.2f %.2f %.2f %.2f\n", f.hit[i * 3] + fwX, f.hit[i * 3 + 1], f.hit[i * 3 + 2] + fwZ, f.nrm[i * 3], f.nrm[i * 3 + 1], f.nrm[i * 3 + 2], v[0], v[1], v[2], v[3], v[4]);
            if (up > tol) { s.bright++; s.bandBright += band; int b = (int)(dist / 25.0); hist[b > 7 ? 7 : b]++; if (up > s.worst) s.worst = up; }
            if (down > tol) s.dark++;
        }
        for (int k = 0; k < CROSS_STATES; k++) { s.mean[k] /= s.band > 0 ? s.band : 1; free_out(&o[k]); }
        total += s.bright;
        if (verbose && (s.bright * 1000 > s.far || verbose > 1))
            printf("    %s sun %2.0f az %3.0f: %ld of %ld far px flash brighter (worst +%.2f; %ld of %ld in 96..150), %ld darker; band mean before %.3f, zeroed %.3f, half %.3f, one missing %.3f, loaded %.3f; by 25 blocks: %ld %ld %ld %ld %ld %ld %ld %ld\n",
                   mode ? "color" : "visibility", elev, az, s.bright, s.far, s.worst, s.bandBright, s.band, s.dark, s.mean[0], s.mean[1], s.mean[2], s.mean[3], s.mean[4],
                   hist[0], hist[1], hist[2], hist[3], hist[4], hist[5], hist[6], hist[7]);
    }
    for (int k = 0; k < CROSS_STATES; k++) free_scene(&sc[k]);
    free_frame(&f);
    return total;
}
static void test_window_cross(PMDevice *d, uint64_t *seq) {
    uint8_t *vox = g_vox;
    const int verbose = getenv("PM_SUN_CROSS_VERBOSE") ? atoi(getenv("PM_SUN_CROSS_VERBOSE")) : 0;
    const struct { int diag; double yaw; int high; const char *name; } cases[] = {
        { 0, 0.0, 0, "straight, looking ahead" }, { 0, 0.0, 1, "straight, looking ahead from above" }, { 0, 90.0, 1, "straight, looking sideways from above" },
        { 0, 180.0, 1, "straight, looking back from above" }, { 1, -45.0, 0, "diagonal, looking ahead" }, { 1, -45.0, 1, "diagonal, looking ahead from above" },
    };
    long total = 0;
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        if (getenv("PM_SUN_CROSS_CASE") && atoi(getenv("PM_SUN_CROSS_CASE")) != (int)i) continue;
        long n = test_window_cross_case(d, seq, cases[i].diag, cases[i].yaw, cases[i].high, verbose);
        printf("  %s chunk crossing, %s: %ld pixel flashes over 48 suns and views\n", mode_name(d), cases[i].name, n);
        total += n;
    }
    g_vox = vox;
    g_win[0] = -128; g_win[1] = 0; g_win[2] = -128;
    memset(g_filled, 0xFF, sizeof(g_filled));
    CHECK(total < 3000, "chunk crossing: %ld far pixels flash brighter than before and after while the new strip loads", total);
}
// Flat ground and a low sun ahead: a ridge at the edge of the loaded world shows up a chunk at a time and must not throw a shadow across the whole view at once.
// far: the z of its near side. The ridge in view distance keeps its shadow. PM_SUN_HORIZON_ONLY=1 runs only this.
static void horizon_heights(int ridgeZ) {
    for (int z = -256; z < 256; z++) for (int x = -256; x < 256; x++)
        g_height[(z & 511) * 512 + (x & 511)] = (uint16_t)((z <= ridgeZ && z > ridgeZ - 16 ? 170 : 128) + 2);
}
static void test_horizon_shadow(PMDevice *d, uint64_t *seq) {
    const int W = 960, H = 600;
    g_win[0] = -128; g_win[1] = 0; g_win[2] = -128;
    memset(g_vox, 0, VOL_BYTES);
    for (int z = -128; z < 128; z++) for (int x = -128; x < 128; x++) for (int y = 120; y <= 128; y++) put(x, y, z, 1);
    finish_scene();
    Cam cam = { { 0.5, 162.5, 0.0 }, 0.0, -20.0, 50.0 };
    Frame f; make_frame(&f, W, H, &cam, 0, 0);
    SunCfg c = default_cfg();
    c.div = 2; c.taps = 16; c.passes = 2; c.top = 130; c.htop = 175; c.debug = 1; c.flags = 3;
    set_light_elevation(&c, 6.5, 180.0);
    const int ridge[6] = { -1000, -240, -200, -190, -180, -115 }; // none, new at the edge, then coming closer
    double mean[6] = { 0 };
    for (int k = 0; k < 6; k++) {
        horizon_heights(ridge[k]);
        Scene sc = upload_scene(d, seq);
        int r = 0; long n = 0;
        Out o = run_sun(d, seq, &sc, &f, &c, NULL, &r, NULL);
        for (int i = 0; i < W * H; i++) {
            double z = f.hit[i * 3 + 2] - 128.0;
            if (f.depth[i] <= 0.0f || z > -20.0 || z < -60.0) continue;
            mean[k] += o.rgba[i * 4 + 1]; n++;
        }
        mean[k] /= n > 0 ? n : 1;
        free_out(&o); free_scene(&sc);
    }
    printf("  %s horizon shadow: visibility %.3f without a ridge, %.3f at 240, %.3f at 200, %.3f at 190, %.3f at 180, %.3f at 115 blocks\n", mode_name(d), mean[0], mean[1], mean[2],
           mean[3], mean[4], mean[5]);
    CHECK(mean[0] > 0.95 && fabs(mean[1] - mean[0]) < 0.02 && mean[2] < mean[0] - 0.02 && mean[3] < mean[2] && mean[4] < mean[3] && mean[2] - mean[4] < 0.5 && mean[5] < 0.1,
          "horizon shadow: %.3f, %.3f, %.3f, %.3f, %.3f, %.3f", mean[0], mean[1], mean[2], mean[3], mean[4], mean[5]);
    free_frame(&f);
}
static void test_plant_window_edge(PMDevice *d, uint64_t *seq) {
    const int W = 960, H = 600;
    const int savedPQ = g_plantQuads;
    g_plantQuads = 1;
    int bad = 0;
    const int inZ = g_terrZ0 - 56, outZ = g_terrZ0 + 16;
    plant_edge_volume(inZ);
    Cam cam = { { 0.5, 196.5, g_terrZ0 + 90.0 }, 0.0, -20.0, 2.0 * atan(tan(35.0 * M_PI / 180.0) * H / 1846.0) * 180.0 / M_PI };
    Frame f; make_frame(&f, W, H, &cam, 0, 0);
    Scene in = upload_scene(d, seq);
    plant_edge_volume(outZ);
    Scene out = upload_scene(d, seq);
    for (int az = 0; az < 2; az++) for (int e = 0; e < 2; e++) {
        const double elev = e == 0 ? 20.0 : 35.0;
        SunCfg c = default_cfg();
        c.div = 2; c.taps = 16; c.passes = 2; c.top = c.htop = 180;
        set_light_elevation(&c, elev, az ? 150.0 : 30.0);
        int r = 0;
        Out oiV, ooV, oiC, ooC;
        g_win[2] = inZ;
        c.debug = 1; c.flags = 3;
        oiV = run_sun(d, seq, &in, &f, &c, NULL, &r, NULL);
        c.debug = 0; c.flags = 7;
        oiC = run_sun(d, seq, &in, &f, &c, NULL, &r, NULL);
        g_win[2] = outZ;
        c.debug = 1; c.flags = 3;
        ooV = run_sun(d, seq, &out, &f, &c, NULL, &r, NULL);
        c.debug = 0; c.flags = 7;
        ooC = run_sun(d, seq, &out, &f, &c, NULL, &r, NULL);
        double visIn = 0.0, visOut = 0.0, colIn = 0.0, colOut = 0.0;
        long n = 0;
        for (int i = 0; i < W * H; i++) {
            if (f.depth[i] <= 0.0f || f.material[i] != 26) continue;
            double z = f.hit[i * 3 + 2] + inZ, x = f.hit[i * 3] - 128.0;
            if (z > outZ - 4 || z < inZ + 12 || fabs(x) > 60.0) continue;
            n++;
            visIn += oiV.rgba[i * 4 + 1];
            visOut += ooV.rgba[i * 4 + 1];
            colIn += oiC.rgba[i * 4 + 1];
            colOut += ooC.rgba[i * 4 + 1];
        }
        CHECK(n > 5000, "plant window edge: too few plant pixels (%ld)", n);
        double c0 = colIn / n, c1 = colOut / n;
        printf("  %s plant window edge, sun %.0f%s (%ld px): visibility %.3f in, %.3f beyond; color %.3f / %.3f (%.1f %%)\n",
               mode_name(d), elev, az ? " behind" : "", n, visIn / n, visOut / n, c0, c1, 100.0 * (c1 / fmax(c0, 1.0e-6) - 1.0));
        if (fabs(c0 - c1) >= 0.06 * fmax(c0, c1)) bad++;
        free_out(&oiV); free_out(&ooV); free_out(&oiC); free_out(&ooC);
    }
    free_scene(&in); free_scene(&out); free_frame(&f);
    // Moving camera crossing the chunk boundary so the hillside plants enter the voxel window.
    int baseChunkZ = (int)floor((g_terrZ0 + 98.0) / 16.0);
    int splitZ = (baseChunkZ - 8) * 16; // plants in [splitZ - 16, splitZ) enter the window when cam crosses baseChunkZ * 16
    double prevCol = -1.0, worstRel = 0.0;
    for (int step = 0; step < 6; step++) {
        double cz = baseChunkZ * 16.0 + 4.0 - step * 2.0; // crosses chunk edge at baseChunkZ * 16
        int camChunkZ = (int)floor(cz / 16.0);
        int winZ = (camChunkZ - 8) * 16;
        // Render geometry from a volume that covers the full hillside, shade with the camera's live window.
        plant_edge_volume(inZ);
        Cam sc = { { 0.5, 196.5, cz }, 0.0, -20.0, 2.0 * atan(tan(35.0 * M_PI / 180.0) * H / 1846.0) * 180.0 / M_PI };
        Frame sf; make_frame(&sf, W, H, &sc, 0, 0);
        plant_edge_volume(winZ);
        Scene ssc = upload_scene(d, seq);
        SunCfg c = default_cfg();
        c.div = 2; c.taps = 16; c.passes = 2; c.top = c.htop = 180;
        c.debug = 0; c.flags = 7;
        set_light_elevation(&c, 20.0, 150.0);
        int r = 0;
        Out so = run_sun(d, seq, &ssc, &sf, &c, NULL, &r, NULL);
        double col = 0.0; long n = 0;
        for (int i = 0; i < W * H; i++) {
            if (sf.depth[i] <= 0.0f || sf.material[i] != 26) continue;
            double z = sf.hit[i * 3 + 2] + inZ, x = sf.hit[i * 3] - 128.0;
            if (z < splitZ - 15.0 || z > splitZ - 1.0 || fabs(x) > 60.0) continue;
            col += so.rgba[i * 4 + 1]; n++;
        }
        if (n > 1000) {
            double cur = col / n;
            if (prevCol > 0.0) worstRel = fmax(worstRel, fabs(cur - prevCol) / fmax(cur, prevCol));
            prevCol = cur;
        }
        free_out(&so); free_scene(&ssc); free_frame(&sf);
    }
    printf("  %s plant window walk (crossing chunk edge): worst step change %.1f %%\n", mode_name(d), 100.0 * worstRel);
    if (worstRel >= 0.06) bad++;
    CHECK(bad == 0, "plant window edge: %d cases jump when the voxel window passes over plants", bad);
    g_plantQuads = savedPQ;
    g_win[0] = -128; g_win[1] = 0; g_win[2] = -128;
}

// A forest seen by one camera just before and just after the voxel window moves a chunk (low sun ahead): the far rows must not start casting leaf shadows at once.
static void test_canopy_step(PMDevice *d, uint64_t *seq) {
    const int W = 960, H = 600;
    for (int e = 0; e < 2; e++) {
        Out o[2]; Frame f; memset(&f, 0, sizeof(f));
        for (int w = 1; w >= 0; w--) { // the moved window first: it holds every tree the frame shows
            const int winZ = w ? -144 : -128;
            g_win[0] = -128; g_win[2] = winZ;
            memset(g_vox, 0, VOL_BYTES);
            for (int z = winZ; z < winZ + 256; z++) for (int x = -128; x < 128; x++) {
                for (int y = 120; y < 128; y++) put(x, y, z, 1);
                int tx = ((x % 9) + 9) % 9, tz = ((z % 9) + 9) % 9;
                if (tx == 4 && tz == 4) for (int y = 128; y < 133; y++) put(x, y, z, 1);
                if (abs(tx - 4) <= 2 && abs(tz - 4) <= 2) for (int y = 132; y < 136; y++) if (get(x, y, z) == 0) put(x, y, z, 2);
            }
            finish_scene();
            for (int z = winZ - 128; z < winZ + 384; z++) for (int x = -256; x < 256; x++)
                g_height[(z & 511) * 512 + (x & 511)] = (uint16_t)((((x % 9) + 9) % 9 == 4 && ((z % 9) + 9) % 9 == 4 ? 133 : 128) + 1); // trunks, no leaves
            if (w) {
                Cam cam = { { 0.5, 168.5, 0.0 }, 0.0, -22.0, 50.0 };
                make_frame(&f, W, H, &cam, 0, 0);
            }
            Scene sc = upload_scene(d, seq);
            SunCfg c = default_cfg();
            c.div = 2; c.taps = 16; c.passes = 2; c.top = c.htop = 140; c.debug = 1; c.flags = 3;
            set_light_elevation(&c, e ? 40.0 : 20.0, 180.0);
            int r = 0;
            o[w] = run_sun(d, seq, &sc, &f, &c, NULL, &r, NULL);
            free_scene(&sc);
        }
        double sum[2] = { 0 }, nearV = 0.0; long n = 0, flips = 0, nearN = 0;
        for (int i = 0; i < W * H; i++) {
            if (f.depth[i] <= 0.0f) continue;
            double ahead = -(f.hit[i * 3 + 2] - 144.0);
            double a = o[0].rgba[i * 4], b = o[1].rgba[i * 4];
            if (ahead > 40.0 && ahead < 70.0) { nearV += b; nearN++; }
            if (ahead < 80.0 || ahead > 140.0) continue;
            sum[0] += a; sum[1] += b; n++;
            if (fabs(a - b) > 0.1) flips++;
        }
        printf("  %s canopy step, sun %.0f: far forest visibility %.3f before the window moves, %.3f after, %.2f %% of %ld pixels jump; near forest %.3f\n", mode_name(d),
               e ? 40.0 : 20.0, sum[0] / n, sum[1] / n, 100.0 * flips / n, n, nearV / nearN);
        CHECK(n > 5000 && flips < 0.01 * n, "canopy step: %.2f %% of the far forest changes when the window moves", 100.0 * flips / n);
        free_out(&o[0]); free_out(&o[1]); free_frame(&f);
    }
    g_win[0] = -128; g_win[1] = 0; g_win[2] = -128;
}

// Low sun ahead over gentle ground, a sparse forest (trunks and leaf canopies) and a distant ridge beyond the voxel window, stepping the camera forward across
// chunk boundaries. The heightmap walk beyond the volume must visit every column instead of taking coarse steps tied to the volume exit, which striped the
// ground with parallel shadow lines that jumped every 16-block window step. PM_SUN_LINES_ONLY=1 runs only this.
static int low_sun_ground_h(int x, int z) {
    int h = 128;
    if (abs(x) > 8 && abs(x) < 70) {
        int dz = abs(z - (-212));
        if (dz <= 1) h = 148;
        else if (dz <= 4) h = 140;
        else if (dz <= 8) h = 135;
        else if (dz <= 14) h = 131;
    }
    return h;
}
static void low_sun_world(int winZ) {
    g_win[0] = -128; g_win[1] = 0; g_win[2] = winZ;
    memset(g_vox, 0, VOL_BYTES);
    for (int z = winZ; z < winZ + 256; z++) for (int x = -128; x < 128; x++) {
        int gh = low_sun_ground_h(x, z);
        for (int y = 120; y <= gh; y++) put(x, y, z, 1);
        int tx = ((x % 13) + 13) % 13, tz = ((z % 13) + 13) % 13;
        if (abs(x) >= 72 && tx == 6 && tz == 6)
            for (int y = gh + 1; y <= gh + 6; y++) put(x, y, z, 1);
        if (abs(x) >= 72 && abs(tx - 6) <= 2 && abs(tz - 6) <= 2)
            for (int y = gh + 5; y <= gh + 8; y++) if (get(x, y, z) == 0) put(x, y, z, 2);
    }
    finish_scene();
    for (int z = winZ - 128; z < winZ + 384; z++) for (int x = -256; x < 256; x++) {
        int gh = low_sun_ground_h(x, z);
        int tx = ((x % 13) + 13) % 13, tz = ((z % 13) + 13) % 13;
        int top = (abs(x) >= 72 && tx == 6 && tz == 6) ? gh + 6 : gh;
        g_height[(z & 511) * 512 + (x & 511)] = (uint16_t)(top + 2);
    }
}
static void test_low_sun_lines(PMDevice *d, uint64_t *seq) {
    const int W = 960, H = 600;
    double worstFlips = 0.0, worstColDiff = 0.0;
    int worstTransitions = 0;
    for (int step = 0; step < 3; step++) {
        const int camZ = -step * 16;
        const int winBefore = camZ - 128, winAfter = camZ - 144;
        low_sun_world(winAfter);
        Cam cam = { { 0.5, 162.5, (double)camZ }, 0.0, -20.0, 50.0 };
        Frame f;
        make_frame(&f, W, H, &cam, 0, 0);
        SunCfg c = default_cfg();
        c.div = 2; c.taps = 16; c.passes = 2; c.top = 155; c.htop = 155;
        set_light_elevation(&c, 7.5, 180.0);
        Out oVis[2], oCol[2];
        for (int w = 0; w < 2; w++) {
            low_sun_world(w ? winAfter : winBefore);
            Scene sc = upload_scene(d, seq);
            int r = 0;
            c.debug = 1; c.flags = 3;
            oVis[w] = run_sun(d, seq, &sc, &f, &c, NULL, &r, NULL);
            c.debug = 0; c.flags = 7;
            oCol[w] = run_sun(d, seq, &sc, &f, &c, NULL, &r, NULL);
            free_scene(&sc);
        }
        long n = 0, flips = 0;
        double colSum = 0.0;
        for (int i = 0; i < W * H; i++) {
            if (f.depth[i] <= 0.0f) continue;
            double ahead = (double)camZ - (f.hit[i * 3 + 2] + winAfter);
            double wx = f.hit[i * 3] - 128.0;
            if (ahead < 20.0 || ahead > 110.0 || fabs(wx) < 12.0 || fabs(wx) > 65.0) continue;
            double a = oVis[0].rgba[i * 4], b = oVis[1].rgba[i * 4];
            if (fabs(a - b) > 0.1) flips++;
            double la = 0.299 * oCol[0].rgba[i * 4] + 0.587 * oCol[0].rgba[i * 4 + 1] + 0.114 * oCol[0].rgba[i * 4 + 2];
            double lb = 0.299 * oCol[1].rgba[i * 4] + 0.587 * oCol[1].rgba[i * 4 + 1] + 0.114 * oCol[1].rgba[i * 4 + 2];
            colSum += fabs(lb - la);
            n++;
        }
        // Count horizontal shadow-line transitions vertically down the left shaded corridor (x = W / 4)
        int transitions = 0, prevLit = -1;
        for (int y = H / 2; y < H; y++) {
            int idx = y * W + W / 4;
            if (f.depth[idx] <= 0.0f) continue;
            double ahead = (double)camZ - (f.hit[idx * 3 + 2] + winAfter);
            if (ahead < 20.0 || ahead > 110.0) continue;
            int lit = oVis[0].rgba[idx * 4] > 0.5f ? 1 : 0;
            if (prevLit >= 0 && lit != prevLit) transitions++;
            prevLit = lit;
        }
        double flipPct = n > 0 ? 100.0 * flips / n : 0.0;
        double meanCol = n > 0 ? colSum / n : 0.0;
        if (flipPct > worstFlips) worstFlips = flipPct;
        if (meanCol > worstColDiff) worstColDiff = meanCol;
        if (transitions > worstTransitions) worstTransitions = transitions;
        printf("  %s low sun lines step %d (camZ=%d, %ld px): vis flips %.2f %%, mean color jump %.4f, corridor transitions %d\n",
               mode_name(d), step, camZ, n, flipPct, meanCol, transitions);
        for (int w = 0; w < 2; w++) { free_out(&oVis[w]); free_out(&oCol[w]); }
        free_frame(&f);
    }
    CHECK(worstFlips < 1.0 && worstColDiff < 0.002 && worstTransitions <= 2,
          "low sun lines: worst vis flips %.2f %%, mean color jump %.4f, corridor transitions %d",
          worstFlips, worstColDiff, worstTransitions);
    g_win[0] = -128; g_win[1] = 0; g_win[2] = -128;
}

// Still camera jitter flicker (MetalFX Temporal) and sub-pixel camera motion (Bilinear) over the stair-stepped hill with 1 x 1 stalks 4 blocks tall on it: the same
// block face seen in two consecutive frames (reprojected, within one pixel footprint) must keep its final luminance. Relight only (flags 4, like the in-game isolate
// mode 2: no trace, visibility 1, so any change is a face or texel decision flip) and full (flags 7; pixels whose exact visibility differs are skipped).
// Printed: the share of matched pixels whose luminance changes by more than 10 %. PM_SUN_JFLICKER_ONLY=1 runs only this.
static int g_terrStalks = 0;
static int terrace_stalk(int wx, int wz) { return g_terrStalks && wx >= -40 && wx <= 40 && ((wx % 5) + 5) % 5 == 0 && ((wz % 7) + 7) % 7 == 0 && wz < g_terrZ0 + 4; }
static double halton_d(int i, int b) { double f = 1.0, r = 0.0; while (i > 0) { f /= b; r += f * (i % b); i /= b; } return r; }
typedef struct { long n, flips, blades, flashes, swaps, sparkles; double worstPatch; } JfStats;
static JfStats run_jflicker(PMDevice *d, uint64_t *seq, int div, int flags, int moving, bool lowScale, bool grass) {
    JfStats st = { 0 };
    const int W = lowScale ? 882 : 960, H = lowScale ? 554 : 600, N = grass ? 24 : 9;
    const double fovy = lowScale ? 70.0 : 2.0 * atan(tan(35.0 * M_PI / 180.0) * H / 1846.0) * 180.0 / M_PI;
    const double pxAng = 2.0 * tan(fovy * M_PI / 360.0) / H;
    SunCfg c = default_cfg();
    c.div = div; c.taps = 12; c.passes = 2; c.top = 190; c.htop = 190;
    c.debug = 0; c.flags = flags;
    if (grass) set_light_elevation(&c, 8.0, 85.35);
    else set_light_elevation(&c, lowScale ? 12.0 : 35.0, 150.0);
    double L[3] = { c.light[0], c.light[1], c.light[2] };
    int savedQuads = g_plantQuads;
    g_terrStalks = !grass;
    if (grass) g_plantQuads = g_terrGrass = g_terrTrees = 1;
    // PM_SUN_JFLICKER_WINZ=z: the sun pass sees the voxel window starting at z (the hill partly beyond it: heightmap only), the depth comes from the whole hill.
    int winZ = getenv("PM_SUN_JFLICKER_WINZ") ? atoi(getenv("PM_SUN_JFLICKER_WINZ")) : -200;
    uint8_t *gameVox = g_vox, *renderVox = malloc(VOL_BYTES);
    g_vox = renderVox;
    terrace_volume(-128, -200);
    g_vox = gameVox;
    terrace_volume(-128, winZ);
    Scene scene = upload_scene(d, seq);
    float *prevL = NULL; double *prevP = NULL, *prevN = NULL; int *prevT = NULL; float prevVp[16]; double prevCam[3] = { 0, 0, 0 };
    const int stride = (W + 3) / 4, patches = stride * ((H + 3) / 4);
    typedef struct { double delta; int count; } Patch;
    Patch *grid = grass ? calloc(patches, sizeof(Patch)) : NULL;
    for (int k = 0; k < N; k++) {
        Cam cam = { { 0.5 + (moving ? 0.03 * k : 0.0), lowScale ? 144.5 : 170.5, lowScale ? -12.0 : 40.0 }, 0.0, -18.0, fovy };
        if (grass) { cam.pos[1] = 140.5; cam.pos[2] = 15.0; }
        double jx = 0.0, jy = 0.0;
        if (!moving) { jx = halton_d(k % (N - 1) + 1, 2) - 0.5; jy = halton_d(k % (N - 1) + 1, 3) - 0.5; }
        Frame f;
        g_vox = renderVox; g_win[2] = -200;
        make_frame(&f, W, H, &cam, jx, jy);
        g_vox = gameVox; g_win[2] = winZ;
        int r = 0;
        Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
        CHECK(r == 1, "sun pass result %d", r);
        float *lum = malloc((size_t)W * H * sizeof(float));
        double *P = malloc((size_t)W * H * 3 * sizeof(double)), *Nn = malloc((size_t)W * H * 3 * sizeof(double));
        int *tl = malloc((size_t)W * H * sizeof(int));
        for (int i = 0; i < W * H; i++) {
            lum[i] = -1.0f;
            if (f.depth[i] <= 0.0f) continue;
            lum[i] = 0.299f * o.rgba[i * 4] + 0.587f * o.rgba[i * 4 + 1] + 0.114f * o.rgba[i * 4 + 2];
            for (int a = 0; a < 3; a++) { P[i * 3 + a] = f.hit[i * 3 + a] + (a == 2 ? -200 : g_win[a]); Nn[i * 3 + a] = f.nrm[i * 3 + a]; }
            tl[i] = (flags & 1) ? terrace_lit(&P[i * 3], &Nn[i * 3], L) : 1;
        }
        if (prevL) {
            for (int i = 0; i < W * H; i++) {
                if (lum[i] < 0.0f) continue;
                double Pr[3] = { P[i * 3] - prevCam[0], P[i * 3 + 1] - prevCam[1], P[i * 3 + 2] - prevCam[2] }, cl[4];
                for (int r2 = 0; r2 < 4; r2++) cl[r2] = prevVp[r2] * Pr[0] + prevVp[4 + r2] * Pr[1] + prevVp[8 + r2] * Pr[2] + prevVp[12 + r2];
                if (cl[3] <= 0.0) continue;
                int px = (int)floor((cl[0] / cl[3] + 1.0) * 0.5 * W), py = (int)floor((cl[1] / cl[3] + 1.0) * 0.5 * H);
                if (px < 0 || py < 0 || px >= W || py >= H) continue;
                int j = py * W + px;
                if (prevL[j] < 0.0f) continue;
                // Reprojection can land in a cutout hole. Measure these transitions
                // before the same-surface filter drops them from the motion test.
                if (grass && f.view[i] > 28.0 && fabs(prevP[3*j+1] - P[3*i+1]) < 1.0 &&
                    ((fabs(Nn[3*i]) > 0.1 && fabs(Nn[3*i+2]) > 0.1 && prevN[3*j+1] > 0.99) ||
                     (fabs(prevN[3*j]) > 0.1 && fabs(prevN[3*j+2]) > 0.1 && Nn[3*i+1] > 0.99))) {
                    st.swaps++;
                    if (fabsf(lum[i] - prevL[j]) > 0.10f) st.sparkles++;
                }
                int same = 1;
                for (int a = 0; a < 3; a++) {
                    if (fabs(prevN[j * 3 + a] - Nn[i * 3 + a]) > 1e-6) same = 0;
                    if ((int)floor(prevP[j * 3 + a] - prevN[j * 3 + a] * 1e-3) != (int)floor(P[i * 3 + a] - Nn[i * 3 + a] * 1e-3)) same = 0;
                }
                double e0 = prevP[j * 3] - P[i * 3], e1 = prevP[j * 3 + 1] - P[i * 3 + 1], e2 = prevP[j * 3 + 2] - P[i * 3 + 2];
                if (!same || sqrt(e0 * e0 + e1 * e1 + e2 * e2) > 1.5 * pxAng * f.view[i] + 0.01) continue;
                if (tl[i] != prevT[j]) continue;
                if (grass) {
                    // Crossed quads have diagonal normals. Track them separately
                    // so the much larger number of solid pixels cannot hide flashes.
                    if (fabs(Nn[3*i]) > 0.1 && fabs(Nn[3*i+2]) > 0.1) {
                        st.blades++;
                        if (fabsf(lum[i] - prevL[j]) > 0.15f) st.flashes++;
                    }
                    Patch *patch = grid + (i / W / 4) * stride + (i % W) / 4;
                    patch->delta += lum[i] - prevL[j];
                    patch->count++;
                }
                st.n++;
                if (fabsf(lum[i] - prevL[j]) > (lowScale ? 0.05f : 0.1f) * fmaxf(fmaxf(lum[i], prevL[j]), 0.05f)) st.flips++;
            }
            if (grass) {
                for (int q = 0; q < patches; q++) if (grid[q].count >= 12)
                    st.worstPatch = fmax(st.worstPatch, fabs(grid[q].delta) / grid[q].count);
                memset(grid, 0, patches * sizeof(Patch));
            }
            free(prevL); free(prevP); free(prevN); free(prevT);
        }
        prevL = lum; prevP = P; prevN = Nn; prevT = tl;
        for (int q = 0; q < 16; q++) prevVp[q] = f.vp[q];
        for (int q = 0; q < 3; q++) prevCam[q] = f.cam.pos[q];
        free_out(&o);
        free_frame(&f);
    }
    free(prevL); free(prevP); free(prevN); free(prevT);
    free_scene(&scene);
    free(grid);
    free(renderVox);
    g_terrStalks = g_terrGrass = g_terrTrees = 0;
    g_plantQuads = savedQuads;
    g_win[0] = -128; g_win[1] = 0; g_win[2] = -128;
    if (grass) printf("  %s blade/ground flashes %ld of %ld\n", mode_name(d), st.sparkles, st.swaps);
    return st;
}
// Flat-colour motion tests miss texture peaks. Compare a lone highlight
// with an equally bright continuous stripe under the same lighting.
static void test_terrain_peaks(PMDevice *d, uint64_t *seq) {
    enum { W = 64, H = 64 };
    build_flat_floor();
    finish_scene();
    fill_heightmap();
    SunCfg c = default_cfg();
    c.flags = 7; c.debug = 0; c.div = 4; c.taps = 12; c.passes = 2; c.sixteen = 1;
    Scene scene = upload_scene(d, seq);
    float rgb[W*H*3];
    for (int dist = 12; dist <= 72; dist += 60) {
        Cam cam = { {0.5, 64.0 + dist, 0.5}, 0, -89.9, 40 };
        Frame f;
        make_frame(&f, W, H, &cam, 0, 0);
        for (int i = 0; i < W*H; ++i) {
            // A thin cutout half a block above a flat floor.
            if (i == W*32+29 || i%W == 35) f.depth[i] = 0.05f / (dist - 0.5f);
            f.sky[i] = 15; f.blk[i] = 0;
            for (int k = 0; k < 3; ++k)
                rgb[3*i+k] = i == W*32+29 || i%W == 35 ? 0.45f : 0.12f;
        }
        int result = 0;
        Out o = run_sun(d, seq, &scene, &f, &c, rgb, &result, NULL);
        float peak = o.rgba[4*(W*32+29)], line = o.rgba[4*(W*32+35)], bg = o.rgba[4*(W*32+30)];
        printf("  %s terrain %d: peak %.3f, line %.3f, background %.3f\n", mode_name(d), dist, peak, line, bg);
        CHECK(result == 1 && line > bg*2 && (dist == 12 ? peak > line*0.85f : peak < line*0.6f),
              "terrain highlight response at %d blocks", dist);
        free_out(&o);
        free_frame(&f);
    }
    free_scene(&scene);
}
// PM_SUN_PART=1..5 runs one part of the full run, so that several processes can share it (tools/run_shader_tests.py): 1 and 2 the jitter flicker test, 3 the far
// terraces, 5 four other slow ones, 4 everything else. Without it all of them run.
static int in_part(int part) {
    const char *only = getenv("PM_SUN_PART");
    return !only || atoi(only) == part;
}
static void test_jitter_flicker(PMDevice *d, uint64_t *seq) {
    if (in_part(1)) test_terrain_peaks(d, seq);
    const int divs[2] = { 4, 2 }, fl[2] = { 4, 7 };
    for (int m = 0; in_part(1) && m < 2; m++) for (int a = 0; a < 2; a++) for (int b = 0; b < 2; b++) {
        if (getenv("PM_SUN_JFLICKER_CASE") && atoi(getenv("PM_SUN_JFLICKER_CASE")) != m * 4 + a * 2 + b) continue;
        JfStats s = run_jflicker(d, seq, divs[a], fl[b], m, false, false);
        printf("  %s flicker, %s, %s, %s: %.2f %% of %ld matched pixels change luminance by more than 10 %%\n", mode_name(d), m ? "camera moving, no jitter" : "still camera, Halton jitter",
               divs[a] == 4 ? "Medium" : "High", fl[b] == 4 ? "relight only" : "full", s.n ? 100.0 * s.flips / s.n : 0.0, s.n);
        // Before the fix (texel face at block edges) the relight alone flipped 2.36 % (Medium, jitter), 1.82 % (High), 0.51 % / 0.27 % (moving); after it 0.09 % or less.
        if (fl[b] == 4) CHECK(s.flips * 200 < s.n, "relight face flicker: %.2f %% of %ld pixels", 100.0 * s.flips / s.n, s.n);
    }
    if (in_part(2) && !getenv("PM_SUN_JFLICKER_CASE")) {
        int saved = g_aoMode;
        g_aoMode = 1;
        JfStats s = run_jflicker(d, seq, 4, 7, 0, true, false);
        JfStats meadow = run_jflicker(d, seq, 4, 7, 0, true, true);
        JfStats moving = run_jflicker(d, seq, 4, 7, 1, true, true);
        g_aoMode = saved;
        printf("  %s 60%% grass, 23 phases: %ld of %ld flips, worst 4x4 change %.4f\n",
               mode_name(d), meadow.flips, meadow.n, meadow.worstPatch);
        CHECK(meadow.n > 7000000 && meadow.worstPatch < 0.30 && meadow.flips * 100 < meadow.n,
              "coherent shadow jumps on grass: %.4f, %ld of %ld", meadow.worstPatch, meadow.flips, meadow.n);
        printf("  %s 60%% grass, moving without jitter: %ld of %ld flips, worst 4x4 change %.4f\n",
               mode_name(d), moving.flips, moving.n, moving.worstPatch);
        printf("  %s moving camera, no wind: %ld flashes on %ld matched blade pixels\n", mode_name(d), moving.flashes, moving.blades);
        CHECK(moving.swaps > 100000 && moving.sparkles * 100 < moving.swaps,
              "blade/ground flashes during a pan: %ld of %ld", moving.sparkles, moving.swaps);
        CHECK(moving.blades > 1000000 && moving.flashes * 10000 < moving.blades,
              "bright grass flashes without wind: %ld of %ld", moving.flashes, moving.blades);
        CHECK(moving.n > 8000000 && moving.worstPatch < 0.35 && moving.flips * 160 < moving.n,
              "moving shadow jumps on grass: %.4f, %ld of %ld", moving.worstPatch, moving.flips, moving.n);
        printf("  %s Medium 60%% low sun: %ld of %ld matched pixels change by over 5%%\n", mode_name(d), s.flips, s.n);
        CHECK(s.n > 2000000 && s.flips * 10000 < 6 * s.n, "low sun flicker at 60%%: %ld of %ld", s.flips, s.n);
    }
}

// Moving sun shadow flicker (the camera flies forward and back in small steps, with or without the MetalFX Halton jitter) over the terraces with tree shaped casters on
// the flat ground in front of them, Medium (divisor 4) and High (divisor 2), visibility view. The same world point on the same face seen in two consecutive frames
// (reprojected, within 1.5 pixel footprints) whose exact visibility (a CPU voxel walk) did not change must keep its visibility: printed is the share that changes by more
// than 0.25, the mean change of 4 x 4 block world patches (against the exact patches), the mean bias against exact, and the contact darkness (the mean visibility of floor
// pixels in exact shadow within 0.6 blocks of a trunk). Report the 72+ block band separately. Repeat 4.5 blocks above the ground,
// isolating the flat floor under the tree shadows. PM_SUN_SFLICKER_ONLY=1 runs only this.
static int sf_lit(const double P[3], const double N[3], const double L[3]) {
    if (N[0] * L[0] + N[1] * L[1] + N[2] * L[2] <= 0.0) return 0;
    double o[3] = { P[0] + N[0] * 1e-4, P[1] + N[1] * 1e-4, P[2] + N[2] * 1e-4 };
    int v[3], st[3]; double tm[3], td[3];
    for (int a = 0; a < 3; a++) {
        v[a] = (int)floor(o[a]);
        double dd = fabs(L[a]) < 1e-12 ? 1e-12 : L[a];
        st[a] = dd > 0 ? 1 : -1;
        tm[a] = ((v[a] + (st[a] > 0)) - o[a]) / dd; td[a] = fabs(1.0 / dd);
    }
    for (int i = 0; i < 4000; i++) {
        int a = tm[0] < tm[1] ? (tm[0] < tm[2] ? 0 : 2) : (tm[1] < tm[2] ? 1 : 2);
        v[a] += st[a]; tm[a] += td[a];
        if (v[1] >= 190 || v[0] < 0 || v[0] > 255 || v[2] < 0 || v[2] > 255) return 1; // above this scene's highest caster
        if (v[1] >= 0 && g_vox[tex_index(v[0], v[1], v[2])]) return 0;
    }
    return 1;
}
typedef struct { long n, flips, nb, bandN, bandFlips, small, diag[6]; double diagDv; double bias, patch, patchTruth, contact; long patchN, contactN; } SfStats;
static SfStats run_sflicker(PMDevice *d, uint64_t *seq, int div, int jitter, int low) {
    SfStats st; memset(&st, 0, sizeof(st));
    const int W = 960, H = 600, N = getenv("PM_SUN_SFLICKER_N") ? atoi(getenv("PM_SUN_SFLICKER_N")) : 17;
    const double fovy = 2.0 * atan(tan(35.0 * M_PI / 180.0) * H / 1846.0) * 180.0 / M_PI;
    const double pxAng = 2.0 * tan(fovy * M_PI / 360.0) / H;
    SunCfg c = default_cfg();
    c.div = div; c.taps = 12; c.passes = 2; c.top = 190; c.htop = 190;
    c.debug = 1; c.flags = 3;
    set_light_elevation(&c, 35.0, 150.0);
    double L[3] = { c.light[0], c.light[1], c.light[2] };
    g_terrTrees = 1;
    terrace_volume(-128, -200);
    Scene scene = upload_scene(d, seq);
    float *prevV = NULL; double *prevP = NULL, *prevN = NULL; int *prevT = NULL; float prevVp[16]; double prevCam[3] = { 0, 0, 0 };
    double prevPV[400], prevPN[400], prevPT[400];
    for (int k = 0; k < N; k++) {
        int kk = k <= N / 2 ? k : N - 1 - k; // forward, then back over the same positions
        Cam cam = { { 0.5, 150.5, 30.0 - 0.07 * kk + (k > N / 2 ? 0.013 : 0.0) }, 0.0, -20.0, fovy };
        if (low) { cam.pos[0] = -5.0; cam.pos[1] = 133.5; cam.pos[2] -= 6.0; }
        double jx = 0.0, jy = 0.0;
        if (jitter) { jx = halton_d(k % 8 + 1, 2) - 0.5; jy = halton_d(k % 8 + 1, 3) - 0.5; }
        Frame f;
        g_win[2] = -200;
        make_frame(&f, W, H, &cam, jx, jy);
        int r = 0;
        Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
        CHECK(r == 1, "sun pass result %d", r);
        float *vis = malloc((size_t)W * H * sizeof(float));
        double *P = malloc((size_t)W * H * 3 * sizeof(double)), *Nn = malloc((size_t)W * H * 3 * sizeof(double));
        int *tl = malloc((size_t)W * H * sizeof(int));
        double pV[400] = { 0 }, pN[400] = { 0 }, pT[400] = { 0 };
        const double *sunDir = L;
        dispatch_apply((size_t)H, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t y) {
            for (int i = (int)y * W; i < (int)(y + 1) * W; i++) {
                if (f.depth[i] > 0.0f) tl[i] = sf_lit(&f.hit[i * 3], &f.nrm[i * 3], sunDir);
            }
        });
        for (int i = 0; i < W * H; i++) {
            vis[i] = -1.0f;
            if (f.depth[i] <= 0.0f) continue;
            vis[i] = o.rgba[i * 4];
            for (int a = 0; a < 3; a++) { P[i * 3 + a] = f.hit[i * 3 + a]; Nn[i * 3 + a] = f.nrm[i * 3 + a]; }
            st.bias += vis[i] - tl[i]; st.nb++;
            double wx = P[i * 3] - 128.0, wz = P[i * 3 + 2] - 200.0;
            int bx = (int)floor((wx + 40.0) / 4.0), bz = (int)floor((wz + 60.0) / 4.0);
            if (bx >= 0 && bx < 20 && bz >= 0 && bz < 20) { int b = bz * 20 + bx; pV[b] += vis[i]; pN[b] += 1.0; pT[b] += tl[i]; }
            if (!tl[i] && Nn[i * 3 + 1] > 0.5) {
                for (int a = 0; a < 5; a++) for (int b = 0; b < 4; b++) {
                    double ex = wx - (g_treeX[a] + (b & 1) * 5 + 0.5), ez = wz - (g_treeZ[b] + 0.5);
                    if (fabs(ex) < 1.1 && fabs(ez) < 1.1 && (fabs(ex) > 0.5 || fabs(ez) > 0.5)) { st.contact += vis[i]; st.contactN++; }
                }
            }
        }
        uint8_t *diagMap = (getenv("PM_SUN_SFLICKER_MAP") && k == 3) ? calloc((size_t)W * H, 1) : NULL;
        if (prevV) {
            for (int i = 0; i < W * H; i++) {
                if (vis[i] < 0.0f) continue;
                double Pr[3] = { P[i * 3] + g_win[0] - prevCam[0], P[i * 3 + 1] - prevCam[1], P[i * 3 + 2] + g_win[2] - prevCam[2] }, cl[4];
                for (int r2 = 0; r2 < 4; r2++) cl[r2] = prevVp[r2] * Pr[0] + prevVp[4 + r2] * Pr[1] + prevVp[8 + r2] * Pr[2] + prevVp[12 + r2];
                if (cl[3] <= 0.0) continue;
                int px = (int)floor((cl[0] / cl[3] + 1.0) * 0.5 * W), py = (int)floor((cl[1] / cl[3] + 1.0) * 0.5 * H);
                if (px < 0 || py < 0 || px >= W || py >= H) continue;
                int j = py * W + px;
                if (prevV[j] < 0.0f) continue;
                int same = 1;
                for (int a = 0; a < 3; a++) {
                    if (fabs(prevN[j * 3 + a] - Nn[i * 3 + a]) > 1e-6) same = 0;
                    if ((int)floor(prevP[j * 3 + a] - prevN[j * 3 + a] * 1e-3) != (int)floor(P[i * 3 + a] - Nn[i * 3 + a] * 1e-3)) same = 0;
                }
                double e0 = prevP[j * 3] - P[i * 3], e1 = prevP[j * 3 + 1] - P[i * 3 + 1], e2 = prevP[j * 3 + 2] - P[i * 3 + 2];
                if (!same || sqrt(e0 * e0 + e1 * e1 + e2 * e2) > 1.5 * pxAng * f.view[i] + 0.01) continue;
                if (tl[i] != prevT[j]) continue;
                st.n++;
                float change = fabsf(vis[i] - prevV[j]);
                if (change > 0.05f) st.small++;
                if (low ? (Nn[i * 3 + 1] > 0.5 && fabs(P[i * 3 + 1] - 129.0) < 0.001) : f.view[i] >= 72.0) {
                    st.bandN++;
                    if (change > 0.25f) st.bandFlips++;
                }
                if (change > 0.25f) {
                    st.flips++;
                    if (getenv("PM_SUN_SFLICKER_DIAG")) { // distance class to the exact shadow edge in the receiver plane, and the receiver kind
                        int ax = fabs(Nn[i * 3]) > 0.5 ? 0 : (fabs(Nn[i * 3 + 1]) > 0.5 ? 1 : 2), u = (ax + 1) % 3, v = (ax + 2) % 3, cls = 3;
                        const double ds[3] = { 0.15, 0.4, 1.0 };
                        for (int q = 0; q < 3 && cls == 3; q++) for (int e = 0; e < 4; e++) {
                            double Q[3] = { P[i * 3], P[i * 3 + 1], P[i * 3 + 2] };
                            Q[e < 2 ? u : v] += (e & 1) ? ds[q] : -ds[q];
                            if (sf_lit(Q, &Nn[i * 3], L) != tl[i]) { cls = q; break; }
                        }
                        st.diag[cls]++;
                        if (diagMap) diagMap[i] = (uint8_t)(1 + cls);
                        if (Nn[i * 3 + 1] > 0.5) st.diag[4]++;
                        if (tl[i]) st.diag[5]++;
                        st.diagDv += vis[i] - tl[i];
                    }
                }
            }
            for (int b = 0; b < 400; b++) {
                if (pN[b] < 30 || prevPN[b] < 30) continue;
                st.patch += fabs(pV[b] / pN[b] - prevPV[b] / prevPN[b]);
                st.patchTruth += fabs(pT[b] / pN[b] - prevPT[b] / prevPN[b]);
                st.patchN++;
            }
            free(prevV); free(prevP); free(prevN); free(prevT);
        }
        if (diagMap) { // PM_SUN_SFLICKER_MAP=path.ppm: visibility in grey, flips at < 0.4 blocks from the exact edge green, < 1 yellow, farther red
            FILE *pf = fopen(getenv("PM_SUN_SFLICKER_MAP"), "wb");
            if (pf) {
                fprintf(pf, "P6 %d %d 255\n", W, H);
                for (int y = H - 1; y >= 0; y--) for (int x = 0; x < W; x++) {
                    int i = y * W + x, g = vis[i] < 0 ? 0 : (int)(fminf(fmaxf(vis[i], 0.0f), 1.0f) * 200.0f) + 30, m = diagMap[i];
                    int rgb[3] = { g, g, g };
                    if (m == 1 || m == 2) { rgb[0] = 0; rgb[1] = 255; rgb[2] = 0; } else if (m == 3) { rgb[0] = 255; rgb[1] = 255; rgb[2] = 0; } else if (m == 4) { rgb[0] = 255; rgb[1] = 0; rgb[2] = 0; }
                    for (int q = 0; q < 3; q++) fputc(rgb[q], pf);
                }
                fclose(pf);
            }
            free(diagMap);
        }
        memcpy(prevPV, pV, sizeof(pV)); memcpy(prevPN, pN, sizeof(pN)); memcpy(prevPT, pT, sizeof(pT));
        prevV = vis; prevP = P; prevN = Nn; prevT = tl;
        for (int q = 0; q < 16; q++) prevVp[q] = f.vp[q];
        for (int q = 0; q < 3; q++) prevCam[q] = f.cam.pos[q];
        free_out(&o);
        free_frame(&f);
    }
    free(prevV); free(prevP); free(prevN); free(prevT);
    free_scene(&scene);
    g_terrTrees = 0;
    g_win[0] = -128; g_win[1] = 0; g_win[2] = -128;
    return st;
}
// What the player sees: a still camera, the game's 8 jitter steps, and the real MetalFX Temporal scaler at 100 % render scale on the lit picture (8 bit, display values).
// Printed: the share of output pixels that jump by more than 20 of 255 at least 3 times in 16 settled frames (exact shadows: none). PM_SUN_TX_ONLY=1 runs only this.
static double tx_scale(id<MTLDevice> dev, int W, int H, uint8_t *const *color, float *const *depth, const double (*jit)[2], int phases) {
    MTLFXTemporalScalerDescriptor *desc = [MTLFXTemporalScalerDescriptor new];
    desc.inputWidth = desc.outputWidth = W; desc.inputHeight = desc.outputHeight = H;
    desc.colorTextureFormat = desc.outputTextureFormat = MTLPixelFormatRGBA8Unorm;
    desc.depthTextureFormat = MTLPixelFormatR32Float; desc.motionTextureFormat = MTLPixelFormatRG16Float;
    desc.autoExposureEnabled = NO;
    id<MTLFXTemporalScaler> sc = [desc newTemporalScalerWithDevice:dev];
    if (!sc) { printf("  no temporal scaler\n"); return 0.0; }
    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLTexture> (^tex)(MTLPixelFormat, int, int, MTLTextureUsage) = ^(MTLPixelFormat f, int w, int h, MTLTextureUsage u) {
        MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
        t.usage = u; t.storageMode = MTLStorageModeShared;
        return [dev newTextureWithDescriptor:t];
    };
    id<MTLTexture> c = tex(MTLPixelFormatRGBA8Unorm, W, H, sc.colorTextureUsage), z = tex(MTLPixelFormatR32Float, W, H, sc.depthTextureUsage), m = tex(MTLPixelFormatRG16Float, W, H, sc.motionTextureUsage);
    id<MTLTexture> ex = tex(MTLPixelFormatR16Float, 1, 1, MTLTextureUsageShaderRead);
    MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
    od.usage = sc.outputTextureUsage; od.storageMode = MTLStorageModePrivate;
    id<MTLTexture> o = [dev newTextureWithDescriptor:od];
    id<MTLBuffer> back = [dev newBufferWithLength:(size_t)W * H * 4 options:MTLResourceStorageModeShared];
    uint16_t one = 0x3c00;
    [ex replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&one bytesPerRow:2];
    uint32_t *zero = calloc((size_t)W * H, 4);
    [m replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:zero bytesPerRow:W * 4];
    free(zero);
    uint8_t *prev = malloc((size_t)W * H), *cnt = calloc((size_t)W * H, 1);
    const int warm = 40, N = warm + 17;
    for (int k = 0; k < N; k++) {
        int ph = k % phases;
        [c replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:color[ph] bytesPerRow:W * 4];
        [z replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:depth[ph] bytesPerRow:W * 4];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        sc.colorTexture = c; sc.depthTexture = z; sc.motionTexture = m; sc.exposureTexture = ex; sc.outputTexture = o;
        sc.inputContentWidth = W; sc.inputContentHeight = H;
        sc.jitterOffsetX = (float)jit[ph][0]; sc.jitterOffsetY = (float)jit[ph][1];
        sc.motionVectorScaleX = sc.motionVectorScaleY = 1.0f; sc.preExposure = 1.0f; sc.depthReversed = YES; sc.reset = k == 0;
        [sc encodeToCommandBuffer:cb];
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        [b copyFromTexture:o sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1) toBuffer:back destinationOffset:0 destinationBytesPerRow:W * 4 destinationBytesPerImage:0];
        [b endEncoding];
        [cb commit]; [cb waitUntilCompleted];
        const uint8_t *px = back.contents;
        for (int i = 0; i < W * H; i++) {
            int v = px[i * 4], dl = abs(v - prev[i]);
            if (k > warm) cnt[i] += dl > 20;
            prev[i] = (uint8_t)v;
        }
    }
    long a = 0;
    for (int i = 0; i < W * H; i++) a += cnt[i] >= 3;
    free(prev); free(cnt);
    return 100.0 * a / (W * H);
}
static double run_tx(PMDevice *d, uint64_t *seq, int div, double elev, double az, int snow) {
    const int W = 960, H = 600; enum { PH = 8 };
    const double fovy = 2.0 * atan(tan(35.0 * M_PI / 180.0) * H / 1846.0) * 180.0 / M_PI;
    SunCfg c = default_cfg();
    c.div = div; c.taps = 12; c.passes = 2; c.top = 190; c.htop = 190; c.debug = 0; c.flags = 7;
    set_light_elevation(&c, elev, az);
    g_terrTrees = 1;
    terrace_volume(-128, -200);
    if (snow) {
        for (int wz = -200; wz < 56; wz++) for (int wx = -128; wx < 128; wx++) {
            int h = terrace_h(wx, wz);
            if (!g_vox[tex_index(wx + 128, h + 1, wz + 200)]) put(wx, h + 1, wz, 3);
        }
        finish_scene();
    }
    Scene scene = upload_scene(d, seq);
    g_win[2] = -200;
    uint8_t *color[PH]; float *depth[PH]; double jit[PH][2];
    for (int k = 0; k < PH; k++) {
        Cam cam = { { 0.5, 137.5, g_terrZ0 + 8.0 }, 0.0, -25.0, fovy };
        jit[k][0] = halton_d(k + 1, 2) - 0.5; jit[k][1] = halton_d(k + 1, 3) - 0.5;
        Frame f;
        make_frame(&f, W, H, &cam, jit[k][0], jit[k][1]);
        float *lum = malloc((size_t)W * H * sizeof(float));
        int r = 0;
        Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
        CHECK(r == 1 && d->shSunSpecUsed >= 2, "temporal probe: not the game's sun pass (%d, %d)", r, d->shSunSpecUsed);
        for (int i = 0; i < W * H; i++) lum[i] = 0.299f * o.rgba[i * 4] + 0.587f * o.rgba[i * 4 + 1] + 0.114f * o.rgba[i * 4 + 2];
        free_out(&o);
        color[k] = malloc((size_t)W * H * 4); depth[k] = malloc((size_t)W * H * sizeof(float));
        memcpy(depth[k], f.depth, (size_t)W * H * sizeof(float));
        for (int i = 0; i < W * H; i++) {
            uint8_t v = (uint8_t)(255.0f * powf(fminf(fmaxf(1.6f * lum[i], 0.0f), 1.0f), 1.0f / 2.2f) + 0.5f);
            color[k][i * 4] = color[k][i * 4 + 1] = color[k][i * 4 + 2] = v; color[k][i * 4 + 3] = 255;
        }
        free(lum);
        free_frame(&f);
    }
    double jumpy = tx_scale(DEV_MTL(d), W, H, color, depth, jit, PH);
    for (int k = 0; k < PH; k++) { free(color[k]); free(depth[k]); }
    free_scene(&scene);
    g_terrTrees = 0;
    g_win[0] = -128; g_win[1] = 0; g_win[2] = -128;
    return jumpy;
}
static void test_temporal_picture(PMDevice *d, uint64_t *seq) {
    if (d->m4) return; // the same picture on both
    // Before the per pixel ray up close: bare 0.0163 % Medium and 0.0055 % High, snow 0.0210 % and 0.0074 %.
    const double limit[2][2] = { { 0.0100, 0.0050 }, { 0.0160, 0.0074 } };
    for (int snow = 0; snow < 2; snow++) for (int div = 4; div >= 2; div -= 2) {
        double sum = 0.0;
        for (int az = 5; az < 40; az += 10) for (int el = 35; el <= 65; el += 10) sum += run_tx(d, seq, div, el, az, snow) / 16.0;
        printf("  %s MetalFX Temporal, still camera, %s, %s: %.4f %% of the pixels keep jumping\n", mode_name(d), snow ? "snow" : "bare", div == 4 ? "Medium" : "High", sum);
        CHECK(sum <= limit[snow][div == 2], "sunlit patches near the camera flicker with MetalFX Temporal: %.4f %%", sum);
    }
}
// Snow close to the camera under things high above it: a tree with snow on it, a tree top, and a roof farther up than a shadow texel's distance can tell.
// Deep inside their shadow no pixel may be lit. PM_SUN_SNOWSHADE_ONLY=1 runs only this, PM_SUN_OUT writes the pictures.
static void test_snow_shade(PMDevice *d, uint64_t *seq) {
    enum { W = 960, H = 600 };
    // The last three from 40 blocks away: trees as far up as the ray of a pixel reaches, and farther (on a cliff).
    const char *kinds[6] = { "under a snowy tree", "under leaves", "under a high roof", "far away, leaves 15 blocks up", "far away, leaves 36 blocks up", "far away, a snowy tree 36 blocks up" };
    for (int kind = 0; kind < 6; kind++) {
        const bool far = kind > 2, snowy = kind == 0 || kind == 5;
        memset(g_vox, 0, VOL_BYTES);
        for (int x = -40; x <= 40; x++) for (int z = -40; z <= 40; z++) { put(x, 64, z, 1); put(x, 65, z, 3); }
        const int base = kind == 2 ? 90 : kind == 3 ? 80 : kind > 3 ? 101 : 76;
        for (int y = base; y < base + 3; y++) for (int x = -6; x <= 6; x++) for (int z = -6; z <= 6; z++) put(x, y, z, kind == 2 ? 1 : 2);
        if (snowy) for (int x = -6; x <= 6; x++) for (int z = -6; z <= 6; z++) put(x, base + 3, z, 3);
        finish_scene();
        fill_heightmap();
        Scene scene = upload_scene(d, seq);
        for (int preset = 0; preset < 3; preset++) for (int j = 0; j < 2; j++) {
            SunCfg c = default_cfg();
            c.div = preset ? 2 : 4; c.taps = preset == 2 ? 16 : 12; c.passes = 2; c.flags = 7; c.debug = 1;
            set_light_elevation(&c, 50.0, 150.0);
            // Looks at the middle of the shadow.
            const double away = (base - 65) / (double)c.light[1];
            Cam cam = { { 0.3 - c.light[0] * away, 72.3, -9.0 - c.light[2] * away }, 180, -38, 70 };
            if (far) { cam.pos[1] += 24; cam.pos[2] -= 26; cam.fovyDeg = 35; }
            Frame f;
            make_frame(&f, W, H, &cam, j ? halton_d(3, 2) - 0.5 : 0, j ? halton_d(3, 3) - 0.5 : 0);
            int r = 0;
            Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
            CHECK(r == 1, "snow shade: sun pass");
            long n = 0, lit = 0;
            const double L[3] = { c.light[0], c.light[1], c.light[2] };
            for (int i = 0; i < W * H; i++) {
                if (f.depth[i] <= 0.0f || f.material[i] != 3 || f.nrm[i * 3 + 1] < 0.5 || f.view[i] > (far ? 70.0 : 25.0)) continue;
                // The sun's ray goes through the whole height of what is above, well inside its sides.
                bool deep = true;
                for (int k = 0; k < 2; k++) for (int a = 0; a < 3; a += 2) {
                    const double at = f.hit[i * 3 + a] + g_win[a] + L[a] * (base + 3 * k - g_win[1] - f.hit[i * 3 + 1]) / L[1];
                    deep = deep && at > -5.0 && at < 6.0;
                }
                if (!deep) continue;
                n++;
                lit += o.rgba[i * 4] > 0.6f;
            }
            printf("  %s snow %s, %s%s: %.3f %% of the shaded pixels are lit, of %ld\n", mode_name(d), kinds[kind], preset == 0 ? "Medium" : preset == 1 ? "High" : "Ultra", j ? ", jitter" : "", 100.0 * lit / fmax(n, 1), n);
            CHECK(n > 10000, "snow shade: only %ld pixels in the shadow", n);
            // (a little sun gets through the leaves themselves; before the fix 22 %)
            CHECK(lit * 500 < n, "snow %s: %.3f %% of the shaded pixels are lit", kinds[kind], 100.0 * lit / n);
            if (getenv("PM_SUN_OUT")) {
                char path[600]; snprintf(path, sizeof(path), "%s/snowshade-%d-%d-%d.ppm", getenv("PM_SUN_OUT"), kind, preset, j);
                FILE *fp = fopen(path, "wb");
                CHECK(fp, "cannot write %s", path);
                if (fp) {
                    fprintf(fp, "P6 %d %d 255\n", W, H);
                    for (int i = 0; i < W * H; i++) for (int a = 0; a < 3; a++) fputc((int)(255 * fminf(fmaxf(o.rgba[i * 4 + a], 0), 1)), fp);
                    fclose(fp);
                }
            }
            free_out(&o); free_frame(&f);
        }
        free_scene(&scene);
    }
}

// From 21 to 49 blocks up: leaves (2), some with snow on them (3).
static int high_tree_id(int x, int y, int z) {
    if (abs(x) > 14 || abs(z) > 14) return 0;
    unsigned h = (unsigned)(x * 73856093) ^ (unsigned)(z * 19349663);
    h = (h ^ h >> 13) * 1274126177u;
    int tall = (int)(h >> 16 & 3) - ((x + 40) % 7 < 2 || (z + 40) % 9 < 2);
    int up = y - (86 + (x + 14));
    return tall <= 0 || up < 0 || up > tall ? 0 : up < tall ? 2 : h >> 20 & 1 ? 3 : 0;
}
static bool high_tree_at(int x, int y, int z) { return high_tree_id(x, y, z) == 2; }

// Uneven trees with some snow on them, high above snow 40 blocks away. The camera stays still and only the MetalFX jitter moves: the shadow has to stay too.
// PM_SUN_SNOWSHADE_ONLY=1 runs this as well.
static void test_high_tree_shadow(PMDevice *d, uint64_t *seq) {
    enum { W = 960, H = 600 };
    memset(g_vox, 0, VOL_BYTES);
    for (int x = -60; x <= 60; x++) for (int z = -60; z <= 60; z++) { put(x, 64, z, 1); put(x, 65, z, 3); }
    for (int x = -14; x <= 14; x++) for (int z = -14; z <= 14; z++) for (int y = 84; y < 122; y++) {
        int id = high_tree_id(x, y, z);
        if (id) put(x, y, z, id);
    }
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    for (int preset = 0; preset < 3; preset++) {
        SunCfg c = default_cfg();
        c.div = preset ? 2 : 4; c.taps = preset == 2 ? 16 : 12; c.passes = 2; c.flags = 7; c.debug = 1;
        set_light_elevation(&c, 50.0, 150.0);
        const double away = 35 / (double)c.light[1];
        float *prev = calloc((size_t)W * H, sizeof(float));
        long n = 0, flips = 0, deepN = 0, deepLit = 0;
        for (int k = 0; k < 9; k++) {
            Cam cam = { { 0.3 - c.light[0] * away, 90.3, -35.0 - c.light[2] * away }, 180, -35, 50 };
            Frame f;
            make_frame(&f, W, H, &cam, halton_d(k % 8 + 1, 2) - 0.5, halton_d(k % 8 + 1, 3) - 0.5);
            int r = 0;
            Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
            CHECK(r == 1, "high trees: sun pass");
            for (int i = 0; i < W * H; i++) {
                bool snow = f.depth[i] > 0.0f && f.material[i] == 3 && f.nrm[i * 3 + 1] > 0.5 && f.hit[i * 3 + 1] + g_win[1] < 66.0 && f.view[i] < 70.0;
                float v = snow ? o.rgba[i * 4] + 1.0f : 0.0f;
                if (v > 0.0f && prev[i] > 0.0f && fminf(v, prev[i]) < 1.9f) { n++; flips += fabsf(v - prev[i]) > 0.25f; }
                prev[i] = v;
                if (!snow || k > 1) continue;
                // Inside the shadow: this pixel's ray and those half a block around it all go through two blocks of a tree or more.
                bool deep = true;
                for (int a = 0; a < 5 && deep; a++) {
                    int cells = 0, last[3] = { -999, 0, 0 };
                    for (double t = 0.3; t < 75 && cells < 2; t += 0.05) {
                        int q[3];
                        for (int b = 0; b < 3; b++) q[b] = (int)floor(f.hit[i * 3 + b] + g_win[b] + c.light[b] * t + (b == 0 ? (a == 1) - (a == 2) : b == 2 ? (a == 3) - (a == 4) : 0) * 0.5);
                        if (q[1] < 84 || (q[0] == last[0] && q[1] == last[1] && q[2] == last[2])) continue;
                        memcpy(last, q, sizeof(q));
                        cells += high_tree_at(q[0], q[1], q[2]);
                    }
                    deep = cells > 1;
                }
                deepN += deep; deepLit += deep && v > 1.45f;
            }
            if (getenv("PM_SUN_OUT") && !k) {
                char path[600]; snprintf(path, sizeof(path), "%s/hightree-%d.ppm", getenv("PM_SUN_OUT"), preset);
                FILE *fp = fopen(path, "wb");
                CHECK(fp, "cannot write %s", path);
                if (fp) {
                    fprintf(fp, "P6 %d %d 255\n", W, H);
                    for (int i = 0; i < W * H; i++) for (int a = 0; a < 3; a++) fputc((int)(255 * fminf(fmaxf(o.rgba[i * 4 + a], 0), 1)), fp);
                    fclose(fp);
                }
            }
            free_out(&o); free_frame(&f);
        }
        printf("  %s shadow of high trees, %s: %.2f %% of the shaded pixels change per jitter step, of %ld\n", mode_name(d), preset == 0 ? "Medium" : preset == 1 ? "High" : "Ultra", 100.0 * flips / fmax(n, 1), n);
        printf("    lit inside the shadow: %.3f %% of %ld\n", 100.0 * deepLit / fmax(deepN, 1), deepN);
        // Before the fix 3.78 and 5.03 %, with most of the shadow missing: its pixels' rays ended below the trees.
        CHECK(n > 450000, "shadow of high trees: only %ld shaded pixels", n);
        CHECK(100.0 * flips / n < 0.2, "shadow of high trees flickers: %.2f %%", 100.0 * flips / n); // (0.28 and 0.31 % with grainy patches where the rays ended among the leaves; Medium 2.92 %)
        CHECK(deepN > 50000 && deepLit * 2000 < deepN, "shadow of high trees: %ld of %ld pixels inside are lit", deepLit, deepN);
        free(prev);
    }
    free_scene(&scene);
}

// Light on snow tops from step to step: on full blocks while the camera moves slowly (edges only), and on leaves, carried off the voxel grid by the wind, while the wind goes on.
// Before: 1.88 % (Medium) and 1.80 % (High) moving; on leaves 0.145 and 0.105 %, with the MetalFX jitter 0.342 and 0.236 %. PM_SUN_LEAFSNOW_ONLY=1 runs only this.
static void test_leaf_snow_light(PMDevice *d, uint64_t *seq) {
    if (d->m4) return;
    enum { W = 640, H = 400, PH = 16 };
    for (int kind = 0; kind < 3; kind++) { // 0 rigid snow while the camera drifts, 1 swaying snow on leaves, 2 the same with the MetalFX jitter
        memset(g_vox, 0, VOL_BYTES);
        for (int x = -10; x <= 10; x++) for (int z = -10; z <= 10; z++) {
            int top = 66 + ((x * 7 + z * 13 + 400) / 5 % 3);
            for (int y = 64; y <= top; y++) put(x, y, z, kind ? 2 : 1);
            put(x, top + 1, z, 3);
        }
        finish_scene();
        fill_heightmap();
        Scene scene = upload_scene(d, seq);
        for (int div = 4; div >= 2; div -= 2) {
            float *prev = calloc((size_t)W * H, sizeof(float));
            long n = 0, flips = 0, dark = 0;
            for (int k = 0; k <= PH; k++) {
                Cam cam = { { 1.7, 78.1, 13.2 }, 0, -40, 60 };
                double jx = 0, jy = 0;
                if (kind == 2) { jx = halton_d(3, 2) - 0.5; jy = halton_d(3, 3) - 0.5; } // the same step every 8 frames
                if (!kind) cam.pos[0] += 0.02 * k;
                Frame f;
                make_frame(&f, W, H, &cam, jx, jy);
                // The snow stays where the leaves carried it, the wind moves on: what still changes is its light alone.
                if (kind) { f.cam.pos[0] += 0.031; f.cam.pos[1] += 0.013; f.cam.pos[2] -= 0.017; }
                const uint8_t leaf = 0x80;
                const float t = k * (kind == 2 ? 8.0f / 60.0f : 1.0f / 15.0f);
                const float wind[12] = { 1.7f * t, 2.3f * t + 1, 3.1f * t + 2, 0.7f * t, kind ? 1.09f : 0, 1, 0, 0, (float)cam.pos[0], 1.62f, (float)cam.pos[2], 1.8f };
                CHECK(pm_wave_grid(d, &leaf, 1, 1) && pm_wave_params(d, wind), "snow on leaves: wind");
                SunCfg c = default_cfg();
                c.div = div; c.taps = 12; c.passes = 2; c.flags = kind ? 23 : 7;
                set_light_elevation(&c, 40.0, 150.0);
                int r = 0;
                Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
                CHECK(r == 1, "snow on leaves: sun pass");
                for (int i = 0; i < W * H; i++) {
                    float v = f.depth[i] > 0.0f && f.material[i] == 3 && f.nrm[i * 3 + 1] > 0.5 ? 0.299f * o.rgba[i * 4] + 0.587f * o.rgba[i * 4 + 1] + 0.114f * o.rgba[i * 4 + 2] : 0.0f;
                    if (v > 0.0f && prev[i] > 0.0f) {
                        n++;
                        flips += fabsf(v - prev[i]) > 0.25f * fmaxf(v, prev[i]);
                        dark += v < 0.25f;
                    }
                    prev[i] = v;
                }
                free_out(&o); free_frame(&f);
            }
            printf("  %s light on snow, %s, %s: %.3f %% of the top pixels change per step, %.1f %% dark, of %ld\n", mode_name(d), kind == 0 ? "rigid, camera moving" : kind == 1 ? "on swaying leaves" : "on swaying leaves, jitter",
                   div == 4 ? "Medium" : "High", 100.0 * flips / n, 100.0 * dark / n, n);
            CHECK(100.0 * flips / n < (kind ? 0.05 : 1.6), "light on snow flickers: %.3f %%", 100.0 * flips / n);
            free(prev);
        }
        free_scene(&scene);
    }
    pm_wave_params(d, NULL);
    pm_wave_grid(d, NULL, 0, 0);
}
static void test_moving_shadow_flicker(PMDevice *d, uint64_t *seq) {
    const int divs[2] = { 4, 2 };
    // Baseline percentages at 9387817 for the 17-frame paths, ordered by camera, preset and jitter.
    const double overall[2][2][2] = { { { 1.1050, 1.2423 }, { 0.8389, 1.2545 } }, { { 0.3019, 0.3699 }, { 0.1363, 0.2138 } } };
    const double band[2][2][2] = { { { 2.1674, 2.6114 }, { 1.7300, 2.7468 } }, { { 0.3109, 0.3789 }, { 0.1402, 0.2188 } } };
    for (int low = 0; low < 2; low++) for (int a = 0; a < 2; a++) for (int j = 0; j < 2; j++) {
        SfStats s = run_sflicker(d, seq, divs[a], j, low);
        printf("  %s moving shadow flicker, %s, %s: %.4f %% flip, %s %.4f %% of %ld, >0.05 %.3f %% of %ld; 4x4 patch change %.4f (exact %.4f); bias %+.4f; contact %.3f of %ld\n",
               mode_name(d), divs[a] == 4 ? "Medium" : "High", j ? "Halton jitter" : "no jitter", s.n ? 100.0 * s.flips / s.n : 0.0,
               low ? "near ground" : "72+ blocks", s.bandN ? 100.0 * s.bandFlips / s.bandN : 0.0, s.bandN, s.n ? 100.0 * s.small / s.n : 0.0, s.n,
               s.patchN ? s.patch / s.patchN : 0.0, s.patchN ? s.patchTruth / s.patchN : 0.0, s.nb ? s.bias / s.nb : 0.0, s.contactN ? s.contact / s.contactN : 0.0, s.contactN);
        if (!getenv("PM_SUN_SFLICKER_N") || atoi(getenv("PM_SUN_SFLICKER_N")) == 17) {
            CHECK(s.n && s.bandN && s.contactN, "moving shadow scene has no matched, band or contact pixels");
            CHECK(100.0 * s.flips / s.n <= 0.6 * overall[low][a][j], "moving shadow flip reduction below 40 %%");
            CHECK(100.0 * s.bandFlips / s.bandN <= 0.6 * band[low][a][j], "moving shadow band flip reduction below 40 %%");
            CHECK(s.contact / s.contactN < 0.017 && fabs(s.bias / s.nb) < 0.01, "trunk contact or mean visibility regressed");
        }
        if (getenv("PM_SUN_SFLICKER_DIAG") && s.flips) printf("    flips by distance to the exact edge: <0.15 %.1f %%, <0.4 %.1f %%, <1 %.1f %%, farther %.1f %%; tops %.1f %%, exact lit %.1f %%, mean vis-exact %+.3f\n",
            100.0 * s.diag[0] / s.flips, 100.0 * s.diag[1] / s.flips, 100.0 * s.diag[2] / s.flips, 100.0 * s.diag[3] / s.flips, 100.0 * s.diag[4] / s.flips, 100.0 * s.diag[5] / s.flips, s.diagDv / s.flips);
    }
}

// A thin pillar's shadow on ground seen at a low angle (issue #46): its middle stays dark and keeps its darkness while the camera walks. The round filter disc mixes in
// sunlit ground many blocks away there, about half as dark and another mix with every step, so the pixel's own ray has to decide (sun_refine_edge).
static void test_thin_pillar_shadow(PMDevice *d, uint64_t *seq) {
    build_flat_floor();
    for (int y = 64; y < 94; y++) put(-2, y, 6, 1);
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    enum { STEPS = 6, SPOTS = 40 };
    for (int preset = 1; preset <= 3; preset++) {
        double last[SPOTS], sum = 0.0, move = 0.0, lit = 0.0;
        long n = 0, moves = 0, litN = 0;
        for (int k = 0; k < STEPS; k++) {
            Cam cam = { { -14.0 + 0.1 * k, 66.5, -10.0 + 0.4 * k }, 100.0, -10.0, 80.0 };
            Frame f;
            make_frame(&f, 1200, 750, &cam, 0, 0);
            SunCfg c = default_cfg();
            set_light_elevation(&c, 52.0, 20.0);
            c.div = preset >= 2 ? 2 : 4; c.taps = preset == 3 ? 16 : 12; c.passes = 2; c.top = 110; c.debug = 1;
            int r = 0;
            Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
            CHECK(r == 1, "sun pass result %d", r);
            for (int j = 0; j < SPOTS * 2; j++) {
                // Middle of the shadow 16 to 26 blocks along the ray from the pillar, and as many spots on sunlit ground 3 blocks beside it.
                double t = 16.0 + 10.0 * (j % SPOTS) / SPOTS;
                double p[3] = { -1.5 - c.light[0] * t + (j >= SPOTS ? 3.0 : 0.0) - cam.pos[0], 64.0 - cam.pos[1], 6.5 - c.light[2] * t - cam.pos[2] }, clip[4];
                for (int q = 0; q < 4; q++) clip[q] = f.vp[q] * p[0] + f.vp[4 + q] * p[1] + f.vp[8 + q] * p[2] + f.vp[12 + q];
                int x = (int)floor((clip[0] / clip[3] + 1.0) * 0.5 * f.W), y = (int)floor((clip[1] / clip[3] + 1.0) * 0.5 * f.H);
                int in = clip[3] > 0.1 && x >= 0 && y >= 0 && x < f.W && y < f.H && is_floor(&f, y * f.W + x);
                double v = in ? o.rgba[(y * f.W + x) * 4] : -1.0;
                if (j >= SPOTS) { if (in) { lit += v; litN++; } continue; }
                if (in) { sum += v; n++; }
                if (in && k > 0 && last[j] >= 0.0) { move += fabs(v - last[j]); moves++; }
                last[j] = v;
            }
            free_out(&o);
            free_frame(&f);
        }
        sum /= fmax(n, 1); move /= fmax(moves, 1); lit /= fmax(litN, 1);
        printf("  %s thin pillar shadow, preset %d: light in its middle %.3f, change per step %.4f (%ld spots), sunlit ground beside it %.3f\n", mode_name(d), preset, sum, move, n, lit);
        CHECK(n > 100 && litN > 100, "too few spots (%ld, %ld)", n, litN);
        CHECK(sum < 0.25, "the thin shadow fades into the ground around it (preset %d: %.3f)", preset, sum);
        CHECK(move < 0.05, "the thin shadow changes as the camera moves (preset %d: %.4f)", preset, move);
        CHECK(lit > 0.95, "sunlit ground is shaded (preset %d: %.3f)", preset, lit);
    }
    free_scene(&scene);
}

// The edge of a pillar's shadow seen from above (issue #46) looks the same along its whole length. The handover from the pixel's own edge to the filtered shadow used to
// cut it off along a line, 12 to 15 blocks from the blocker and again 26 to 34 blocks from the camera, with specks and torn edges there.
static void test_pillar_shadow_softness(PMDevice *d, uint64_t *seq) {
    build_flat_floor();
    for (int y = 64; y < 94; y++) put(-2, y, 6, 1);
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    static const double view[4][3] = { { 21, -67, 4 }, { 21, -45, 12 }, { 29, -67, 5 }, { 36, -67, 8 } }; // height above the floor, pitch, z
    enum { BINS = 44 };
    for (int preset = 1; preset <= 3; preset++) for (int w = 0; w < 4; w++) {
        Cam cam = { { -3.0, 64.0 + view[w][0], view[w][2] }, 350.0, view[w][1], 70.0 };
        Frame f;
        make_frame(&f, 1600, 1004, &cam, 0, 0);
        SunCfg c = default_cfg();
        set_light_elevation(&c, 52.0, 20.0);
        c.div = preset >= 2 ? 2 : 4; c.taps = preset == 3 ? 16 : 12; c.passes = 2; c.top = 110; c.debug = 1;
        int r = 0;
        Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
        CHECK(r == 1, "sun pass result %d", r);
        // Softness of a stretch of the shadow: the partly lit area on both sides, per block of its length.
        double soft[BINS], jump = 0.0;
        int seen = 0;
        long wrong = 0, sure = 0; // points at least 0.06 blocks from the exact edge, and those of them on the wrong side
        for (int b = 0; b < BINS; b++) {
            double sum = 0.0;
            int all = 1;
            for (int i = 0; i < 20 && all; i++) for (int j = -60; j <= 60 && all; j++) {
                double t = 6.0 + 0.5 * (b + (i + 0.5) / 20.0); // blocks along the ray from the pillar's middle
                double p[3] = { -1.5 - c.light[0] * t + j * 0.03 - cam.pos[0], 64.0 - cam.pos[1], 6.5 - c.light[2] * t - cam.pos[2] }, clip[4];
                for (int q = 0; q < 4; q++) clip[q] = f.vp[q] * p[0] + f.vp[4 + q] * p[1] + f.vp[8 + q] * p[2] + f.vp[12 + q];
                int x = (int)floor((clip[0] / clip[3] + 1.0) * 0.5 * f.W), y = (int)floor((clip[1] / clip[3] + 1.0) * 0.5 * f.H);
                if (!(clip[3] > 0.1 && x >= 0 && y >= 0 && x < f.W && y < f.H && is_floor(&f, y * f.W + x))) { all = 0; break; }
                double v = o.rgba[(y * f.W + x) * 4];
                sum += fmin(v, 1.0 - v) * 0.03 / 20.0;
                int hit[2];
                for (int g = 0; g < 2; g++) { // the ray against the pillar, 0.06 blocks narrower and wider
                    double e = g ? 0.06 : -0.06, t0 = 0.0, t1 = (30.0 + e) / c.light[1];
                    double o3[2] = { p[0] + cam.pos[0], p[2] + cam.pos[2] }, l3[2] = { c.light[0], c.light[2] }, lo[2] = { -2.0 - e, 6.0 - e }, hi[2] = { -1.0 + e, 7.0 + e };
                    for (int a = 0; a < 2; a++) { t0 = fmax(t0, (lo[a] - o3[a]) / l3[a]); t1 = fmin(t1, (hi[a] - o3[a]) / l3[a]); }
                    hit[g] = t0 < t1;
                }
                if (hit[0] == hit[1]) { sure++; wrong += hit[0] ? v > 0.1 : v < 0.9; }
            }
            soft[b] = all ? sum : -1.0;
            seen += all;
            if (b >= 2 && all && soft[b - 2] >= 0.0) jump = fmax(jump, fabs(soft[b] - soft[b - 2])); // over one block
        }
        printf("  %s pillar shadow from above, preset %d view %d: largest change of softness per block %.4f (%d stretches), %ld of %ld points on the wrong side of the edge\n", mode_name(d), preset, w, jump, seen, wrong, sure);
        CHECK(sure > 10000 && wrong * 1000 < sure, "the shadow is displaced or has holes (preset %d view %d: %ld of %ld)", preset, w, wrong, sure);
        CHECK(seen >= 20, "too little of the shadow in view (%d)", seen);
        CHECK(jump < 0.02, "the shadow edge changes along a line (preset %d view %d: %.4f)", preset, w, jump);
        free_out(&o);
        free_frame(&f);
    }
    free_scene(&scene);
}

// The soft edge of a tree's shadow while the camera walks past (issue #46), wind off: how often the light of a point on the ground hops, that is, does not follow the
// straight line between its values one step before and after. With a single filter pass it hopped at 2 to 5 % of the points and the edge shook.
static void test_leaf_shadow_shake(PMDevice *d, uint64_t *seq) {
    build_flat_floor();
    for (int y = 64; y < 69; y++) put(-9, y, -4, 1);
    for (int x = -12; x <= -6; x++) for (int z = -7; z <= -1; z++) for (int y = 68; y < 72; y++)
        if (!get(x, y, z) && abs(x + 9) + abs(z + 4) + (y > 70 ? 2 : 0) < 6) put(x, y, z, 2);
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    enum { STEPS = 8, NX = 200, NZ = 160 };
    float *val = malloc(sizeof(float) * STEPS * NX * NZ);
    for (int preset = 1; preset <= 3; preset++) {
        for (int k = 0; k < STEPS; k++) {
            Cam cam = { { -8.0 + 0.03 * k, 65.62, -15.0 + 0.02 * k }, 172.0, -20.0, 70.0 };
            Frame f;
            make_frame(&f, 1470, 923, &cam, 0, 0);
            SunCfg c = default_cfg();
            set_light_elevation(&c, 52.0, 20.0);
            c.div = preset >= 2 ? 2 : 4; c.taps = preset == 3 ? 16 : 12; c.passes = getenv("PM_SUN_PASSES") ? atoi(getenv("PM_SUN_PASSES")) : 2; c.top = 110; c.debug = 1;
            int r = 0;
            Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
            CHECK(r == 1, "sun pass result %d", r);
            for (int j = 0; j < NX * NZ; j++) {
                double p[3] = { -13.0 + 0.04 * (j % NX) - cam.pos[0], 64.0 - cam.pos[1], -12.0 + 0.04 * (j / NX) - cam.pos[2] }, clip[4];
                for (int q = 0; q < 4; q++) clip[q] = f.vp[q] * p[0] + f.vp[4 + q] * p[1] + f.vp[8 + q] * p[2] + f.vp[12 + q];
                double x = (clip[0] / clip[3] + 1.0) * 0.5 * f.W - 0.5, y = (clip[1] / clip[3] + 1.0) * 0.5 * f.H - 0.5, v = 0.0;
                int X = (int)floor(x), Y = (int)floor(y), ok = clip[3] > 0.1 && X >= 0 && Y >= 0 && X + 1 < f.W && Y + 1 < f.H;
                for (int b = 0; b < 4 && ok; b++) {
                    int i = (Y + (b >> 1)) * f.W + X + (b & 1);
                    if (!is_floor(&f, i)) ok = 0;
                    else v += ((b & 1) ? x - X : 1.0 - (x - X)) * ((b >> 1) ? y - Y : 1.0 - (y - Y)) * o.rgba[i * 4];
                }
                val[k * NX * NZ + j] = ok ? (float)v : -1.0f;
            }
            free_out(&o);
            free_frame(&f);
        }
        long n = 0, hops = 0, shade = 0, sun = 0;
        for (int k = 1; k < STEPS - 1; k++) for (int j = 0; j < NX * NZ; j++) {
            float a = val[(k - 1) * NX * NZ + j], b = val[k * NX * NZ + j], c = val[(k + 1) * NX * NZ + j];
            if (a < 0.0f || b < 0.0f || c < 0.0f) continue;
            n++;
            shade += b < 0.5f;
            sun += b > 0.95f;
            hops += fabsf(a - 2.0f * b + c) > 0.1f;
        }
        printf("  %s leaf shadow while walking, preset %d: %.3f %% of %ld points hop, %.0f %% in shade\n", mode_name(d), preset, 100.0 * hops / fmax(n, 1), n, 100.0 * shade / fmax(n, 1));
        CHECK(n > 50000 && shade * 10 > n && sun * 20 > n, "the leaf shadow or the sunlit ground around it is missing (%ld points, %ld in shade, %ld in full sun)", n, shade, sun);
        CHECK(hops * 1000 < n * 15, "the edge of a leaf shadow shakes (preset %d: %.3f %%)", preset, 100.0 * hops / fmax(n, 1));
    }
    free(val);
    free_scene(&scene);
}

// Gaps of light between tree shadows in a forest while the camera walks (issue #46): the mean light of a patch of ground, 1 x 1 block, may not snap from one step to
// the next. With one ray per shadow texel it did in about 1 % of the patches up to 26 blocks and 7 % beyond.
static void test_forest_light_snaps(PMDevice *d, uint64_t *seq) {
    build_flat_floor();
    for (int a = -4; a <= 4; a++) for (int b = 0; b < 7; b++) {
        int tx = -8 + a * 9 + (b & 1) * 4, tz = -9 + b * 8, h = 67 + ((a * 7 + b * 3) & 3);
        for (int y = 64; y < h; y++) put(tx, y, tz, 1);
        for (int x = tx - 3; x <= tx + 3; x++) for (int z = tz - 3; z <= tz + 3; z++) for (int y = h; y < h + 4; y++)
            if (!get(x, y, z) && abs(x - tx) + abs(z - tz) + (y > h + 2 ? 2 : 0) < 6) put(x, y, z, 2);
    }
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    enum { STEPS = 14, NX = 56, NZ = 46 };
    static float mean[STEPS][NZ][NX], away[NZ][NX];
    for (int preset = 1; preset <= 3; preset++) {
        double trunk[2] = { 0 }, shade = 0.0; // light in the shadow of the trunks up to 26 blocks and beyond, and in the shade of leaves
        long trunkN[2] = { 0 }, shadeN = 0, full = 0;
        for (int k = 0; k < STEPS; k++) {
            Cam cam = { { -6.0 + 0.02 * k, 65.62 + 0.05 * sin(k * 0.35), -16.0 + 0.05 * k }, 180.0, -12.0, 70.0 };
            Frame f;
            make_frame(&f, 1470, 923, &cam, 0, 0);
            SunCfg c = default_cfg();
            set_light_elevation(&c, 52.0, 20.0);
            c.div = preset >= 2 ? 2 : 4; c.taps = preset == 3 ? 16 : 12; c.passes = 2; c.top = 110; c.debug = 1;
            int r = 0;
            Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
            CHECK(r == 1, "sun pass result %d", r);
            for (int jz = 0; jz < NZ; jz++) for (int jx = 0; jx < NX; jx++) {
                double sum = 0.0;
                int ok = 1;
                for (int t = 0; t < 20 && ok; t++) {
                    double p[3] = { -34.0 + jx + 0.2 * (t % 5) + 0.1 - cam.pos[0], 64.0 - cam.pos[1], -12.0 + jz + 0.25 * (t / 5) + 0.125 - cam.pos[2] }, clip[4];
                    for (int q = 0; q < 4; q++) clip[q] = f.vp[q] * p[0] + f.vp[4 + q] * p[1] + f.vp[8 + q] * p[2] + f.vp[12 + q];
                    double x = (clip[0] / clip[3] + 1.0) * 0.5 * f.W - 0.5, y = (clip[1] / clip[3] + 1.0) * 0.5 * f.H - 0.5;
                    int X = (int)floor(x), Y = (int)floor(y);
                    if (!(clip[3] > 0.1 && X >= 0 && Y >= 0 && X + 1 < f.W && Y + 1 < f.H)) { ok = 0; break; }
                    for (int b = 0; b < 4 && ok; b++) {
                        int i = (Y + (b >> 1)) * f.W + X + (b & 1);
                        if (!is_floor(&f, i) || fabs(f.view[i] - clip[3]) > fmax(0.6, 0.003 * clip[3] * clip[3])) ok = 0; // (a trunk or canopy in front)
                        else sum += ((b & 1) ? x - X : 1.0 - (x - X)) * ((b >> 1) ? y - Y : 1.0 - (y - Y)) * o.rgba[i * 4] / 20.0;
                    }
                    away[jz][jx] = (float)clip[3];
                }
                mean[k][jz][jx] = ok ? (float)sum : -1.0f;
            }
            if (k == 0) for (double z = -14.0; z < 45.0; z += 0.07) for (double x = -34.0; x < 22.0; x += 0.07) {
                double p[3] = { x - cam.pos[0], 64.0 - cam.pos[1], z - cam.pos[2] }, clip[4];
                for (int q = 0; q < 4; q++) clip[q] = f.vp[q] * p[0] + f.vp[4 + q] * p[1] + f.vp[8 + q] * p[2] + f.vp[12 + q];
                int X = (int)floor((clip[0] / clip[3] + 1.0) * 0.5 * f.W), Y = (int)floor((clip[1] / clip[3] + 1.0) * 0.5 * f.H);
                if (!(clip[3] > 0.1 && X >= 0 && Y >= 0 && X < f.W && Y < f.H) || !is_floor(&f, Y * f.W + X) || fabs(f.view[Y * f.W + X] - clip[3]) > fmax(0.6, 0.003 * clip[3] * clip[3])) continue;
                double v = o.rgba[(Y * f.W + X) * 4];
                full += v > 0.95;
                int in = 0; // well inside the shadow of a trunk
                for (int a = -4; a <= 4 && !in; a++) for (int b = 0; b < 7 && !in; b++) {
                    double t0 = 0.0, t1 = (3 + ((a * 7 + b * 3) & 3)) / c.light[1], lo[2] = { -8 + a * 9 + (b & 1) * 4 + 0.12, -9 + b * 8 + 0.12 }, at[2] = { x, z }, dir[2] = { c.light[0], c.light[2] };
                    for (int q = 0; q < 2; q++) { double u = (lo[q] - at[q]) / dir[q], w = (lo[q] + 0.76 - at[q]) / dir[q]; t0 = fmax(t0, fmin(u, w)); t1 = fmin(t1, fmax(u, w)); }
                    in = t0 < t1;
                }
                if (in) { trunk[clip[3] > 26.0] += v; trunkN[clip[3] > 26.0]++; }
                else if (v < 0.5) { shade += v; shadeN++; }
            }
            free_out(&o);
            free_frame(&f);
        }
        shade /= fmax(shadeN, 1);
        for (int q = 0; q < 2; q++) trunk[q] /= fmax(trunkN[q], 1);
        printf("  %s forest floor, preset %d: light %.3f in trunk shadows up to 26 blocks, %.3f beyond (%ld, %ld points), %.3f in leaf shade, %ld points in full sun\n", mode_name(d), preset,
               trunk[0], trunk[1], trunkN[0], trunkN[1], shade, full);
        CHECK(trunkN[0] > 1000 && trunkN[1] > 1000 && full > 300, "no trunk shadows or sunlit gaps in view");
        CHECK(trunk[0] < 0.6 * shade && trunk[1] < 0.6 * shade, "trunk shadows fade into the shade of the leaves (preset %d: %.3f, %.3f of %.3f)", preset, trunk[0], trunk[1], shade);
        long n[2] = { 0 }, snaps[2] = { 0 }, gaps = 0;
        double worst[2] = { 0 };
        for (int k = 1; k < STEPS; k++) for (int jz = 0; jz < NZ; jz++) for (int jx = 0; jx < NX; jx++) {
            float a = mean[k - 1][jz][jx], b = mean[k][jz][jx];
            if (a < 0.0f || b < 0.0f) continue;
            int far = away[jz][jx] > 26.0f;
            n[far]++;
            gaps += b > 0.3f;
            snaps[far] += fabsf(a - b) > 0.12f;
            worst[far] = fmax(worst[far], fabsf(a - b));
        }
        printf("  %s forest floor while walking, preset %d: light snaps at %ld of %ld patches up to 26 blocks (largest %.3f), %ld of %ld beyond (largest %.3f), %ld lit\n", mode_name(d),
               preset, snaps[0], n[0], worst[0], snaps[1], n[1], worst[1], gaps);
        CHECK(n[0] > 2000 && n[1] > 2000 && gaps > 200, "the forest floor is not in view (%ld, %ld, %ld lit)", n[0], n[1], gaps);
        CHECK(snaps[0] * 500 < n[0] && snaps[1] * 50 < n[1], "light between tree shadows snaps (preset %d: %ld of %ld, beyond 26 blocks %ld of %ld)", preset, snaps[0], n[0], snaps[1], n[1]);
    }
    free_scene(&scene);
}

// A crossed tuft at the foot of a one-block step. The first light grazes the top from the
// centre anchor, the second puts the offset anchor just short of the wall. Both rays should
// stay blocked. A slightly higher first light clears the step from the centre only.
static void test_plant_distance(PMDevice *d, uint64_t *seq) {
    memset(g_vox, 0, VOL_BYTES);
    for (int z = -8; z <= 8; z++) for (int x = -8; x <= 8; x++) {
        put(x, 63, z, 1);
        if (z < 0) put(x, 64, z, 1);
    }
    put(0, 64, 0, 26);
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    g_plantQuads = 1;
    const int size = 192;
    double fovy = 2.0 * atan(tan(35.0 * M_PI / 180.0) * size / 1846.0) * 180.0 / M_PI;
    double pitch = 20.0 * M_PI / 180.0;
    SunCfg c = default_cfg();
    c.debug = 1; c.taps = 12; c.top = c.htop = 90;
    for (int dist = 10; dist <= 100; dist += 45) {
        Cam cam = { { 0.5, 64.4 + sin(pitch) * dist, 0.5 + cos(pitch) * dist }, 0, -20, fovy };
        Frame f;
        make_frame(&f, size, size, &cam, 0, 0);
        for (c.div = 2; c.div <= 4; c.div += 2) for (int k = 0; k < 3; k++) {
            set_light_elevation(&c, k == 0 ? 56.4 : 58.0, k == 1 ? 170.0 : 150.0);
            int r = 0;
            Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
            CHECK(r == 1, "plant sun pass result %d", r);
            double sum = 0.0;
            int n = 0;
            for (int i = 0; i < size * size; i++) {
                if (f.depth[i] <= 0 || fabs(f.nrm[3*i]) < 0.6 || fabs(f.nrm[3*i+2]) < 0.6) continue;
                sum += o.rgba[4*i];
                n++;
            }
            CHECK(n > 10 && fabs(sum / n - (k == 2 ? 0.5 : 0.0)) < 0.08,
                  "plant visibility %.3f over %d pixels at %d blocks, light %d, divisor %d", n ? sum / n : 0.0, n, dist, k, c.div);
            free_out(&o);
        }
        free_frame(&f);
    }
    g_plantQuads = 0;
    free_scene(&scene);
}

// Plants in the shadow of a roof of slabs or stairs, or of a full block behind dense leaves: the tufts that no shadow texel met must be as dark as the others.
static void test_plant_roof(PMDevice *d, uint64_t *seq) {
    const char *names[4] = { "slab roof", "stair roof", "full roof", "leaves before a full roof" };
    g_plantQuads = 1;
    for (int kind = 0; kind < 4; kind++) {
        memset(g_vox, 0, VOL_BYTES);
        for (int z = -40; z <= 40; z++) for (int x = -40; x <= 40; x++) put(x, 63, z, 1);
        for (int z = 0; z <= 3; z++) for (int x = -8; x <= 8; x++) put(x, 64, z, 26);
        for (int z = -14; z <= -1; z++) for (int x = -20; x <= 20; x++) {
            put(x, 67, z, kind == 0 ? 6 : kind == 1 ? 12 : 1);
            if (kind == 3) { put(x, 66, z, 2); put(x, 65, z, 2); }
        }
        finish_scene();
        fill_heightmap();
        Scene scene = upload_scene(d, seq);
        SunCfg c = default_cfg();
        c.debug = 1; c.taps = 12; c.top = c.htop = 90;
        set_light_elevation(&c, 35.0, 180.0);
        for (int dist = 32; dist <= 62; dist += 30) for (c.div = 4; c.div >= 2; c.div -= 2) {
            long n = 0, lit = 0; double sum = 0.0;
            for (int i = 0; i < 12; i++) {
                double pitch = 35.0 * M_PI / 180.0;
                Cam cam = { { 0.5 + 0.043 * i, 64.5 + sin(pitch) * dist + 0.031 * i, 2.0 + cos(pitch) * dist }, 0, -35, 24 };
                Frame f;
                make_frame(&f, 480, 320, &cam, 0, 0);
                int r = 0;
                Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
                for (int q = 0; q < f.W * f.H; q++) {
                    if (f.depth[q] <= 0 || fabs(f.nrm[3*q]) < 0.6 || fabs(f.nrm[3*q+2]) < 0.6) continue;
                    n++; sum += o.rgba[4*q]; lit += o.rgba[4*q] > 0.1f;
                }
                free_out(&o); free_frame(&f);
            }
            printf("  %s plants under a %s, %d blocks, divisor %d: mean light %.4f, %ld of %ld lit\n", mode_name(d), names[kind], dist, c.div, n ? sum / n : 0.0, lit, n);
            CHECK(n > 1000 && lit * 500 < n, "plants under a %s are lit (%ld of %ld)", names[kind], lit, n);
        }
        free_scene(&scene);
    }
    g_plantQuads = 0;
}

// Render one narrow strip of a cross quad over a real depth buffer. Its tip
// can leave the voxel, so a ray cast clipped to the voxel cannot generate it.
static void test_blade_strip(PMDevice *d, uint64_t *seq, int edge, bool medium, bool distant) {
    memset(g_vox, 0, VOL_BYTES);
    for (int z = -8; z <= 8; ++z) for (int x = -8; x <= 8; ++x) {
        put(x, 63, z, 1);
        if (edge ? x < 0 : z < 0) put(x, 64, z, 1);
    }
    // A one-block overhang beyond the old 32-block fallback. Its top is
    // below the coarse terrain walk's tolerance, but both plant rays hit it.
    if (distant) for (int z = -2; z <= 2; z++) put(40, 69, z, 1);
    put(0, 64, 0, 26);
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    SunCfg c = default_cfg();
    c.debug = 1; c.passes = 2; c.top = c.htop = 90;
    if (medium) { c.div = 4; c.taps = 12; c.passes = 2; }
    uint8_t sprite = 127;
    CHECK(pm_wave_grid(d, &sprite, 1, 1), "blade grid");
    // The offset cross ends 0.003 blocks inside an open Z boundary.
    // The step on the left casts the same shadow, with sky behind the blade.
    const double cx = edge ? 0.78 : 0.94, cz = edge ? 0.024 : 0.06;
    const int size = 128;
    const double focal = 920;
    double fovy = 360 / M_PI * atan(size / (2 * focal));
    for (int wind = 1; wind >= 0; --wind) for (int dist = 12; dist <= (wind ? 36 : 84); dist += 24) {
        int bad = 0, total = 0, across = 0;
        // The centre just clears the step at 58 degrees. At 56.4 both
        // anchors are blocked. Check individual pixels, never a tuft mean.
        for (int j = 0; j < 8; ++j) {
            double amp = wind * (j + 1) / (medium ? 4.0 : 8.0);
            double dx = 0.09 * amp * (0.9063 * 1.25 - 0.4226 * 0.14);
            double dz = 0.09 * amp * (0.4226 * 1.25 + 0.9063 * 0.14);
            double dy = -0.6 * (dx*dx + dz*dz);
            Cam cam = { {cx + (wind && !edge ? 0 : (j - 4.0) * 0.25 * dist / focal), 64.5, dist + cz}, 0, 0, fovy };
            float params[] = {1.57,1.57,1.57,1.57, amp,1,0,0,cam.pos[0],0,cam.pos[2],0};
            CHECK(pm_wave_params(d, params), "blade wind");
            c.flags = 7 | (wind ? 16 : 0);
            Frame f;
            make_frame(&f, size, size, &cam, 0, 0);
            // Intersect x + z = cx + cz + (dx + dz) * height, with a pinned base.
            for (int y = 0; y < size; ++y) for (int x = 0; x < size; ++x) {
                double rx = (x + 0.5 - size/2) / focal, ry = (size/2 - y - 0.5) / focal;
                double bend = (dx + dz) / (1 + dy);
                double t = (cam.pos[0] + cam.pos[2] - (cx + cz) - 0.5*bend) / (1 - rx + ry*bend);
                double h = (0.5 + ry*t) / (1 + dy), wx = cam.pos[0] + rx*t;
                if (h < 0.15 || h > 0.94 || fabs(wx - dx*h - cx) > (edge ? 0.021 : 0.010)) continue;
                int i = y*size + x;
                f.depth[i] = 0.05 / t;
                f.sky[i] = 15;
                f.material[i] = 26;
                across += wx > 1;
            }
            for (int lit = 0; lit <= 1; ++lit) {
                if (distant) set_light_elevation(&c, lit ? 12.0 : 8.36, 90.0);
                else set_light_elevation(&c, lit ? 58.0 : 56.4, edge ? 300 : 150);
                int r = 0;
                Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
                CHECK(r == 1, "blade sun pass");
                for (int i = 0; i < size*size; ++i) if (f.material[i] == 26) {
                    ++total;
                    bad += !(fabs(o.rgba[4*i] - (distant ? 1.0 : 0.5) * lit) <= 0.01);
                }
                free_out(&o);
            }
            free_frame(&f);
        }
        if (edge) printf("  %s blade edge divisor %d wind %d distance %d: %d/%d unstable\n", mode_name(d), c.div, wind, dist, bad, total);
        CHECK(total > 0 && (edge || !wind || across > 0) && !bad, "blade divisor %d wind %d distance %d: %d/%d unstable, %d across", c.div, wind, dist, bad, total, across);
    }
    pm_wave_params(d, NULL);
    pm_wave_grid(d, NULL, 0, 0);
    free_scene(&scene);
}

static void test_blade_motion(PMDevice *d, uint64_t *seq) {
    test_blade_strip(d, seq, 0, false, false);
    test_blade_strip(d, seq, 1, false, false);
    test_blade_strip(d, seq, 0, true, false);
    test_blade_strip(d, seq, 1, true, false);
    test_blade_strip(d, seq, 1, true, true);
}

// ---- snow staircase edges (PM_SUN_SNOW_ONLY=1 runs only this) --------------------------------------------------------------------------------
// Bright albedo staircase terrain in shade: 2/16 snow layers on top of full blocks, a bottom slab and a 14/16 snow layer (partial heights),
// plus a full block staircase as the control, seen close and at mid distance from several sub-pixel camera positions on Metal 3 and Metal 4.
// Metric: edge pixels on a convex top/side boundary that are brighter or darker by more than 4 codes (8 bit) than both neighbouring faces.
static int snow_height(int wz) { return 64 + (wz + 24) / 5; }
static void build_snow_scene(int topId) {
    memset(g_vox, 0, VOL_BYTES);
    for (int wz = -24; wz <= 60; wz++) {
        int h = snow_height(wz);
        for (int wx = -24; wx <= 24; wx++) {
            for (int y = 54; y <= h; y++) put(wx, y, wz, 1);
            put(wx, h + 1, wz, topId);
        }
    }
    finish_scene();
    fill_heightmap();
}
static int snow_face(const double *n) { // 0 sky, 1 top, 2 side (horizontal), 3 bottom
    if (n[1] > 0.7) return 1;
    if (n[1] < -0.7) return 3;
    return 2;
}
// A lit wall gets a much larger multiplier than a snow top. At grazing angles a
// pixel can land on the thin layer while its shadow texel sees the wall.
static void test_distant_snow(PMDevice *d, uint64_t *seq) {
    enum { W = 950, H = 360 };
    int oldZ = g_win[2], oldAO = g_aoMode;
    terrace_volume(-128, (g_terrZ0 - 130) & ~15);
    // The heightmap describes the ground below the non-colliding snow.
    for (int z = g_win[2]; z < g_win[2] + 256; z++)
        for (int x = -128; x < 128; x++) put(x, terrace_h(x, z) + 1, z, 3);
    finish_scene();
    Scene scene = upload_scene(d, seq);
    SunCfg c = default_cfg();
    c.passes = 2; c.top = c.htop = 180;
    set_light_elevation(&c, 45.0, 60.0);
    g_aoMode = 2;
    float *rgb = malloc(W * H * 3 * sizeof(float));
    int tops = 0, bright[2] = {0};
    for (int k = 0; k < 12; k++) { // with the temporal jitter, then without
        Cam cam = { { 0.5 + 0.02 * k, 160.5, g_terrZ0 + 108.0 + 0.01 * k }, 0.0, -8.0, 26.2 };
        Frame f; make_frame(&f, W, H, &cam, k < 6 ? halton_d(k + 1, 2) - 0.5 : 0.0, k < 6 ? halton_d(k + 1, 3) - 0.5 : 0.0);
        for (int i = 0; i < W * H; i++) {
            double *n = f.nrm + 3 * i;
            float shade = fabs(n[0]) > 0.5 ? 0.6f : fabs(n[2]) > 0.5 ? 0.8f : 1.0f;
            for (int j = 0; j < 3; j++) rgb[3 * i + j] = 0.9f * shade;
        }
        for (int far = 0; far < 2; far++) {
            memset(g_filled, far ? 0 : 0xff, sizeof(g_filled));
            int r = 0;
            Out o = run_sun(d, seq, &scene, &f, &c, rgb, &r, NULL);
            CHECK(r == 1, "distant snow sun pass");
            for (int i = 0; i < W * H; i++) {
                if (f.material[i] != 3 || f.nrm[3 * i + 1] < 0.9 || f.view[i] < 60) continue;
                if (!far) tops++;
                if (o.rgba[4 * i + 1] > 1.2f) bright[far]++;
            }
            free_out(&o);
        }
        memset(g_filled, 0xff, sizeof(g_filled));
        free_frame(&f);
    }
    printf("  %s distant snow: %d bright tops, %d heightmap only, of %d each\n", mode_name(d), bright[0], bright[1], tops);
    CHECK(tops > 10000 && !bright[0] && !bright[1], "distant snow flashes: %d loaded, %d heightmap of %d", bright[0], bright[1], tops);
    free(rgb); free_scene(&scene); g_win[2] = oldZ; g_aoMode = oldAO;
}
static void test_snow_edges(PMDevice *d, uint64_t *seq) {
    test_distant_snow(d, seq);
    const int thresh = 4;
    const int W = 960, H = 600;
    const Cam cams[2] = {
        { { 0.5, 70.3, -27.5 }, 180.0, -24.0, 70.0 }, // close
        { { 0.5, 76.1, -34.7 }, 180.0, -15.0, 70.0 }, // mid
    };
    const char *camNames[2] = { "close", "mid" };
    const double offs[4][3] = { { 0, 0, 0 }, { 0.011, 0.007, 0.004 }, { 0.023, 0.013, 0.009 }, { 0.005, 0.029, 0.002 } };
    const int ids[4] = { 3, 6, 9, 1 };
    const char *shapeNames[4] = { "snow 2/16", "slab 8/16", "snow 14/16", "full control" };
    for (int si = 0; si < 4; si++) {
        build_snow_scene(ids[si]);
        Scene scene = upload_scene(d, seq);
        SunCfg c = default_cfg();
        c.div = 2; c.taps = 16; c.passes = 2; c.top = 120;
        set_light_elevation(&c, -120.0, 45.0); // fully shaded: every face normal faces away from the sun
        int oldAo = g_aoMode; g_aoMode = 2;
        for (int ci = 0; ci < 2; ci++) {
            for (int oi = 0; oi < 4; oi++) {
                Cam cam = cams[ci];
                cam.pos[0] += offs[oi][0]; cam.pos[1] += offs[oi][1]; cam.pos[2] += offs[oi][2];
                Frame f; make_frame(&f, W, H, &cam, 0, 0);
                for (size_t i = 0; i < (size_t)W * H; i++) { f.sky[i] = 15; f.blk[i] = 0; }
                float *alb = malloc((size_t)W * H * 3 * sizeof(float));
                for (size_t i = 0; i < (size_t)W * H; i++) {
                    // Bright snow albedo with the vanilla directional face shade baked in, as the world target holds it.
                    const double *n = &f.nrm[i * 3];
                    float fsh = 1.0f;
                    if (fabs(n[1]) >= fabs(n[0]) && fabs(n[1]) >= fabs(n[2])) fsh = n[1] > 0.0 ? 1.0f : 0.5f;
                    else if (fabs(n[0]) >= fabs(n[2])) fsh = 0.6f;
                    else fsh = 0.8f;
                    alb[i*3] = 0.90f * fsh; alb[i*3+1] = 0.93f * fsh; alb[i*3+2] = 0.97f * fsh;
                }
                int r = 0;
                Out out = run_sun(d, seq, &scene, &f, &c, alb, &r, NULL);
                CHECK(r == 1, "snow edges sun pass");
                assert_finite(&out, "snow edges");
                uint8_t *fc = calloc((size_t)W * H, 1);
                uint8_t *edge = calloc((size_t)W * H, 1);
                uint8_t *bnd = calloc((size_t)W * H, 1);
                for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
                    size_t i = (size_t)y * W + x;
                    if (f.depth[i] <= 0.0f || f.material[i] == 0) continue;
                    fc[i] = (uint8_t)snow_face(&f.nrm[i * 3]);
                }
                for (int y = 1; y < H - 1; y++) for (int x = 1; x < W - 1; x++) {
                    size_t i = (size_t)y * W + x;
                    if (fc[i] != 1 && fc[i] != 2) continue;
                    int other = fc[i] == 1 ? 2 : 1;
                    const int off4[4] = { -1, 1, -W, W };
                    for (int d4 = 0; d4 < 4; d4++) {
                        size_t j = (size_t)((long)i + off4[d4]);
                        if (fc[j] != other) continue;
                        bnd[i] = 1;
                        // Convex only: the top face pixel lies behind the side face plane (into the block), not in front of a wall foot.
                        size_t pt = fc[i] == 1 ? i : j, ps = fc[i] == 2 ? i : j;
                        const double *n = &f.nrm[ps * 3];
                        double d3 = 0.0;
                        for (int k = 0; k < 3; k++) d3 += (f.hit[pt * 3 + k] - f.hit[ps * 3 + k]) * n[k];
                        if (d3 < -0.0005) edge[i] = 1;
                    }
                }
                long edgePix = 0, checked = 0, bad = 0;
                for (int y = 20; y < H - 20; y++) for (int x = 20; x < W - 20; x++) {
                    size_t i = (size_t)y * W + x;
                    if (!edge[i]) continue;
                    edgePix++;
                    float l = 0.2126f * out.rgba[i*4] + 0.7152f * out.rgba[i*4+1] + 0.0722f * out.rgba[i*4+2];
                    int code = (int)lroundf(fminf(fmaxf(l, 0.0f), 1.0f) * 255.0f);
                    // Local medians of the non-boundary top and side pixels around this edge pixel.
                    int bt[128], bs[128], nt = 0, ns = 0;
                    for (int dy = -7; dy <= 7; dy++) for (int dx = -7; dx <= 7; dx++) {
                        size_t j = (size_t)(y + dy) * W + x + dx;
                        if (bnd[j]) continue;
                        if (fc[j] == 1 && nt < 128) { float lj = 0.2126f*out.rgba[j*4]+0.7152f*out.rgba[j*4+1]+0.0722f*out.rgba[j*4+2]; bt[nt++] = (int)lroundf(fminf(fmaxf(lj,0.0f),1.0f)*255.0f); }
                        if (fc[j] == 2 && ns < 128) { float lj = 0.2126f*out.rgba[j*4]+0.7152f*out.rgba[j*4+1]+0.0722f*out.rgba[j*4+2]; bs[ns++] = (int)lroundf(fminf(fmaxf(lj,0.0f),1.0f)*255.0f); }
                    }
                    if (nt < 12 || ns < 4) continue;
                    checked++;
                    for (int a = 0; a < nt; a++) for (int b2 = a + 1; b2 < nt; b2++) if (bt[b2] < bt[a]) { int t = bt[a]; bt[a] = bt[b2]; bt[b2] = t; }
                    for (int a = 0; a < ns; a++) for (int b2 = a + 1; b2 < ns; b2++) if (bs[b2] < bs[a]) { int t = bs[a]; bs[a] = bs[b2]; bs[b2] = t; }
                    int mt = bt[nt / 2], ms = bs[ns / 2];
                    if ((code > mt + thresh && code > ms + thresh) || (code < mt - thresh && code < ms - thresh)) {
                        bad++;
                        if (bad <= 5) printf("    %s %s %s off %d pixel %d,%d code %d (top %d side %d)\n",
                                             mode_name(d), shapeNames[si], camNames[ci], oi, x, y, code, mt, ms);
                    }
                }
                CHECK(edgePix > 1000 && checked > 500, "%s %s %s off %d: too few edge pixels (%ld, %ld)", mode_name(d), shapeNames[si], camNames[ci], oi, edgePix, checked);
                CHECK(bad == 0, "%s %s %s off %d: %ld isolated edge pixels brighter or darker than both faces", mode_name(d), shapeNames[si], camNames[ci], oi, bad);
                free(bnd); free(edge); free(fc); free(alb); free_out(&out); free_frame(&f);
            }
        }
        g_aoMode = oldAo;
        free_scene(&scene);
    }
    printf("  %s snow edges: 4 shapes, close and mid, 4 sub-pixel positions\n", mode_name(d));
}

// A sign rotated 22.5 degrees, viewed head on. Its board is
// continuous even where the interior crosses sixteenth-block grid planes.
static void test_sign_face(PMDevice *d, uint64_t *seq) {
    memset(g_vox, 0, VOL_BYTES);
    finish_scene();
    Scene scene = upload_scene(d, seq);
    SunCfg c = default_cfg();
    c.debug = 2;
    Cam cam = { { 1.25, 65.81, 2.31 }, -22.5, 0, 6 };
    Frame f;
    make_frame(&f, 256, 128, &cam, 0, 0);
    for (int i = 0; i < f.W * f.H; i++) {
        f.depth[i] = 0.05f / 6.0f;
        f.sky[i] = 15;
    }
    for (int step = 0; step < 3; step++) {
        f.cam.pos[0] += 0.006;
        f.cam.pos[1] += 0.007;
        int res = 0, wrong = 0;
        Out out = run_sun(d, seq, &scene, &f, &c, NULL, &res, NULL);
        CHECK(res == 1, "sign face did not render");
        for (int y = 16; y < f.H - 16; y++) for (int x = 32; x < f.W - 32; x++)
            wrong += out.rgba[4 * (y * f.W + x) + 2] < 0.95;
        printf("  %s sign step %d: %d incorrect face normals\n", mode_name(d), step, wrong);
        CHECK(wrong == 0, "grid lines changed the sign board normal");
        free_out(&out);
    }
    free_frame(&f);
    free_scene(&scene);
}

int main(void) {
    int ran = 0, skipped = 0;
    setvbuf(stdout, NULL, _IOLBF, 0);
    @autoreleasepool {
        build_table();
        g_vox = calloc(VOL_BYTES, 1);
        g_coarse = calloc(32 * 32 * 48, 1);
        g_height = calloc(512 * 512, 2);
        for (int m4 = 0; m4 <= 1; m4++) {
            if (getenv(m4 ? "PM_SUN_M3_ONLY" : "PM_SUN_M4_ONLY")) continue;
            PMDevice *d = pm_device_create(1, m4);
            if (!d || (m4 && !d->m4)) {
                printf("SKIP Metal %d (%s)\n", m4 ? 4 : 3, d ? d->m4Reason : "Metal unavailable");
                if (d) pm_device_destroy(d);
                skipped++;
                continue;
            }
            ran++;
            uint64_t seq = 0;
            if (getenv("PM_SUN_SIGN_ONLY")) { test_sign_face(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_LONE_ONLY")) { test_lone_leaf_shadow(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_ROOF_ONLY")) { test_plant_roof(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_SNOW_ONLY")) { test_snow_edges(d, &seq); test_swaying_snow(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_SNOWSHADE_ONLY")) { test_snow_shade(d, &seq); test_high_tree_shadow(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_LEAFSNOW_ONLY")) { test_leaf_snow_light(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_TX_ONLY")) { test_temporal_picture(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_PILLAR_ONLY")) { test_thin_pillar_shadow(d, &seq); test_pillar_shadow_softness(d, &seq); test_leaf_shadow_shake(d, &seq); test_forest_light_snaps(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_SFLICKER_ONLY")) { test_moving_shadow_flicker(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_JFLICKER_ONLY")) { test_jitter_flicker(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_STRIP_ONLY")) { test_loading_strip(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_CROSS_ONLY")) { test_window_cross(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_HORIZON_ONLY")) { test_horizon_shadow(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_PLANT_EDGE_ONLY")) { test_plant_window_edge(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_EDGE_ONLY")) { test_window_edge(d, &seq); test_plant_window_edge(d, &seq); test_canopy_step(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_LINES_ONLY")) { test_low_sun_lines(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_TERRACE_ONLY")) { test_far_terraces(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_PERF_ONLY")) { test_perf(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_BLADE_ONLY")) { test_blade_motion(d, &seq); pm_device_destroy(d); continue; }
            if (getenv("PM_SUN_WIND_ONLY")) {
                test_blade_motion(d, &seq);
                test_leaf_texture(d, &seq);
                test_leaf_wind(d, &seq);
                test_flat_cover(d, &seq);
                pm_device_destroy(d);
                continue;
            }
            if (getenv("PM_SUN_RAIN_ONLY")) {
                build_stage();
                Scene rainy = upload_scene(d, &seq);
                test_block_light(d, &seq, &rainy);
                test_rain(d, &seq, &rainy);
                free_scene(&rainy);
                pm_device_destroy(d);
                continue;
            }
            if (getenv("PM_SUN_PART") && !in_part(4)) {
                if (in_part(3)) test_far_terraces(d, &seq);
                else if (in_part(1) || in_part(2)) test_jitter_flicker(d, &seq);
                else if (in_part(5)) {
                    test_temporal_picture(d, &seq);
                    test_moving_shadow_flicker(d, &seq);
                    test_lone_leaf_shadow(d, &seq);
                    test_window_cross(d, &seq);
                } else CHECK(0, "PM_SUN_PART is 1 to 5");
                printf("%s shaders sun (%s), %d checks\n", g_failed ? "FAILED" : "PASS", d->m4 ? "Metal 4" : "Metal 3", g_checks);
                pm_device_destroy(d);
                continue;
            }
            test_glass(d, &seq);
            if (getenv("PM_SUN_GLASS_ONLY")) { pm_device_destroy(d); continue; }
            test_blade_motion(d, &seq);
            test_plant_distance(d, &seq);
            test_waving_leaf_edges(d, &seq);
            test_waving_leaf_layers(d, &seq);
            test_sign_face(d, &seq);
            build_stage();
            Scene scene = upload_scene(d, &seq);
            test_shadow_vs_reference(d, &seq, &scene);
            test_acne(d, &seq);
            test_unknown(d, &seq);
            test_heightmap(d, &seq);
            test_heightmap_top(d, &seq);
            if (in_part(3)) test_far_terraces(d, &seq);
            if (in_part(1)) test_jitter_flicker(d, &seq);
            if (in_part(5)) test_temporal_picture(d, &seq);
            test_snow_shade(d, &seq);
            test_high_tree_shadow(d, &seq);
            test_thin_pillar_shadow(d, &seq); test_pillar_shadow_softness(d, &seq); test_leaf_shadow_shake(d, &seq); test_forest_light_snaps(d, &seq);
            test_leaf_snow_light(d, &seq);
            if (in_part(5)) test_moving_shadow_flicker(d, &seq);
            build_stage();
            free_scene(&scene);
            scene = upload_scene(d, &seq);
            test_jitter(d, &seq, &scene);
            test_block_light(d, &seq, &scene);
            test_relight(d, &seq, &scene, 1);
            test_relight(d, &seq, &scene, 3);
            test_rain(d, &seq, &scene);
#ifdef PM_HAS_CLOUDS
            if (!getenv("PM_SKIP_CLOUD_SHADOW")) test_cloud_shadow(d, &seq, &scene);
#endif
            test_fog(d, &seq, &scene);
            test_thin(d, &seq);
            test_plant_roof(d, &seq);
            if (in_part(5)) test_lone_leaf_shadow(d, &seq);
            test_leaf_behind_solid(d, &seq);
            test_leaf_texture(d, &seq);
            test_leaf_wind(d, &seq);
            test_flat_cover(d, &seq);
            test_tone_presets(d, &seq, &scene);
            if (!getenv("PM_SKIP_GARBAGE")) test_garbage(d, &seq, &scene);
            free_scene(&scene);
            test_snow_edges(d, &seq);
            test_swaying_snow(d, &seq);
            test_window_edge(d, &seq);
            test_plant_window_edge(d, &seq);
            test_loading_strip(d, &seq);
            if (in_part(5)) test_window_cross(d, &seq);
            test_horizon_shadow(d, &seq);
            test_canopy_step(d, &seq);
            test_low_sun_lines(d, &seq);
            if (!getenv("PM_SUN_SKIP_PERF")) test_perf(d, &seq);
            printf("%s shaders sun (%s), %d checks\n", g_failed ? "FAILED" : "PASS", d->m4 ? "Metal 4" : "Metal 3", g_checks);
            pm_device_destroy(d);
        }
    }
    CHECK(!g_imageMismatch, "image differs from reference beyond tolerance");
    if (g_failed) return 1;
    return ran && !skipped ? 0 : 77;
}
