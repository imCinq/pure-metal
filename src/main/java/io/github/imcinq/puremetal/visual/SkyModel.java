package io.github.imcinq.puremetal.visual;

import java.nio.ByteBuffer;

/**
 * Shaders phase 6: the analytic sky of P1 and the grading of P2b, as plain numbers (no Minecraft types, so an offline test can sweep a day). The caller
 * ({@link ShaderPasses}) sets the inputs from the frame (vanilla's sky color, fog color, sunrise color, the sun and moon directions the sky sprites are drawn
 * at, weather) and calls {@link #compute}; {@link #fill} writes the native parameter block (PMSkyParams in puremetal.m, {@link #PARAM_BYTES}).
 *
 * <p>The sky is vanilla's sky, reshaped: a zenith color from vanilla's sky color (biome tint, time of day, weather) times a tint plus a floor by the sun's
 * elevation, times a profile over the view elevation from a Rayleigh and Mie single scattering integral (Earth atmosphere, ozone, planet shadow; 64 bins),
 * blended to vanilla's fog color toward the horizon (exactly the fog color at and below it, so the fogged far terrain meets the sky without a seam), plus a sun
 * and moon corona and a three layer sunset band (gold, peach-pink, the belt opposite the sun) driven by vanilla's sunrise alpha.
 */
public final class SkyModel {
    /** Bytes of PMSkyParams: the inverse view-projection, twelve vec4 and the table (64 bins, two vec4 each). */
    public static final int LUT_BINS = 64;
    public static final int PARAM_BYTES = 64 + 12 * 16 + LUT_BINS * 2 * 16;

    // Atmosphere (meters, per meter): Earth radius and top, Rayleigh and Mie scattering, Mie extinction, scale heights, ozone absorption (tent at 25 km).
    private static final double R_GROUND = 6360e3;
    private static final double R_TOP = 6420e3;
    private static final double OBSERVER = 200.0;
    private static final double[] BETA_R = {5.802e-6, 13.558e-6, 33.1e-6};
    private static final double BETA_M = 3.996e-6;
    private static final double BETA_M_EXT = 4.40e-6;
    private static final double H_R = 8000.0;
    private static final double H_M = 1200.0;
    private static final double[] BETA_O = {0.650e-6, 1.881e-6, 0.085e-6};
    /** The ozone column relative to a Rayleigh-like column (it sits higher; enough for the blue twilight zenith). */
    private static final double OZONE_SCALE = 0.6;
    private static final int STEPS = 40;
    /**
     * Profile softening: with r = radiance / zenith radiance per channel and L its luminance ratio, the profile is (r / L)^HUE_GAMMA x L^LUMA_GAMMA, clamped to
     * [PROFILE_MIN, PROFILE_MAX] (the corona profile likewise with MIE_LUMA_GAMMA).
     */
    private static final double HUE_GAMMA = 0.65;
    private static final double LUMA_GAMMA = 0.30;
    private static final double MIE_LUMA_GAMMA = 0.3;
    private static final double PROFILE_MIN = 0.3;
    private static final double PROFILE_MAX = 2.2;
    /**
     * Sun corona strength at a high sun (30 degrees and up) and a low one (0 to 10 degrees), for the lobes 0.50 HG(0.90) + 0.45 HG(0.76) + 0.20 HG(0.55)
     * (half widths about 5, 12 and 25 degrees): 6 degrees from the sun the halo adds about 0.35 at noon, and the center goes above 1 so the shoulder rounds
     * the square sprite into a white core. (A wide lobe at g 0.40, weight 0.30, washed the whole noon sky: +0.08 at 40 degrees from the sun.) Moon: 0.6 HG(0.92) + 0.4 HG(0.70), times the phase brightness with a floor (a new moon keeps a faint halo).
     */
    public static final double SUN_CORONA = 0.45;
    public static final double SUN_CORONA_LOW = 0.68;
    private static final double[] SUN_LOBES = {0.50, 0.45, 0.20};
    public static final double MOON_CORONA = 0.20;
    private static final double MOON_PHASE_FLOOR = 0.35;
    private static final double[] MOON_CORONA_COLOR = {0.62, 0.76, 1.00};
    /** Corona color at a sun elevation of 0, 10 and 30 degrees and up. */
    private static final double[][] CORONA_COLOR = {{1.00, 0.66, 0.34}, {1.00, 0.85, 0.60}, {1.00, 0.97, 0.90}};
    /**
     * The zenith is vanilla's sky color times a tint plus a floor (T, F), by sun elevation at the anchors below: night, blue hour, sunset, golden hour, noon.
     * The floor gives the night a navy sky (vanilla's night sky color is 0, a tint alone cannot lift it) and keeps the sunset zenith blue-violet, never grey.
     */
    private static final double[] ANCHORS = {-14.0, -7.0, 1.0, 12.0, 30.0};
    private static final double[][] ZENITH_TINT = {{1.0, 1.0, 1.0}, {0.60, 0.80, 1.30}, {0.78, 0.82, 1.12}, {0.68, 0.78, 0.92}, {0.68, 0.80, 0.94}};
    private static final double[] RAIN_TINT = {0.70, 0.72, 0.75};
    private static final double[][] ZENITH_FLOOR = {{0.020, 0.032, 0.075}, {0.03, 0.05, 0.14}, {0.02, 0.02, 0.05}, {0, 0, 0}, {0, 0, 0}};
    /** Sunset band layers: gold near the horizon and the sun (sunset and sunrise), peach-pink wider, dusty rose in rain, the pink belt opposite the sun. */
    private static final double[] GOLD_SUNSET = {1.00, 0.66, 0.28};
    private static final double[] GOLD_SUNRISE = {1.00, 0.74, 0.40};
    private static final double[] PINK = {0.96, 0.52, 0.42};
    private static final double[] PINK_RAIN = {0.55, 0.38, 0.36};
    private static final double[] BELT = {0.62, 0.48, 0.60};
    private static final double BELT_STRENGTH = 0.35;

