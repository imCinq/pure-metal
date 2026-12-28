// Offscreen regression for sun shadow flicker on far foliage (Shaders Medium and High) on the real entry points, Metal 3 and Metal 4; run it with the debug layer.
// It reuses the scene, camera and runner of tools/test_shaders_sun.m (included with its main renamed). A forest on a hillside 40 to 120 blocks away (oak like
// canopies, cutout leaves drawn with the same 16 x 16 mask the shadow trace reads, leaf coverage on as the game sends it) is seen with the pixel size of
// 2940 x 1846 at fovy 70 while the camera turns in quarter pixel steps with a sub-pixel jitter. Measured over far foliage pixels between consecutive steps:
//   - per pixel change of the final luminance and of the visibility view;
//   - change of the mean luminance of 8 x 8 pixel blocks (the visible dapple pattern);
//   - the same with the shadow trace off (flags 6: relight without shadows), the floor that the geometry alone gives (cutout holes, face shading).
//   - the same with no relight at all (vanilla: the geometry's own aliasing).
// Checks (8 x 8 blocks): the relight without shadows within 2 x vanilla (leaf faces), with shadows within 4 x vanilla, visibility change below 0.058 (limits in
// PM_FLICKER_MAX_FACE, _LIT, _VIS). PM_FLICKER_REF=1 also prints a CPU reference (exact per pixel visibility at mean leaf coverage) and the GPU error against it.
// PM_FLICKER_DUMP=prefix writes the luminance of two steps as PGM files.
// clang -fobjc-arc -O2 -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/test_shaders_flicker.m -o /tmp/pm-shaders-flicker
// MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog /tmp/pm-shaders-flicker
#define main pm_sun_test_main
#include "test_shaders_sun.m"
#undef main

#define FW 980
#define FH 616
#define NSTEP 8

static uint32_t g_maskWords[256];
static float *g_rgb[NSTEP]; // input color: albedo 0.5 with vanilla's face shade of the true face baked in (the relight divides it out)

static double hill_h(int wx, int wz) {
    double r = wz > -32 ? 0.0 : (-32.0 - wz) * 0.22;
    return 63.0 + r + 1.5 * sin(wx * 0.17) * cos(wz * 0.13);
}
static void build_forest(void) {
    memset(g_vox, 0, VOL_BYTES);
    for (int wz = -125; wz < 125; wz++) for (int wx = -125; wx < 125; wx++) {
        int h = (int)hill_h(wx, wz);
        for (int y = 50; y <= h; y++) put(wx, y, wz, 1);
    }
    rng_state = 4242u;
    for (int gz = -122; gz <= -36; gz += 4) for (int gx = -100; gx <= 100; gx += 4) {
        int tx = gx + (int)(rnd() % 3) - 1, tz = gz + (int)(rnd() % 3) - 1;
        int base = (int)hill_h(tx, tz) + 1, trunk = 4 + (int)(rnd() % 3);
        for (int y = 0; y < trunk; y++) put(tx, base + y, tz, 1);
        int top = base + trunk;
        for (int dy = -2; dy <= 2; dy++) for (int dz = -3; dz <= 3; dz++) for (int dx = -3; dx <= 3; dx++) {
            if (dx * dx + dz * dz + dy * dy * 2 > 9 + (int)(rnd() % 4)) continue;
            if (!get(tx + dx, top + dy, tz + dz)) put(tx + dx, top + dy, tz + dz, 2);
        }
    }
    finish_scene();
    fill_heightmap();
}

// A hillside of grass (id 26, crossed cutout quads) with ground cover (id 27, flat, drawn as nothing by the CPU cast: the shadow trace and the relight see the id) and
// stone pillars that throw shadows over it, 40 to 120 blocks away: the far plants of the flicker report (grass, flowers and leaf litter on the ground).
static float *g_rgbP[NSTEP];
static void build_plants(void) {
    memset(g_vox, 0, VOL_BYTES);
    for (int wz = -125; wz < 125; wz++) for (int wx = -125; wx < 125; wx++) {
        int h = (int)hill_h(wx, wz);
        for (int y = 50; y <= h; y++) put(wx, y, wz, 1);
    }
    rng_state = 777u;
    for (int wz = -122; wz <= (getenv("PM_PLANT_NEAR") ? -6 : -36); wz++) for (int wx = -100; wx <= 100; wx++) {
        int h = (int)hill_h(wx, wz);
        if (get(wx, h + 1, wz)) continue;
        uint32_t k = rnd() % 100u;
        // three fields: grass (dense, 62 %, with some flat cover), sparse flowers (12 %) in the middle, crop rows (every other column fully planted) on the right
        if (wx < -33) { if (k < 62u) put(wx, h + 1, wz, 26); else if (k < 70u) put(wx, h + 1, wz, 27); }
        else if (wx < 33) { if (k < 12u) put(wx, h + 1, wz, 26); }
        else if ((wx & 1) == 0 && (wz & 3) != 3) put(wx, h + 1, wz, 26);
    }
    for (int gz = -118; gz <= -40; gz += 9) for (int gx = -96; gx <= 96; gx += 9) {
        int tx = gx + (int)(rnd() % 3), tz = gz + (int)(rnd() % 3), base = (int)hill_h(tx, tz) + 1;
        for (int y = 0; y < 5; y++) put(tx, base + y, tz, 1);
    }
    finish_scene();
    fill_heightmap();
}
static double lum(const float *p) { return 0.2126 * p[0] + 0.7152 * p[1] + 0.0722 * p[2]; }

// Far foliage: a leaf voxel right behind the hit, 40 to 120 blocks away.
static int g_farId = 2; // the voxel id the measured pixels belong to: 2 leaves, 26 upright plants
static double g_r0 = 40.0, g_r1 = 120.0; // the distance range of the measured pixels
static int far_leaf(const Frame *f, int i) {
    if (f->depth[i] <= 0.0f) return 0;
    double w = f->view[i];
    if (w < g_r0 || w > g_r1) return 0;
    const double *h = f->hit + i * 3, *n = f->nrm + i * 3;
    int vx = (int)floor(h[0] - n[0] * 0.01) + g_win[0], vy = (int)floor(h[1] - n[1] * 0.01) + g_win[1], vz = (int)floor(h[2] - n[2] * 0.01) + g_win[2];
    int id = get(vx, vy, vz);
    if (g_farId == 126) { // the plant field: plants and the ground cells that carry one
        return id == 26;
    }
    return id == g_farId;
}

typedef struct { double pix, pixBig, blk, blkBig; long n, nb, tuftPairs, tuftJumps; } Inst;

// CPU reference visibility of a far leaf pixel with each leaf plane at the mask's mean coverage (the limit the leaf coverage fades to at distance): march from inside
// the pixel's own leaf voxel toward the sun, every further leaf voxel costs two planes, a solid voxel is full shadow.
static double g_meanCov = 0.0;
static double ref_leaf_vis(const Frame *f, int i, const double L[3]) {
    const double *h = f->hit + i * 3, *n = f->nrm + i * 3;
    double o[3] = { h[0] - n[0] * 0.02, h[1] - n[1] * 0.02, h[2] - n[2] * 0.02 };
    int v[3], stp[3]; double tn[3], td[3];
    for (int a = 0; a < 3; a++) {
        double dd = fabs(L[a]) < 1e-8 ? 1e-8 : L[a];
        v[a] = (int)floor(o[a]); stp[a] = dd > 0 ? 1 : -1;
        tn[a] = ((v[a] + (dd > 0 ? 1 : 0)) - o[a]) / dd; td[a] = fabs(1.0 / dd);
    }
    double trans = 1.0; int leaf = 0;
    for (int it = 0; it < 600; it++) {
        int ax = (tn[0] <= tn[1] && tn[0] <= tn[2]) ? 0 : (tn[1] <= tn[2] ? 1 : 2);
        v[ax] += stp[ax]; tn[ax] += td[ax];
        if (v[0] < 0 || v[0] > 255 || v[2] < 0 || v[2] > 255 || v[1] < 0 || v[1] > 383) break;
        int id = g_vox[tex_index(v[0], v[1], v[2])];
        if (id == 1) return 0.0;
        if (id == 2) { trans *= (1.0 - g_meanCov) * (1.0 - g_meanCov); leaf = 1; }
    }
    return leaf ? 0.15 + 0.85 * trans : 1.0;
}

