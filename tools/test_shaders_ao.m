// Offscreen regression for the Shaders phase 5 ambient occlusion (GTAO inside the sun pass: downsample in the trace, GTAO, blur, upsample in the relight) on the real
// entry points, Metal 3 and Metal 4, quarter-grid AO with Medium, High and Ultra sun settings. It reuses the scene, camera and runner of
// tools/test_shaders_sun.m (included with its main renamed): depth buffers come from a double precision CPU ray cast of the very same voxels. Checks:
//   1. an inside corner (floor at the foot of a wall) and a shelter (a roof two blocks above the floor on a back wall: the floor at the back wall and the ceiling
//      corner) get AO; open floor around them gets none;
//   2. no self occlusion on flat ground seen at grazing angles (camera 1.6 blocks above the floor, up to 40 blocks away);
//   3. thickness and halos: a pole 3 blocks in front of a wall does not darken the wall (also right beside its silhouette in the image), the pole's own face gets no
//      halo from the wall behind it, a pole 1 block in front only darkens the wall within the radius;
//   4. stability: four sub-pixel projection jitters give the same AO profile at the foot of the wall;
//   5. emissive pixels (block light 15), pixels without light data (entities) and sky pixels are untouched;
//   6. nothing non-finite is ever written (the garbage frames of the sun test with AO on, also in the AO debug view);
//   7. Off: AO mode 0 allocates no AO target, frees them after AO was on and forgets an allocation failure (also on the explicit release); the relight with AO off equals the one with AO on wherever AO is 1;
//   8. GPU time per pass on the realistic 2940 x 1846 scene of the sun test, Medium and High (printed).
//   9. moving thin silhouettes: fence posts 45 blocks away, seen with the pixel size of 2940 x 1846 at fovy 70, under eight quarter pixel camera offsets: the AO
//      of the post faces and of the floor around their feet must not flicker;
//  10. torch light protected: sky 8 / block 13 in the corner keeps its block light share (AO darkening scaled by 1 - wB), and caves (sky light 4 or less) get AO on
//      vanilla's own light, strong torch light in caves almost none;
//  11. fixed points on terrace walls and tops over a 17-frame approach and retreat (PM_AO_MOVING_ONLY=1).
// clang -fobjc-arc -O2 -mmacosx-version-min=14.0 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface tools/test_shaders_ao.m -o /tmp/pm-shaders-ao
// MTL_DEBUG_LAYER=1 MTL_DEBUG_LAYER_ERROR_MODE=nslog /tmp/pm-shaders-ao        (PM_AO_SKIP_PERF=1 skips the benchmark)
#define main pm_sun_test_main
#include "test_shaders_sun.m"
#undef main

#define AW 960
#define AH 600