    // ---- inputs ----
    /** Unit directions to the sun and the moon (world axes, as the sky renderer draws the sprites: tilted on Medium and High, see SunModel.direction). */
    public final double[] sunDir = new double[3];
    public final double[] moonDir = new double[3];
    public int moonPhase;
    public double rain;
    public double thunder;
    /** Vanilla's sky color (SkyRenderState.skyColor), fog color (the world's clear color, FogData.color) and sunrise color with its alpha (0 when none). */
    public final double[] skyColor = new double[3];
    public final double[] fogColor = new double[3];
    public final double[] sunriseColor = new double[4];
    /** Vanilla's sky fog end in blocks (FogData.skyEnd); the horizon band of the sky follows it like vanilla's sky disc. */
    public double skyEnd = 192.0;
    /** The F3+K "view sky" mode: the bare sky on every pixel. */
    public boolean viewSky;
    /** misc.zw: the aurora strength (0 off) and its animation clock in seconds (wrapped to keep float precision). */
    public double aurora, auroraSeconds;
    /** The rainbow strength after rain (0 off, Rainbow.java): written into misc.z negated (the aurora and the rainbow never share a frame: night vs day). */
    public double rainbow;

    // ---- outputs ----
    /** Per bin: the sky profile rgb and the Mie (corona) profile rgb. */
    public final float[] lut = new float[LUT_BINS * 8];
    public final double[] sunCoronaColor = new double[3];
    /** Zenith color (vanilla's sky color times the tint plus the floor), the sun lobe weights and the horizon cut, and the sunset layers (rgb, strength). */
    public final double[] zenith = new double[3];
    public final double[] sunLobes = new double[4];
    public final double[] gold = new double[4];
    public final double[] pink = new double[4];
    public final double[] belt = new double[4];
    public double sunCorona;
    public double moonCorona;
    public double horizonBand;
    public double glowAlpha;
    public double desaturation;
    public double brightness;
    /** Elevation of the sun in degrees (true, not clamped). */
    public double sunElevation;

    private final double[] scratchR = new double[3];
    private final double[] scratchM = new double[3];
    private final double[] zenR = new double[3];
    private final double[] zenM = new double[3];
    private final float[] dayLut = new float[LUT_BINS * 8];
    private final float[] nightLut = new float[LUT_BINS * 8];
    /**
     * Profile tables per whole degree of light elevation from {@link #GRID_MIN} to 90, computed on first use (a table costs about a millisecond of CPU) and
     * interpolated linearly in between, so the sky moves smoothly with the time of day and a frame never computes more than two tables.
     */
    private static final int GRID_MIN = -4;
    private final float[][] grid = new float[91 - GRID_MIN][];
    private final double[] view = new double[3];
    private final double[] sunOd = new double[3];