static void dump_pgm(const char *name, const Out *o) {
    FILE *fp = fopen(name, "wb");
    if (!fp) return;
    fprintf(fp, "P5 %d %d 255\n", o->W, o->H);
    for (int i = 0; i < o->W * o->H; i++) { double v = lum(o->rgba + i * 4); fputc((int)fmin(255.0, fmax(0.0, v * 255.0 + 0.5)), fp); }
    fclose(fp);
}

// Runs NSTEP camera steps with the given preset (1 Medium, 2 High), flags and debug view and measures the change between consecutive steps.
static double g_sunEl = 40.0, g_sunAz = 60.0;
static Inst measure_rgb(PMDevice *d, uint64_t *seq, Scene *scene, Frame *fr, float **rgb, int preset, int ao, int flags, int debug, int view, double meanRgb[4]) {
    Inst r; memset(&r, 0, sizeof(r));
    Out prev; memset(&prev, 0, sizeof(prev));
    for (int k = 0; k < NSTEP; k++) {
        g_aoMode = ao;
        SunCfg c = default_cfg();
        set_light_elevation(&c, g_sunEl, g_sunAz);
        c.div = preset == 2 ? 2 : 4; c.taps = preset == 2 ? 16 : 12; c.passes = preset == 2 ? 2 : 1;
        c.flags = flags; c.debug = debug; c.top = 110;
        int res = 0;
        Out o = run_sun(d, seq, scene, &fr[k], &c, rgb[k], &res, NULL);
        if (meanRgb) for (int i = 0; i < FW * FH; i++) if (far_leaf(&fr[k], i)) { for (int j = 0; j < 3; j++) meanRgb[j] += o.rgba[i * 4 + j]; meanRgb[3]++; }
        g_aoMode = 0;
        CHECK(res == 1, "sun pass result %d", res);
        if (getenv("PM_FLICKER_DUMP") && debug == 0 && flags == 7 && k <= 1 && d->m4 == 0) {
            char nm[600]; snprintf(nm, sizeof nm, "%s.%s.%d.pgm", getenv("PM_FLICKER_DUMP"), preset == 2 ? "high" : "medium", k); dump_pgm(nm, &o);
        }
        if (k > 0) {
            const Frame *a = &fr[k - 1], *b = &fr[k];
            for (int i = 0; i < FW * FH; i++) {
                if (!far_leaf(a, i) || !far_leaf(b, i)) continue;
                double va = view ? prev.rgba[i * 4] : lum(prev.rgba + i * 4), vb = view ? o.rgba[i * 4] : lum(o.rgba + i * 4);
                double dv = fabs(vb - va);
                r.pix += dv; r.pixBig += dv > 0.05; r.n++;
                // A pan can reveal a different, legitimately darker tuft. Isolate
                // shadow changes where both frames hit the same upright plant.
                if (view && g_farId == 126 && a->material[i] == 26 && b->material[i] == 26) {
                    const double *p = a->hit + 3*i, *q = b->hit + 3*i;
                    if (floor(p[0]) == floor(q[0]) && floor(p[1]) == floor(q[1]) && floor(p[2]) == floor(q[2])) {
                        r.tuftPairs++;
                        r.tuftJumps += dv > 0.05;
                    }
                }
            }
            for (int by = 0; by + 8 <= FH; by += 8) for (int bx = 0; bx + 8 <= FW; bx += 8) {
                double sa = 0, sb = 0; int n = 0;
                for (int y = by; y < by + 8; y++) for (int x = bx; x < bx + 8; x++) {
                    int i = y * FW + x;
                    if (!far_leaf(a, i) || !far_leaf(b, i)) continue;
                    sa += view ? prev.rgba[i * 4] : lum(prev.rgba + i * 4); sb += view ? o.rgba[i * 4] : lum(o.rgba + i * 4); n++;
                }
                if (n < 48) continue;
                double dv = fabs(sb - sa) / n;
                r.blk += dv; r.blkBig += dv > 0.02; r.nb++;
            }
            free_out(&prev);
        }
        prev = o;
    }
    free_out(&prev);
    if (r.n) { r.pix /= r.n; r.pixBig = 100.0 * r.pixBig / r.n; }
    if (r.nb) { r.blk /= r.nb; r.blkBig = 100.0 * r.blkBig / r.nb; }
    if (meanRgb && meanRgb[3] > 0) for (int j = 0; j < 3; j++) meanRgb[j] /= meanRgb[3];
    return r;
}
static Inst measure(PMDevice *d, uint64_t *seq, Scene *scene, Frame *fr, int preset, int flags, int debug, int view) {
    return measure_rgb(d, seq, scene, fr, g_rgb, preset, preset, flags, debug, view, NULL);
}

static void report_reference(Frame *fr, const Out *gpuVis) {
    SunCfg c = default_cfg();
    set_light_elevation(&c, 40.0, 60.0);
    double L[3] = { c.light[0], c.light[1], c.light[2] };
    static float *rv[NSTEP];
    for (int k = 0; k < NSTEP; k++) {
        rv[k] = malloc((size_t)FW * FH * sizeof(float));
        for (int i = 0; i < FW * FH; i++) rv[k][i] = far_leaf(&fr[k], i) ? (float)ref_leaf_vis(&fr[k], i, L) : -1.0f;
    }
    double pix = 0, blk = 0; long n = 0, nb = 0;
    for (int k = 1; k < NSTEP; k++) {
        for (int i = 0; i < FW * FH; i++) if (rv[k][i] >= 0 && rv[k - 1][i] >= 0) { pix += fabs(rv[k][i] - rv[k - 1][i]); n++; }
        for (int by = 0; by + 8 <= FH; by += 8) for (int bx = 0; bx + 8 <= FW; bx += 8) {
            double sa = 0, sb = 0; int m = 0;
            for (int y = by; y < by + 8; y++) for (int x = bx; x < bx + 8; x++) { int i = y * FW + x; if (rv[k][i] >= 0 && rv[k - 1][i] >= 0) { sa += rv[k - 1][i]; sb += rv[k][i]; m++; } }
            if (m >= 48) { blk += fabs(sb - sa) / m; nb++; }
        }
    }
    double err = 0, bigErr = 0; long ne = 0;
    if (gpuVis) for (int i = 0; i < FW * FH; i++) if (rv[0][i] >= 0) { double e = fabs(gpuVis->rgba[i * 4] - rv[0][i]); err += e; bigErr += e > 0.3; ne++; }
    printf("  CPU reference (per pixel, mean leaf coverage %.3f): visibility per pixel change %.4f, 8x8 blocks %.4f; GPU first frame against it: mean error %.4f, over 0.3 in %.1f %%\n",
           g_meanCov, pix / fmax(n, 1), blk / fmax(nb, 1), err / fmax(ne, 1), 100.0 * bigErr / fmax(ne, 1));
    for (int k = 0; k < NSTEP; k++) free(rv[k]);
}

