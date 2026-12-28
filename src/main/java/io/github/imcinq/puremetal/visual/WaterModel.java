package io.github.imcinq.puremetal.visual;

import java.nio.ByteBuffer;

/**
 * The water of Shaders phase 8 (Medium and High): camera, light, waves, absorption and the water sprite rectangles of one frame, written as the native
 * parameter block (PMWaterParams in puremetal.m, {@link #PARAM_BYTES}). Pure: plain numbers in, plain numbers out, so an offline test can sweep a day.
 *
 * <p>Waves: six layers of one baked slope tile (puremetal.m, water_tile_upload), each mapped by an integer matrix so a camera wrap of {@link #WRAP} blocks moves
 * every layer by whole tiles; each layer drifts by its own velocity on a real-time clock, and its offset is kept as the fractional part (the tile repeats at 1), so
 * the time wraps seamlessly and never loses precision. Still water is calmer than flowing water, rain makes both rougher. Flowing water does not follow its flow
 * direction (the mark carries no direction): it only gets stronger ripples.
 */
public final class WaterModel {
    public static final int PARAM_BYTES = 120 * 4;
    /** The camera position is sent modulo this many blocks (the wave layers' integer matrices make it seamless). */
    public static final double WRAP = 1024.0;
    /** RMS slope scale of still and flowing water, the ripple layers, and the extra roughness at full rain. */
    public static final double STILL_AMPLITUDE = 0.13;
    public static final double FLOW_AMPLITUDE = 0.52;
    public static final double RIPPLE_AMPLITUDE = 0.20;
    public static final double RAIN_BOOST = 0.40;
    /** Layer drift speeds (tile units per second) and directions; the long swell moves slowest. */
    private static final double[] SPEED = {0.010, 0.022, 0.040, 0.075, 0.16, 0.30};
    private static final double[] ANGLE = {0.3, 2.1, 4.0, 5.6, 1.2, 3.3};
    /** Absorption per block per unit of -ln(tint), the turbidity floor per block, the scatter albedo and the refraction offset (blocks per unit slope). */
    public static final double ABSORPTION = 0.11;
    public static final double TURBIDITY = 0.012;
    public static final double SCATTER = 0.48;
    public static final double REFRACTION = 0.18;
    /** Glint strengths: the sun, and the moon at full moon (0 at new moon). */
    public static final double SUN_GLINT = 1.20;
    public static final double MOON_GLINT = 0.35;
    private static final double[] MOON_COLOR = {0.55, 0.68, 1.00};
    /** Sky light on the water body (times the hemisphere map's zenith), and the direct sun on it. */
    private static final double[] BODY_SKY = {0.30, 0.42, 0.54};
    public static final double BODY_SUN = 0.12;
    private static final double[] BLOCK_LIGHT = {1.00, 0.70, 0.42};
    public static final double BLOCK_LIGHT_LEVEL = 0.45;
    /** The water texture's average brightness (about 0.85) times vanilla's water alpha (about 0.7): the night floor is this times vanilla's sky light, per tint channel. */
    public static final double FLOOR = 0.66;
    /** The share of the seabed vanilla's water lets through at any depth (1 - the texture's alpha): part of the floor. */
    public static final double FLOOR_SEABED = 0.27;
    /** SSR ray length in blocks (High). */
    public static final double SSR_DISTANCE = 96.0;
    /**
     * Reactive weight cap: the water's own MetalFX reactive value never exceeds this (more would drop temporal accumulation and shimmer). Always written; the
     * native P1.5 zeroes it unless the reactive mask was cleared before it this frame (classic path, known only at P1.5).
     */
    public static final double REACTIVE_CAP = 0.6;