    /** Sine of the view elevation at the center of table bin {@code i} (the shader's mapping u = 0.5 + 0.5 sign(s) sqrt(|s|)). */
    public static double binSine(final int i) {
        double u = i / (double)(LUT_BINS - 1);
        double v = 2.0 * u - 1.0;
        return Math.signum(v) * v * v;
    }

    /** Schueler's Chapman function approximation: the optical depth along a ray to space relative to the vertical one, x = r / H, h = altitude / H. */
    static double chapman(final double x, final double h, final double cosZenith) {
        double c = Math.sqrt(x + h);
        if (cosZenith >= 0.0) {
            return c / (c * cosZenith + 1.0) * Math.exp(-h);
        }
        double x0 = Math.sqrt(1.0 - cosZenith * cosZenith) * (x + h);
        double c0 = Math.sqrt(x0);
        return 2.0 * c0 * Math.exp(x - x0) - c / (1.0 - c * cosZenith) * Math.exp(-h);
    }

    /** Optical depth (per channel) from altitude {@code h} toward a body at {@code cosZenith}; +infinity when the planet is in the way. */
    static void sunDepth(final double h, final double cosZenith, final double[] out) {
        double r = R_GROUND + h;
        double horizon = -Math.sqrt(Math.max(0.0, 1.0 - (R_GROUND / r) * (R_GROUND / r)));
        if (cosZenith < horizon) {
            out[0] = out[1] = out[2] = Double.POSITIVE_INFINITY;
            return;
        }
        double cr = H_R * chapman(R_GROUND / H_R, h / H_R, cosZenith);
        double cm = H_M * chapman(R_GROUND / H_M, h / H_M, cosZenith);
        for (int i = 0; i < 3; i++) {
            out[i] = BETA_R[i] * cr + BETA_M_EXT * cm + BETA_O[i] * OZONE_SCALE * cr;
        }
    }

    /**
     * Single scattering along a view ray from the observer (sine of the view elevation {@code s}) with the light at {@code cosSun} (cosine of its zenith angle,
     * taken as the same at every point of the ray): Rayleigh and Mie in-scattering without the phase functions (the shader applies the corona lobes itself).
     */
    void inscatter(final double s, final double cosSun, final double[] outR, final double[] outM) {
        double r0 = R_GROUND + OBSERVER;
        double b = r0 * s;
        double tMax = -b + Math.sqrt(Math.max(0.0, b * b - (r0 * r0 - R_TOP * R_TOP)));
        double disc = b * b - (r0 * r0 - R_GROUND * R_GROUND);
        if (s < 0.0 && disc > 0.0) {
            tMax = Math.min(tMax, -b - Math.sqrt(disc));
        }
        double[] view = this.view;
        double[] sun = this.sunOd;
        view[0] = view[1] = view[2] = 0.0;
        double cosE = Math.sqrt(Math.max(0.0, 1.0 - s * s));
        outR[0] = outR[1] = outR[2] = 0.0;
        outM[0] = outM[1] = outM[2] = 0.0;
        double prevT = 0.0;
        for (int k = 0; k < STEPS; k++) {
            // Quadratic spacing: dense near the observer, where the air is.
            double x0 = k / (double)STEPS;
            double x1 = (k + 1) / (double)STEPS;
            double t = tMax * 0.25 * (x0 + x1) * (x0 + x1);
            double dt = tMax * (x1 * x1 - x0 * x0);
            double px = t * cosE;
            double py = r0 + t * s;
            double h = Math.max(0.0, Math.sqrt(px * px + py * py) - R_GROUND);
            double rhoR = Math.exp(-h / H_R);
            double rhoM = Math.exp(-h / H_M);
            double seg = t - prevT;
            prevT = t;
            for (int i = 0; i < 3; i++) {
                view[i] += (BETA_R[i] * rhoR + BETA_M_EXT * rhoM + BETA_O[i] * OZONE_SCALE * rhoR) * seg;
            }
            sunDepth(h, cosSun, sun);
            for (int i = 0; i < 3; i++) {
                double tr = Math.exp(-(view[i] + sun[i]));
                outR[i] += tr * rhoR * BETA_R[i] * dt;
                outM[i] += tr * rhoM * BETA_M * dt;
            }
        }
    }

