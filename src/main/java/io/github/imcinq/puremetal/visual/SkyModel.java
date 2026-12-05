package io.github.imcinq.puremetal.visual;

import java.nio.ByteBuffer;

/**
 * Shaders phase 6: the analytic sky of P1 and the grading of P2b, as plain numbers (no Minecraft types, so an offline test can sweep a day). The caller
 * ({@link ShaderPasses}) sets the inputs from the frame (vanilla's sky color, fog color, sunrise color, the sun and moon directions the sky sprites are drawn
 * at, weather) and calls {@link #compute}; {@link #fill} writes the native parameter block (PMSkyParams in puremetal.m, {@link #PARAM_BYTES}).
 *
 * <p>The sky is vanilla's sky, shaped by physics: vanilla's sky color (biome tint, time of day, rain, thunder) times a profile over the view elevation from a
 * Rayleigh and Mie single scattering integral (Earth atmosphere, ozone, planet shadow; the table is computed here once per frame, 64 bins), blended to vanilla's
 * fog color toward the horizon the way vanilla's sky disc fog does (so the far terrain, fogged to the same color, meets the sky without a seam), plus a sun and
 * moon corona and vanilla's sunrise color as a glow on the sun side. Only the shape comes from the physics (the profile is normalized at the zenith and
 * softened by a square root); the colors stay Minecraft's.
 */
public final class SkyModel {
    /** Bytes of PMSkyParams: the inverse view-projection, nine vec4 and the table (64 bins, two vec4 each). */
    public static final int LUT_BINS = 64;
    public static final int PARAM_BYTES = 64 + 9 * 16 + LUT_BINS * 2 * 16;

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
    private static final double HUE_GAMMA = 0.3;
    private static final double LUMA_GAMMA = 0.06;
    private static final double MIE_LUMA_GAMMA = 0.3;
    private static final double PROFILE_MIN = 0.3;
    private static final double PROFILE_MAX = 3.0;
    /** Corona strength at a high sun and of the moon (times the phase brightness). */
    public static final double SUN_CORONA = 0.35;
    public static final double MOON_CORONA = 0.10;
    private static final double[] MOON_CORONA_COLOR = {0.72, 0.82, 1.00};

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

