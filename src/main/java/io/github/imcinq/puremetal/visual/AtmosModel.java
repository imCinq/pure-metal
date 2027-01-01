package io.github.imcinq.puremetal.visual;

import java.nio.ByteBuffer;

/**
 * Shaders phase 9 (P2a, before the hand): aerial haze, light shafts, bloom and the dimension looks of one frame, written as the native parameter block
 * (PMAtmosParams in puremetal.m, {@link #PARAM_BYTES}). Pure: plain numbers in, plain numbers out, so an offline test can sweep a day and every dimension.
 *
 * <p>Haze: exponential height fog integrated along the view ray (density {@link #HAZE_DENSITY} per block at {@link #HAZE_BASE}, scale height
 * {@link #HAZE_HEIGHT}), toward vanilla's fog color (the phase 6 sky at the horizon is exactly that color) plus a forward scattering glow of the sun, tapered by
 * vanilla's own fog so the render distance edge is exactly vanilla's (no seam with the sky). Rain makes it denser and greyer, clear mornings add a thin ground
 * mist. Shafts: screen space radial shafts of the sky's visibility toward the tilted sun (cloud transmittance included), from 3 above the horizon, faded by
 * weather and when the sun leaves the screen (the native side computes the screen position from the view-projection). Bloom: a mip chain of the HDR world,
 * mixed in energy conserving (1 - s) x color + s x bloom, with emissive blocks and HDR highlights boosted in its source.
 */
public final class AtmosModel {
    public static final int PARAM_BYTES = 3 * 64 + 14 * 16;

    public static final int MODE_OVERWORLD = 0;
    public static final int MODE_NETHER = 1;
    public static final int MODE_END = 2;
    public static final int MODE_UNDERWATER = 3;

    public static final int FLAG_HAZE = 1;
    public static final int FLAG_SHAFTS = 2;
    public static final int FLAG_BLOOM = 4;
    public static final int FLAG_END_SKY = 8;

    public static final int DEBUG_NONE = 0;
    public static final int DEBUG_BLOOM = 1;
    public static final int DEBUG_SHAFTS = 2;