    /** The profile table for a light at {@code elevationDegrees} (GRID_MIN..90), interpolated between the whole degree tables. */
    private void table(final double elevationDegrees, final float[] out) {
        double e = clamp(elevationDegrees, GRID_MIN, 90.0);
        int i0 = (int)Math.min(Math.floor(e), 89.0);
        double f = e - i0;
        float[] a = gridTable(i0);
        float[] b = gridTable(i0 + 1);
        for (int i = 0; i < out.length; i++) {
            out[i] = (float)(a[i] + (b[i] - a[i]) * f);
        }
    }

    private float[] gridTable(final int degree) {
        float[] t = this.grid[degree - GRID_MIN];
        if (t == null) {
            t = new float[LUT_BINS * 8];
            computeTable(degree, t);
            this.grid[degree - GRID_MIN] = t;
        }
        return t;
    }

    /** Fills a profile table for a light at {@code elevationDegrees} (see HUE_GAMMA). */
    void computeTable(final double elevationDegrees, final float[] out) {
        double cosSun = Math.sin(Math.toRadians(elevationDegrees));
        inscatter(1.0, cosSun, this.zenR, this.zenM);
        for (int i = 0; i < LUT_BINS; i++) {
            double s = binSine(i);
            inscatter(s, cosSun, this.scratchR, this.scratchM);
            // Separate brightness and hue: the hue of the scattering follows with HUE_GAMMA, the brightness with LUMA_GAMMA.
            double[] all = this.view;
            double[] zen = this.sunOd;
            for (int c = 0; c < 3; c++) {
                all[c] = this.scratchR[c] + this.scratchM[c];
                zen[c] = this.zenR[c] + this.zenM[c];
            }
            double lum = ratio(lumaOf(all), lumaOf(zen));
            double lumM = ratio(lumaOf(this.scratchM), lumaOf(this.zenM));
            for (int c = 0; c < 3; c++) {
                double hue = ratio(ratio(all[c], zen[c]), lum);
                double hueM = ratio(ratio(this.scratchM[c], this.zenM[c]), lumM);
                out[i * 8 + c] = (float)clamp(Math.pow(hue, HUE_GAMMA) * Math.pow(lum, LUMA_GAMMA), PROFILE_MIN, PROFILE_MAX);
                out[i * 8 + 4 + c] = (float)clamp(Math.pow(hueM, HUE_GAMMA) * Math.pow(lumM, MIE_LUMA_GAMMA), 0.5, 4.0);
            }
            out[i * 8 + 3] = 0.0F;
            out[i * 8 + 7] = 0.0F;
        }
        // Below the horizon the view rays hit the ground and the integral changes abruptly; the sky there is the fog color anyway, but the corona still uses
        // the Mie profile a little below the horizon, so the bins below it repeat the first bin above it (no jump across the horizon).
        for (int i = 0; i < LUT_BINS / 2; i++) {
            System.arraycopy(out, (LUT_BINS / 2) * 8, out, i * 8, 8);
        }
    }

    private static double ratio(final double a, final double b) {
        return b > 1e-30 ? a / b : 1.0;
    }

    static double clamp(final double v, final double lo, final double hi) {
        return Math.max(lo, Math.min(hi, v));
    }

    /** Interpolates rows given at {@link #ANCHORS} (smoothly between neighbours, held beyond the ends) at sun elevation {@code e}. */
    static void anchored(final double e, final double[][] rows, final double[] out) {
        int n = ANCHORS.length;
        if (e <= ANCHORS[0] || e >= ANCHORS[n - 1]) {
            System.arraycopy(rows[e <= ANCHORS[0] ? 0 : n - 1], 0, out, 0, out.length);
            return;
        }
        int i = 0;
        while (e > ANCHORS[i + 1]) {
            i++;
        }
        double t = SunModel.smoothstep(ANCHORS[i], ANCHORS[i + 1], e);
        for (int c = 0; c < out.length; c++) {
            out[c] = rows[i][c] + (rows[i + 1][c] - rows[i][c]) * t;
        }
    }

    private static double lerp(final double a, final double b, final double t) {
        return a + (b - a) * t;
    }