    // ---- inputs, set by the caller each frame ----
    /** The effective (jittered) view-projection, column-major, camera relative (the camera rule: ShaderPasses.effectiveViewProjection). */
    public final float[] viewProjection = new float[16];
    public final float[] inverseViewProjection = new float[16];
    /** |m11| of the projection (1 / tan(half the vertical field of view)). */
    public double projectionY = 1.0;
    public int width;
    public int height;
    public double camX;
    public double camY;
    public double camZ;
    /** Directions to the sun and the moon as the sky draws them (SkyModel), moon phase index (0 full .. 4 new). */
    public final double[] sunDir = {0.0, 1.0, 0.0};
    public final double[] moonDir = {0.0, -1.0, 0.0};
    public int moonPhase;
    public double rain;
    public double thunder;
    /** Vanilla's lightmap color at full sky light and no block light (0..1), the floor the water never goes under. */
    public final double[] vanillaSky = {1.0, 1.0, 1.0};
    /** Seconds on a real-time clock (any origin). */
    public double seconds;
    /** Phase 9: the camera is under water (the slim pass: marking and the underside's Snell's window, no snapshot, no SSR). */
    public boolean under;
    /** Under water: the surface takes the time of day, as the haze gives it to the water around (off without the haze). */
    public boolean followDay = true;
    /** Under water: the camera is in flowing water (a waterfall, a stream), its sides are always see-through. */
    public boolean flowing;
    /** A taller column of water joins the local surface. */
    public boolean lakeWall;
    public boolean insideSheet;
    /** Signed offsets to exposed faces within reach of the near plane. Zero means no exit. */
    public double exitX, exitY, exitZ;
    public int exitSky;
    /** Under water: the height of the surface over the camera, above 0. */
    public double surfaceAbove = 1.0;
    public boolean high;
    /** With {@link #high}: the screen space reflections march in 2 x 2 pixel cells (High); false is the full resolution march (Ultra). */
    public boolean ssrHalf;
    /** Bench only: the SSR cost probe (0 normal 48 steps, 1 64 blocks, 3 3 bisection steps, 4 no march, 5 64 steps, 6 the old 96 steps). */
    public static volatile int ssrProbe = Integer.getInteger("puremetal.waterSsrProbe", 0);
    /** 0 off, 1 the mark view (-Dpuremetal.shadersDebug=water), 2 normals, 3 reflection (F3+K). */
    public int debugView;
    /** Vanilla's fog: environmental start and end, render distance start and end, color (rgb, a). */
    public final float[] fog = new float[4];
    public final float[] fogColor = {0.0F, 0.0F, 0.0F, 0.0F};
    /** Atlas rectangles (u0, v0, u1, v1) of the still, flowing and overlay water sprites. */
    public final float[] still = new float[4];
    public final float[] flow = new float[4];
    public final float[] over = new float[4];

    // ---- outputs of compute() ----
    public final double[] offsets = new double[12];
    public double sunGlint;
    public double moonGlint;
    /** The weight of the vanilla floor: 1 at night and in full rain, 0 on a clear day (then the deep water is meant to be darker than vanilla's). */
    public double night;
    public final double[] sunColor = new double[3];
    private final double[] depthScratch = new double[3];
    private final double[] zenithScratch = new double[3];

    /** Computes this frame's values from the inputs (once per frame, before {@link #fill}). */
    public void compute() {
        for (int i = 0; i < 6; i++) {
            double s = SPEED[i] * seconds;
            offsets[2 * i] = frac(s * Math.cos(ANGLE[i]));
            offsets[2 * i + 1] = frac(s * Math.sin(ANGLE[i]));
        }
        double r = clamp(rain, 0.0, 1.0);
        double se = SunModel.elevationOf(sunDir);
        double me = SunModel.elevationOf(moonDir);
        // The sun's color at the ground (the sky model's transmittance relative to the zenith): orange at sunset, 0 below the horizon.
        double cz = Math.sin(Math.toRadians(se));
        SkyModel.sunDepth(0.0, cz, depthScratch);
        SkyModel.sunDepth(0.0, 1.0, zenithScratch);
        double sunFade = SunModel.fade(se);
        night = Math.max(1.0 - sunFade, r);
        for (int i = 0; i < 3; i++) {
            double d = depthScratch[i] - zenithScratch[i];
            sunColor[i] = Double.isFinite(d) ? Math.exp(-d) * sunFade : 0.0;
        }
        // Rain is overcast: no glint (the cloud shadow takes it away where clouds are; the rain dims what is left).
        sunGlint = se > SunModel.FADE_LOW ? SUN_GLINT * sunFade * (1.0 - r) : 0.0;
        double phase = (moonPhase & 7) / 8.0 * Math.PI * 2.0;
        moonGlint = me > SunModel.FADE_LOW ? MOON_GLINT * (1.0 + Math.cos(phase)) * 0.5 * SunModel.fade(me) * (1.0 - r) * (1.0 - sunFade) : 0.0;
        if (moonGlint < 1.0e-4) {
            moonGlint = 0.0; // the new moon gives exactly none
        }
    }