    /** Overworld haze density per block at {@link #HAZE_BASE} (clear weather): about 15 % at 100 blocks, 28 % at 200 near sea level. */
    public static final double HAZE_DENSITY = 1.0 / 420.0;
    public static final double HAZE_BASE = 64.0;
    public static final double HAZE_HEIGHT = 60.0;
    /** Rain multiplies the density by 1 + 3 rain (+ 1.5 thunder). */
    public static final double HAZE_RAIN = 3.0;
    public static final double HAZE_THUNDER = 1.5;
    /** Overworld haze strength levels: Current (the phase 9 look), Stronger (+50 % density), Strongest (+150 % density). */
    public static final int HAZE_CURRENT = 0;
    public static final int HAZE_STRONGER = 1;
    public static final int HAZE_STRONGEST = 2;
    /** The level used in play (chosen by the owner in game, 2026-12-12). */
    public static final int HAZE_LEVEL_DEFAULT = HAZE_STRONGEST;
    public static final String[] HAZE_LEVEL_NAMES = {"Current", "Stronger", "Strongest"};
    /** Per level: density multiplier and scale height (a lower scale height thins the haze with height: peaks poke out, valleys stay misty). */
    private static final double[] HAZE_LEVEL_DENSITY = {1.0, 1.5, 2.5};
    private static final double[] HAZE_LEVEL_HEIGHT = {HAZE_HEIGHT, 44.0, 40.0};
    /** Stronger levels: share of the clear daylight haze tinted toward {@link #HAZE_BLUE} (x the fog color's luminance). */
    private static final double[] HAZE_LEVEL_TINT = {0.0, 0.55, 0.65};
    private static final double[] HAZE_BLUE = {0.58, 0.80, 1.25};
    /** Haze density per block while Distant Horizons draws terrain, the same at every height: nearby chunks and LODs share it, so their border does not show. */
    public static final double LOD_HAZE_DENSITY = 1.0 / 1400.0;
    /** Ground mist on clear mornings: density per block at {@link #MIST_BASE}, scale height. */
    public static final double MIST_DENSITY = 0.018;
    public static final double MIST_BASE = 62.0;
    public static final double MIST_HEIGHT = 9.0;
    /** The haze's forward glow: sun color x strength x HG(g) (peak 1 toward the sun). */
    public static final double GLOW_STRENGTH = 0.45;
    public static final double GLOW_G = 0.72;
    /** Nether: uniform density, warm tint of the biome fog, lava glow below about y 31 + 24. */
    public static final double NETHER_DENSITY = 1.0 / 100.0;
    /** Phase 10: the warm tint of the biome fog color, lifted (the biome's own fog is a dark red: the haze is the same hue, brighter, so the distance glows). */
    private static final double[] NETHER_TINT = {1.25 * 1.35, 1.0 * 1.35, 0.80 * 1.35};
    private static final double[] LAVA_GLOW = {1.0, 0.34, 0.06};
    public static final double LAVA_GLOW_STRENGTH = 0.50;
    /** Phase 10: a denser layer over the lava sea (density per block at {@link #NETHER_MIST_BASE}, scale height): depth layering, ridges separate by their haze. */
    public static final double NETHER_MIST_DENSITY = 1.0 / 45.0;
    public static final double NETHER_MIST_BASE = 34.0;
    public static final double NETHER_MIST_HEIGHT = 22.0;
    /** Phase 10: the lava's glow on the fog toward the horizon (added color x this x exp(-8 max(view elevation sine + 0.2, 0))), on the sky and on fogged pixels. */
    public static final double NETHER_HORIZON_GLOW = 0.08;
    /** End: a light violet haze toward the horizon color of the End sky (see PM_ATMOS_FN). */
    public static final double END_DENSITY = 1.0 / 260.0;
    /** Underwater: extinction per block = UNDERWATER_SIGMA x -ln(fog color) + UNDERWATER_BASE (reds die first). */
    public static final double UNDERWATER_SIGMA = 0.0062;
    public static final double UNDERWATER_BASE = 0.0022;
    /** Underwater: the in-scatter is the fog color x (1 + this): biome-tinted blue haze. */
    public static final double UNDERWATER_SCATTER = 0.35;
    private static final double[] WATER_NIGHT = {0.24, 0.27, 0.33};
    private static final double[] WATER_LOW_SUN = {2.40, 0.94, 0.72};
    private static final double[] WATER_NOON = {1.0, 1.12, 1.03};
    /** Shafts: strength at a low sun and at noon, the reach toward the sun (fraction of the way) and the decay along it. */
    public static final double SHAFT_LOW = 1.25;
    public static final double SHAFT_NOON = 0.45;
    public static final double SHAFT_REACH = 0.92;
    public static final double SHAFT_DECAY = 1.6;
    /** Bloom: mix strength, emissive source boost, HDR source boost, upsample radius weight. */
    public static final double BLOOM_STRENGTH = 0.085;
    public static final double BLOOM_EMISSIVE = 10.0;
    public static final double BLOOM_HDR = 4.0;
    public static final double BLOOM_RADIUS = 0.62;

    // ---- inputs, set by the caller each frame ----
    public int mode;
    public int flags;
    public int debugView;
    public boolean high;
    /** Overworld haze level ({@link #HAZE_CURRENT}, {@link #HAZE_STRONGER}, {@link #HAZE_STRONGEST}). */
    public int hazeLevel = HAZE_LEVEL_DEFAULT;
    /** Taps of each of the three radial shaft blur passes: 8 (Medium and High), 12 (Ultra). */
    public int shaftTaps = 8;
    public final float[] inverseViewProjection = new float[16];
    public final float[] viewProjection = new float[16];
    public int width;
    public int height;
    /** |projection[5]| of the level projection (pixel angle). */
    public double projectionY = 1.0;
    public double camY;
    /** Camera x and z, and (under water only) the height of the water surface above the camera. */
    public double camX;
    public double camZ;
    public double surfaceAbove = 6.0;
    /** Sky light at the camera, 0..1 (smoothed by the caller): the haze weight of pixels without light data. */
    public double cameraSky = 1.0;
    public final double[] sunDir = {0.0, 1.0, 0.0};
    public double rain;
    public double thunder;
    public boolean underwaterRays;
    /** Horizontal displacement per vertical block uses sunDir.xz times this factor. Zero selects lake refraction. */
    public double sheetSunScale;
    /** Water Effects are off: the pass has to fit vanilla's own water surface to the color of the water. */
    public boolean plainWater;
    public double seconds;
    /** Vanilla fog of this frame: environmental start, end, render distance start, end; color rgb and alpha. */
    public final double[] fog = new double[4];
    public final double[] fogColor = {0.0, 0.0, 0.0, 1.0};

