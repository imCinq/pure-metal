package io.github.imcinq.puremetal.visual;

import java.nio.ByteBuffer;

/**
 * The volumetric clouds of Shaders phase 7 (Medium and High): shape, light, wind, history reset and the cloud shadow map of one frame, written as the native
 * parameter block (PMCloudParams in puremetal.m, {@link #PARAM_BYTES}). Pure: plain numbers in, plain numbers out, so an offline test can sweep a day.
 *
 * <p>Geometry: a slab from the dimension's cloud height up {@link #THICKNESS} blocks, curved over a camera-centered planet of radius {@link #PLANET_RADIUS} so it
 * reaches the horizon. Density: a tileable shape volume and a weather map (both equalized, so the cloud coverage at a point equals the local weather value), eroded
 * by a detail volume. All textures tile within {@link #PERIOD} blocks, so the camera position and the wind offset are sent modulo it (no precision loss far out).
 * The wind integrates a real-time clock (never the frame count). Light: the tilted sun (the direction the shadows use, not clamped) or the moon, with the sun's
 * color through the air above the clouds ({@link SkyModel#sunDepth}), so the clouds keep their light past sunset; ambient comes from the phase 6 sky function in the
 * shader.
 */
public final class CloudModel {
    public static final int PARAM_BYTES = 192 + 15 * 16;
    public static final double PLANET_RADIUS = 40000.0;
    public static final double THICKNESS = 256.0;
    /** Every noise texture tiles within this many blocks (shape 512, detail 128, weather 8192). */
    public static final double PERIOD = 8192.0;
    public static final double SHAPE_BLOCKS = 512.0;
    public static final double SHAPE_BLOCKS_VERTICAL = 256.0;
    public static final double DETAIL_BLOCKS = 64.0;
    public static final double WEATHER_BLOCKS = 8192.0;
    /** Longest march step in blocks (longer steps band at the horizon). */
    public static final double STEP_MAX = 48.0;
    public static final double MAX_DISTANCE = 9000.0;
    /** Distance haze: far clouds fade into the sky behind them, 1 - exp(-(d / D)^2). */
    public static final double HAZE_DISTANCE = 5000.0;
    public static final double COVERAGE_CLEAR = 0.27;
    public static final double COVERAGE_RAIN = 0.94;
    public static final double COVERAGE_THUNDER = 1.0;
    public static final double WEATHER_SPREAD = 0.75;
    /** Extinction per block at density 1, clear and in rain. */
    public static final double SIGMA_CLEAR = 0.048;
    public static final double SIGMA_RAIN = 0.12;
    public static final double DETAIL_STRENGTH = 0.72;
    public static final double WIND_SPEED = 4.0;
    public static final double WIND_SPEED_RAIN = 7.0;
    private static final double WIND_X = 0.94;
    private static final double WIND_Z = 0.342;
    /** The sun's light on the clouds is its color through the air above this altitude (meters of the sky model). */
    public static final double CLOUD_ALTITUDE = 2500.0;
    public static final double SUN_INTENSITY = 0.88;
    public static final double MOON_INTENSITY = 0.08;
    private static final double[] MOON_COLOR = {0.55, 0.68, 1.00};
    public static final int SHADOW_SIZE = 256;
    public static final double SHADOW_EXTENT = 1024.0;
    public static final double SHADOW_STRENGTH = 0.58;
    /** History weight of the new frame. */
    public static final double TEMPORAL_ALPHA = 0.18;
    private static final double GOLDEN = 0.6180339887498949;
    /** Trace resolution floor (pixels) and divisors. */
    public static final int FLOOR_W = 480;
    public static final int FLOOR_H = 270;

