package io.github.imcinq.puremetal.visual;

/**
 * The direct light of the Shaders relight (phase 4): which body lights the world (sun or moon), where it is, how strong and what color. Pure: plain numbers in, plain
 * numbers out, no Minecraft types, so an offline test can sweep a whole day.
 *
 * <p>Geometry. Vanilla's sky draws the sun at the local direction (0, 1, 0), rotated about X by {@code sunAngle} after a -90 degree turn about Y (SkyRenderer), which in
 * world axes (east +X, up +Y, south +Z) is {@code (-sin a, cos a, 0)}: noon is straight up, a = -90 degrees is the sunrise in the east. The design tilts that path
 * about the east-west axis by {@link #TILT_DEGREES} so noon shadows are not straight down: {@code (-sin a, cos a cos t, cos a sin t)}; the noon sun then stands in
 * the south at 60 degrees. The moon uses the same construction with {@code moonAngle}. Until the analytic sky of phase 6 draws the sun at the tilted place the
 * vanilla sun sprite stays on the untilted path (the sun and its shadows disagree by up to 30 degrees at noon, nothing at sunrise and sunset); -Dpuremetal.sunTilt=0
 * removes the tilt.
 *
 * <p>Rules (design, "Relight model"): the tracing elevation is clamped to at least {@link #MIN_TRACE_ELEVATION} degrees so a ray never runs along the ground;
 * the light fades over elevation -3 to +5 degrees (a smoothstep); the moon is a cool, weak light whose shadows only darken down to {@link #MOON_SHADOW_FLOOR};
 * rain and thunder dim the sun.
 */
public final class SunModel {
    /**
     * Default tilt of the sun path. 0 until phase 6 draws the sun disc itself: the vanilla sprite stays on the untilted path, so a tilt would make shadows disagree
     * with the visible sun (up to 30 degrees at noon). The design value is 30 (test it with -Dpuremetal.sunTilt=30); phase 6 raises this default.
     */
    public static final double DEFAULT_TILT_DEGREES = 0.0;
    public static final double TILT_DEGREES = readTilt();
    public static final double MIN_TRACE_ELEVATION = 2.0;
    public static final double FADE_LOW = -3.0;
    public static final double FADE_HIGH = 5.0;
    /** Direct light of the noon sun on a surface facing it, in units of the vanilla sky light contribution at sky level 15 (sunlit top face about 1.1 with the fill). */
    public static final double SUN_INTENSITY = 1.05;
    public static final double MOON_INTENSITY = 0.12;
    public static final double MOON_SHADOW_FLOOR = 0.75;
    private static final double[] SUN_LOW = {1.00, 0.52, 0.24};
    private static final double[] SUN_HIGH = {1.00, 0.94, 0.82};
    private static final double[] MOON_COLOR = {0.55, 0.68, 1.00};

    /** Unit direction TO the light (world axes), elevation clamped to at least {@link #MIN_TRACE_ELEVATION}. */
    public final double[] dir = new double[3];
    /** Direct light color times intensity. */
    public final double[] color = new double[3];
    /** True elevation of the chosen body in degrees (not clamped). */
    public double elevation;
    /** 1 when the chosen body is the moon. */
    public boolean moon;
    /** Shadows darken down to this fraction of the light only (0 for the sun, {@link #MOON_SHADOW_FLOOR} for the moon). */
    public double shadowFloor;
    /** How much the direct light is present, 0..1 (the sun's fade times the weather): the relight lowers the sky fill and undoes the face shade by this much. */
    public double dayness;
    /** True when some body gives a usable light (intensity above a small threshold). */
    public boolean active;

    private static double readTilt() {
        String v = System.getProperty("puremetal.sunTilt");
        if (v != null) {
            try {
                double d = Double.parseDouble(v.trim());
                if (d >= 0.0 && d <= 60.0) {
                    return d;
                }
            } catch (NumberFormatException ignored) {
                // fall through to the default
            }
        }
        return DEFAULT_TILT_DEGREES;
    }

    public static double smoothstep(final double a, final double b, final double x) {
        double t = Math.max(0.0, Math.min(1.0, (x - a) / (b - a)));
        return t * t * (3.0 - 2.0 * t);
    }

    /** The unit direction of a body at {@code angle} radians (vanilla sun or moon angle) with the path tilted by {@code tiltDegrees}; {@code out} gets x, y, z. */
    public static void direction(final double angle, final double tiltDegrees, final double[] out) {
        double tilt = Math.toRadians(tiltDegrees);
        double c = Math.cos(angle);
        out[0] = -Math.sin(angle);
        out[1] = c * Math.cos(tilt);
        out[2] = c * Math.sin(tilt);
    }