static void test_flicker(PMDevice *d, uint64_t *seq, Scene *scene, Frame *fr, int preset) {
    const char *pn = preset == 2 ? "High" : "Medium";
    if (getenv("PM_FLICKER_REF")) {
        g_aoMode = preset;
        SunCfg c = default_cfg();
        set_light_elevation(&c, 40.0, 60.0);
        c.div = preset == 2 ? 2 : 4; c.taps = preset == 2 ? 16 : 12; c.passes = preset == 2 ? 2 : 1; c.debug = 1; c.top = 110;
        int res = 0;
        Out o = run_sun(d, seq, scene, &fr[0], &c, g_rgb[0], &res, NULL);
        g_aoMode = 0;
        report_reference(fr, &o);
        free_out(&o);
    }
    Inst lit = measure(d, seq, scene, fr, preset, 7, 0, 0);
    Inst flo = measure(d, seq, scene, fr, preset, 6, 0, 0);
    Inst vis = measure(d, seq, scene, fr, preset, 7, 1, 1);
    Inst van = measure(d, seq, scene, fr, preset, 0, 0, 0);
    printf("  %s %s far foliage (40..120 blocks, %ld px pairs, %ld blocks): luminance per pixel mean %.4f (>0.05: %.1f %%), 8x8 blocks mean %.4f (>0.02: %.1f %%); "
           "no-shadow floor per pixel %.4f (%.1f %%), blocks %.4f (%.1f %%); visibility per pixel mean %.4f (>0.05: %.1f %%), blocks %.4f; vanilla (no relight) per pixel %.4f, blocks %.4f\n",
           mode_name(d), pn, lit.n, lit.nb, lit.pix, lit.pixBig, lit.blk, lit.blkBig, flo.pix, flo.pixBig, flo.blk, flo.blkBig, vis.pix, vis.pixBig, vis.blk, van.pix, van.blk);
    CHECK(lit.n > 20000 && lit.nb > 300, "%s: too few far foliage samples (%ld px, %ld blocks)", pn, lit.n, lit.nb);
    // Limits against vanilla (no relight), whose geometry alone moves 8 x 8 block means by about 0.003 here. Before the fix (f8b2f07): relight without shadows
    // 0.0225 / 0.0149 (Medium / High, leaf faces from noisy depth normals), with shadows 0.0191 / 0.0135, visibility blocks 0.067 / 0.048.
    double kFace = getenv("PM_FLICKER_MAX_FACE") ? atof(getenv("PM_FLICKER_MAX_FACE")) : 2.0;
    double kLit = getenv("PM_FLICKER_MAX_LIT") ? atof(getenv("PM_FLICKER_MAX_LIT")) : 4.0;
    double maxVis = getenv("PM_FLICKER_MAX_VIS") ? atof(getenv("PM_FLICKER_MAX_VIS")) : 0.058;
    CHECK(flo.blk <= kFace * van.blk + 0.001, "%s: far leaf faces flicker in the relight without shadows (8x8 block change %.4f, vanilla %.4f)", pn, flo.blk, van.blk);
    CHECK(lit.blk <= kLit * van.blk + 0.001, "%s: far foliage dapple flickers (8x8 block change %.4f, vanilla %.4f)", pn, lit.blk, van.blk);
    CHECK(vis.blk <= maxVis, "%s: far foliage visibility flickers (8x8 block change %.4f)", pn, vis.blk);
    // The fixture must hold both lit and shadowed far foliage (visibility forced to 1 would pass the bounds above).
    {
        g_aoMode = preset;
        SunCfg c = default_cfg();
        set_light_elevation(&c, 40.0, 60.0);
        c.div = preset == 2 ? 2 : 4; c.taps = preset == 2 ? 16 : 12; c.passes = preset == 2 ? 2 : 1; c.debug = 1; c.top = 110;
        int res = 0;
        Out o = run_sun(d, seq, scene, &fr[0], &c, g_rgb[0], &res, NULL);
        g_aoMode = 0;
        long n = 0, litN = 0, darkN = 0;
        for (int i = 0; i < FW * FH; i++) if (far_leaf(&fr[0], i)) { n++; litN += o.rgba[i * 4] > 0.9f; darkN += o.rgba[i * 4] < 0.5f; }
        free_out(&o);
        printf("  %s %s far foliage visibility: %.1f %% lit (> 0.9), %.1f %% shadowed (< 0.5)\n", mode_name(d), pn, 100.0 * litN / fmax(n, 1), 100.0 * darkN / fmax(n, 1));
        CHECK(litN > n / 10 && darkN > n / 10, "%s: the fixture needs lit and shadowed far foliage (%ld lit, %ld shadowed of %ld)", pn, litN, darkN, n);
    }
}

// Far plants (grass, flowers, ground cover): the same 8 x 8 block measure as the forest, over pixels whose block is an upright plant (id 26). Before the plant
// fix a far plant pixel took its class from the noisy depth normal (an axis aligned normal reads as a solid face), the face dependent light, and a visibility per
// trace texel; the report limits are against vanilla (no relight) like the forest's.
// The plant field as the game sees it beyond the 8 chunk voxel window: the columns are unknown, only the heightmap (MOTION_BLOCKING_NO_LEAVES: the ground, plants do
// not count) is known. The voxels stay in the CPU scene, so the measured pixels are the same plants.
static void plants_unknown(void) {
    for (int cx = -7; cx <= 6; cx++) for (int cz = -8; cz <= -3; cz++) set_column_known(cx, cz, 0);
    for (int wz = -125; wz < 125; wz++) for (int wx = -125; wx < 125; wx++) {
        // The pillars still block motion beyond the voxel window. Only skip the plants.
        int h = (int)hill_h(wx, wz);
        while (get(wx, h + 1, wz) == 1) h++;
        g_height[(wz & 511) * 512 + (wx & 511)] = (uint16_t)(h + 2);
    }
}
static int g_unknownTag = 0;
static void test_plants(PMDevice *d, uint64_t *seq, Scene *scene, Frame *fr, int preset) {
    const char *pn = preset == 2 ? (g_unknownTag ? "High (beyond the window)" : "High") : (g_unknownTag ? "Medium (beyond the window)" : "Medium");
    g_farId = getenv("PM_FLK_ID") ? atoi(getenv("PM_FLK_ID")) : 126;
    if (getenv("PM_FLK_R0")) { g_r0 = atof(getenv("PM_FLK_R0")); g_r1 = atof(getenv("PM_FLK_R1")); }
    Inst lit = measure_rgb(d, seq, scene, fr, g_rgbP, preset, preset, 7, 0, 0, NULL);
    Inst flo = measure_rgb(d, seq, scene, fr, g_rgbP, preset, preset, 6, 0, 0, NULL);
    Inst vis = measure_rgb(d, seq, scene, fr, g_rgbP, preset, preset, 7, 1, 1, NULL);
    Inst van = measure_rgb(d, seq, scene, fr, g_rgbP, preset, preset, 0, 0, 0, NULL);
    g_farId = 2;
    printf("  %s %s far plants (40..120 blocks, %ld px pairs, %ld blocks): luminance 8x8 blocks mean %.4f (>0.02: %.1f %%), no-shadow floor %.4f, visibility blocks %.4f, vanilla %.4f\n",
           mode_name(d), pn, lit.n, lit.nb, lit.blk, lit.blkBig, flo.blk, vis.blk, van.blk);
    CHECK(lit.n > 20000 && lit.nb > 300, "%s: too few far plant samples (%ld px, %ld blocks)", pn, lit.n, lit.nb);
    // Absolute limits, measured before the plant fix (Medium / High): relight without shadows 0.0031 / 0.0015, final 0.0041 / 0.0026 (5.4 / 2.1 % of the blocks above 0.02),
    // visibility 0.0123 / 0.0104; after: 0.0006, 0.0014 / 0.0013 (0.8 / 0.7 %), 0.0073 / 0.0068. (vanilla's own plant color does not change between steps in this fixture, the geometry is baked into the input color).
    double maxFace = getenv("PM_PLANT_MAX_FACE") ? atof(getenv("PM_PLANT_MAX_FACE")) : (g_unknownTag ? 0.0018 : 0.0012); // beyond the window (before the fix 0.0428): the ground texels between the plants share the pixel blocks
    double maxLit = getenv("PM_PLANT_MAX_LIT") ? atof(getenv("PM_PLANT_MAX_LIT")) : 0.0022;
    double maxVis = getenv("PM_PLANT_MAX_VIS") ? atof(getenv("PM_PLANT_MAX_VIS")) : 0.0095;
    double maxBig = getenv("PM_PLANT_MAX_BIG") ? atof(getenv("PM_PLANT_MAX_BIG")) : 2.5;
    CHECK(flo.blk <= maxFace, "%s: far plant faces flicker in the relight without shadows (8x8 block change %.4f)", pn, flo.blk);
    CHECK(lit.blk <= maxLit, "%s: far plants flicker (8x8 block change %.4f)", pn, lit.blk);
    CHECK(lit.blkBig <= maxBig, "%s: far plant blocks change by more than 0.02 (%.1f %%)", pn, lit.blkBig);
    CHECK(vis.blk <= maxVis, "%s: far plant visibility flickers (8x8 block change %.4f)", pn, vis.blk);
    if (!g_unknownTag && !getenv("PM_FLK_ID") && !getenv("PM_FLK_R0") && !getenv("PM_PLANT_PITCH") && !getenv("PM_FLICKER_SUN")) {
        CHECK(vis.tuftPairs > 20000 && vis.tuftJumps * 5000 <= vis.tuftPairs,
              "%s: shadow visibility jumps on the same tuft (%ld of %ld)", pn, vis.tuftJumps, vis.tuftPairs);
    }
}