    // ---- inputs, set by the caller each frame ----
    /** The march and light parameters of the top tier (Ultra: 64 steps, 6 light steps, 400 blocks, 16 shadow samples). */
    public boolean high;
    /** The trace at half resolution (High and Ultra); Medium traces at quarter resolution. */
    public boolean halfRes;
    public double camX;
    public double camY;
    public double camZ;
    /** Unit directions to the sun and the moon with the sky's tilt (not clamped). */
    public final double[] sunDir = new double[3];
    public final double[] moonDir = new double[3];
    public int moonPhase;
    public double rain;
    public double thunder;
    public double cloudHeight = 192.33;
    /** Vanilla's render distance fog end (blocks). */
    public double fogEnd = 192.0;
    /** The unjittered effective camera-relative view-projection of the level draw and its inverse (column-major). */
    public final float[] viewProjection = new float[16];
    public final float[] inverseViewProjection = new float[16];
    public int fullWidth;
    public int fullHeight;
    /** Shaders.generation(): a preset change resets the history. */
    public long generation;
    /** Seconds on a real-time clock. */
    public double seconds;
    /** Cloud shadows wanted (the relight runs) and the light the relight uses (SunModel: the tilted, clamped direction, its true elevation). */
    public boolean shadows;
    public final double[] shadowDir = new double[3];
    public double shadowElevation;
    /** 0 none, 1 the clouds alone over grey, 2 the transmittance. */
    public int debugMode;

    // ---- derived ----
    public int traceWidth;
    public int traceHeight;
    public final double[] lightDir = new double[3];
    public final double[] lightColor = new double[3];
    public boolean moonLight;
    public double coverage;
    public double sigma;
    public double ambientScale;
    public double shadowStrength;
    public double shadowOriginX;
    public double shadowOriginZ;
    public boolean reset;
    public double windX;
    public double windZ;
    public double windDeltaX;
    public double windDeltaZ;

    private boolean havePrev;
    private double prevSeconds;
    private double prevCamX;
    private double prevCamY;
    private double prevCamZ;
    /** The sun direction of the last frame: a time jump to the same elevation on the other side of the sky must reset too. */
    private final double[] prevSunDir = new double[3];
    private double prevRain;
    private double prevThunder;
    private double prevCloudHeight;
    private long prevGeneration;
    private boolean prevHigh;
    private boolean prevHalf;
    private int prevTraceW;
    private int prevTraceH;
    private int prevFullW;
    private int prevFullH;
    private final float[] prevViewProjection = new float[16];
    private final float[] nextPrevViewProjection = new float[16];
    private long frames;
    private final double[] depthScratch = new double[3];
    private final double[] zenithScratch = new double[3];
    private final double[] sunScratch = new double[3];

    /** Forgets the history (the next frame resets it): clouds were off for a while, the level changed. */
    public void invalidate() {
        havePrev = false;
    }

    /** Trace size for a full size and preset: half (High) or quarter (Medium) resolution, at least 480 x 270 (never more than the full size). */
    public static int traceSize(final int full, final boolean high, final int floor) {
        int div = high ? 2 : 4;
        return Math.max((full + div - 1) / div, Math.min(full, floor));
    }

    /** The sun's color on the clouds by its elevation (degrees): the transmittance from {@link #CLOUD_ALTITUDE} relative to the zenith's; 0 behind the planet. */
    public void sunColor(final double elevationDegrees, final double[] out) {
        double cz = Math.sin(Math.toRadians(elevationDegrees));
        SkyModel.sunDepth(CLOUD_ALTITUDE, cz, depthScratch);
        SkyModel.sunDepth(CLOUD_ALTITUDE, 1.0, zenithScratch);
        // The planet's edge as seen from the cloud altitude (about -1.6 degrees): the last of the light fades out over the 1.5 degrees above it, so the color
        // reaches 0 continuously where the sun sets for the clouds.
        double edge = -Math.toDegrees(Math.acos(6360e3 / (6360e3 + CLOUD_ALTITUDE)));
        double fade = SunModel.smoothstep(edge, edge + 1.5, elevationDegrees);
        for (int i = 0; i < 3; i++) {
            double d = depthScratch[i] - zenithScratch[i];
            out[i] = Double.isFinite(d) ? Math.exp(-d) * fade : 0.0;
        }
    }

