package io.github.imcinq.puremetal.visual;

/**
 * Waving Leaves: the per frame wind block (PmWave of {@link WavePatch}), computed on the CPU in double precision. No Minecraft dependencies, so the offline
 * tests run it.
 *
 * <p>Time: the real time clock wrapped to 4096 seconds. Every wave frequency is a whole number of cycles per 4096 s, so the phases are continuous across the
 * wrap (no pop), and they never depend on the game time (a paused or frozen game keeps swaying, and there is no jump when it resumes). The phase of each
 * wave is {@code -2 pi frac(cycles * seconds / 4096)}, so a wave travels along its wave vector.
 *
 * <p>Strength: one tuned value; rain and thunder raise it (rain 0.45, thunder 0.35, so a thunderstorm is 1.8 times the calm sway). It scales only the amplitude
 * (never a frequency or phase), so weather changes never jump or retime the sway.
 *
 * <p>Position: the camera's world position mod 256 blocks. The wind is periodic in 256 blocks, so the shader needs nothing else, at any distance from the origin.
 */
public final class WaveWind {
    /** Wrap period of the real time clock, in seconds. */
    public static final double PERIOD = 4096.0;
    /** Cycles per period of the three travelling waves and the gust: 0.27 Hz, 0.55 Hz, 0.95 Hz and 0.10 Hz. */
    public static final int[] CYCLES = {1100, 2250, 3900, 420};
    /** The period of the wind field in blocks (the wave vectors are integers per this). */
    public static final int FIELD = 256;
    /** Rain and thunder weights of the strength (1 at rest). */
    public static final float RAIN_GAIN = 0.45F, THUNDER_GAIN = 0.35F;
    /** Floats in the block. */
    public static final int FLOATS = 12;

    private WaveWind() {
    }

    /** The strength for the weather: 1 in calm weather up to 1 + 0.45 + 0.35. */
    public static float strength(final float rain, final float thunder) {
        float r = Math.min(Math.max(rain, 0.0F), 1.0F);
        float t = Math.min(Math.max(thunder, 0.0F), 1.0F);
        return 1.0F + RAIN_GAIN * r + THUNDER_GAIN * t;
    }

    /** The phase (radians, a float) of wave {@code index} at {@code seconds} of the real time clock (any value; wrapped here in double precision). */
    public static float phase(final int index, final double seconds) {
        double wrapped = seconds % PERIOD;
        if (wrapped < 0.0) {
            wrapped += PERIOD;
        }
        double cycles = CYCLES[index] * wrapped / PERIOD;
        return (float) (-2.0 * Math.PI * (cycles - Math.floor(cycles)));
    }

    /** x mod 256 as a float in [0, 256). */
    static float wrap(final double x) {
        double m = x % FIELD;
        return (float) (m < 0.0 ? m + FIELD : m);
    }

    /**
     * Fills the twelve floats: phases (4), then strength, plants (0 or 1) and the two atlas size slots the native side overwrites, then the camera x, y (0), z
     * mod 256 and 0.
     */
    public static void fill(final float[] out, final double seconds, final double camX, final double camZ, final float rain, final float thunder, final boolean plants) {
        fill(out, seconds, camX, camZ, rain, thunder, plants, 1.0F);
    }

    /** Same as {@link #fill(float[], double, double, double, float, float, boolean)} with a user wind-strength multiplier ({@code userScale}, 1.0 = default). */
    public static void fill(final float[] out, final double seconds, final double camX, final double camZ, final float rain, final float thunder, final boolean plants,
                            final float userScale) {
        for (int i = 0; i < 4; i++) {
            out[i] = phase(i, seconds);
        }
        out[4] = strength(rain, thunder) * Math.max(userScale, 0.0F);
        out[5] = plants ? 1.0F : 0.0F;
        out[6] = 0.0F;
        out[7] = 0.0F;
        out[8] = wrap(camX);
        out[9] = 0.0F;
        out[10] = wrap(camZ);
        out[11] = 0.0F;
    }
}