    // ---- outputs (compute) ----
    public final double[] sunColor = new double[3];
    public double sunElevation;
    /** 0..1: how much the Overworld haze is the one shared with Distant Horizons' terrain ({@link #LOD_HAZE_DENSITY}, no ground mist). */
    public double lodLink;
    /** Distant Horizons blended nearby chunks into its already hazed terrain from fadeStart to fadeEnd blocks, this many times this frame (0: not). */
    public double fadeStart;
    public double fadeEnd;
    public int fades;

    public static double smoothstep(final double a, final double b, final double x) {
        return SunModel.smoothstep(a, b, x);
    }

    /** Under water: 1 around sunrise and sunset, 0 at night and from the middle of the morning on. {@code sunY}: the sine of the sun's elevation. */
    public static double waterLowSun(final double sunY) {
        return smoothstep(-0.12, 0.06, sunY) * (1.0 - smoothstep(0.06, 0.45, sunY));
    }

    /** The water's color over the day per channel: deep blue at night, muted and warmer with a low sun, clearer and greener at noon. In sync with dayU in puremetal.m. */
    public static double waterTint(final int channel, final double sunY) {
        double night = WATER_NIGHT[channel];
        double t = night + (1.0 - night) * smoothstep(-0.12, 0.25, sunY);
        t *= 1.0 + (WATER_LOW_SUN[channel] - 1.0) * waterLowSun(sunY);
        return t * (1.0 + (WATER_NOON[channel] - 1.0) * smoothstep(0.40, 0.95, sunY));
    }

    private static double clamp(final double v, final double lo, final double hi) {
        return Math.max(lo, Math.min(hi, v));
    }

    /** The sun's direct color at the ground (no exposure, weather applied), 0 below -3 degrees. */
    public void compute() {
        sunElevation = SunModel.elevationOf(sunDir);
        double[] c = new double[3];
        SunModel.sunColor(sunElevation, c);
        double k = SunModel.sunIntensity(sunElevation) * SunModel.fade(sunElevation) * SunModel.weather(rain, thunder);
        for (int i = 0; i < 3; i++) {
            sunColor[i] = c[i] * k;
        }
    }

    /** Shaft strength this frame (before the native screen fade): low sun strong, noon weaker, 0 below the horizon and in heavy rain. */
    public double shaftStrength() {
        if ((flags & FLAG_SHAFTS) == 0 || mode != MODE_OVERWORLD) {
            return 0.0;
        }
        double e = sunElevation;
        double rise = smoothstep(0.5, 4.0, e);
        double s = SHAFT_NOON + (SHAFT_LOW - SHAFT_NOON) * (1.0 - smoothstep(12.0, 40.0, e));
        double weather = 1.0 - smoothstep(0.15, 0.85, rain);
        return s * rise * weather;
    }

    /** Morning ground mist factor (clear sunrise only: the sun rises in +x). */
    public double mist() {
        if (mode != MODE_OVERWORLD) {
            return 0.0;
        }
        double e = sunElevation;
        double morning = smoothstep(0.0, 0.25, sunDir[0]);
        return smoothstep(-8.0, 0.0, e) * (1.0 - smoothstep(8.0, 22.0, e)) * morning * (1.0 - rain);
    }

    /** The haze density shared with Distant Horizons' terrain, with the weather. */
    public double lodHazeDensity() {
        return LOD_HAZE_DENSITY * (1.0 + HAZE_RAIN * clamp(rain, 0.0, 1.0) + HAZE_THUNDER * clamp(thunder, 0.0, 1.0));
    }

