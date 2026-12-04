// Offscreen regression for the Shaders phase 5 ambient occlusion (GTAO inside the sun pass: downsample in the trace, GTAO, blur, upsample in the relight) on the real
// entry points, Metal 3 and Metal 4, Medium (quarter grid) and High (half grid); run it with the debug layer. It reuses the scene, camera and runner of
// tools/test_shaders_sun.m (included with its main renamed): depth buffers come from a double precision CPU ray cast of the very same voxels. Checks:
//   1. an inside corner (floor at the foot of a wall) and a shelter (a roof two blocks above the floor on a back wall: the floor at the back wall and the ceiling
//      corner) get AO; open floor around them gets none;
//   2. no self occlusion on flat ground seen at grazing angles (camera 1.6 blocks above the floor, up to 40 blocks away);
//   3. thickness and halos: a pole 3 blocks in front of a wall does not darken the wall (also right beside its silhouette in the image), the pole's own face gets no
//      halo from the wall behind it, a pole 1 block in front only darkens the wall within the radius;
//   4. stability: four sub-pixel projection jitters give the same AO profile at the foot of the wall;
//   5. emissive pixels (block light 15), pixels without light data (entities) and sky pixels are untouched;
//   6. nothing non-finite is ever written (the garbage frames of the sun test with AO on, also in the AO debug view);
//   7. Off: AO mode 0 allocates no AO target and frees them after AO was on; the relight with AO off equals the one with AO on wherever AO is 1;
//   8. GPU time per pass on the realistic 2940 x 1846 scene of the sun test, Medium and High (printed).
// clang -fobjc-arc -O2 -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/test_shaders_ao.m -o /tmp/pm-shaders-ao
// MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog /tmp/pm-shaders-ao        (PM_AO_SKIP_PERF=1 skips the benchmark)
#define main pm_sun_test_main
#include "test_shaders_sun.m"
#undef main

#define AW 960
#define AH 600

static void build_ao_scene(void) {
    build_flat_floor();                                                                                       // floor top at y 64
    for (int z = -6; z <= 6; z++) for (int y = 64; y <= 67; y++) { put(8, y, z, 1); put(9, y, z, 1); }      // wall, face at x 8 toward -x
    for (int x = -14; x <= -8; x++) for (int z = -12; z <= -6; z++) put(x, 66, z, 1);                         // shelter: roof two blocks above the floor,
    for (int x = -14; x <= -8; x++) for (int y = 64; y <= 66; y++) put(x, y, -13, 1);                         // on a back wall (face at z -12)
    for (int x = -8; x <= 10; x++) for (int y = 64; y <= 69; y++) { put(x, y, -23, 1); put(x, y, -24, 1); }        // back wall, face at z -22 toward +z
    for (int y = 64; y <= 68; y++) put(0, y, -19, 1);                                                         // far pole: back face z -19, 3 blocks before the wall
    for (int y = 64; y <= 68; y++) put(5, y, -21, 1);                                                         // near pole: back face z -21, 1 block before the wall
    finish_scene();
    fill_heightmap();
}

static SunCfg ao_cfg(int mode, int debug) {
    SunCfg c = default_cfg();
    c.div = mode == 2 ? 2 : 4;
    c.taps = mode == 2 ? 16 : 12;
    c.passes = mode == 2 ? 2 : 1;
    c.debug = debug;
    return c;
}

// The AO debug view (white = unoccluded): runs the light and sun pass with AO mode `mode`; out.rgba[i * 4] is the upsampled AO of pixel i.
static Out run_ao_on(PMDevice *d, uint64_t *seq, Scene *scene, const Frame *f, int mode, int preset, int debug) {
    g_aoMode = mode;
    SunCfg c = ao_cfg(preset, debug);
    int r = 0;
    Out o = run_sun(d, seq, scene, f, &c, NULL, &r, NULL);
    CHECK(r == 1, "sun pass result %d", r);
    g_aoMode = 0;
    return o;
}
static Out run_ao(PMDevice *d, uint64_t *seq, Scene *scene, const Frame *f, int mode, int debug) { return run_ao_on(d, seq, scene, f, mode, mode, debug); }