static void build_ao_scene(void) {
    set_box(16, 0, 0, 0, 0, 16, 8, 16); set_box(16, 1, 0, 8, 0, 8, 16, 16); // stair id 16: q = 5, upper x half 0
    build_flat_floor();                                                                                       // floor top at y 64
    for (int z = -6; z <= 6; z++) for (int y = 64; y <= 67; y++) { put(8, y, z, 1); put(9, y, z, 1); }      // wall, face at x 8 toward -x
    for (int x = -14; x <= -8; x++) for (int z = -12; z <= -6; z++) put(x, 66, z, 1);                         // shelter: roof two blocks above the floor,
    for (int x = -14; x <= -8; x++) for (int y = 64; y <= 66; y++) put(x, y, -13, 1);                         // on a back wall (face at z -12)
    for (int x = -8; x <= 10; x++) for (int y = 64; y <= 69; y++) { put(x, y, -23, 1); put(x, y, -24, 1); }        // back wall, face at z -22 toward +z
    for (int y = 64; y <= 68; y++) put(0, y, -19, 1);                                                         // far pole: back face z -19, 3 blocks before the wall
    for (int y = 64; y <= 68; y++) put(5, y, -21, 1);                                                         // near pole: back face z -21, 1 block before the wall
    for (int k = 0; k < 3; k++) { put(-32 + 2 * k, 64, 0, 42); put(-32 + 2 * k, 65, 0, 42); }                 // three fence posts (2 high, 1/4 wide) far from the camera
    put(30, 64, 0, 6);                                                                                        // 1/2 bottom slab on the floor
    put(40, 64, 0, 16);                                                                                       // stair on the floor (upper quadrant on -x half)
    put(50, 64, 0, 2);                                                                                        // leaves block on the floor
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

// Change only the wall. The floor must pick up its colour close to the
// corner, never at a distance, on Medium, in a sealed cave or at night.
static void test_indirect(PMDevice *d, uint64_t *seq, Scene *scene) {
    Frame f; Cam cam = corner_cam();
    make_frame(&f, AW, AH, &cam, 0, 0);
    float *rgb = malloc(AW * AH * 3 * sizeof(float));
    enum { HIGH, ULTRA, MEDIUM, NIGHT, SDR, JITTER, CAVE };
    const char *names[] = {"High", "Ultra", "Medium", "night", "RGBA8", "jitter", "cave"};
    double reference = 0, highNear = 0, highMiddle = 0;
    for (int pass = HIGH; pass <= CAVE; pass++) {
        if (pass == JITTER) {
            free_frame(&f);
            make_frame(&f, AW, AH, &cam, 0.35, -0.4);
        }
        g_aoMode = pass == MEDIUM ? 1 : 2;
        SunCfg c = ao_cfg(g_aoMode, 0);
        if (pass == HIGH) { c.taps = 12; c.passes = 1; }
        if (pass == NIGHT) c.dayness = 0;
        if (pass == SDR) c.sixteen = 0;
        if (pass == CAVE) memset(f.sky, 0, AW * AH);
        Out o[2];
        for (int k = 0; k < 2; k++) {
            for (int i = 0; i < AW * AH; i++) {
                bool wall = f.depth[i] > 0 && fabs(wx_of(&f, i) - 8.0) < 1e-6 && f.nrm[3*i] < -0.5;
                // Shaded concrete against a bright floor. The old bright-wall
                // fixture hid the loss of colour on darker vanilla materials.
                rgb[3*i] = wall ? (k ? 0.06f : 0.36f) : 0.85f;
                rgb[3*i+1] = wall ? 0.08f : 0.85f;
                rgb[3*i+2] = wall ? (k ? 0.36f : 0.06f) : 0.85f;
            }
            int r = 0;
            o[k] = run_sun(d, seq, scene, &f, &c, rgb, &r, NULL);
            CHECK(r == 1, "indirect pass failed");
            MTLPixelFormat format = pass == MEDIUM ? MTLPixelFormatR32Uint : MTLPixelFormatRG32Uint;
            CHECK(PM_OBJ(id<MTLTexture>, d->shAoA).pixelFormat == format, "wrong AO format after preset change");
            assert_finite(&o[k], "indirect");
        }
        double middle = 0;
        int nm = 0;
        double red = 0, blue = 0, far = 0, peak = 0;
        int n = 0;
        for (int i = 0; i < AW * AH; i++) {
            if (f.depth[i] <= 0 || f.nrm[3*i+1] < 0.5 || fabs(wy_of(&f, i) - 64.0) > 1e-6) continue;
            double x = 8.0 - wx_of(&f, i);
            float *a = o[0].rgba + 4*i, *b = o[1].rgba + 4*i;
            double dr = a[0] - b[0], db = b[2] - a[2];
            peak = fmax(peak, fmax(fabs(dr), fabs(db)));
            if (x > 1.6) far = fmax(far, fmax(fabs(dr), fabs(db)));
            if (x > 0.40 && x < 0.70 && fabs(wz_of(&f, i)) < 3) { middle += dr; nm++; }
            if (x > 0.02 && x < 0.25 && fabs(wz_of(&f, i)) < 3) {
                red += dr; blue += db; n++;
            }
        }
        CHECK(n > 100 && nm > 100 && far == 0, "floor coverage %d, distant leakage %g", n, far);
        printf("  indirect %s: near red %.5f blue %.5f middle %.5f peak %.5f far %.5f\n", names[pass], red/n, blue/n, middle/nm, peak, far);
        if (pass == HIGH) { highNear = red/n; highMiddle = middle/nm; }
        if (pass == ULTRA) {
            reference = red/n;
            CHECK(reference > 1.15 * highNear && middle/nm > 1.25 * highMiddle, "Ultra needs more strength and reach");
        }
        if (pass == JITTER) CHECK(fabs(red/n - reference) < 0.005, "unstable bounce under jitter");
        if (pass == HIGH || pass == ULTRA || pass == SDR || pass == JITTER) {
            CHECK(red/n > 0.035 && blue/n > 0.035 && peak < (pass == HIGH ? 0.11 : 0.18), "missing or excessive bounce");
        } else CHECK(peak == 0, "unexpected indirect light");
        free_out(&o[0]); free_out(&o[1]);
    }
    g_aoMode = 0;
    free(rgb);
    free_frame(&f);
}

// A close wall meeting the floor. Averaging across the wall isolates the
// horizontal bands that sweep over the corner as the camera moves.
static void test_corner_bands(PMDevice *d, uint64_t *seq, Scene *scene) {
    Cam cam = {{6, 64.55, 0}, 90, -13, 55};
    Frame f;
    make_frame(&f, 1168, 668, &cam, 0, 0);
    Out o = run_ao(d, seq, scene, &f, 2, 4);
    double prev = 0, slope = 0, ripple = 0, mean = 0;
    for (int y = 288; y < 358; y++) {
        int i = y * f.W + f.W/2;
        CHECK(fabs(wx_of(&f, i) - 8.0) < 1e-6, "missing corner wall");
        double row = 0;
        for (int x = -140; x <= 140; x++) row += o.rgba[(i+x)*4];
        row /= 281;
        mean += row / 70;
        if (y >= 290) ripple += fabs((row - prev) - slope);
        slope = row - prev;
        prev = row;
    }
    printf("  %s corner band variation %.5f\n", mode_name(d), ripple);
    CHECK(fabs(mean - 0.7443) < 0.005, "wall lost its original corner shading %.5f", mean);
    CHECK(ripple < 0.04, "visible horizontal AO bands %.5f", ripple);
    free_out(&o);
    free_frame(&f);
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

// Sub-pixel camera motion past thin fence posts: the AO at fixed world points (cells of 1/16 block on the floor around the posts and on their front faces) stays put,
// so no thin feature drops in and out of the downsample.
static void test_silhouette(PMDevice *d, uint64_t *seq, Scene *scene, int mode) {
    const char *pn = mode == 2 ? "High" : "Medium";
    enum { NOFF = 8, FX = 112, FZ = 48, PX = 4, PY = 32, NC = FX * FZ + 3 * PX * PY };
    static double cs[NOFF][NC];
    static int cn[NOFF][NC];
    memset(cs, 0, sizeof(cs)); memset(cn, 0, sizeof(cn));
    double band = 0.0; int nb = 0;
    for (int k = 0; k < NOFF; k++) {
        Cam c = { { -29.8 + 0.009 * k, 66.6, 45.0 }, 0.0, -2.5, 25.6 }; // fovy 25.6 at 600 rows: the pixel size of fovy 70 at 1846 rows
        Frame f;
        make_frame(&f, AW, AH, &c, 0, 0);
        Out o = run_ao(d, seq, scene, &f, mode, 4);
        for (int i = 0; i < f.W * f.H; i++) {
            if (f.depth[i] <= 0.0f) continue;
            double x = wx_of(&f, i), y = wy_of(&f, i), z = wz_of(&f, i);
            float v = o.rgba[i * 4];
            int cell = -1;
            if (is_floor(&f, i)) {
                int cx = (int)floor((x + 33.0) * 16.0), cz = (int)floor((z + 1.0) * 16.0);
                if (cx >= 0 && cx < FX && cz >= 0 && cz < FZ) cell = cz * FX + cx;
                if (k == 0 && cell >= 0) {
                    double dmin = 9.0;
                    for (int pz = 0; pz < 3; pz++) {
                        double x0 = -32 + 2 * pz + 0.375, x1 = x0 + 0.25, dx = x < x0 ? x0 - x : (x > x1 ? x - x1 : 0.0), dz = z < 0.375 ? 0.375 - z : (z > 0.625 ? z - 0.625 : 0.0);
                        dmin = fmin(dmin, sqrt(dx * dx + dz * dz));
                    }
                    if (dmin < 0.3) { band += v; nb++; }
                }
            } else if (f.nrm[i * 3 + 2] > 0.5 && fabs(z - 0.625) < 1e-6 && y >= 64.0 && y < 66.0) {
                for (int pz = 0; pz < 3; pz++) {
                    double x0 = -32 + 2 * pz + 0.375;
                    if (x > x0 && x < x0 + 0.25) cell = FX * FZ + pz * PX * PY + (int)fmin(31.0, (y - 64.0) * 16.0) * PX + (int)fmin(3.0, (x - x0) * 16.0);
                }
            }
            if (cell >= 0) { cs[k][cell] += v; cn[k][cell]++; }
        }
        free_out(&o);
        free_frame(&f);
    }
    double sumF = 0, sumP = 0, maxF = 0, maxP = 0; long nF = 0, nP = 0, bigF = 0, bigP = 0;
    for (int k = 1; k < NOFF; k++) for (int c = 0; c < NC; c++) {
        if (!cn[0][c] || !cn[k][c]) continue;
        double dv = fabs(cs[k][c] / cn[k][c] - cs[0][c] / cn[0][c]);
        if (c < FX * FZ) { sumF += dv; nF++; maxF = fmax(maxF, dv); bigF += dv > 0.05; } else { sumP += dv; nP++; maxP = fmax(maxP, dv); bigP += dv > 0.05; }
    }
    printf("  %s %s moving thin silhouettes at 45 blocks (8 quarter pixel camera offsets): floor at the posts' feet AO %.3f (%d px); change at fixed world points: floor mean %.4f, "
           "max %.3f, over 0.05 in %.2f %% of %ld; post faces mean %.4f, max %.3f, over 0.05 in %.2f %% of %ld\n", mode_name(d), pn, nb ? band / nb : -1.0, nb,
           sumF / fmax(nF, 1), maxF, 100.0 * bigF / fmax(nF, 1), nF, sumP / fmax(nP, 1), maxP, 100.0 * bigP / fmax(nP, 1), nP);
    CHECK(nb > 20 && nF > 1000 && nP > 500, "too few silhouette samples (%d %ld %ld)", nb, nF, nP);
    CHECK(sumF / nF < 0.01 && sumP / nP < 0.01, "%s: AO around thin posts flickers (mean change %.4f floor, %.4f posts)", pn, sumF / nF, sumP / nP);
    CHECK(bigF < nF / 20 && bigP < nP / 20, "%s: AO around thin posts pops (%ld of %ld floor points, %ld of %ld post points change by more than 0.05)", pn, bigF, nF, bigP, nP);
}

// Torch light keeps its share and caves get AO: the relit color with AO on over AO off on the corner floor (sky 8 / block 13 against sky 8 / block 0; cave sky 2
// with block 0 and block 13).
static double corner_ratio(PMDevice *d, uint64_t *seq, Scene *scene, int mode, int sky, int blk) {
    Frame f; Cam cam = corner_cam();
    make_frame(&f, AW, AH, &cam, 0, 0);
    for (int i = 0; i < f.W * f.H; i++) if (f.depth[i] > 0.0f) { f.sky[i] = (uint8_t)sky; f.blk[i] = (uint8_t)blk; }
    Out on = run_ao(d, seq, scene, &f, mode, 0);
    Out off = run_ao_on(d, seq, scene, &f, 0, mode, 0);
    double worst = 1.0, openWorst = 1.0;
    for (int i = 0; i < f.W * f.H; i++) {
        if (!is_floor(&f, i)) continue;
        double x = wx_of(&f, i), z = wz_of(&f, i);
        if (z < -4.0 || z > 4.0) continue;
        double r = on.rgba[i * 4 + 1] / fmax(off.rgba[i * 4 + 1], 1e-6);
        if (x >= 7.0) worst = fmin(worst, r);
        if (x < 5.0) openWorst = fmin(openWorst, r);
    }
    CHECK(openWorst > 0.995, "open floor darkened at sky %d block %d (%.4f)", sky, blk, openWorst);
    free_out(&on); free_out(&off);
    free_frame(&f);
    return worst;
}
static void test_torch_and_cave(PMDevice *d, uint64_t *seq, Scene *scene, int mode) {
    const char *pn = mode == 2 ? "High" : "Medium";
    uint32_t lut[256];
    build_lut(0.5f, lut);
    double wB = (lut[8 * 16 + 13] & 255u) / 255.0, wC = (lut[2 * 16 + 13] & 255u) / 255.0;
    double plain = 1.0 - corner_ratio(d, seq, scene, mode, 8, 0), torch = 1.0 - corner_ratio(d, seq, scene, mode, 8, 13);
    double cave = 1.0 - corner_ratio(d, seq, scene, mode, 2, 0), caveTorch = 1.0 - corner_ratio(d, seq, scene, mode, 2, 13);
    printf("  %s %s darkening of the corner floor by AO: sky 8 %.3f, sky 8 + torch 13 %.3f (block share %.2f); cave sky 2 %.3f, cave + torch 13 %.3f (block share %.2f)\n",
           mode_name(d), pn, plain, torch, wB, cave, caveTorch, wC);
    CHECK(plain > 0.05 && plain <= 0.4 + 1e-3, "%s: corner darkening at sky 8 is %.3f", pn, plain);
    CHECK(torch <= (1.0 - wB) * plain * 1.6 + 0.005, "%s: torch light is darkened (%.3f against %.3f at block share %.2f)", pn, torch, plain, wB);
    CHECK(cave > 0.05 && cave <= 0.4 + 1e-3, "%s: caves get no AO (%.3f)", pn, cave);
    CHECK(caveTorch <= (1.0 - wC) * cave + 0.005, "%s: torch light in a cave is darkened (%.3f against %.3f at block share %.2f)", pn, caveTorch, cave, wC);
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

// Floor beside a partial block (bottom slab, stair, leaves) at close range: the voxel corner kernel must weight the partial shape, not
// treat only full cubes as occluders. The blurred quarter resolution AO texture holds the GTAO result of the same frame; bilinear interpolation
// with the same plane and depth tolerances gives the GTAO value a floor pixel on an open plane receives, as a sanity reference.
static void test_partial_ao(PMDevice *d, uint64_t *seq, Scene *scene) {
    const int bx[3] = { 30, 40, 50 };
    const char *nm[3] = { "slab", "stair", "leaves" };
    for (int mode = 1; mode <= 2; mode++) {
        const char *pn = mode == 2 ? "High" : "Medium";
        for (int b = 0; b < 3; b++) {
            Cam cam = { { bx[b] + 0.5, 65.5, 3.5 }, 0.0, -40.0, 70.0 };
            Frame f;
            make_frame(&f, AW, AH, &cam, 0, 0);
            Out o = run_ao(d, seq, scene, &f, mode, 4);
            CHECK(d->shAoB && d->shAoZ, "missing AO targets");
            id<MTLTexture> at = PM_OBJ(id<MTLTexture>, d->shAoB);
            int aw = (int)at.width, ah = (int)at.height;
            int bpp = at.pixelFormat == MTLPixelFormatRG32Uint ? 8 : 4;
            void *ab = pm_buffer_create(d, (size_t)aw * ah * bpp);
            void *zb = pm_buffer_create(d, (size_t)aw * ah * 4);
            pm_copy_texture_to_buffer(d, d->shAoB, 0, 0, 0, 0, aw, ah, ab, 0, aw * bpp);
            pm_copy_texture_to_buffer(d, d->shAoZ, 0, 0, 0, 0, aw, ah, zb, 0, aw * 4);
            submit_and_wait(d, seq);
            const uint8_t *ap = pm_buffer_contents(ab);
            const float *zp = pm_buffer_contents(zb);
            double sumA = 0, sumG = 0, sumAbs = 0, maxAbs = 0, minA = 1.0, maxA = 0.0, minG = 1.0, maxG = 0.0;
            int n = 0;
            for (int i = 0; i < f.W * f.H; i++) {
                if (!is_floor(&f, i)) continue;
                double x = wx_of(&f, i), z = wz_of(&f, i);
                if (x < bx[b] + 0.05 || x > bx[b] + 0.95 || z < 1.04 || z > 1.3) continue;
                float hx = ((float)(i % f.W) + 0.5f) / 4.0f - 0.5f, hy = ((float)(i / f.W) + 0.5f) / 4.0f - 0.5f;
                int h0x = (int)floorf(hx), h0y = (int)floorf(hy);
                float frx = hx - h0x, fry = hy - h0y;
                int tx[4] = { h0x, h0x + 1, h0x + 1, h0x }, ty[4] = { h0y + 1, h0y + 1, h0y, h0y };
                float bw[4] = { (1.0f - frx) * fry, frx * fry, frx * (1.0f - fry), (1.0f - frx) * (1.0f - fry) };
                double wt[4], sum = 0, sw = 0; bool all = true;
                double cw = f.view[i];
                double keyFloor = wy_of(&f, i) - cam.pos[1];
                for (int k = 0; k < 4; k++) {
                    int cx = tx[k] < 0 ? 0 : (tx[k] >= aw ? aw - 1 : tx[k]);
                    int cy = ty[k] < 0 ? 0 : (ty[k] >= ah ? ah - 1 : ty[k]);
                    uint32_t u = 0; memcpy(&u, ap + ((size_t)cy * aw + cx) * bpp, 4);
                    uint32_t zbits = 0; memcpy(&zbits, zp + (size_t)cy * aw + cx, 4);
                    zbits &= ~7u; float zval = 0; memcpy(&zval, &zbits, 4);
                    uint32_t fl = (u >> 10) & 31u;
                    float key = half_to_float((uint16_t)(u >> 16));
                    if ((fl & 16u) == 0u || (fl & 15u) != 2u || fabs((double)key - keyFloor) > 0.1) { all = false; break; }
                    double qd = (key - keyFloor) / (0.05 + 0.01 * cw);
                    double qw = (zval - cw) / (0.4 + 0.03 * cw);
                    wt[k] = (bw[k] + 1.0e-3) * exp(-(qd * qd + qw * qw));
                    uint32_t val = u & 1023u;
                    sum += (double)val / 1023.0 * wt[k];
                    sw += wt[k];
                }
                if (!all || sw < 0.5) continue;
                double gtao = sum / sw;
                double got = o.rgba[i * 4];
                double e = fabs(got - gtao);
                sumA += got; sumG += gtao; sumAbs += e;
                if (e > maxAbs) maxAbs = e;
                if (got < minA) minA = got; if (got > maxA) maxA = got;
                if (gtao < minG) minG = gtao; if (gtao > maxG) maxG = gtao;
                n++;
            }
            printf("  %s %s partial %s: %d px, relit AO %.4f [%.3f..%.3f], GTAO %.4f [%.3f..%.3f], mean diff %.4f max diff %.4f\n",
                   mode_name(d), pn, nm[b], n, n ? sumA / n : -1, minA, maxA, n ? sumG / n : -1, minG, maxG,
                   n ? sumAbs / n : -1, maxAbs);
            CHECK(n > 500, "too few floor pixels beside the %s (%d)", nm[b], n);
            CHECK(sumG / n < 0.94, "%s: no GTAO corner occlusion beside the %s (%.3f)", pn, nm[b], sumG / n);
            // The analytic voxel kernel and screen-space GTAO are different approximations (the kernel has a fixed in-plane profile,
            // GTAO integrates the actual horizon), so a mean difference up to 0.12 and a pointwise difference up to 0.30 are expected.
            // Without partial shapes in the voxel kernel the floor beside a slab, stair or leaves gets no AO at all (mean diff ~0.25,
            // max diff ~0.45), which fails both bounds.
            CHECK(fabs(sumA / n - sumG / n) < 0.12 && maxAbs < 0.30, "%s: floor beside the %s does not get corner AO comparable to GTAO (relit %.3f, GTAO %.3f, max diff %.3f)",
                  pn, nm[b], sumA / n, sumG / n, maxAbs);
            pm_release(ab); pm_release(zb);
            free_out(&o);
            free_frame(&f);
        }
    }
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
    d->shAoFailW = 123; d->shAoFailH = 45; // a remembered allocation failure must not outlive AO turned off (a preset toggle retries)
    Out off2 = run_ao(d, seq, scene, &f, 0, 0);
    CHECK(d->shAoZ == NULL && d->shAoA == NULL, "AO targets kept after AO turned off");
    CHECK(d->shAoFailW == 0 && d->shAoFailH == 0, "AO allocation failure kept after AO turned off");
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

// The explicit release (shadows turned off) forgets an AO allocation failure too, and the next AO frame allocates and runs again.
static void test_release(PMDevice *d, uint64_t *seq, Scene *scene) {
    d->shAoFailW = 123; d->shAoFailH = 45;
    pm_shaders_sun_release(d);
    CHECK(d->shAoFailW == 0 && d->shAoFailH == 0 && d->shAoZ == NULL, "AO allocation failure or targets kept after the explicit release");
    Frame f; Cam cam = corner_cam();
    make_frame(&f, AW, AH, &cam, 0, 0);
    Out o = run_ao(d, seq, scene, &f, 1, 4);
    int n = 0;
    double a0 = corner_band(&f, &o, 0.0, 0.25, &n);
    CHECK(d->shAoZ != NULL && n > 50 && a0 < 0.85, "no AO after the explicit release (%.3f)", a0);
    printf("  %s explicit release: allocation failure forgotten, AO back on the next frame (corner %.3f)\n", mode_name(d), a0);
    free_out(&o);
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
// Follow fixed points on each terrace riser and tread. Reject any bilinear
// footprint crossing a silhouette or leaving the original plane.
static double moving_sample(const Frame *f, const Out *o, double x, double y, double z, int axis) {
    double clip[4], p[] = {x, y, z};
    for (int r = 0; r < 4; r++) {
        clip[r] = f->vp[12+r];
        for (int j = 0; j < 3; j++) clip[r] += f->vp[4*j+r] * (p[j] - f->cam.pos[j]);
    }
    if (clip[3] <= 0) return -1;
    double u = (clip[0]/clip[3]+1)*0.5*f->W-0.5, v = (clip[1]/clip[3]+1)*0.5*f->H-0.5;
    if (u < 0 || v < 0 || u >= f->W-1 || v >= f->H-1) return -1;
    int ix = (int)u, iy = (int)v;
    double val = 0;
    for (int j = 0; j < 2; j++) for (int i = 0; i < 2; i++) {
        int q = (iy+j)*f->W+ix+i;
        if (f->nrm[3*q+axis] < 0.99 || fabs(f->hit[3*q+axis]+g_win[axis]-p[axis]) > 1e-5) return -1;
        val += o->rgba[q*4]*(i ? u-ix : 1-u+ix)*(j ? v-iy : 1-v+iy);
    }
    return val;
}

static void test_moving_ao(PMDevice *d, uint64_t *seq) {
    enum { frames = 17, columns = 320, rows = 16, steps = 20 };
    int oldZ = g_win[2];
    terrace_volume(-128, -200);
    Scene scene = upload_scene(d, seq);
    for (int preset = 0; preset < 3; preset++) {
        SunCfg c = ao_cfg(preset ? 2 : 1, 4);
        if (preset == 1) { c.taps = 12; c.passes = 1; }
        c.top = c.htop = 190;
        g_aoMode = preset ? 2 : 1;
        typedef struct { double ao[frames]; int plane; } Track;
        Track (*tracks)[steps][rows][columns] = calloc(2, sizeof(*tracks));
        for (int k = 0; k < frames; k++) {
            Cam cam = {{0.5, 136.5, -27.0-0.25*(8-abs(k-8))}, 0, -16, 40};
            Frame f;
            make_frame(&f, AW, AH, &cam, 0, 0);
            int result = 0;
            Out o = run_sun(d, seq, &scene, &f, &c, NULL, &result, NULL);
            CHECK(result == 1, "moving AO pass");
            for (int i = 0; i < columns; i++) {
                double x = (i+0.5)/16-10;
                int wx = (int)floor(x);
                for (int b = 0; b < steps; b++) {
                    int z = -34-b, y = terrace_h(wx,z)+1;
                    if (terrace_h(wx,z-1) != y) continue;
                    for (int j = 0; j < rows; j++) {
                        double h = (j+0.5)/rows;
                        for (int a = 0; a < 2; a++) {
                            Track *t = &tracks[a][b][j][i];
                            if (!k) t->plane = y;
                            if (!t->plane) continue;
                            t->ao[k] = moving_sample(&f, &o, x, a ? y+h : y, a ? z : z+h, a+1);
                            if (t->ao[k] < 0) t->plane = 0;
                        }
                    }
                }
            }
            free_out(&o);
            free_frame(&f);
        }
        // Change in contrast across a quarter block isolates lateral motion
        // from the uniform brightening or dimming of a whole face.
        for (int a = 0; a < 2; a++) {
            double sum = 0, change = 0, lateral = 0;
            int n = 0, pairs = 0;
            for (int b = 0; b < steps; b++) for (int j = 0; j < rows; j++) for (int i = 0; i < columns; i++) {
                Track *t = &tracks[a][b][j][i];
                if (!t->plane) continue;
                bool pair = i >= 4 && t[-4].plane == t->plane;
                n++;
                pairs += pair;
                for (int k = 0; k < frames; k++) {
                    sum += t->ao[k];
                    if (!k) continue;
                    double delta = t->ao[k]-t->ao[k-1];
                    change += delta*delta;
                    if (pair) {
                        double diff = delta-(t[-4].ao[k]-t[-4].ao[k-1]);
                        lateral += diff*diff;
                    }
                }
            }
            CHECK(pairs > 500, "insufficient moving AO pairs %d", pairs);
            double mean = sum/(n*frames), rms = sqrt(change/(n*(frames-1))), side = sqrt(lateral/(pairs*(frames-1)));
            printf("  %s %s %s n=%d mean %.6f step RMS %.6f sideways contrast RMS %.6f\n", mode_name(d),
                   preset == 0 ? "Medium" : preset == 1 ? "High" : "Ultra", a ? "walls" : "tops",
                   n, mean, rms, side);
            // Screen-space baseline (tops, walls): step .04063/.03518,
            // lateral .02895/.01170. Require at least 70% less motion
            // while keeping the mean close enough to rule out disabling AO.
            CHECK(fabs(mean - (a ? 0.895 : 0.847)) < 0.03, "terrace mean AO %.5f", mean);
            CHECK(rms < (a ? 0.0105 : 0.0121) && side < (a ? 0.0035 : 0.0086), "moving AO %.6f, lateral %.6f", rms, side);
        }
        free(tracks);
    }
    g_aoMode = 0;
    free_scene(&scene);
    g_win[2] = oldZ;
}

int main(void) {
    setvbuf(stdout, NULL, _IOLBF, 0);
    @autoreleasepool {
        build_table();
        g_vox = calloc(VOL_BYTES, 1);
        g_coarse = calloc(32 * 32 * 48, 1);
        g_height = calloc(512 * 512, 2);
        int ran = 0;
        for (int m4 = 0; m4 <= 1; m4++) {
            PMDevice *d = pm_device_create(1, m4);
            if (!d) { printf("SKIP %s (Metal unavailable)\n", m4 ? "Metal 4" : "Metal 3"); continue; }
            if (m4 && !d->m4) { printf("SKIP Metal 4 (%s)\n", d->m4Reason); pm_device_destroy(d); continue; }
            ran++;
            int failuresBefore = g_failed;
            uint64_t seq = 0;
            test_moving_ao(d, &seq);
            if (getenv("PM_AO_MOVING_ONLY")) { pm_device_destroy(d); continue; }
            build_ao_scene();
            Scene scene = upload_scene(d, &seq);
            test_indirect(d, &seq, &scene);
            test_corner_bands(d, &seq, &scene);
            for (int mode = 1; mode <= 2; mode++) {
                test_corner_and_overhang(d, &seq, &scene, mode);
                test_grazing(d, &seq, &scene, mode);
                test_poles(d, &seq, &scene, mode);
                test_ao_jitter(d, &seq, &scene, mode);
                test_silhouette(d, &seq, &scene, mode);
                test_torch_and_cave(d, &seq, &scene, mode);
                test_untouched(d, &seq, &scene, mode);
            }
            test_partial_ao(d, &seq, &scene);
            test_off(d, &seq, &scene);
            test_release(d, &seq, &scene);
            free_scene(&scene);
            build_stage();
            scene = upload_scene(d, &seq);
            g_aoMode = 2;
            test_cloud_shadow(d, &seq, &scene);
            g_aoMode = 0;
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
            printf("%s shaders ao (%s), %d checks\n", g_failed == failuresBefore ? "PASS" : "FAILED", mode_name(d), g_checks);
            pm_device_destroy(d);
        }
        if (!ran) { printf("FAIL no Metal backend ran\n"); return 1; }
    }
    return g_failed ? 1 : 0;
}
#endif