    /** The Overworld haze color. Clear daylight: tinted toward a sky blue of the same luminance; rain, thunder and a low or set sun keep the fog color (grey, warm). */
    public void overworldHazeColor(final double[] out) {
        int level = Math.max(HAZE_CURRENT, Math.min(HAZE_STRONGEST, hazeLevel));
        double day = smoothstep(4.0, 20.0, sunElevation) * (1.0 - clamp(rain, 0.0, 1.0)) * (1.0 - clamp(thunder, 0.0, 1.0));
        double t = HAZE_LEVEL_TINT[level] * day;
        double r = clamp(fogColor[0], 0.0, 4.0), g = clamp(fogColor[1], 0.0, 4.0), b = clamp(fogColor[2], 0.0, 4.0);
        double lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
        out[0] = r + (lum * HAZE_BLUE[0] - r) * t;
        out[1] = g + (lum * HAZE_BLUE[1] - g) * t;
        out[2] = b + (lum * HAZE_BLUE[2] - b) * t;
    }

    /** The color the Overworld haze gains looking straight at the sun. */
    public void overworldGlow(final double[] out) {
        double g = GLOW_STRENGTH * (1.0 - 0.8 * clamp(rain, 0.0, 1.0));
        for (int i = 0; i < 3; i++) {
            out[i] = sunColor[i] * g;
        }
    }