// MetalFX Temporal: the camera is still and the projection moves by the Halton (2, 3) sequence in +-0.5 pixel, 8 frames. A pixel that sees the same block in all 8 frames
// must keep its light: the per pixel standard deviation of the relight against vanilla's own (the baked color does not change with the jitter for the same face).
static float *g_rgbJ[NSTEP];
static double halton(int i, int b) { double f = 1.0, r = 0.0; while (i > 0) { f /= b; r += f * (i % b); i /= b; } return r; }
static double g_jitStd[2];
static void test_halton(PMDevice *d, uint64_t *seq, Scene *scene, Frame *fj, int preset, int id, const char *what) {
    const char *pn = preset == 2 ? "High" : "Medium";
    g_farId = id; g_r0 = 3.0; g_r1 = 200.0;
    static double S[2][FW * FH], Q[2][FW * FH];
    memset(S, 0, sizeof S); memset(Q, 0, sizeof Q);
    static unsigned char ok[FW * FH];
    memset(ok, 1, sizeof ok);
    for (int pass = 0; pass < 2; pass++) { // 0: relight with shadows and AO, 1: vanilla (flags 0)
        for (int k = 0; k < NSTEP; k++) {
            g_aoMode = preset;
            SunCfg c = default_cfg();
            set_light_elevation(&c, g_sunEl, g_sunAz);
            c.div = preset == 2 ? 2 : 4; c.taps = preset == 2 ? 16 : 12; c.passes = preset == 2 ? 2 : 1;
            c.flags = pass == 0 ? 7 : 0; c.debug = 0; c.top = 110;
            int res = 0;
            Out o = run_sun(d, seq, scene, &fj[k], &c, g_rgbJ[k], &res, NULL);
            g_aoMode = 0;
            CHECK(res == 1, "sun pass result %d", res);
            for (int i = 0; i < FW * FH; i++) {
                double v = lum(o.rgba + i * 4);
                S[pass][i] += v; Q[pass][i] += v * v;
                if (pass == 0 && !far_leaf(&fj[k], i)) ok[i] = 0;
            }
            free_out(&o);
        }
    }
    double st[2] = { 0, 0 }; long n = 0;
    for (int i = 0; i < FW * FH; i++) {
        if (!ok[i]) continue;
        for (int p = 0; p < 2; p++) { double m = S[p][i] / NSTEP; st[p] += sqrt(fmax(Q[p][i] / NSTEP - m * m, 0.0)); }
        n++;
    }
    g_jitStd[0] = st[0] / fmax(n, 1); g_jitStd[1] = st[1] / fmax(n, 1);
    printf("  %s %s Halton jitter 8 frames, %s (%ld px): per pixel luminance std relight %.4f, vanilla %.4f\n", mode_name(d), pn, what, n, g_jitStd[0], g_jitStd[1]);
    // Measured (Medium / High): ground 0.0030 / 0.0026, plants 0.0017 / 0.0009 (vanilla's own ground 0.0011: its face shade follows the depth normal under jitter).
    CHECK(n > 20000, "%s: too few %s pixels in all 8 jittered frames (%ld)", pn, what, n);
    CHECK(g_jitStd[0] < (id == 1 ? 0.006 : 0.004), "%s: the %s light moves with the Temporal jitter (per pixel std %.4f)", pn, what, g_jitStd[0]);
    g_farId = 2; g_r0 = 40.0; g_r1 = 120.0;
}