    /** Computes this frame's values from the inputs (once per frame, before {@link #fill}). */
    public void compute() {
        traceWidth = traceSize(fullWidth, high || halfRes, FLOOR_W);
        traceHeight = traceSize(fullHeight, high || halfRes, FLOOR_H);
        double r = clamp(rain, 0.0, 1.0);
        double th = clamp(thunder, 0.0, 1.0);
        double dt = havePrev ? seconds - prevSeconds : 0.0;
        boolean timeGap = dt < 0.0 || dt > 0.5;
        dt = clamp(dt, 0.0, 0.25);
        double speed = WIND_SPEED + (WIND_SPEED_RAIN - WIND_SPEED) * r;
        windDeltaX = WIND_X * speed * dt;
        windDeltaZ = WIND_Z * speed * dt;
        windX = wrap(windX + windDeltaX);
        windZ = wrap(windZ + windDeltaZ);
        coverage = clamp(COVERAGE_CLEAR + (COVERAGE_RAIN - COVERAGE_CLEAR) * r + (COVERAGE_THUNDER - COVERAGE_RAIN) * th * r, 0.0, 1.0);
        sigma = SIGMA_CLEAR + (SIGMA_RAIN - SIGMA_CLEAR) * r;
        ambientScale = 0.8 * (1.0 - 0.45 * r - 0.2 * th);
        // The light: the sun until it is behind the planet as seen from the clouds (its color is 0 there), then the moon, which ramps in only after that, so the
        // direction switches while both are dark (no pop).
        double se = SunModel.elevationOf(sunDir);
        double me = SunModel.elevationOf(moonDir);
        double weather = SunModel.weather(r, th);
        double[] sc = sunScratch;
        sunColor(se, sc);
        double sunFade = SunModel.smoothstep(-2.0, 1.0, se);
        double sunMax = Math.max(sc[0], Math.max(sc[1], sc[2])) * sunFade;
        double lowSun = 1.0 + 0.6 * (1.0 - SunModel.smoothstep(5.0, 30.0, se));
        double moonStrength = MOON_INTENSITY * SunModel.moonPhaseBrightness(moonPhase) * SunModel.smoothstep(-3.0, 6.0, me)
            * (1.0 - SunModel.smoothstep(-6.0, -2.0, se)) * (1.0 - 0.7 * r);
        moonLight = sunMax <= 1.0e-4 && moonStrength > 0.0;
        double[] body = moonLight ? moonDir : sunDir;
        double len = Math.sqrt(body[0] * body[0] + body[1] * body[1] + body[2] * body[2]);
        for (int i = 0; i < 3; i++) {
            lightDir[i] = len > 1e-9 ? body[i] / len : (i == 1 ? 1.0 : 0.0);
            lightColor[i] = moonLight ? MOON_COLOR[i] * moonStrength : sc[i] * sunFade * SUN_INTENSITY * weather * lowSun;
        }
        // A low sun keeps its punch on the clouds (no grey veil at golden hour) while the shade dims with it.
        ambientScale *= moonLight ? 1.0 : 0.6 + 0.4 * SunModel.smoothstep(0.0, 20.0, se);
        // Cloud shadows: the relight's light, faded out below about 10 degrees.
        // In rain the deck covers nearly everything and vanilla's rain already dims the sun: the shadow fades so the ground is not darkened twice.
        shadowStrength = shadows ? SHADOW_STRENGTH * SunModel.smoothstep(4.0, 10.0, shadowElevation) * (1.0 - 0.75 * r) : 0.0;
        double ly = Math.max(shadowDir[1], 0.03);
        double refY = Math.min(camY, cloudHeight - 64.0);
        double t = (cloudHeight - refY) / ly;
        double texel = SHADOW_EXTENT / SHADOW_SIZE;
        double cx = camX + shadowDir[0] * t;
        double cz = camZ + shadowDir[2] * t;
        shadowOriginX = Math.floor(cx / texel) * texel - SHADOW_EXTENT * 0.5;
        shadowOriginZ = Math.floor(cz / texel) * texel - SHADOW_EXTENT * 0.5;
        // History reset: first frame, preset change, camera cut, time or weather jump, cloud height change, resize (render scale), a gap in the clock.
        double dx = camX - prevCamX;
        double dy = camY - prevCamY;
        double dz = camZ - prevCamZ;
        reset = !havePrev || timeGap || generation != prevGeneration || high != prevHigh || halfRes != prevHalf || dx * dx + dy * dy + dz * dz > 32.0 * 32.0
            || angleDegrees(sunDir, prevSunDir) > 1.0 || Math.abs(r - prevRain) > 0.05 || Math.abs(th - prevThunder) > 0.05 || cloudHeight != prevCloudHeight
            || traceWidth != prevTraceW || traceHeight != prevTraceH || fullWidth != prevFullW || fullHeight != prevFullH;
        if (!havePrev) {
            System.arraycopy(viewProjection, 0, prevViewProjection, 0, 16);
        } else {
            System.arraycopy(nextPrevViewProjection, 0, prevViewProjection, 0, 16);
        }
        System.arraycopy(viewProjection, 0, nextPrevViewProjection, 0, 16);
        frames++;
    }