static double wx_of(const Frame *f, int i) { return f->hit[i * 3] + g_win[0]; }
static double wy_of(const Frame *f, int i) { return f->hit[i * 3 + 1] + g_win[1]; }
static double wz_of(const Frame *f, int i) { return f->hit[i * 3 + 2] + g_win[2]; }

static Cam corner_cam(void) { Cam c = { { 3.5, 67.5, 0.5 }, 90.0, -30.0, 70.0 }; return c; }

// Mean AO of floor pixels at the foot of the wall (x in [8 - b1, 8 - b0), z in [-4, 4]).
static double corner_band(const Frame *f, const Out *o, double b0, double b1, int *n) {
    double s = 0; int c = 0;
    for (int i = 0; i < f->W * f->H; i++) {
        if (!is_floor(f, i)) continue;
        double x = wx_of(f, i), z = wz_of(f, i);
        if (z < -4.0 || z > 4.0 || x < 8.0 - b1 || x >= 8.0 - b0) continue;
        s += o->rgba[i * 4]; c++;
    }
    if (n) *n = c;
    return c ? s / c : -1.0;
}

static void test_corner_and_overhang(PMDevice *d, uint64_t *seq, Scene *scene, int mode) {
    const char *pn = mode == 2 ? "High" : "Medium";
    Frame f; Cam cam = corner_cam();
    make_frame(&f, AW, AH, &cam, 0, 0);
    Out o = run_ao(d, seq, scene, &f, mode, 4);
    int n0, n1, n2, n3, nf;
    double a0 = corner_band(&f, &o, 0.0, 0.25, &n0), a1 = corner_band(&f, &o, 0.25, 0.5, &n1), a2 = corner_band(&f, &o, 0.5, 1.0, &n2);
    double a3 = corner_band(&f, &o, 1.0, 1.5, &n3), af = corner_band(&f, &o, 2.5, 4.0, &nf);
    // the wall face at its foot
    double ws = 0; int wn = 0;
    for (int i = 0; i < f.W * f.H; i++) {
        if (f.depth[i] <= 0.0f || f.nrm[i * 3] > -0.5 || fabs(wx_of(&f, i) - 8.0) > 1e-6) continue;
        double y = wy_of(&f, i), z = wz_of(&f, i);
        if (y > 64.25 || z < -4.0 || z > 4.0) continue;
        ws += o.rgba[i * 4]; wn++;
    }
    double strength = 0.6, flo = 0.6;
    printf("  %s %s inside corner, AO by distance from the wall: 0-0.25 %.3f (%d px), 0.25-0.5 %.3f, 0.5-1 %.3f, 1-1.5 %.3f, 2.5-4 %.3f (%d px); wall foot %.3f (%d px)\n",
           mode_name(d), pn, a0, n0, a1, a2, a3, af, nf, wn ? ws / wn : -1.0, wn);
    printf("  %s %s ambient factor at the foot of the wall %.3f (vanilla AO there about 0.6 at the corner vertex, 0.8 half a block out)\n", mode_name(d), pn,
           fmax(1.0 - strength * (1.0 - a0), flo));
    CHECK(n0 > 50 && nf > 200 && wn > 50, "too few pixels (%d, %d, %d)", n0, nf, wn);
    CHECK(a0 < 0.85, "%s: the inside corner gets too little AO (%.3f)", pn, a0);
    CHECK(a0 < a1 + 0.02 && a1 < a2 + 0.02 && a2 < a3 + 0.02, "%s: AO does not fade out from the wall (%.3f %.3f %.3f %.3f)", pn, a0, a1, a2, a3);
    CHECK(af > 0.985, "%s: open floor 2.5 to 4 blocks from the wall is darkened (%.3f)", pn, af);
    CHECK(ws / wn < 0.9, "%s: the wall foot gets too little AO (%.3f)", pn, ws / wn);
    free_out(&o);
    free_frame(&f);

    // Shelter (roof two blocks above the floor on a back wall), seen from eye height in front of it.
    Cam oc = { { -11.0, 65.0, -3.0 }, 0.0, 0.0, 70.0 };
    make_frame(&f, AW, AH, &oc, 0, 0);
    o = run_ao(d, seq, scene, &f, mode, 4);
    double bs = 0, cs = 0, ms = 0, os = 0; int bn = 0, cn = 0, mn = 0, on = 0;
    for (int i = 0; i < f.W * f.H; i++) {
        if (f.depth[i] <= 0.0f) continue;
        double x = wx_of(&f, i), y = wy_of(&f, i), z = wz_of(&f, i);
        float v = o.rgba[i * 4];
        bool inX = x >= -13.0 && x <= -9.0;
        bool backWall = f.nrm[i * 3 + 2] > 0.5 && fabs(z + 12.0) < 1e-6 && inX;
        if (backWall && y < 64.25) { bs += v; bn++; }                                                       // back wall at the floor
        if (backWall && y > 65.75) { cs += v; cn++; }                                                       // back wall under the ceiling
        if (is_floor(&f, i) && inX && z >= -9.5 && z <= -7.5) { ms += v; mn++; }                            // floor under the middle of the roof
        if (is_floor(&f, i) && ((x >= -5.5 && x <= -4.0) || x <= -16.5) && z >= -10.0 && z <= -6.0) { os += v; on++; }
    }
    printf("  %s %s shelter: back wall at the floor %.3f (%d px), under the ceiling %.3f (%d px; the ceiling is seen at a grazing angle), floor under the middle of the roof %.3f (%d px), open floor beside it %.3f (%d px)\n",
           mode_name(d), pn, bn ? bs / bn : -1.0, bn, cn ? cs / cn : -1.0, cn, mn ? ms / mn : -1.0, mn, on ? os / on : -1.0, on);
    CHECK(bn > 50 && cn > 50 && mn > 100 && on > 100, "too few shelter pixels (%d, %d, %d, %d)", bn, cn, mn, on);
    CHECK(bs / bn < 0.92, "%s: the back wall of the shelter gets too little AO at the floor (%.3f)", pn, bs / bn);
    CHECK(cs / cn < 0.92, "%s: the back wall of the shelter gets too little AO under the ceiling (%.3f)", pn, cs / cn);
    CHECK(ms / mn > 0.985, "%s: the floor two blocks from everything is darkened (%.3f)", pn, ms / mn);
    CHECK(os / on > 0.985, "%s: the open floor beside the shelter is darkened (%.3f)", pn, os / on);
    free_out(&o);
    free_frame(&f);
}