    /** Elevation in degrees of a unit direction. */
    public static double elevationOf(final double[] dir) {
        return Math.toDegrees(Math.asin(Math.max(-1.0, Math.min(1.0, dir[1]))));
    }

    /** Fade of a body by elevation: 0 at -3 degrees and below, 1 at +5 degrees and above. */
    public static double fade(final double elevationDegrees) {
        return smoothstep(FADE_LOW, FADE_HIGH, elevationDegrees);
    }

    /** Dimming of the sun by weather: rain level and thunder level, both 0..1. */
    public static double weather(final double rain, final double thunder) {
        double r = Math.max(0.0, Math.min(1.0, rain));
        double t = Math.max(0.0, Math.min(1.0, thunder));
        return (1.0 - 0.85 * r) * (1.0 - 0.4 * t);
    }

    /** Brightness of the moon by phase index (0 full .. 4 new, vanilla MoonPhase order): 1 at full, 0.25 at new. */
    public static double moonPhaseBrightness(final int phaseIndex) {
        double x = (phaseIndex & 7) / 8.0 * Math.PI * 2.0;
        return 0.25 + 0.75 * (1.0 + Math.cos(x)) * 0.5;
    }

    /** Sun color by elevation: orange near the horizon, near white high up (a smooth blend over 0..35 degrees). */
    static void sunColor(final double elevationDegrees, final double[] out) {
        double t = smoothstep(0.0, 35.0, elevationDegrees);
        for (int i = 0; i < 3; i++) {
            out[i] = SUN_LOW[i] + (SUN_HIGH[i] - SUN_LOW[i]) * t;
        }
    }

    /** The sun's strength by elevation, besides the fade: the low sun crosses more air. */
    static double sunExtinction(final double elevationDegrees) {
        return 0.45 + 0.55 * smoothstep(0.0, 25.0, elevationDegrees);
    }

    /** Computes the light for the given angles (radians), moon phase index, rain and thunder levels. */
    public void compute(final double sunAngle, final double moonAngle, final int moonPhase, final double rain, final double thunder) {
        double[] sd = new double[3];
        double[] md = new double[3];
        direction(sunAngle, TILT_DEGREES, sd);
        direction(moonAngle, TILT_DEGREES, md);
        double se = elevationOf(sd);
        double me = elevationOf(md);
        double weather = weather(rain, thunder);
        double sunStrength = SUN_INTENSITY * fade(se) * sunExtinction(se) * weather;
        double moonStrength = MOON_INTENSITY * moonPhaseBrightness(moonPhase) * fade(me);
        // No pop at dusk and dawn: the sun's light is exactly 0 at elevation -3 (fade) and the moon is held at 0 until then and ramps in over the next 5 degrees
        // below (weather cannot move the switch, it is decided by the sun's elevation alone), so the trace direction and the shadow floor change only while both
        // lights are 0.
        double moonGate = 1.0 - smoothstep(FADE_LOW - 5.0, FADE_LOW, se);
        moonStrength *= moonGate;
        this.moon = se <= FADE_LOW && moonStrength > 0.0;
        double[] chosen = this.moon ? md : sd;
        this.elevation = this.moon ? me : se;
        double clamped = Math.max(this.elevation, MIN_TRACE_ELEVATION);
        double horizontal = Math.hypot(chosen[0], chosen[2]);
        double ce = Math.cos(Math.toRadians(clamped));
        double se2 = Math.sin(Math.toRadians(clamped));
        if (horizontal > 1.0e-9) {
            this.dir[0] = chosen[0] / horizontal * ce;
            this.dir[2] = chosen[2] / horizontal * ce;
        } else {
            this.dir[0] = ce;
            this.dir[2] = 0.0;
        }
        this.dir[1] = se2;
        if (this.moon) {
            for (int i = 0; i < 3; i++) {
                this.color[i] = MOON_COLOR[i] * moonStrength;
            }
            this.shadowFloor = MOON_SHADOW_FLOOR;
            this.dayness = 0.0;
        } else {
            double[] c = new double[3];
            sunColor(se, c);
            for (int i = 0; i < 3; i++) {
                this.color[i] = c[i] * sunStrength;
            }
            this.shadowFloor = 0.0;
            this.dayness = fade(se) * weather;
        }
        this.active = Math.max(Math.max(this.color[0], this.color[1]), this.color[2]) > 0.002;
    }
}