    /** Ends the frame: this frame's camera, clock and weather become the reference of the next one. */
    public void commit() {
        prevSeconds = seconds;
        prevCamX = camX;
        prevCamY = camY;
        prevCamZ = camZ;
        System.arraycopy(sunDir, 0, prevSunDir, 0, 3);
        prevRain = clamp(rain, 0.0, 1.0);
        prevThunder = clamp(thunder, 0.0, 1.0);
        prevCloudHeight = cloudHeight;
        prevGeneration = generation;
        prevHigh = high;
        prevHalf = halfRes;
        prevTraceW = traceWidth;
        prevTraceH = traceHeight;
        prevFullW = fullWidth;
        prevFullH = fullHeight;
        havePrev = true;
    }

    private static double angleDegrees(final double[] a, final double[] b) {
        double la = Math.sqrt(a[0] * a[0] + a[1] * a[1] + a[2] * a[2]), lb = Math.sqrt(b[0] * b[0] + b[1] * b[1] + b[2] * b[2]);
        double c = (a[0] * b[0] + a[1] * b[1] + a[2] * b[2]) / Math.max(la * lb, 1e-30);
        return Math.toDegrees(Math.acos(clamp(c, -1.0, 1.0)));
    }

    private static double wrap(final double v) {
        double m = v % PERIOD;
        return m < 0.0 ? m + PERIOD : m;
    }

    static double clamp(final double v, final double lo, final double hi) {
        return Math.max(lo, Math.min(hi, v));
    }

    /** Writes PMCloudParams. False (nothing usable written) when a value is not finite. */
    public boolean fill(final ByteBuffer out) {
        int o = 0;
        boolean ok = true;
        for (int i = 0; i < 16; i++) {
            out.putFloat(o + i * 4, inverseViewProjection[i]);
            out.putFloat(o + 64 + i * 4, viewProjection[i]);
            out.putFloat(o + 128 + i * 4, prevViewProjection[i]);
            ok &= Float.isFinite(inverseViewProjection[i]) && Float.isFinite(viewProjection[i]) && Float.isFinite(prevViewProjection[i]);
        }
        o = 192;
        o = vec4(out, o, wrap(camX), camY, wrap(camZ), 0.0);
        o = vec4(out, o, cloudHeight, THICKNESS, PLANET_RADIUS, MAX_DISTANCE);
        o = vec4(out, o, coverage, WEATHER_SPREAD, sigma, DETAIL_STRENGTH);
        o = vec4(out, o, windX, windZ, windDeltaX, windDeltaZ);
        o = vec4(out, o, camX - prevCamX, camY - prevCamY, camZ - prevCamZ, reset ? 1.0 : 0.0);
        o = vec4(out, o, lightDir[0], lightDir[1], lightDir[2], 0.8);
        o = vec4(out, o, lightColor[0], lightColor[1], lightColor[2], ambientScale);
        double rr = clamp(rain, 0.0, 1.0);
        o = vec4(out, o, 0.55, 0.62 - 0.2 * rr, 0.05 * (1.0 - rr), 0.30 + 0.2 * rr);
        o = vec4(out, o, STEP_MAX, high ? 64.0 : 48.0, high ? 6.0 : 4.0, (frames * GOLDEN) % 1.0);
        o = vec4(out, o, traceWidth, traceHeight, fullWidth, fullHeight);
        o = vec4(out, o, shadowOriginX - camX, shadowOriginZ - camZ, 1.0 / SHADOW_EXTENT, shadowStrength);
        o = vec4(out, o, shadowDir[0], shadowDir[1], shadowDir[2], high ? 16.0 : 12.0);
        o = vec4(out, o, Math.max(fogEnd, 16.0), 1.0 / HAZE_DISTANCE, high ? 400.0 : 300.0, debugMode);
        o = vec4(out, o, 1.0 / SHAPE_BLOCKS, 1.0 / SHAPE_BLOCKS_VERTICAL, 1.0 / DETAIL_BLOCKS, 1.0 / WEATHER_BLOCKS);
        o = vec4(out, o, TEMPORAL_ALPHA, 0.66 + 0.06 * rr, 1.0, -0.30);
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