static void test_grazing(PMDevice *d, uint64_t *seq, Scene *scene, int mode) {
    const char *pn = mode == 2 ? "High" : "Medium";
    double worst = 1.0; long n = 0;
    for (int k = 0; k < 3; k++) {
        const double h[3] = { 65.62, 64.6, 70.0 };
        Cam c = { { 0.5, h[k], 40.5 }, 0.0, k == 2 ? -20.0 : -2.0, 70.0 };
        Frame f;
        make_frame(&f, AW, AH, &c, 0, 0);
        Out o = run_ao(d, seq, scene, &f, mode, 4);
        for (int i = 0; i < f.W * f.H; i++) {
            if (!is_floor(&f, i)) continue;
            double z = wz_of(&f, i), x = wx_of(&f, i);
            if (z < 10.0 || fabs(x) > 60.0) continue; // nothing but floor there (3 blocks from the wall end at z 7)
            if (o.rgba[i * 4] < worst && getenv("PM_AO_VERBOSE")) printf("    grazing cam %d worst so far at pixel (%d, %d) world (%.2f, %.2f) w %.2f AO %.4f\n", k, i % f.W, i / f.W, x, z, f.view[i], o.rgba[i * 4]);
            worst = fmin(worst, o.rgba[i * 4]); n++;
        }
        free_out(&o);
        free_frame(&f);
    }
    printf("  %s %s open floor at grazing angles: %ld px, lowest AO %.4f\n", mode_name(d), pn, n, worst);
    CHECK(n > 10000, "too few grazing floor pixels (%ld)", n);
    CHECK(worst > 0.995, "%s: flat ground occludes itself (AO %.4f)", pn, worst);
}