    /** Writes the block (little endian, {@link #PARAM_BYTES}); false (nothing usable) when a value is not finite. */
    public boolean fill(final ByteBuffer out) {
        int o = 0;
        for (int i = 0; i < 16; i++) {
            out.putFloat(o + i * 4, inverseViewProjection[i]);
            out.putFloat(o + 64 + i * 4, viewProjection[i]);
        }
        o = 128;
        double w = Math.max(width, 1);
        double h = Math.max(height, 1);
        vec4(out, o, w, h, 1.0 / w, 1.0 / h);
        vec4(out, o + 16, wrap(camX), camY, wrap(camZ), 2.0 / (h * Math.max(Math.abs(projectionY), 1.0e-6)));
        vec4(out, o + 32, sunDir[0], sunDir[1], sunDir[2], sunGlint);
        vec4(out, o + 48, sunColor[0], sunColor[1], sunColor[2], 0.0); // w: the cloud shadow map, set natively
        vec4(out, o + 64, moonDir[0], moonDir[1], moonDir[2], under ? followDay ? surfaceAbove : -surfaceAbove : moonGlint);
        vec4(out, o + 80, MOON_COLOR[0], MOON_COLOR[1], MOON_COLOR[2], clamp(rain, 0.0, 1.0));
        vec4(out, o + 96, BODY_SKY[0], BODY_SKY[1], BODY_SKY[2], under && lakeWall ? (insideSheet ? -2.0 : -1.0) : BODY_SUN);
        // Block light and the SSR probe are unused by the underwater pipeline.
        boolean clipped = under && (exitX != 0 || exitY != 0 || exitZ != 0);
        if (clipped) vec4(out, o + 112, exitX, exitY, exitZ, flowing ? 1.25 : 1.0);
        else vec4(out, o + 112, BLOCK_LIGHT[0] * BLOCK_LIGHT_LEVEL, BLOCK_LIGHT[1] * BLOCK_LIGHT_LEVEL, BLOCK_LIGHT[2] * BLOCK_LIGHT_LEVEL, under ? flowing ? 1.25 : 1.0 : 0.0);
        vec4(out, o + 128, STILL_AMPLITUDE, FLOW_AMPLITUDE, RIPPLE_AMPLITUDE, RAIN_BOOST);
        for (int i = 0; i < 3; i++) {
            vec4(out, o + 144 + i * 16, offsets[4 * i], offsets[4 * i + 1], offsets[4 * i + 2], offsets[4 * i + 3]);
        }
        // Under water the floor is the whole look of the water faces the OIT stages discarded (sides, the top seen from above): never faded out by day.
        double floor = under ? 1.0 : night;
        vec4(out, o + 192, vanillaSky[0] * FLOOR * floor, vanillaSky[1] * FLOOR * floor, vanillaSky[2] * FLOOR * floor, FLOOR_SEABED * floor);
        vec4(out, o + 208, ABSORPTION, TURBIDITY, SCATTER, REFRACTION);
        vec4(out, o + 224, debugView, REACTIVE_CAP, clipped ? -1 - exitSky : ssrProbe, high ? (ssrHalf ? -SSR_DISTANCE : SSR_DISTANCE) : 0.0); // the sign: negative marches in 2 x 2 pixel cells
        vec4(out, o + 240, fog[0], fog[1], fog[2], fog[3]);
        vec4(out, o + 256, fogColor[0], fogColor[1], fogColor[2], fogColor[3]);
        vec4(out, o + 272, still[0], still[1], still[2], still[3]);
        vec4(out, o + 288, flow[0], flow[1], flow[2], flow[3]);
        vec4(out, o + 304, over[0], over[1], over[2], over[3]);
        vec4(out, o + 320, 0.0, 0.0, 0.0, 0.0); // cloud shadow lookup: set natively
        vec4(out, o + 336, 0.0, 0.0, 0.0, 0.0);
        for (int i = 0; i < PARAM_BYTES; i += 4) {
            if (!Float.isFinite(out.getFloat(i))) {
                return false;
            }
        }
        return o + 352 == PARAM_BYTES;
    }

    static double wrap(final double v) {
        double m = v % WRAP;
        return m < 0.0 ? m + WRAP : m;
    }

    private static double frac(final double v) {
        return v - Math.floor(v);
    }

    private static double clamp(final double v, final double lo, final double hi) {
        return Math.max(lo, Math.min(hi, v));
    }

    private static void vec4(final ByteBuffer out, final int offset, final double x, final double y, final double z, final double w) {
        out.putFloat(offset, (float)x);
        out.putFloat(offset + 4, (float)y);
        out.putFloat(offset + 8, (float)z);
        out.putFloat(offset + 12, (float)w);
    }
}
