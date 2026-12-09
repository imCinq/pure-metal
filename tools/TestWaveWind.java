import io.github.imcinq.puremetal.visual.WavePatch;
import io.github.imcinq.puremetal.visual.WaveWind;

/**
 * Offline test of the Waving Leaves wind block (visual/WaveWind) and the sprite grid rasterizer (WavePatch.paintRect): phases are continuous across the
 * 4096 s clock wrap and independent of anything but the real time clock, the strength is 1 in calm weather and 1.8 in a thunderstorm and never retimes a
 * phase, the camera is wrapped mod 256 exactly, the far edge texel of a sprite carries its class and the padding texel after it stays free.
 * <pre>
 *   javac -d /path/to/scratch -cp jspecify.jar src/main/java/io/github/imcinq/puremetal/visual/WaveWind.java src/main/java/io/github/imcinq/puremetal/visual/WavePatch.java tools/TestWaveWind.java
 *   java -cp /path/to/scratch:jspecify.jar TestWaveWind
 * </pre>
 */
public final class TestWaveWind {
    private static int checks;

    private static void check(final boolean ok, final String message) {
        checks++;
        if (!ok) {
            throw new AssertionError(message);
        }
    }

    public static void main(final String[] args) {
        // the wrap of the real time clock: the phase moves by its normal step, never a jump
        for (int i = 0; i < 4; i++) {
            double step = 2.0 * Math.PI * WaveWind.CYCLES[i] / WaveWind.PERIOD * 0.02;
            float a = WaveWind.phase(i, 4095.99), b = WaveWind.phase(i, 4096.01);
            double d = Math.abs(a - b);
            d = Math.min(d, 2.0 * Math.PI - d);
            check(Math.abs(d - step) < 1e-3, "wave " + i + " jumps at the wrap: " + d + " vs " + step);
            check(WaveWind.phase(i, 0.0) == 0.0F && WaveWind.phase(i, 4096.0 * 7) == 0.0F, "phase at a whole period is 0");
            // a long running game: the phase of any clock reading equals the phase of its wrapped reading
            check(Math.abs(WaveWind.phase(i, 123456.789) - WaveWind.phase(i, 123456.789 % 4096.0)) < 1e-6, "wrapped clock");
            // continuity: the phase never moves by more than its step plus rounding
            double worst = 0.0;
            for (double t = 1000.0; t < 1010.0; t += 0.001) {
                double dd = Math.abs(WaveWind.phase(i, t + 0.001) - WaveWind.phase(i, t));
                dd = Math.min(dd, 2.0 * Math.PI - dd);
                worst = Math.max(worst, dd);
            }
            check(worst < 2.0 * Math.PI * WaveWind.CYCLES[i] / WaveWind.PERIOD * 0.001 * 1.01 + 1e-5, "wave " + i + " continuity " + worst);
        }
        // strength: 1 calm, up to 1.8; rain and thunder only scale the amplitude
        check(WaveWind.strength(0.0F, 0.0F) == 1.0F, "calm");
        check(Math.abs(WaveWind.strength(1.0F, 0.0F) - 1.45F) < 1e-6 && Math.abs(WaveWind.strength(1.0F, 1.0F) - 1.8F) < 1e-6, "storm");
        check(WaveWind.strength(5.0F, -3.0F) == WaveWind.strength(1.0F, 0.0F), "clamped");
        float[] a = new float[WaveWind.FLOATS], b = new float[WaveWind.FLOATS];
        WaveWind.fill(a, 500.25, 1234.5, -987.25, 0.0F, 0.0F, true);
        WaveWind.fill(b, 500.25, 1234.5, -987.25, 1.0F, 1.0F, true);
        for (int i = 0; i < 4; i++) {
            check(a[i] == b[i], "weather retimes phase " + i);
        }
        check(a[4] == 1.0F && Math.abs(b[4] - 1.8F) < 1e-6 && a[5] == 1.0F, "block layout");
        WaveWind.fill(b, 500.25, 1234.5, -987.25, 0.0F, 0.0F, false);
        check(b[5] == 0.0F, "plants off");
        WaveWind.fill(b, 500.25, 1234.5, -987.25, 1.0F, 1.0F, true, 1.5F);
        check(Math.abs(b[4] - 1.8F * 1.5F) < 1e-6, "user wind strength scale");
        for (int i = 0; i < 4; i++) {
            check(a[i] == b[i], "user wind strength retimes phase " + i);
        }
        // the camera mod 256, exactly (double precision, far from the origin)
        WaveWind.fill(a, 0.0, 29999999.5, -29999999.75, 0.0F, 0.0F, true);
        check(a[8] == (float) (29999999.5 % 256.0) && a[10] == (float) (256.0 - (29999999.75 % 256.0)), "camera wrap " + a[8] + " " + a[10]);
        WaveWind.fill(a, 0.0, -0.5, 0.0, 0.0F, 0.0F, true);
        check(a[8] == 255.5F && a[10] == 0.0F, "negative camera wrap");

        // the grid rasterizer: far edge inclusive, the padding texel after it free, plant heights run 63 (top) to 0 (base)
        int w = 64, h = 64;
        byte[] grid = new byte[w * h];
        WavePatch.paintRect(grid, w, h, 8.0F / w, 8.0F / h, 24.0F / w, 24.0F / h, true, 0, 0);
        check((grid[8 * w + 8] & 0xFF) == 0x80 && (grid[24 * w + 24] & 0xFF) == 0x80 && (grid[8 * w + 24] & 0xFF) == 0x80, "leaf corners incl. the far edge");
        check(grid[25 * w + 25] == 0 && grid[8 * w + 25] == 0 && grid[7 * w + 8] == 0, "padding stays free");
        WavePatch.paintRect(grid, w, h, 32.0F / w, 8.0F / h, 48.0F / w, 24.0F / h, false, 0, 63);
        check((grid[8 * w + 32] & 0xFF) == (0x40 | 63) && (grid[24 * w + 40] & 0xFF) == 0x40, "plant top 63 and base 0");
        WavePatch.paintRect(grid, w, h, 32.0F / w, 32.0F / h, 48.0F / w, 40.0F / h, false, 0, 31);
        WavePatch.paintRect(grid, w, h, 32.0F / w, 42.0F / h, 48.0F / w, 50.0F / h, false, 32, 63);
        check((grid[32 * w + 32] & 0xFF) == (0x40 | 31) && (grid[40 * w + 32] & 0xFF) == 0x40 && (grid[42 * w + 32] & 0xFF) == (0x40 | 63) && (grid[50 * w + 32] & 0xFF) == (0x40 | 32),
            "tall plant halves");
        // a rectangle partly outside the atlas never writes outside it
        WavePatch.paintRect(grid, w, h, -0.5F, -0.5F, 2.0F, 2.0F, true, 0, 0);
        check((grid[0] & 0xFF) == 0x80 && (grid[w * h - 1] & 0xFF) == 0x80, "clamped to the atlas");
        System.out.println("Wave wind: " + checks + " checks passed");
    }
}