static void test_poles(PMDevice *d, uint64_t *seq, Scene *scene, int mode) {
    const char *pn = mode == 2 ? "High" : "Medium";
    Cam c = { { 2.5, 66.8, -11.0 }, 0.0, -6.0, 70.0 };
    Frame f;
    make_frame(&f, AW, AH, &c, 0, 0);
    Out o = run_ao(d, seq, scene, &f, mode, 4);
    double farMin = 1.0, haloMin = 1.0, faceMin = 1.0, nearFarMin = 1.0, nearBehind = 1.0;
    int nFar = 0, nHalo = 0, nFace = 0, nNear = 0;
    for (int y = 0; y < f.H; y++) for (int x = 0; x < f.W; x++) {
        int i = y * f.W + x;
        if (f.depth[i] <= 0.0f) continue;
        double px = wx_of(&f, i), py = wy_of(&f, i), pz = wz_of(&f, i);
        float v = o.rgba[i * 4];
        bool wall = f.nrm[i * 3 + 2] > 0.5 && fabs(pz + 22.0) < 1e-6 && py > 65.2 && py < 68.8;
        if (wall && px >= -2.0 && px <= 3.0) {
            farMin = fmin(farMin, v); nFar++;
            // beside the far pole's silhouette in the image (within 4 pixels of a pole pixel)
            bool nearSil = false;
            for (int dy = -4; dy <= 4 && !nearSil; dy++) for (int dx = -4; dx <= 4; dx++) {
                int xx = x + dx, yy = y + dy;
                if (xx < 0 || yy < 0 || xx >= f.W || yy >= f.H) continue;
                int j = yy * f.W + xx;
                if (f.depth[j] > 0.0f && fabs(wz_of(&f, j) + 18.0) < 1e-6 && f.nrm[j * 3 + 2] > 0.5) { nearSil = true; break; }
            }
            if (nearSil) { haloMin = fmin(haloMin, v); nHalo++; }
        }
        if (wall && px >= 3.5 && px <= 7.5) {
            // distance from the near pole's box x [5, 6], z [-21, -20]
            double dx = px < 5.0 ? 5.0 - px : (px > 6.0 ? px - 6.0 : 0.0), dz = -21.0 - pz;
            double dist = sqrt(dx * dx + dz * dz);
            if (dist > 1.3) { nearFarMin = fmin(nearFarMin, v); nNear++; }
            else if (px >= 5.2 && px <= 5.8) nearBehind = fmin(nearBehind, v);
        }
        if (f.nrm[i * 3 + 2] > 0.5 && fabs(pz + 18.0) < 1e-6 && px > 0.05 && px < 0.95 && py > 65.2 && py < 68.0) { faceMin = fmin(faceMin, v); nFace++; }
    }
    printf("  %s %s poles: wall behind the far pole min %.3f (%d px), beside its silhouette %.3f (%d px), its own face %.3f (%d px); near pole: wall beyond the radius %.3f (%d px), right behind it %.3f\n",
           mode_name(d), pn, farMin, nFar, haloMin, nHalo, faceMin, nFace, nearFarMin, nNear, nearBehind);
    CHECK(nFar > 500 && nHalo > 50 && nFace > 100 && nNear > 200, "too few pole pixels (%d %d %d %d)", nFar, nHalo, nFace, nNear);
    CHECK(farMin > 0.985, "%s: a pole 3 blocks in front darkens the wall (%.3f)", pn, farMin);
    CHECK(haloMin > 0.985, "%s: halo beside the pole's silhouette (%.3f)", pn, haloMin);
    CHECK(faceMin > 0.985, "%s: the pole's face gets AO from the wall behind it (%.3f)", pn, faceMin);
    CHECK(nearFarMin > 0.985, "%s: the near pole darkens the wall beyond the AO radius (%.3f)", pn, nearFarMin);
    free_out(&o);
    free_frame(&f);
}