    /** Computes the outputs from the inputs. */
    public void compute() {
        double sunEl = SunModel.elevationOf(this.sunDir);
        double moonEl = SunModel.elevationOf(this.moonDir);
        this.sunElevation = sunEl;
        double rainL = clamp(this.rain, 0.0, 1.0);
        double thunderL = clamp(this.thunder, 0.0, 1.0);
        // The profile of the sky: lit by the sun down to a little below the horizon (twilight), by the moon at night; the two are blended over -10..-4 degrees,
        // so the table moves smoothly with the time of day.
        double day = SunModel.smoothstep(-10.0, -4.0, sunEl);
        if (day > 0.0) {
            table(clamp(sunEl, -4.0, 90.0), this.dayLut);
        }
        if (day < 1.0) {
            table(clamp(moonEl, 5.0, 90.0), this.nightLut);
        }
        for (int i = 0; i < this.lut.length; i++) {
            float a = day > 0.0 ? this.dayLut[i] : 0.0F;
            float b = day < 1.0 ? this.nightLut[i] : 0.0F;
            this.lut[i] = (float)(b + (a - b) * day);
        }
        double phase = SunModel.moonPhaseBrightness(this.moonPhase);
        // Zenith: vanilla's sky color times the tint plus the floor (the night floor follows the moon phase and halves in rain).
        double[] t = new double[3];
        double[] f = new double[3];
        anchored(sunEl, ZENITH_TINT, t);
        // Rain: vanilla already greys its sky color, so the clear sky tint (deep blue) gives way to a cool grey one (rain zenith about 0.30 0.34 0.40).
        for (int c = 0; c < 3; c++) {
            t[c] = lerp(t[c], RAIN_TINT[c], rainL);
        }
        anchored(sunEl, ZENITH_FLOOR, f);
        double nightW = 1.0 - SunModel.smoothstep(ANCHORS[0], ANCHORS[1], sunEl);
        double floorScale = lerp(1.0, (0.6 + 0.4 * phase) * (1.0 - 0.5 * rainL), nightW);
        for (int c = 0; c < 3; c++) {
            this.zenith[c] = this.skyColor[c] * t[c] + f[c] * floorScale;
        }
        // Sun corona: stronger at a low sun; below -2 degrees only the wide lobe stays (afterglow); rain leaves a soft white patch (the wide lobe, 0.15).
        double fade = SunModel.smoothstep(-6.0, 4.0, sunEl);
        double strength = lerp(SUN_CORONA_LOW, SUN_CORONA, SunModel.smoothstep(10.0, 30.0, sunEl));
        double after = 1.0 - SunModel.smoothstep(-4.0, -1.0, sunEl);
        for (int i = 0; i < 3; i++) {
            double w = SUN_LOBES[i] * (i == 2 ? 1.0 - 0.6 * after : 1.0 - after);
            this.sunLobes[i] = lerp(w, i == 2 ? 1.0 : 0.0, rainL);
        }
        // The horizon cut keeps the low sun's glow (0.2 below 10 degrees, 0.6 at noon).
        this.sunLobes[3] = 0.2 + 0.4 * SunModel.smoothstep(10.0, 30.0, sunEl);
        this.sunCorona = lerp(strength, 0.15, rainL) * fade * (1.0 - 0.5 * thunderL);
        double ce = clamp(sunEl, 0.0, 30.0);
        double[] lo = ce <= 10.0 ? CORONA_COLOR[0] : CORONA_COLOR[1];
        double[] hi = ce <= 10.0 ? CORONA_COLOR[1] : CORONA_COLOR[2];
        double ct = ce <= 10.0 ? ce / 10.0 : (ce - 10.0) / 20.0;
        for (int c = 0; c < 3; c++) {
            this.sunCoronaColor[c] = lerp(lerp(lo[c], hi[c], ct), 1.0, rainL);
        }
        double night = 1.0 - SunModel.smoothstep(-8.0, 0.0, sunEl);
        this.moonCorona = MOON_CORONA * Math.max(phase, MOON_PHASE_FLOOR) * SunModel.smoothstep(-4.0, 6.0, moonEl) * night * (1.0 - 0.8 * rainL);
        double end = this.skyEnd > 1.0 ? this.skyEnd : 192.0;
        // The fog band above the horizon, narrower than vanilla's sky disc (16 / end) so the gradient above it reads; at and below the horizon the fog weight
        // is 1 for any band, so the sky still meets the fogged terrain without a seam.
        this.horizonBand = clamp(10.0 / end, 0.012, 0.07);
        // Sunset band: vanilla's sunrise alpha drives it (remapped to alpha^0.6), gone by -9 degrees; rain keeps a quarter of it, dusty rose, without gold.
        this.glowAlpha = Math.pow(clamp(this.sunriseColor[3], 0.0, 1.0), 0.6) * SunModel.smoothstep(-9.0, -1.0, sunEl) * (1.0 - 0.75 * rainL);
        double rise = SunModel.smoothstep(-0.3, 0.3, this.sunDir[0]);
        for (int c = 0; c < 3; c++) {
            this.gold[c] = lerp(GOLD_SUNSET[c], GOLD_SUNRISE[c], rise);
            this.pink[c] = lerp(PINK[c], PINK_RAIN[c], rainL);
            this.belt[c] = BELT[c];
        }
        this.gold[3] = 1.0 - rainL;
        this.pink[3] = 1.0 - 0.2 * rise;
        this.belt[3] = BELT_STRENGTH;
        this.desaturation = clamp(0.55 * rainL + 0.15 * thunderL, 0.0, 0.7);
        this.brightness = 1.0 - 0.35 * thunderL;
    }

