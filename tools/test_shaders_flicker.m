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

static double lum(const float *p) { return 0.2126 * p[0] + 0.7152 * p[1] + 0.0722 * p[2]; }

// Far foliage: a leaf voxel right behind the hit, 40 to 120 blocks away.
static int far_leaf(const Frame *f, int i) {
    if (f->depth[i] <= 0.0f) return 0;
    double w = f->view[i];
    if (w < 40.0 || w > 120.0) return 0;
    const double *h = f->hit + i * 3, *n = f->nrm + i * 3;
    int vx = (int)floor(h[0] - n[0] * 0.01) + g_win[0], vy = (int)floor(h[1] - n[1] * 0.01) + g_win[1], vz = (int)floor(h[2] - n[2] * 0.01) + g_win[2];
    return get(vx, vy, vz) == 2;
}

typedef struct { double pix, pixBig, blk, blkBig; long n, nb; } Inst;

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
static Inst measure(PMDevice *d, uint64_t *seq, Scene *scene, Frame *fr, int preset, int flags, int debug, int view) {
    Inst r; memset(&r, 0, sizeof(r));
    Out prev; memset(&prev, 0, sizeof(prev));
    for (int k = 0; k < NSTEP; k++) {
        g_aoMode = preset;
        SunCfg c = default_cfg();
        set_light_elevation(&c, 40.0, 60.0);
        c.div = preset == 2 ? 2 : 4; c.taps = preset == 2 ? 16 : 12; c.passes = preset == 2 ? 2 : 1;
        c.flags = flags; c.debug = debug; c.top = 110;
        int res = 0;
        Out o = run_sun(d, seq, scene, &fr[k], &c, g_rgb[k], &res, NULL);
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
    return r;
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

// Review cases at a distance (pixel size of 2940 x 1846 at fovy 70), Medium and High:
//   a. a leaf wall's sunlit +X face near the edges between its blocks is never shadowed by its own neighbour (an edge must not pick the perpendicular plane);
//   b. the back one of two adjacent leaf layers 190 blocks away, seen through the front layer's holes, stays in the front layer's shade (no blend across layers);
//   c. lone leaf blocks in front of a stone wall (between non-leaf shadow texels) get their exact leaf face.
static void build_review_scene(void) {
    build_flat_floor();
    for (int z = -60; z <= -20; z++) for (int y = 64; y <= 67; y++) put(-20, y, z, 2);                  // a: wall, +X face at x -19
    for (int x = 0; x <= 40; x++) for (int y = 64; y <= 70; y++) { put(x, y, -100, 2); put(x, y, -101, 2); } // b: layers, front face z -99, back plane z -100
    for (int x = -70; x <= -30; x++) for (int y = 64; y <= 72; y++) put(x, y, -75, 1);                  // c: stone wall
    for (int x = -66; x <= -34; x += 4) put(x, 67, -60, 2);                                              //    lone leaves before it
    finish_scene();
    fill_heightmap();
}
static int vox_behind(const Frame *f, int i) {
    const double *h = f->hit + i * 3, *n = f->nrm + i * 3;
    return get((int)floor(h[0] - n[0] * 0.01) + g_win[0], (int)floor(h[1] - n[1] * 0.01) + g_win[1], (int)floor(h[2] - n[2] * 0.01) + g_win[2]);
}
static void test_review(PMDevice *d, uint64_t *seq, Scene *scene, const Frame *f, int preset) {
    const char *pn = preset == 2 ? "High" : "Medium";
    SunCfg c = default_cfg();
    set_light_elevation(&c, 40.0, 60.0);
    c.div = preset == 2 ? 2 : 4; c.taps = preset == 2 ? 16 : 12; c.passes = preset == 2 ? 2 : 1; c.top = 110;
    g_aoMode = preset;
    int res = 0;
    c.debug = 1;
    Out ov = run_sun(d, seq, scene, f, &c, NULL, &res, NULL);
    c.debug = 2;
    Out on = run_sun(d, seq, scene, f, &c, NULL, &res, NULL);
    g_aoMode = 0;
    long nA = 0, badA = 0, nB = 0, badB = 0, nC = 0, badC = 0;
    for (int i = 0; i < f->W * f->H; i++) {
        if (f->depth[i] <= 0.0f || vox_behind(f, i) != 2) continue;
        const double *h = f->hit + i * 3, *n = f->nrm + i * 3;
        double wx = h[0] + g_win[0], wz = h[2] + g_win[2];
        float v = ov.rgba[i * 4];
        if (n[0] > 0.5 && fabs(wx + 19.0) < 1e-6) { nA++; badA += v < 0.85f; }
        else if (n[2] > 0.5 && fabs(wz + 100.0) < 1e-6) { nB++; badB += v > 0.6f; }
        else if (wz > -61.0 && wz < -58.9 && wx < -30.0) {
            nC++;
            float ex[3] = { (float)n[0], (float)n[1], (float)n[2] };
            int ok = 1;
            for (int k = 0; k < 3; k++) ok &= fabsf(on.rgba[i * 4 + k] - (ex[k] * 0.5f + 0.5f)) < 0.02f;
            badC += !ok;
        }
    }
    free_out(&ov); free_out(&on);
    printf("  %s %s review cases: wall face near block edges shadowed %ld of %ld; back leaf layer at 190 blocks lit %ld of %ld; lone leaves with a wrong face %ld of %ld\n",
           mode_name(d), pn, badA, nA, badB, nB, badC, nC);
    CHECK(nA > 2000 && nB > 300 && nC > 100, "%s: review scene too small (%ld %ld %ld)", pn, nA, nB, nC);
    CHECK(badA == 0, "%s: a leaf face shadows itself at block edges (%ld of %ld)", pn, badA, nA); // 23 of 2453 before the review fixes
    CHECK(badB <= nB / 10, "%s: the back leaf layer takes the front layer's light (%ld of %ld)", pn, badB, nB);
    // Today 33 (Medium) and 5 (High) of 565, 48 before the review fixes: a small headroom so a partial regression fails.
    long maxC = preset == 2 ? 8 : 37;
    CHECK(badC <= maxC, "%s: lone far leaves get a wrong face (%ld of %ld, at most %ld)", pn, badC, nC, maxC);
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
        int ran = 0;
        Frame rf;
        for (int m4 = 0; m4 <= 1; m4++) {
            PMDevice *d = pm_device_create(1, m4);
            if (!d) { printf("SKIP %s (Metal unavailable)\n", m4 ? "Metal 4" : "Metal 3"); continue; }
            if (m4 && !d->m4) { printf("SKIP Metal 4 (%s)\n", d->m4Reason); pm_device_destroy(d); continue; }
            uint64_t seq = 0;
            Scene scene = upload_scene(d, &seq);
            for (int preset = 1; preset <= 2; preset++) test_flicker(d, &seq, &scene, fr, preset);
            free_scene(&scene);
            build_review_scene();
            {
                double fovy = 2.0 * atan(tan(35.0 * M_PI / 180.0) * FH / 1846.0) * 180.0 / M_PI;
                Cam c = { { 10.5, 76.6, 90.5 }, -8.0, -3.0, fovy };
                make_frame(&rf, FW, FH, &c, 0.0, 0.0);
            }
            scene = upload_scene(d, &seq);
            for (int preset = 1; preset <= 2; preset++) test_review(d, &seq, &scene, &rf, preset);
            free_frame(&rf);
            free_scene(&scene);
            build_forest();
            ran++;
            printf("PASS shaders flicker (%s), %d checks\n", d->m4 ? "Metal 4" : "Metal 3", g_checks);
            pm_device_destroy(d);
        }
        for (int k = 0; k < NSTEP; k++) { free_frame(&fr[k]); free(g_rgb[k]); }
        if (!ran) { printf("FAIL no Metal backend ran\n"); return 1; }
    }
    return 0;
}