// Review cases at a distance (pixel size of 2940 x 1846 at fovy 70), Medium and High:
//   a. a leaf wall's sunlit +X face near the edges between its blocks is never shadowed by its own neighbour (an edge must not pick the perpendicular plane);
//   b. the back one of two adjacent leaf layers 190 blocks away, seen through the front layer's holes, takes the light of the front layer block in front of it (far
//      foliage: one visibility per canopy surface block, whatever hole or face a pixel hits; before the far foliage fix it had to stay in the front layer's shade);
//   c. lone far leaf blocks in front of a stone wall (between non-leaf shadow texels) show the face independent grey in the normal view (before: their exact face).
static void build_review_scene(void) {
    build_flat_floor();
    for (int z = -60; z <= -20; z++) for (int y = 64; y <= 67; y++) put(-20, y, z, 2);                  // a: wall, +X face at x -19
    for (int x = 0; x <= 40; x++) for (int y = 64; y <= 70; y++) { put(x, y, -100, 2); put(x, y, -101, 2); } // b: layers, front face z -99, back plane z -100
    for (int x = -70; x <= -30; x++) for (int y = 64; y <= 72; y++) put(x, y, -75, 1);                  // c: stone wall
    for (int x = -66; x <= -34; x += 4) put(x, 67, -60, 2);                                              //    lone leaves before it
    for (int tx = 3; tx <= 23; tx += 5) {                                                               // d: trees beyond the voxel window (columns unknown below)
        for (int y = 64; y <= 67; y++) put(tx, y, -40, 1);
        for (int dy = 0; dy <= 2; dy++) for (int dz = -2; dz <= 2; dz++) for (int dx = -2; dx <= 2; dx++) if (abs(dx) + abs(dz) + dy < 5 && !get(tx + dx, 68 + dy, -40 + dz)) put(tx + dx, 68 + dy, -40 + dz, 2);
    }
    for (int x = 22; x <= 38; x++) for (int z = -60; z <= -50; z++) for (int y = 72; y <= 73; y++)      // e: a canopy with one block gaps, 145 blocks out
        if (x % 3 != 0 || z % 3 != 0) put(x, y, z, 2);
    finish_scene();
    fill_heightmap();
}
// Case d of the review scene: after the frame is made, the chunks of the trees become unknown columns (the game's view beyond the 8 chunk voxel window, where only
// the heightmap is known), and their heightmap is the game's MOTION_BLOCKING_NO_LEAVES (leaves do not count).
static void review_unknown(void) {
    for (int cx = 0; cx <= 1; cx++) for (int cz = -3; cz <= -3; cz++) set_column_known(cx, cz, 0);
    for (int wz = -48; wz < -32; wz++) for (int wx = 0; wx < 32; wx++) {
        int h = 0;
        for (int y = VY - 1; y >= 0; y--) { int id = get(wx, y, wz); if (id != 0 && id != 2) { h = y + 1; break; } }
        g_height[(wz & 511) * 512 + (wx & 511)] = (uint16_t)(h + 1);
    }
}
static int vox_behind(const Frame *f, int i) {
    const double *h = f->hit + i * 3, *n = f->nrm + i * 3;
    return get((int)floor(h[0] - n[0] * 0.01) + g_win[0], (int)floor(h[1] - n[1] * 0.01) + g_win[1], (int)floor(h[2] - n[2] * 0.01) + g_win[2]);
}
static void test_review(PMDevice *d, uint64_t *seq, Scene *scene, const Frame *f, const Frame *nearby, int preset) {
    const char *pn = preset == 2 ? "High" : "Medium";
    SunCfg c = default_cfg();
    set_light_elevation(&c, 40.0, 60.0);
    c.div = preset == 2 ? 2 : 4; c.taps = preset == 2 ? 16 : 12; c.passes = preset == 2 ? 2 : 1; c.top = 110;
    g_aoMode = preset;
    int res = 0;
    c.debug = 1;
    Out ov = run_sun(d, seq, scene, f, &c, NULL, &res, NULL);
    Out nearVis = run_sun(d, seq, scene, nearby, &c, NULL, &res, NULL);
    c.debug = 2;
    Out on = run_sun(d, seq, scene, f, &c, NULL, &res, NULL);
    g_aoMode = 0;
    long nA = 0, badA = 0, nB = 0, badB = 0, nC = 0, badC = 0, nD = 0, badD = 0, nE = 0, badE = 0;
    const double L[3] = { c.light[0], c.light[1], c.light[2] };
    double frontV = 0.0; long nF = 0;
    for (int i = 0; i < f->W * f->H; i++) {
        if (f->depth[i] <= 0.0f || vox_behind(f, i) != 2) continue;
        const double *h = f->hit + i * 3, *n = f->nrm + i * 3;
        if (n[2] > 0.5 && fabs(h[2] + g_win[2] + 99.0) < 1e-6) { frontV += ov.rgba[i * 4]; nF++; }
    }
    frontV /= fmax(nF, 1);
    for (int i = 0; i < f->W * f->H; i++) {
        if (f->depth[i] <= 0.0f) continue;
        const double *h = f->hit + i * 3, *n = f->nrm + i * 3;
        double wx = h[0] + g_win[0], wz = h[2] + g_win[2];
        if (vox_behind(f, i) != 2) continue;
        float v = ov.rgba[i * 4];
        if (n[0] > 0.5 && fabs(wx + 19.0) < 1e-6) { nA++; badA += v < 0.85f; if (v < 0.85f && getenv("PM_FLICKER_WHERE")) printf("    wall px %d %d v %.3f w %.2f y %.2f z %.2f\n", i % f->W, i / f->W, v, f->view[i], h[1] + g_win[1], wz); }
        else if (n[2] > 0.5 && fabs(wz + 100.0) < 1e-6) { nB++; badB += fabs(v - frontV) > 0.15; }
        else if (wz > -61.0 && wz < -58.9 && wx < -30.0) {
            nC++;
            int ok = 1;
            for (int k = 0; k < 3; k++) ok &= fabsf(on.rgba[i * 4 + k] - 0.5f) < 0.02f;
            badC += !ok;
        } else if (wx >= 0.0 && wx < 32.0 && wz >= -48.0 && wz < -32.0) {
            nD++;
            int ok = 1;
            for (int k = 0; k < 3; k++) ok &= fabsf(on.rgba[i * 4 + k] - 0.5f) < 0.02f;
            badD += !ok;
        }
    }
    // Check both sides of the leaf shadow fade. The original view is 145 blocks away.
    for (int near = 0; near <= 1; near++) {
        const Frame *view = near ? nearby : f;
        const Out *vis = near ? &nearVis : &ov;
        long count = 0, lit = 0;
        for (int i = 0; i < view->W * view->H; i++) {
            if (view->depth[i] <= 0.0f) continue;
            const double *h = view->hit + i * 3, *n = view->nrm + i * 3;
            double wx = h[0] + g_win[0], wz = h[2] + g_win[2];
            if (wx < 22 || wx >= 39 || wz < -60 || wz >= -49 || n[1] <= 0.5 || vox_behind(view, i) != 1) continue;
            if (!ref_shadow(h, n, L, view->view[i])) continue;
            count++;
            lit += vis->rgba[i * 4] > 0.75f;
        }
        if (near) { nE = count; badE = lit; }
        else CHECK(count > 100 && count - lit <= count / 20, "%s: far canopy shadow did not fade (%ld of %ld lit)", pn, lit, count);
    }
    free_out(&nearVis);
    free_out(&ov); free_out(&on);
    printf("  %s %s review cases: wall face near block edges shadowed %ld of %ld; back leaf layer at 190 blocks off the front layer's light (%.3f) %ld of %ld; "
           "lone far leaves not face independent %ld of %ld; far leaves beyond the voxel window not face independent %ld of %ld; shadowed ground in canopy gaps lit %ld of %ld\n", mode_name(d), pn, badA, nA, frontV, badB, nB, badC, nC, badD, nD, badE, nE);
    CHECK(nA > 2000 && nB > 300 && nC > 100 && nD > 300, "%s: review scene too small (%ld %ld %ld %ld)", pn, nA, nB, nC, nD);
    CHECK(badA == 0, "%s: a leaf face shadows itself at block edges (%ld of %ld)", pn, badA, nA); // 23 of 2453 before the review fixes
    CHECK(badB <= nB / 20, "%s: the back leaf layer does not take the front layer's light (%ld of %ld)", pn, badB, nB);
    CHECK(badC <= nC / 20, "%s: lone far leaves are lit by their face (%ld of %ld)", pn, badC, nC);
    CHECK(nE > 100 && badE <= nE / 20, "%s: shadowed ground seen through canopy gaps is lit (%ld of %ld)", pn, badE, nE);
    CHECK(badD <= nD / 20, "%s: far leaves beyond the voxel window are lit by their face (%ld of %ld)", pn, badD, nD);
}