    /** Writes PMSkyParams. False (nothing usable written) when a value is not finite. */
    public boolean fill(final ByteBuffer out, final float[] inverseViewProjection, final int width, final int height) {
        int o = 0;
        for (int i = 0; i < 16; i++) {
            out.putFloat(o + i * 4, inverseViewProjection[i]);
        }
        o = 64;
        o = vec4(out, o, width, height, 0.0, 0.0);
        o = vec4(out, o, this.sunDir[0], this.sunDir[1], this.sunDir[2], this.sunCorona);
        o = vec4(out, o, this.moonDir[0], this.moonDir[1], this.moonDir[2], this.moonCorona);
        o = vec4(out, o, this.zenith[0], this.zenith[1], this.zenith[2], this.horizonBand);
        o = vec4(out, o, this.fogColor[0], this.fogColor[1], this.fogColor[2], this.glowAlpha);
        o = vec4(out, o, this.gold[0], this.gold[1], this.gold[2], this.gold[3]);
        o = vec4(out, o, this.pink[0], this.pink[1], this.pink[2], this.pink[3]);
        o = vec4(out, o, this.belt[0], this.belt[1], this.belt[2], this.belt[3]);
        o = vec4(out, o, this.sunCoronaColor[0], this.sunCoronaColor[1], this.sunCoronaColor[2], this.brightness);
        o = vec4(out, o, MOON_CORONA_COLOR[0], MOON_CORONA_COLOR[1], MOON_CORONA_COLOR[2], this.desaturation);
        o = vec4(out, o, this.sunLobes[0], this.sunLobes[1], this.sunLobes[2], this.sunLobes[3]);
        // misc.xy: the sun's azimuth as a unit vector (x, z) for the sunrise glow, once per frame instead of per pixel; 0 with the sun at the zenith.
        double az = Math.hypot(this.sunDir[0], this.sunDir[2]);
        o = vec4(out, o, az > 1e-6 ? this.sunDir[0] / az : 0.0, az > 1e-6 ? this.sunDir[2] / az : 0.0, this.rainbow > 0.0 ? -this.rainbow : this.aurora,
            this.auroraSeconds % 4096.0);
        boolean ok = true;
        for (int i = 0; i < this.lut.length; i++) {
            out.putFloat(o + i * 4, this.lut[i]);
            ok &= Float.isFinite(this.lut[i]);
        }
        for (int i = 0; i < 16; i++) {
            ok &= Float.isFinite(inverseViewProjection[i]);
        }
        return ok && finite(this.sunDir) && finite(this.moonDir) && finite(this.skyColor) && finite(this.fogColor) && finite(this.sunriseColor)
            && finite(this.sunCoronaColor) && finite(this.zenith) && finite(this.sunLobes) && finite(this.gold) && finite(this.pink) && finite(this.belt)
            && Double.isFinite(this.sunCorona + this.moonCorona + this.glowAlpha + this.desaturation + this.horizonBand);
    }