static void test_ao_jitter(PMDevice *d, uint64_t *seq, Scene *scene, int mode) {
    const char *pn = mode == 2 ? "High" : "Medium";
    const double jit[4][2] = { { 0.0, 0.0 }, { 0.35, 0.2 }, { -0.3, 0.4 }, { 0.1, -0.45 } };
    double prof[4][8];
    for (int j = 0; j < 4; j++) {
        Frame f; Cam cam = corner_cam();
        make_frame(&f, AW, AH, &cam, jit[j][0], jit[j][1]);
        Out o = run_ao(d, seq, scene, &f, mode, 4);
        for (int b = 0; b < 8; b++) {
            int n = 0;
            prof[j][b] = corner_band(&f, &o, b * 0.25, (b + 1) * 0.25, &n);
            CHECK(n > 30, "too few pixels in band %d (%d)", b, n);
        }
        free_out(&o);
        free_frame(&f);
    }
    double worst = 0.0;
    for (int j = 1; j < 4; j++) for (int b = 0; b < 8; b++) worst = fmax(worst, fabs(prof[j][b] - prof[0][b]));
    printf("  %s %s jitter: AO profile at the wall foot %.3f %.3f %.3f %.3f %.3f %.3f %.3f %.3f, largest change over 4 sub-pixel jitters %.4f\n", mode_name(d), pn,
           prof[0][0], prof[0][1], prof[0][2], prof[0][3], prof[0][4], prof[0][5], prof[0][6], prof[0][7], worst);
    CHECK(worst < 0.02, "%s: AO changes by %.4f under sub-pixel jitter", pn, worst);
}