// Game-like far foliage (the in-game diagnosis of 2026-12-05: with AO and sun shadows off, Medium still flickered on a far forest where Low is flat and stable).
// Same forest and camera turn, but the frame is made the way the game makes it: the leaf cutout uses the mipmapped alpha (4 levels, the 2^L box average, linear
// between levels, opaque at alpha >= 0.5) at the pixel's footprint, the leaf texture has varied texel colors (mip averaged), and every pixel has vanilla's sky
// light (flood filled: open columns 15, -1 per block elsewhere, so faces seen through holes inside a canopy are darker) baked into its color with the face shade.
// Low is the input unchanged (no relight); Medium with visibility forced to 1 (flags 6, AO off) is the isolation key's mode 3.
#define LY0 40
#define LYN 88
static uint8_t *g_skyl;
static float *g_rgbG[NSTEP];
static size_t sl_idx(int lx, int y, int lz) { return ((size_t)lx * 256 + lz) * LYN + (size_t)(y - LY0); }
static int vox_l(int lx, int y, int lz) { return g_vox[tex_index(lx, y - g_win[1], lz)]; }
static void compute_skylight(void) {
    size_t n = (size_t)256 * 256 * LYN;
    if (!g_skyl) g_skyl = malloc(n);
    memset(g_skyl, 0, n);
    int *q = malloc(n * sizeof(int));
    size_t qh = 0, qt = 0;
    for (int lx = 0; lx < 256; lx++) for (int lz = 0; lz < 256; lz++)
        for (int y = LY0 + LYN - 1; y >= LY0 && vox_l(lx, y, lz) == 0; y--) { g_skyl[sl_idx(lx, y, lz)] = 15; q[qt++] = (int)sl_idx(lx, y, lz); }
    while (qh < qt) {
        int c = q[qh++];
        int y = c % LYN + LY0, lz = (c / LYN) % 256, lx = c / LYN / 256, L = g_skyl[c];
        if (L <= 1) continue;
        const int nb[6][3] = { { 1, 0, 0 }, { -1, 0, 0 }, { 0, 1, 0 }, { 0, -1, 0 }, { 0, 0, 1 }, { 0, 0, -1 } };
        for (int k = 0; k < 6; k++) {
            int x2 = lx + nb[k][0], y2 = y + nb[k][1], z2 = lz + nb[k][2];
            if (x2 < 0 || x2 > 255 || z2 < 0 || z2 > 255 || y2 < LY0 || y2 >= LY0 + LYN || vox_l(x2, y2, z2) == 1) continue;
            size_t j = sl_idx(x2, y2, z2);
            if (g_skyl[j] < L - 1) { g_skyl[j] = (uint8_t)(L - 1); q[qt++] = (int)j; }
        }
    }
    free(q);
}
static int sky_front(const double h[3], const double nn[3]) {
    int lx = (int)floor(h[0] + nn[0] * 0.5), y = (int)floor(h[1] + nn[1] * 0.5), lz = (int)floor(h[2] + nn[2] * 0.5);
    if (y >= LY0 + LYN) return 15;
    if (lx < 0 || lx > 255 || lz < 0 || lz > 255 || y < LY0) return 0;
    return g_skyl[sl_idx(lx, y, lz)];
}
static double tex_shade(int ix, int iy) { uint32_t h = ref_hash3(ix, iy, 7); return 0.55 + 0.45 * (double)(h & 255u) / 255.0; }
static double leaf_mip_shade(int ix, int iy, int l) {
    int s = 1 << l, x0 = ix & ~(s - 1), y0 = iy & ~(s - 1), n = 0; double sum = 0;
    for (int y = y0; y < y0 + s; y++) for (int x = x0; x < x0 + s; x++) if ((g_maskWords[y >> 1] >> (((y & 1) << 4) + x)) & 1u) { sum += tex_shade(x, y); n++; }
    return n ? sum / n : tex_shade(ix, iy);
}
// Game-like input color of every frame (needs compute_skylight and the frames' light data rewritten).
static void make_game_rgb(Frame *fr, double pixRad, float brightness) {
    uint32_t lut[256];
    build_lut(brightness, lut);
    for (int k = 0; k < NSTEP; k++) {
        Frame *f = &fr[k];
        double o[3] = { f->cam.pos[0] - g_win[0], f->cam.pos[1] - g_win[1], f->cam.pos[2] - g_win[2] };
        g_rgbG[k] = malloc((size_t)FW * FH * 3 * sizeof(float));
        for (int i = 0; i < FW * FH; i++) {
            float *c = g_rgbG[k] + i * 3;
            c[0] = c[1] = c[2] = 0.0f;
            if (f->depth[i] <= 0.0f) continue;
            const double *h = f->hit + i * 3, *n = f->nrm + i * 3;
            int sky = sky_front(h, n);
            f->sky[i] = (uint8_t)sky;
            double lold = ((lut[sky * 16] >> 8) & 255u) * 0.01;
            double sh = fabs(n[0]) > 0.5 ? 0.6 : (n[1] > 0.5 ? 1.0 : (n[1] < -0.5 ? 0.5 : 0.8));
            int vx = (int)floor(h[0] - n[0] * 0.01), vy = (int)floor(h[1] - n[1] * 0.01), vz = (int)floor(h[2] - n[2] * 0.01);
            double alb[3] = { 0.42, 0.40, 0.37 };
            if (vox_l(vx, vy, vz) == 2) {
                double q[3] = { fmin(fmax(h[0] - vx, 0.0), 0.9999), fmin(fmax(h[1] - vy, 0.0), 0.9999), fmin(fmax(h[2] - vz, 0.0), 0.9999) };
                double u = q[0], vv = q[2];
                if (fabs(n[0]) > 0.5) { u = q[2]; vv = fmin(1.0 - q[1], 0.9999); } else if (fabs(n[2]) > 0.5) { u = q[0]; vv = fmin(1.0 - q[1], 0.9999); }
                int ix = (int)(u * 16.0), iy = (int)(vv * 16.0);
                double d[3] = { h[0] - o[0], h[1] - o[1], h[2] - o[2] }, dl = sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
                double cs = fabs(d[0] * n[0] + d[1] * n[1] + d[2] * n[2]) / dl;
                double lod = fmin(fmax(log2(dl * pixRad * 16.0 / fmax(cs, 0.05)), 0.0), 4.0);
                int l0 = (int)lod; double t = leaf_mip_shade(ix, iy, l0), t1 = l0 < 4 ? leaf_mip_shade(ix, iy, l0 + 1) : t;
                double sv = t + (t1 - t) * (lod - l0);
                alb[0] = 0.30 * sv; alb[1] = 0.52 * sv; alb[2] = 0.16 * sv; // oak leaves with the plains tint
            }
            for (int j = 0; j < 3; j++) c[j] = (float)(alb[j] * lold * sh);
        }
    }
}
static void test_game(PMDevice *d, uint64_t *seq, Scene *scene, Frame *fr, int preset) {
    const char *pn = preset == 2 ? "High" : "Medium";
    if (getenv("PM_FLICKER_SUN")) sscanf(getenv("PM_FLICKER_SUN"), "%lf,%lf", &g_sunEl, &g_sunAz);
    printf("  game-like sun elevation %.0f azimuth %.0f\n", g_sunEl, g_sunAz);
    double mLow[4] = { 0 }, mV1[4] = { 0 }, mFull[4] = { 0 };
    Inst low = measure_rgb(d, seq, scene, fr, g_rgbG, preset, 0, 0, 0, 0, mLow);
    Inst v1 = measure_rgb(d, seq, scene, fr, g_rgbG, preset, 0, 6, 0, 0, mV1);
    Inst full = measure_rgb(d, seq, scene, fr, g_rgbG, preset, preset, 7, 0, 0, mFull);
    printf("  %s %s game-like far foliage (%ld px pairs, %ld blocks), 8x8 block change / per pixel: Low %.4f / %.4f, visibility 1 (mode 3) %.4f / %.4f, "
           "full %.4f / %.4f; mean color Low (%.3f %.3f %.3f) mode 3 (%.3f %.3f %.3f) full (%.3f %.3f %.3f)\n",
           mode_name(d), pn, low.n, low.nb, low.blk, low.pix, v1.blk, v1.pix, full.blk, full.pix,
           mLow[0], mLow[1], mLow[2], mV1[0], mV1[1], mV1[2], mFull[0], mFull[1], mFull[2]);
    g_sunEl = 40.0; g_sunAz = 60.0;
    CHECK(low.n > 20000 && low.nb > 300, "%s: too few game-like far foliage samples (%ld px, %ld blocks)", pn, low.n, low.nb);
    double kG = getenv("PM_FLICKER_MAX_GAME") ? atof(getenv("PM_FLICKER_MAX_GAME")) : 1.4; // 1.16 x Low measured with the far foliage path
    CHECK(v1.blk <= kG * low.blk + 0.001, "%s: game-like far foliage flickers with visibility 1 (8x8 block change %.4f, Low %.4f)", pn, v1.blk, low.blk);
}