    private static boolean finite(final double[] v) {
        for (double x : v) {
            if (!Double.isFinite(x)) {
                return false;
            }
        }
        return true;
    }

    private static int vec4(final ByteBuffer out, final int offset, final double x, final double y, final double z, final double w) {
        out.putFloat(offset, (float)x);
        out.putFloat(offset + 4, (float)y);
        out.putFloat(offset + 8, (float)z);
        out.putFloat(offset + 12, (float)w);
        return offset + 16;
    }

    // ---- P2b grading --------------------------------------------------------------------------------------------------------------------------------

    // Rows at ANCHORS (night, blue hour, sunset, golden hour, noon): white balance, vibrance, contrast, shade tint and strength, overall gain.
    // Dialed back toward BSL's clean, natural color grading (less oversaturated sunlight/shadows).
    private static final double[][] WB = {{0.86, 0.95, 1.15}, {0.90, 0.97, 1.12}, {1.09, 0.99, 0.86}, {1.06, 1.00, 0.90}, {1.01, 1.00, 0.99}};
    private static final double[][] VIBRANCE = {{0.84}, {0.98}, {1.05}, {1.07}, {1.05}};
    private static final double[][] CONTRAST = {{1.00}, {1.02}, {1.03}, {1.04}, {1.04}};
    private static final double[][] SHADE_TINT = {{0.90, 0.96, 1.12}, {0.90, 0.96, 1.12}, {0.90, 0.92, 1.14}, {0.88, 0.94, 1.12}, {0.90, 0.96, 1.10}};
    private static final double[][] SHADE_STRENGTH = {{0.16}, {0.26}, {0.35}, {0.36}, {0.32}};
    private static final double[][] GAIN = {{1.10}, {1.02}, {1.03}, {1.05}, {1.08}};
    private static final double[] WB_RAIN = {0.97, 1.00, 1.03};
    public static final double VIBRANCE_MAX = 1.25;
    public static final int GRADE_FLOATS = 12;

    /**
     * The grading block of the P2b resolve ({@link #GRADE_FLOATS} floats: white balance gains rgb (luminance normalized, times the night gain), vibrance, shade
     * tint rgb (luminance normalized), shade strength, contrast, 3 unused), by the time of day from the rows above. Rain pulls the white balance 70 % toward a
     * cool neutral, the vibrance to 0.85 (thunder 0.75), the contrast to 0.95 and halves the shade tint. Outside the overworld sky: neutral, vibrance 1.04.
     */
    public static void grading(final double sunElevationDegrees, final double rain, final double thunder, final boolean overworld, final float[] out) {
        double r = clamp(rain, 0.0, 1.0);
        double th = clamp(thunder, 0.0, 1.0);
        double[] g = {1.0, 1.0, 1.0};
        double[] tint = {1.0, 1.0, 1.0};
        double[] one = new double[1];
        double sat = 1.04;
        double contrast = 1.0;
        double shade = 0.0;
        double gain = 1.0;
        if (overworld) {
            double e = sunElevationDegrees;
            anchored(e, WB, g);
            anchored(e, SHADE_TINT, tint);
            anchored(e, VIBRANCE, one);
            sat = one[0];
            anchored(e, CONTRAST, one);
            contrast = one[0];
            anchored(e, SHADE_STRENGTH, one);
            shade = one[0];
            anchored(e, GAIN, one);
            gain = one[0];
            for (int i = 0; i < 3; i++) {
                g[i] = lerp(g[i], WB_RAIN[i], 0.7 * r);
            }
            sat = lerp(sat, 0.85 - 0.10 * th, r);
            contrast = lerp(contrast, 0.95, r);
            shade *= 1.0 - 0.5 * r;
        }
        double l = lumaOf(g);
        double lt = lumaOf(tint);
        for (int i = 0; i < 3; i++) {
            out[i] = (float)(g[i] / l * gain);
            out[4 + i] = (float)(tint[i] / lt);
        }
        out[3] = (float)Math.min(sat, VIBRANCE_MAX);
        out[7] = (float)shade;
        out[8] = (float)contrast;
        out[9] = out[10] = out[11] = 0.0F;
    }

    static double lumaOf(final double[] c) {
        return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2];
    }
}