static void test_untouched(PMDevice *d, uint64_t *seq, Scene *scene, int mode) {
    const char *pn = mode == 2 ? "High" : "Medium";
    Frame f; Cam cam = corner_cam();
    make_frame(&f, AW, AH, &cam, 0, 0);
    // emissive pixels (block light 15) and pixels without light data (entities) on the floor at the foot of the wall, where AO is strongest
    int nE = 0, nN = 0, nS = 0;
    for (int i = 0; i < f.W * f.H; i++) {
        if (!is_floor(&f, i)) continue;
        double x = wx_of(&f, i), z = wz_of(&f, i);
        if (x < 7.0) continue;
        if (z >= 0.0 && z < 1.0) { f.blk[i] = 15; nE++; }
        if (z >= -3.0 && z < -2.0) { f.sky[i] = 255; nN++; }
    }
    Out dbg = run_ao(d, seq, scene, &f, mode, 4);
    Out on = run_ao(d, seq, scene, &f, mode, 0);
    Out off = run_ao_on(d, seq, scene, &f, 0, mode, 0);
    double badE = 0, badN = 0, badS = 0, diffN = 0, diffE = 0, darkest = 1.0;
    for (int i = 0; i < f.W * f.H; i++) {
        if (f.depth[i] <= 0.0f) {
            nS++;
            for (int k = 0; k < 3; k++) badS = fmax(badS, fabs(on.rgba[i * 4 + k] - 0.5f));
            continue;
        }
        if (!is_floor(&f, i) || wx_of(&f, i) < 7.0) continue;
        double z = wz_of(&f, i);
        bool e = z >= 0.0 && z < 1.0, n = z >= -3.0 && z < -2.0;
        if (e) { badE = fmax(badE, fabs(dbg.rgba[i * 4] - 1.0f)); for (int k = 0; k < 3; k++) diffE = fmax(diffE, fabs(on.rgba[i * 4 + k] - off.rgba[i * 4 + k])); }
        if (n) { badN = fmax(badN, fabs(dbg.rgba[i * 4] - 1.0f)); for (int k = 0; k < 3; k++) diffN = fmax(diffN, fabs(on.rgba[i * 4 + k] - off.rgba[i * 4 + k])); }
        if (!e && !n && z > 1.5 && z < 3.5) darkest = fmin(darkest, on.rgba[i * 4 + 1] / fmax(off.rgba[i * 4 + 1], 1e-6));
    }
    printf("  %s %s untouched: emissive %d px (AO off by %.4f, color by %.6f), no light data %d px (AO off by %.4f, color by %.6f); "
           "AO darkens the shaded corner floor to %.3f of the AO-off relight at most\n", mode_name(d), pn, nE, badE, diffE, nN, badN, diffN, darkest);
    (void)nS; (void)badS;
    CHECK(nE > 100 && nN > 100, "too few pixels (%d %d)", nE, nN);
    CHECK(badE == 0.0 && diffE == 0.0, "%s: emissive pixels get AO", pn);
    CHECK(badN == 0.0 && diffN == 0.0, "%s: pixels without light data get AO", pn);
    CHECK(darkest >= 0.6 - 1e-3 && darkest < 0.99, "%s: the AO factor on the relit corner is %.3f (floor 0.6)", pn, darkest);
    free_out(&dbg); free_out(&on); free_out(&off);
    free_frame(&f);
}

// Wherever AO is exactly 1 (open floor), the relight with AO on equals the one with AO off; AO mode 0 allocates nothing and frees the targets of an earlier frame.
static void test_off(PMDevice *d, uint64_t *seq, Scene *scene) {
    Frame f; Cam c = { { 0.5, 65.62, 40.5 }, 0.0, -2.0, 70.0 };
    make_frame(&f, AW, AH, &c, 0, 0);
    Out off = run_ao(d, seq, scene, &f, 0, 0);
    CHECK(d->shAoZ == NULL && d->shAoA == NULL, "AO targets allocated with AO off");
    Out on = run_ao(d, seq, scene, &f, 1, 0);
    CHECK(d->shAoZ != NULL && d->shAoA != NULL, "AO targets missing with AO on");
    double worst = 0, skyBad = 0; long n = 0, nSky = 0;
    for (int i = 0; i < f.W * f.H; i++) {
        if (f.depth[i] <= 0.0f) { nSky++; for (int k = 0; k < 3; k++) skyBad = fmax(skyBad, fabs(on.rgba[i * 4 + k] - 0.5f)); continue; }
        if (!is_floor(&f, i) || wz_of(&f, i) < 9.0) continue;
        for (int k = 0; k < 3; k++) worst = fmax(worst, fabs(on.rgba[i * 4 + k] - off.rgba[i * 4 + k]));
        n++;
    }
    Out off2 = run_ao(d, seq, scene, &f, 0, 0);
    CHECK(d->shAoZ == NULL && d->shAoA == NULL, "AO targets kept after AO turned off");
    double same = 0;
    for (int i = 0; i < f.W * f.H * 4; i++) same = fmax(same, fabs(off2.rgba[i] - off.rgba[i]));
    printf("  %s AO off: no targets, freed after AO was on; open floor (%ld px) relit identically with AO on (largest difference %.6f); AO off twice identical (%.6f); "
           "sky with AO on %ld px untouched (%.6f)\n", mode_name(d), n, worst, same, nSky, skyBad);
    CHECK(nSky > 1000 && skyBad == 0.0, "sky pixels changed with AO on (%ld px, %.6f)", nSky, skyBad);
    CHECK(worst < 1.0e-3, "AO on changes open floor by %.6f", worst);
    CHECK(same == 0.0, "AO off is not deterministic");
    free_out(&off); free_out(&on); free_out(&off2);
    free_frame(&f);
}