// Random faces (the in-game view of 2026-12-05, isolation mode 7: every far tree a per pixel mix of top, side, bottom and inner faces changing every frame).
// Fancy leaves keep the faces between leaf blocks, so through cutout holes a far pixel sees inner faces. Simulated on the forest frames: every far leaf pixel's
// hit moves, per pixel and per frame at random, to one of the leaf faces its ray crosses within the canopy (the entry face or an inner face up to three blocks
// deeper: the face of the next leaf block, facing the camera), with vanilla's face shade of that face baked into its color. Low (no relight) shows the noise
// vanilla's own colors carry; the relight must not add to it: the 8 x 8 block change relative to the mean luminance stays within 1.4 x Low for Medium and High
// (2.74 / 2.46 x before the far foliage fix, 1.22 / 1.21 x after), the visibility view's 8 x 8 change below 0.02 (0.055 / 0.046 before, 0.011 after). The near range
// is checked by the image compare (tools/test_shaders_sun.m PM_SUN_REF_MAXW).
static float *g_rgbR[NSTEP];
static void randomize_faces(Frame *dst, const Frame *src, int k) {
    *dst = *src;
    size_t n = (size_t)src->W * src->H;
    dst->depth = malloc(n * 4); memcpy(dst->depth, src->depth, n * 4);
    dst->hit = malloc(n * 24); memcpy(dst->hit, src->hit, n * 24);
    dst->nrm = malloc(n * 24); memcpy(dst->nrm, src->nrm, n * 24);
    dst->view = malloc(n * 8); memcpy(dst->view, src->view, n * 8);
    dst->material = malloc(n); memcpy(dst->material, src->material, n);
    dst->sky = malloc(n); memcpy(dst->sky, src->sky, n);
    dst->blk = malloc(n); memcpy(dst->blk, src->blk, n);
    double o[3] = { src->cam.pos[0] - g_win[0], src->cam.pos[1] - g_win[1], src->cam.pos[2] - g_win[2] };
    double vpD[16];
    for (int i = 0; i < 16; i++) vpD[i] = src->vp[i];
    rng_state = 777u + 31u * (uint32_t)k;
    g_rgbR[k] = malloc(n * 3 * sizeof(float));
    for (size_t i = 0; i < n; i++) {
        if (far_leaf(src, (int)i)) {
            const double *h = src->hit + i * 3;
            double d[3] = { h[0] - o[0], h[1] - o[1], h[2] - o[2] }, dl = sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
            for (int a = 0; a < 3; a++) d[a] /= dl;
            // DDA from just inside the entry voxel: candidate faces are the crossings into a further leaf voxel (inner faces), up to three.
            double cand[4][4]; int axc[4]; int nc = 0;
            int v[3], stp[3]; double tn[3], td[3], t0 = 1e-4;
            for (int a = 0; a < 3; a++) {
                double q = h[a] + d[a] * t0, dd = fabs(d[a]) < 1e-9 ? 1e-9 : d[a];
                v[a] = (int)floor(q); stp[a] = dd > 0 ? 1 : -1;
                tn[a] = ((v[a] + (dd > 0 ? 1 : 0)) - h[a]) / dd; td[a] = fabs(1.0 / dd);
            }
            for (int it = 0; it < 6 && nc < 3; it++) {
                int ax = (tn[0] <= tn[1] && tn[0] <= tn[2]) ? 0 : (tn[1] <= tn[2] ? 1 : 2);
                double t = tn[ax];
                v[ax] += stp[ax]; tn[ax] += td[ax];
                if (get(v[0] + g_win[0], v[1] + g_win[1], v[2] + g_win[2]) != 2) break;
                for (int a = 0; a < 3; a++) cand[nc][a] = h[a] + d[a] * t;
                cand[nc][ax] = (double)(v[ax] + (stp[ax] > 0 ? 0 : 1)); // exactly on the plane
                axc[nc] = ax * 2 + (stp[ax] > 0 ? 1 : 0); // the face faces the camera: normal -step
                nc++;
            }
            int pick = (int)(rnd() % (uint32_t)(nc + 1)) - 1; // -1 keeps the entry face
            if (pick >= 0) {
                double *hh = dst->hit + i * 3, *nn = dst->nrm + i * 3;
                for (int a = 0; a < 3; a++) { hh[a] = cand[pick][a]; nn[a] = 0.0; }
                int ax = axc[pick] >> 1;
                nn[ax] = (axc[pick] & 1) ? -1.0 : 1.0;
                double cr[4] = { hh[0] - o[0], hh[1] - o[1], hh[2] - o[2], 1.0 }, clip[4];
                for (int rr = 0; rr < 4; rr++) clip[rr] = vpD[0 * 4 + rr] * cr[0] + vpD[1 * 4 + rr] * cr[1] + vpD[2 * 4 + rr] * cr[2] + vpD[3 * 4 + rr] * cr[3];
                dst->depth[i] = (float)(clip[2] / clip[3]);
                dst->view[i] = clip[3];
            }
        }
        const double *nn = dst->nrm + i * 3;
        float sh = fabs(nn[0]) > 0.5 ? 0.6f : (nn[1] > 0.5 ? 1.0f : (nn[1] < -0.5 ? 0.5f : 0.8f));
        for (int j = 0; j < 3; j++) g_rgbR[k][i * 3 + j] = 0.5f * sh;
    }
}
static void test_random_faces(PMDevice *d, uint64_t *seq, Scene *scene, Frame *frR, Frame *fr, int preset) {
    const char *pn = preset == 2 ? "High" : "Medium";
    double mLow[4] = { 0 }, mFull[4] = { 0 }, mBase[4] = { 0 }, mBaseLow[4] = { 0 };
    Inst low = measure_rgb(d, seq, scene, frR, g_rgbR, preset, 0, 0, 0, 0, mLow);
    Inst full = measure_rgb(d, seq, scene, frR, g_rgbR, preset, preset, 7, 0, 0, mFull);
    Inst vis = measure_rgb(d, seq, scene, frR, g_rgbR, preset, preset, 7, 1, 1, NULL);
    if (getenv("PM_FLICKER_DIAG")) {
        Inst a0 = measure_rgb(d, seq, scene, frR, g_rgbR, preset, 0, 7, 0, 0, NULL);
        Inst f6 = measure_rgb(d, seq, scene, frR, g_rgbR, preset, 0, 6, 0, 0, NULL);
        Inst aov = measure_rgb(d, seq, scene, frR, g_rgbR, preset, preset, 7, 4, 1, NULL);
        printf("  diag: AO off %.4f, AO and shadows off %.4f, AO view blocks %.4f\n", a0.blk, f6.blk, aov.blk);
    }
    measure_rgb(d, seq, scene, fr, g_rgb, preset, preset, 7, 0, 0, mBase);
    measure_rgb(d, seq, scene, fr, g_rgb, preset, 0, 0, 0, 0, mBaseLow);
    double lumLow = 0.2126 * mLow[0] + 0.7152 * mLow[1] + 0.0722 * mLow[2], lumFull = 0.2126 * mFull[0] + 0.7152 * mFull[1] + 0.0722 * mFull[2];
    double lumB = 0.2126 * mBase[0] + 0.7152 * mBase[1] + 0.0722 * mBase[2], lumBL = 0.2126 * mBaseLow[0] + 0.7152 * mBaseLow[1] + 0.0722 * mBaseLow[2];
    printf("  %s %s random far leaf faces (%ld px pairs, %ld blocks): 8x8 block change Low %.4f, full %.4f (%.2f x Low); per pixel Low %.4f, full %.4f; visibility blocks %.4f, "
           "per pixel %.4f; far canopy mean luminance: random faces Low %.4f full %.4f (x %.3f), entry faces Low %.4f full %.4f (x %.3f)\n",
           mode_name(d), pn, low.n, low.nb, low.blk, full.blk, full.blk / fmax(low.blk, 1e-9), low.pix, full.pix, vis.blk, vis.pix,
           lumLow, lumFull, lumFull / fmax(lumLow, 1e-9), lumBL, lumB, lumB / fmax(lumBL, 1e-9));
    CHECK(low.n > 20000 && low.nb > 300, "%s: too few random face samples (%ld px, %ld blocks)", pn, low.n, low.nb);
    // Relative to the mean luminance (the relight scales the image: the same relative noise as Low is invariant).
    double k = getenv("PM_FLICKER_MAX_RANDOM") ? atof(getenv("PM_FLICKER_MAX_RANDOM")) : 1.4;
    double relLow = low.blk / fmax(lumLow, 1e-9), relFull = full.blk / fmax(lumFull, 1e-9);
    printf("  %s %s random far leaf faces, 8x8 block change relative to the mean: Low %.4f, full %.4f (%.2f x Low)\n", mode_name(d), pn, relLow, relFull, relFull / fmax(relLow, 1e-9));
    CHECK(relFull <= k * relLow, "%s: far foliage with random faces flickers (relative 8x8 block change %.4f, Low %.4f)", pn, relFull, relLow);
    double kv = getenv("PM_FLICKER_MAX_RVIS") ? atof(getenv("PM_FLICKER_MAX_RVIS")) : 0.02;
    CHECK(vis.blk <= kv, "%s: far foliage visibility depends on the face (8x8 block change %.4f)", pn, vis.blk);
}

// Moving across the diagonal of a leaf used to switch its shadow ray
// between the -X and +Z faces. Only one of those rays hits the neighbour.
static void test_leaf_diagonal(PMDevice *d, uint64_t *seq) {
    build_flat_floor();
    put(0, 70, 0, 2);
    put(1, 70, 0, 1);
    finish_scene();
    fill_heightmap();
    Scene scene = upload_scene(d, seq);
    SunCfg c = default_cfg();
    c.debug = 1;
    set_light_elevation(&c, 35, 90);
    double mean[2] = {0};
    for (int k = 0; k < 2; k++) {
        Cam cam = { { -19.5 + (k ? 0.05 : -0.05), 70.5, 20.5 }, 45, 0, 70 };
        Frame f; make_frame(&f, 960, 600, &cam, 0, 0);
        int r = 0, n = 0;
        Out o = run_sun(d, seq, &scene, &f, &c, NULL, &r, NULL);
        for (int i = 0; i < f.W * f.H; i++) {
            double *q = f.hit + 3*i;
            if (f.depth[i] <= 0 || fabs(q[1] + g_win[1] - 70.5) > 0.32 ||
                fabs(q[0] + g_win[0]) > 1e-5 || fabs(q[2] + g_win[2] - 0.5) > 0.32) continue;
            mean[k] += o.rgba[4*i];
            n++;
        }
        CHECK(r && n > 20, "leaf diagonal coverage %d", n);
        mean[k] /= n;
        free_out(&o);
        free_frame(&f);
    }
    printf("  %s leaf diagonal visibility %.3f -> %.3f\n", mode_name(d), mean[0], mean[1]);
    CHECK(fabs(mean[0] - mean[1]) < 0.05, "leaf shadow blink");
    free_scene(&scene);
}

