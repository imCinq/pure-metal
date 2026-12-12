package io.github.imcinq.puremetal.visual;

import java.lang.ref.WeakReference;
import net.minecraft.client.multiplayer.ClientLevel;

/**
 * A rainbow after rain (High and Ultra, client only, no option). When the rain level falls from substantial to 0 in the overworld while the sun is up and
 * below {@link #MAX_ELEVATION}, half of the rain ends show a rainbow opposite the sun. The roll is deterministic like the aurora nights: the seed of
 * {@link Aurora#seed()} (world seed or server address), the day number and which rain end of that day it is, so a reload never rerolls it and every Pure
 * Metal player on one server sees the same rainbows. It fades in over a few seconds, lasts {@link #MIN_SECONDS} to {@link #MAX_SECONDS} of real time, then
 * fades out; it also fades out early when rain returns or the sun climbs too high or sets. The sky shader draws it on sky pixels only (pm_rainbow).
 */
public final class Rainbow {
    /** The primary bow is 42 degrees from the antisolar point: above that sun elevation it is below the horizon. */
    static final double MAX_ELEVATION = 42.0;
    static final double MIN_ELEVATION = 0.5;
    /** The rain level that counts as a real shower, and the level that counts as its end. */
    static final double RAIN_SUBSTANTIAL = 0.5;
    static final double RAIN_DRY = 1.0e-3;
    static final double CHANCE = 0.5;
    static final double MIN_SECONDS = 90.0;
    static final double MAX_SECONDS = 120.0;
    static final double FADE_IN_SECONDS = 5.0;
    static final double FADE_OUT_SECONDS = 8.0;
    private static final long SALT = 0x5241494E424F5753L;
    /** Dev only: -Dpuremetal.rainbowForce=true shows it whenever the sun is up below 42 degrees and it is not raining, to review the look. */
    private static final boolean FORCE = Boolean.getBoolean("puremetal.rainbowForce");

    private static WeakReference<ClientLevel> world = new WeakReference<>(null);
    private static boolean wet;
    private static long day = Long.MIN_VALUE;
    private static int endsToday;
    private static long showUntil;
    private static double level;
    private static long lastFrame;

    private Rainbow() {
    }

    /** High and Ultra only (the analytic sky must run). */
    static boolean enabled() {
        Shaders.Preset p = Shaders.preset();
        return Shaders.sky() && (p == Shaders.Preset.HIGH || p == Shaders.Preset.ULTRA);
    }

    /** Whether the rain end number {@code index} of day {@code dayNumber} shows a rainbow. */
    static boolean rolls(final long seed, final long dayNumber, final int index) {
        return Aurora.pick(seed ^ SALT, dayNumber * 64L + index) < CHANCE;
    }

    /** This rainbow's length in seconds, from the same roll inputs. */
    static double seconds(final long seed, final long dayNumber, final int index) {
        return MIN_SECONDS + (MAX_SECONDS - MIN_SECONDS) * Aurora.pick(seed ^ ~SALT, dayNumber * 64L + index);
    }

    /** The sun factor: 0 below the horizon or above {@link #MAX_ELEVATION}, eased near both ends. */
    static double sunFactor(final double elevation) {
        return SunModel.smoothstep(MIN_ELEVATION, 3.0, elevation) * (1.0 - SunModel.smoothstep(36.0, MAX_ELEVATION, elevation));
    }

    /** This frame's eased strength for the sky shader (0 off). Called once per frame while the overworld analytic sky runs. */
    public static double update(final ClientLevel w, final double sunElevationDegrees, final double rain) {
        long now = System.nanoTime();
        double dt = lastFrame == 0L ? 0.0 : Math.min((now - lastFrame) * 1e-9, 0.5);
        lastFrame = now;
        if (world.get() != w) {
            // A new world (or a dimension change back to the overworld) starts with no shower in progress: joining in clear weather never counts as a rain end.
            world = new WeakReference<>(w);
            wet = rain >= RAIN_SUBSTANTIAL;
            showUntil = 0L;
            level = 0.0;
            day = Long.MIN_VALUE;
            endsToday = 0;
        }
        double goal = 0.0;
        if (enabled()) {
            if (rain >= RAIN_SUBSTANTIAL) {
                wet = true;
            }
            if (wet && rain <= RAIN_DRY) {
                wet = false;
                long today = Math.floorDiv(w.getOverworldClockTime(), 24000L);
                if (today != day) {
                    day = today;
                    endsToday = 0;
                }
                int index = endsToday++;
                long seed = Aurora.seed();
                if (sunElevationDegrees > MIN_ELEVATION && sunElevationDegrees < MAX_ELEVATION && rolls(seed, today, index)) {
                    showUntil = now + (long)(seconds(seed, today, index) * 1.0e9);
                }
            }
            boolean showing = now < showUntil;
            double clear = 1.0 - SunModel.smoothstep(0.0, 0.05, rain);
            if (showing && (rain > 0.05 || sunFactor(sunElevationDegrees) <= 0.0)) {
                showUntil = 0L; // rain returned or the sun left the band: this rainbow is over (it fades out)
                showing = false;
            }
            goal = (showing || FORCE ? 1.0 : 0.0) * clear * sunFactor(sunElevationDegrees);
        } else {
            showUntil = 0L;
            wet = false;
        }
        double step = dt / (goal > level ? FADE_IN_SECONDS : FADE_OUT_SECONDS);
        level += Math.clamp(goal - level, -step, step);
        if (level < 1.0e-4 && goal == 0.0) {
            level = 0.0;
        }
        return level;
    }
}