static void test_ao_garbage(PMDevice *d, uint64_t *seq, Scene *scene) {
    for (int mode = 1; mode <= 2; mode++) {
        g_aoMode = mode;
        test_garbage(d, seq, scene);
        // and the AO debug view on the same garbage
        Frame f; Cam cam = stage_cam();
        make_frame(&f, 160, 96, &cam, 0, 0);
        rng_state = 99u;
        for (int i = 0; i < f.W * f.H; i++) {
            switch (rnd() % 6) {
                case 0: f.depth[i] = NAN; break;
                case 1: f.depth[i] = INFINITY; break;
                case 2: f.depth[i] = 1e-30f; break;
                case 3: f.depth[i] = -1.0f; break;
                default: break;
            }
        }
        SunCfg c = ao_cfg(mode, 4);
        int r = 0;
        Out o = run_sun(d, seq, scene, &f, &c, NULL, &r, NULL);
        CHECK(r == 1, "sun pass result %d", r);
        assert_finite(&o, "AO debug view on garbage depth");
        free_out(&o);
        free_frame(&f);
        g_aoMode = 0;
    }
    printf("  %s AO on garbage depth (Medium and High, all views): finite\n", mode_name(d));
}

#ifndef PM_AO_NO_MAIN
int main(void) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    @autoreleasepool {
        build_table();
        g_vox = calloc(VOL_BYTES, 1);
        g_coarse = calloc(32 * 32 * 48, 1);
        g_height = calloc(512 * 512, 2);
        for (int m4 = 0; m4 <= 1; m4++) {
            PMDevice *d = pm_device_create(1, m4);
            if (!d) { printf("SKIP %s (Metal unavailable)\n", m4 ? "Metal 4" : "Metal 3"); continue; }
            if (m4 && !d->m4) { printf("SKIP Metal 4 (%s)\n", d->m4Reason); pm_device_destroy(d); continue; }
            uint64_t seq = 0;
            build_ao_scene();
            Scene scene = upload_scene(d, &seq);
            for (int mode = 1; mode <= 2; mode++) {
                test_corner_and_overhang(d, &seq, &scene, mode);
                test_grazing(d, &seq, &scene, mode);
                test_poles(d, &seq, &scene, mode);
                test_ao_jitter(d, &seq, &scene, mode);
                test_untouched(d, &seq, &scene, mode);
            }
            test_off(d, &seq, &scene);
            free_scene(&scene);
            build_stage();
            scene = upload_scene(d, &seq);
            test_ao_garbage(d, &seq, &scene);
            free_scene(&scene);
            if (!getenv("PM_AO_SKIP_PERF")) {
                for (int mode = 1; mode <= 2; mode++) {
                    setenv("PM_SUN_BIG", "1", 1);
                    setenv("PM_SUN_AO", mode == 2 ? "2" : "1", 1);
                    setenv("PM_SUN_DIV", mode == 2 ? "2" : "4", 1);
                    setenv("PM_SUN_TAPS", mode == 2 ? "16" : "12", 1);
                    setenv("PM_SUN_PASSES", mode == 2 ? "2" : "1", 1);
                    printf("  %s realistic benchmark, %s:\n", mode_name(d), mode == 2 ? "High" : "Medium");
                    test_perf(d, &seq);
                }
            }
            printf("PASS shaders ao (%s), %d checks\n", d->m4 ? "Metal 4" : "Metal 3", g_checks);
            pm_device_destroy(d);
        }
    }
    return 0;
}
#endif