int main(void) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    setenv("PM_SUN_MIP", "1", 1); // leaf coverage on, as the game sends it (SunPass res.y)
    @autoreleasepool {
        build_table();
        g_vox = calloc(VOL_BYTES, 1);
        g_coarse = calloc(32 * 32 * 48, 1);
        g_height = calloc(512 * 512, 2);
        build_masks(g_maskWords);
        { int cnt = 0; for (int k = 0; k < 8; k++) cnt += __builtin_popcount(g_maskWords[k]); g_meanCov = cnt / 256.0; }
        g_leafCutMask = g_maskWords;
        g_plantQuads = 1;
        build_forest();
        // The camera turns in quarter pixel steps (fovy chosen so a pixel has the angular size of 2940 x 1846 at fovy 70) with a quarter pixel vertical jitter.
        double fovy = 2.0 * atan(tan(35.0 * M_PI / 180.0) * FH / 1846.0) * 180.0 / M_PI;
        double pixDeg = fovy / FH;
        static Frame fr[NSTEP];
        for (int k = 0; k < NSTEP; k++) {
            Cam c = { { 0.5, 67.6, 6.5 }, 0.25 * pixDeg * k, 4.0, fovy };
            make_frame(&fr[k], FW, FH, &c, 0.0, 0.25 * (k & 1));
            g_rgb[k] = malloc((size_t)FW * FH * 3 * sizeof(float));
            for (int i = 0; i < FW * FH; i++) {
                const double *n = fr[k].nrm + i * 3;
                float sh = fabs(n[0]) > 0.5 ? 0.6f : (n[1] > 0.5 ? 1.0f : (n[1] < -0.5 ? 0.5f : 0.8f));
                for (int j = 0; j < 3; j++) g_rgb[k][i * 3 + j] = 0.5f * sh;
            }
        }
        static Frame frG[NSTEP];
        g_leafPixRad = pixDeg * M_PI / 180.0;
        for (int k = 0; k < NSTEP; k++) {
            Cam c = { { 0.5, 67.6, 6.5 }, 0.25 * pixDeg * k, 4.0, fovy };
            make_frame(&frG[k], FW, FH, &c, 0.0, 0.25 * (k & 1));
        }
        g_leafPixRad = 0.0;
        compute_skylight();
        make_game_rgb(frG, pixDeg * M_PI / 180.0, default_cfg().brightness);
        static Frame frR[NSTEP];
        for (int k = 0; k < NSTEP; k++) randomize_faces(&frR[k], &fr[k], k);
        static Frame frP[NSTEP];
        build_plants();
        for (int k = 0; k < NSTEP; k++) {
            Cam c = { { 0.5, 67.6, 6.5 }, 0.25 * pixDeg * k, getenv("PM_PLANT_PITCH") ? atof(getenv("PM_PLANT_PITCH")) : 4.0, fovy };
            make_frame(&frP[k], FW, FH, &c, 0.0, 0.25 * (k & 1));
            g_rgbP[k] = malloc((size_t)FW * FH * 3 * sizeof(float));
            for (int i = 0; i < FW * FH; i++) {
                const double *n = frP[k].nrm + i * 3;
                float sh = fabs(n[0]) > 0.5 ? 0.6f : (n[1] > 0.5 ? 1.0f : (n[1] < -0.5 ? 0.5f : 0.8f));
                for (int j = 0; j < 3; j++) g_rgbP[k][i * 3 + j] = 0.5f * sh;
            }
        }
        static Frame frJ[NSTEP];
        for (int k = 0; k < NSTEP; k++) {
            Cam c = { { 0.5, 67.6, 6.5 }, 0.0, getenv("PM_PLANT_PITCH") ? atof(getenv("PM_PLANT_PITCH")) : -8.0, fovy };
            make_frame(&frJ[k], FW, FH, &c, halton(k + 1, 2) - 0.5, halton(k + 1, 3) - 0.5);
            g_rgbJ[k] = malloc((size_t)FW * FH * 3 * sizeof(float));
            for (int i = 0; i < FW * FH; i++) {
                const double *n = frJ[k].nrm + i * 3;
                float sh = fabs(n[0]) > 0.5 ? 0.6f : (n[1] > 0.5 ? 1.0f : (n[1] < -0.5 ? 0.5f : 0.8f));
                for (int j = 0; j < 3; j++) g_rgbJ[k][i * 3 + j] = 0.5f * sh;
            }
        }
        build_forest();
        int ran = 0;
        Frame rf, nearby;
        for (int m4 = 0; m4 <= 1; m4++) {
            PMDevice *d = pm_device_create(1, m4);
            if (!d) { printf("SKIP %s (Metal unavailable)\n", m4 ? "Metal 4" : "Metal 3"); continue; }
            if (m4 && !d->m4) { printf("SKIP Metal 4 (%s)\n", d->m4Reason); pm_device_destroy(d); continue; }
            int failuresBefore = g_failed;
            uint64_t seq = 0;
            Scene scene = upload_scene(d, &seq);
            for (int preset = 1; preset <= 2; preset++) test_flicker(d, &seq, &scene, fr, preset);
            for (int preset = 1; preset <= 2; preset++) test_game(d, &seq, &scene, frG, preset);
            for (int preset = 1; preset <= 2; preset++) test_random_faces(d, &seq, &scene, frR, fr, preset);
            free_scene(&scene);
            build_plants();
            scene = upload_scene(d, &seq);
            for (int preset = 1; preset <= 2; preset++) test_plants(d, &seq, &scene, frP, preset);
            for (int preset = 1; preset <= 2; preset++) { test_halton(d, &seq, &scene, frJ, preset, 1, "ground"); test_halton(d, &seq, &scene, frJ, preset, 26, "plants"); }
            free_scene(&scene);
            plants_unknown();
            scene = upload_scene(d, &seq);
            g_unknownTag = 1;
            for (int preset = 1; preset <= 2; preset++) test_plants(d, &seq, &scene, frP, preset);
            g_unknownTag = 0;
            free_scene(&scene);
            // A fresh device for the review scene: after this many passes the Metal 4 harness failed its next submit after the scene swap (queue error 1, not
            // seen in engine paths; the committed test with fewer passes before the swap did not show it).
            pm_device_destroy(d);
            d = pm_device_create(1, m4);
            if (!d || (m4 && !d->m4)) {
                printf("FAIL Metal %d: the second device could not be created\n", m4 ? 4 : 3);
                if (d) pm_device_destroy(d);
                return 1;
            }
            seq = 0;
            build_review_scene();
            {
                double fovy = 2.0 * atan(tan(35.0 * M_PI / 180.0) * FH / 1846.0) * 180.0 / M_PI;
                Cam c = { { 10.5, 76.6, 90.5 }, -8.0, -3.0, fovy };
                make_frame(&rf, FW, FH, &c, 0.0, 0.0);
                c.pos[2] = 16.5;
                make_frame(&nearby, FW, FH, &c, 0.0, 0.0);
            }
            if (!getenv("PM_FLICKER_KNOWN")) review_unknown();
            scene = upload_scene(d, &seq);
            for (int preset = 1; preset <= 2; preset++) test_review(d, &seq, &scene, &rf, &nearby, preset);
            free_frame(&nearby);
            free_frame(&rf);
            free_scene(&scene);
            ran++;
            test_leaf_diagonal(d, &seq);
            build_forest();
            printf("%s shaders flicker (%s), %d checks\n", g_failed == failuresBefore ? "PASS" : "FAILED", mode_name(d), g_checks);
            pm_device_destroy(d);
        }
        for (int k = 0; k < NSTEP; k++) {
            free_frame(&fr[k]); free(g_rgb[k]);
            free_frame(&frG[k]); free(g_rgbG[k]);
            free_frame(&frR[k]); free(g_rgbR[k]);
            free_frame(&frP[k]); free(g_rgbP[k]);
            free_frame(&frJ[k]); free(g_rgbJ[k]);
        }
        free(g_skyl);
        if (!ran) { printf("FAIL no Metal backend ran\n"); return 1; }
    }
    return g_failed ? 1 : 0;
}