    // ---- outputs ----
    /** Per bin: the sky profile rgb and the Mie (corona) profile rgb. */
    public final float[] lut = new float[LUT_BINS * 8];
    public final double[] sunCoronaColor = new double[3];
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
            // Separate brightness and hue: the hue of the scattering follows with a square root, the brightness only gently (vanilla's own gradient, through
            // its fog color, already brightens toward the horizon).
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
    }

    private static double ratio(final double a, final double b) {
        return b > 1e-30 ? a / b : 1.0;
    }

    static double clamp(final double v, final double lo, final double hi) {
        return Math.max(lo, Math.min(hi, v));
    }

    /** Transmittance of sunlight to the observer for a body at {@code elevationDegrees} (below the horizon: the horizon's), normalized to a maximum of 1. */
    static void sunColor(final double elevationDegrees, final double[] out) {
        double e = Math.max(elevationDegrees, 0.5);
        double[] od = new double[3];
        sunDepth(OBSERVER, Math.sin(Math.toRadians(e)), od);
        double m = 0.0;
        for (int i = 0; i < 3; i++) {
            out[i] = Math.exp(-od[i]);
            m = Math.max(m, out[i]);
        }
        for (int i = 0; i < 3; i++) {
            out[i] = m > 1e-12 ? out[i] / m : 1.0;
        }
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
        double weather = (1.0 - 0.85 * rainL) * (1.0 - 0.5 * thunderL);
        sunColor(sunEl, this.sunCoronaColor);
        this.sunCorona = SUN_CORONA * SunModel.smoothstep(-6.0, 4.0, sunEl) * weather;
        double night = 1.0 - SunModel.smoothstep(-8.0, 0.0, sunEl);
        this.moonCorona = MOON_CORONA * SunModel.moonPhaseBrightness(this.moonPhase) * SunModel.smoothstep(-4.0, 6.0, moonEl) * night * weather;
        double end = this.skyEnd > 1.0 ? this.skyEnd : 192.0;
        this.horizonBand = clamp(16.0 / end, 0.015, 0.15);
        this.glowAlpha = clamp(this.sunriseColor[3], 0.0, 1.0) * (1.0 - 0.7 * rainL);
        this.desaturation = clamp(0.35 * rainL + 0.2 * thunderL, 0.0, 0.6);
        this.brightness = 1.0 - 0.15 * thunderL;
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
        o = vec4(out, o, this.skyColor[0], this.skyColor[1], this.skyColor[2], this.horizonBand);
        o = vec4(out, o, this.fogColor[0], this.fogColor[1], this.fogColor[2], this.glowAlpha);
        o = vec4(out, o, this.sunriseColor[0], this.sunriseColor[1], this.sunriseColor[2], this.desaturation);
        o = vec4(out, o, this.sunCoronaColor[0], this.sunCoronaColor[1], this.sunCoronaColor[2], this.brightness);
        o = vec4(out, o, MOON_CORONA_COLOR[0], MOON_CORONA_COLOR[1], MOON_CORONA_COLOR[2], 0.0);
        // misc.xy: the sun's azimuth as a unit vector (x, z) for the sunrise glow, once per frame instead of per pixel; 0 with the sun at the zenith.
        double az = Math.hypot(this.sunDir[0], this.sunDir[2]);
        o = vec4(out, o, az > 1e-6 ? this.sunDir[0] / az : 0.0, az > 1e-6 ? this.sunDir[2] / az : 0.0, 0.0, 0.0);
        boolean ok = true;
        for (int i = 0; i < this.lut.length; i++) {
            out.putFloat(o + i * 4, this.lut[i]);
            ok &= Float.isFinite(this.lut[i]);
        }
        for (int i = 0; i < 16; i++) {
            ok &= Float.isFinite(inverseViewProjection[i]);
        }
        return ok && finite(this.sunDir) && finite(this.moonDir) && finite(this.skyColor) && finite(this.fogColor) && finite(this.sunriseColor)
            && finite(this.sunCoronaColor) && Double.isFinite(this.sunCorona + this.moonCorona + this.glowAlpha + this.desaturation + this.horizonBand);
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

    private static final double[] WB_WARM = {1.07, 1.00, 0.88};
    private static final double[] WB_COOL = {0.90, 0.97, 1.12};
    private static final double[] SHADE_TINT = {0.86, 0.97, 1.22};
    public static final double SAT_DAY = 1.08;
    public static final double SAT_NIGHT = 0.88;
    public static final double SAT_RAIN = 0.92;
    public static final double SHADE_STRENGTH = 0.55;

    /**
     * The grading block of the P2b resolve (8 floats: white balance gains rgb, saturation, shade tint rgb, shade strength): white balance by the time of day
     * (warm at sunrise and sunset, neutral at noon, cool at night; the gains keep the luminance), gentle saturation, and the cool blue of the shade by day. Rain
     * pulls everything toward neutral. Outside the overworld sky only the saturation stays (dimension looks come later).
     */
    public static void grading(final double sunElevationDegrees, final double rain, final boolean overworld, final float[] out) {
        double r = clamp(rain, 0.0, 1.0);
        double[] g = {1.0, 1.0, 1.0};
        double sat = 1.04;
        double shade = 0.0;
        if (overworld) {
            double e = sunElevationDegrees;
            double warm = SunModel.smoothstep(-6.0, 2.0, e) * (1.0 - SunModel.smoothstep(6.0, 30.0, e));
            double night = 1.0 - SunModel.smoothstep(-12.0, -3.0, e);
            for (int i = 0; i < 3; i++) {
                double v = 1.0 + (WB_WARM[i] - 1.0) * warm;
                v += (WB_COOL[i] - v) * night;
                g[i] = v + (1.0 - v) * 0.6 * r;
            }
            sat = SAT_DAY + (SAT_NIGHT - SAT_DAY) * night;
            sat += (SAT_RAIN - sat) * r;
            shade = SHADE_STRENGTH * SunModel.smoothstep(-2.0, 10.0, e) * (1.0 - 0.6 * r);
        }
        double l = lumaOf(g);
        double[] tint = SHADE_TINT.clone();
        double lt = lumaOf(tint);
        for (int i = 0; i < 3; i++) {
            out[i] = (float)(g[i] / l);
            out[4 + i] = (float)(tint[i] / lt);
        }
        out[3] = (float)sat;
        out[7] = (float)shade;
    }

    static double lumaOf(final double[] c) {
        return 0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2];
    }
}