    /** Writes PMAtmosParams. False (nothing usable written) when a value is not finite. */
    public boolean fill(final ByteBuffer out) {
        boolean ok = true;
        for (int i = 0; i < 16; i++) {
            out.putFloat(i * 4, inverseViewProjection[i]);
            out.putFloat(64 + i * 4, viewProjection[i]);
            out.putFloat(128 + i * 4, 0.0F); // the cloud view-projection: native
            ok &= Float.isFinite(inverseViewProjection[i]) && Float.isFinite(viewProjection[i]);
        }
        double rr = clamp(rain, 0.0, 1.0);
        double th = clamp(thunder, 0.0, 1.0);
        int o = 192;
        o = vec4(out, o, width, height, 1.0 / Math.max(width, 1), 1.0 / Math.max(height, 1));
        o = vec4(out, o, mode, flags, debugView, seconds % 4096.0);
        double pixelAngle = 2.0 / Math.max(1.0, height * Math.abs(projectionY));
        o = vec4(out, o, camY, HAZE_BASE, pixelAngle, clamp(cameraSky, 0.0, 1.0));
        // haze: density, 1 / scale height, mist density, 1 / mist scale height
        double[] fc = {clamp(fogColor[0], 0.0, 4.0), clamp(fogColor[1], 0.0, 4.0), clamp(fogColor[2], 0.0, 4.0)};
        double[] hazeColor = fc.clone();
        double density;
        double invHeight;
        double[] glow = new double[3];
        double glowG = GLOW_G;
        double[] dim = new double[4];
        double[] dim2 = new double[4];
        double mistDensity = 0.0;
        double mistInvHeight = 1.0 / MIST_HEIGHT;
        switch (mode) {
            case MODE_NETHER -> {
                density = NETHER_DENSITY;
                invHeight = 0.0;
                for (int i = 0; i < 3; i++) {
                    hazeColor[i] = fc[i] * NETHER_TINT[i];
                    dim[i] = LAVA_GLOW[i];
                }
                dim[3] = LAVA_GLOW_STRENGTH;
                mistDensity = NETHER_MIST_DENSITY;
                mistInvHeight = 1.0 / NETHER_MIST_HEIGHT;
                dim2[0] = NETHER_MIST_BASE;
                dim2[1] = NETHER_HORIZON_GLOW;
            }
            case MODE_END -> {
                density = END_DENSITY;
                invHeight = 0.0;
                // star strength, nebula strength, vanilla sky share
                dim[0] = 1.0;
                dim[1] = 1.0;
                dim[2] = 0.30;
            }
            case MODE_UNDERWATER -> {
                density = 0.0;
                invHeight = 0.0;
                // Keep the distant haze in sync with the underwater surface in puremetal.m.
                double fb = clamp(fc[2], 0.04, 1.0);
                hazeColor[0] = fc[0];
                hazeColor[1] = 0.15 * fc[1] + 0.85 * Math.max(fc[1], fb * 0.52);
                hazeColor[2] = 0.15 * fc[2] + 0.85 * fb * 0.80;
                for (int i = 0; i < 3; i++) {
                    dim[i] = UNDERWATER_SIGMA * -Math.log(clamp(hazeColor[i], 0.04, 1.0)) + UNDERWATER_BASE;
                }
                dim[3] = UNDERWATER_SCATTER;
                // The water follows the time of day (the same curves in the surface shader); vanilla's water fog keeps its daylight color all night.
                for (int i = 0; i < 3; i++) {
                    hazeColor[i] *= waterTint(i, sunDir[1]);
                    glow[i] = fc[i]; // vanilla's own fog color, which the pass exchanges for hazeColor
                }
                dim2[0] = surfaceAbove;
                dim2[1] = plainWater ? 1.0 : 0.0;
                // Underwater scattering uses the haze composite, independent of the air shaft mask.
                if (underwaterRays) {
                    dim2[3] = smoothstep(0.0, 0.30, sunDir[1]) * (1.0 - smoothstep(0.05, 0.85, rr));
                }
            }
            default -> {
                density = HAZE_DENSITY * (1.0 + HAZE_RAIN * rr + HAZE_THUNDER * th);
                invHeight = 1.0 / HAZE_HEIGHT;
                overworldGlow(glow);
                dim2[0] = MIST_BASE;
                if (fades > 0 && fadeEnd > fadeStart) {
                    dim2[1] = fadeStart;
                    dim2[3] = (fades > 1 ? -1.0 : 1.0) / (fadeEnd - fadeStart); // negative: blended twice
                }
                int level = Math.max(HAZE_CURRENT, Math.min(HAZE_STRONGEST, hazeLevel));
                if (level != HAZE_CURRENT) {
                    density *= HAZE_LEVEL_DENSITY[level];
                    invHeight = 1.0 / HAZE_LEVEL_HEIGHT[level];
                }
                overworldHazeColor(hazeColor);
                double link = clamp(lodLink, 0.0, 1.0);
                density += (lodHazeDensity() - density) * link;
                invHeight *= 1.0 - link;
            }
        }
        double mist = mist() * (1.0 - clamp(lodLink, 0.0, 1.0));
        if (mode == MODE_UNDERWATER) {
            // Camera x and z, wrapped to the period of the light pattern.
            o = vec4(out, o, camX - Math.floor(camX / 256.0) * 256.0, camZ - Math.floor(camZ / 256.0) * 256.0, waterLowSun(sunDir[1]), sheetSunScale);
        } else {
            o = vec4(out, o, density, invHeight, mode == MODE_NETHER ? mistDensity : MIST_DENSITY * mist, mistInvHeight);
        }
        o = vec4(out, o, hazeColor[0], hazeColor[1], hazeColor[2], clamp(fogColor[3], 0.0, 1.0));
        o = vec4(out, o, glow[0], glow[1], glow[2], glowG);
        o = vec4(out, o, sunDir[0], sunDir[1], sunDir[2], shaftStrength());
        o = vec4(out, o, sunColor[0], sunColor[1], sunColor[2], SHAFT_DECAY);
        o = vec4(out, o, fog[0], Math.max(fog[1], fog[0] + 1.0e-3), fog[2], Math.max(fog[3], fog[2] + 1.0e-3));
        o = vec4(out, o, BLOOM_STRENGTH, BLOOM_EMISSIVE, BLOOM_HDR, BLOOM_RADIUS);
        o = vec4(out, o, dim[0], dim[1], dim[2], dim[3]);
        o = vec4(out, o, dim2[0], dim2[1], shaftTaps, dim2[3]);
        o = vec4(out, o, 0.0, 0.0, SHAFT_REACH, 0.0); // sun screen position and fade: native
        o = vec4(out, o, camX - Math.floor(camX), camY - Math.floor(camY), camZ - Math.floor(camZ), 0.0);
        for (int i = 192; i < PARAM_BYTES; i += 4) {
            ok &= Float.isFinite(out.getFloat(i));
        }
        return ok && o == PARAM_BYTES;
    }

    private static int vec4(final ByteBuffer out, final int offset, final double x, final double y, final double z, final double w) {
        out.putFloat(offset, (float)x);
        out.putFloat(offset + 4, (float)y);
        out.putFloat(offset + 8, (float)z);
        out.putFloat(offset + 12, (float)w);
        return offset + 16;
    }
}
