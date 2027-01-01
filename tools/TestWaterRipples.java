import io.github.imcinq.puremetal.visual.WaterRipples;
import java.nio.file.Files;
import java.nio.file.Path;

/**
 * Offline test of the water ripples (pure Java): a swimmer's rings, a boat's wake, banks, the moving field, still water at the end. With a directory argument it writes the
 * slopes of a boat's wake on Ultra to ripples.bin for tools/test_shaders_water.m.
 */
public final class TestWaterRipples {
    private static int failures;

    private static void check(final String what, final double value, final double low, final double high) {
        boolean ok = value >= low && value <= high;
        System.out.printf("%s %s: %.4f (%.4f to %.4f)%n", ok ? "ok  " : "FAIL", what, value, low, high);
        failures += ok ? 0 : 1;
    }

    private static void swim(final WaterRipples w, final double x, final double z, final double speed, final double radius, final double amount, final int steps) {
        double before = 0.0;
        for (int i = 0; i < steps; i++) {
            double now = amount * Math.min(1.0, (i + 1) / 10.0) * (1.0 + 0.35 * Math.min(speed, 1.0) * Math.sin(i * WaterRipples.STEP * 1.6 * 2.0 * Math.PI));
            w.step();
            w.push(x + speed * i * WaterRipples.STEP, z, radius, before);
            w.push(x + speed * (i + 1) * WaterRipples.STEP, z, radius, -now);
            before = now;
        }
    }

    /** The steepest slope between two distances from a point. */
    private static double slope(final WaterRipples w, final double x, final double z, final double from, final double to) {
        w.writeSlopes();
        double most = 0.0;
        for (int j = 0; j < w.size; j++) {
            for (int i = 0; i < w.size; i++) {
                double r = Math.hypot((i + 0.5) / w.cells + w.originX - x, (j + 0.5) / w.cells + w.originZ - z);
                if (r >= from && r < to) {
                    int at = (j * w.size + i) * 4;
                    most = Math.max(most, Math.hypot(Float.float16ToFloat(w.data.getShort(at)), Float.float16ToFloat(w.data.getShort(at + 2))));
                }
            }
        }
        return most;
    }

    public static void main(final String[] args) throws Exception {
        for (int cells : new int[] {4, 8}) {
            String q = cells == 8 ? "Ultra " : "High ";
            WaterRipples w = new WaterRipples(cells);
            w.reset(-32, -32);
            w.step();
            check(q + "untouched water moves", w.writeSlopes() ? 1 : 0, 0, 0);
            swim(w, -4.0, 0.0, 2.0, 0.3, 0.14, 240);
            check(q + "swimmer, 2 to 4 blocks away", slope(w, 4.0, 0.0, 2.0, 4.0), 0.02, WaterRipples.SLOPE_MAX);
            check(q + "swimmer, steepest", slope(w, 4.0, 0.0, 0.0, 90.0), 0.05, WaterRipples.SLOPE_MAX);
            int steps = 0;
            while (w.writeSlopes() && steps < 3000) {
                w.step();
                steps++;
            }
            check(q + "seconds until the water is still", steps * WaterRipples.STEP, 2.0, 20.0);

            // A boat leaves a V: behind it the waves stay inside a wedge.
            w.reset(-32, -32);
            swim(w, -20.0, 0.0, 8.0, 0.55, 0.50, 240);
            check(q + "boat wake, 8 to 16 blocks back", slope(w, 12.0, 0.0, 8.0, 16.0), 0.03, WaterRipples.SLOPE_MAX);
            check(q + "ahead of the boat", slope(w, 20.5, 0.0, 0.0, 5.0), 0.0, 0.002);
            if (cells == 8 && args.length > 0) {
                byte[] out = new byte[w.data.capacity()];
                w.data.get(0, out);
                Files.write(Path.of(args[0], "ripples.bin"), out);
            }
            double here = w.heightAt(5.3, 1.9);
            w.move(-24, -40);
            check(q + "a wave stays in place as the field moves", w.heightAt(5.3, 1.9) - here, 0.0, 0.0);
            check(q + "that wave exists", Math.abs(here), 1.0E-5, 1.0);
            w.move(-32, -32);
            check(q + "and back", w.heightAt(5.3, 1.9) - here, 0.0, 0.0);
            check(q + "unknown columns after the move", Float.isNaN(w.columns[0]) ? 1 : 0, 1, 1);

            // A dive: a dent that closes at once sends out a ring.
            w.reset(-32, -32);
            double dent = 0.0;
            for (int i = 0; i < 120; i++) {
                double to = i == 0 ? 0.6 : dent * Math.exp(-WaterRipples.STEP / 0.15);
                w.step();
                w.push(0.0, 0.0, 0.42, dent);
                w.push(0.0, 0.0, 0.42, -to);
                dent = to;
            }
            check(q + "ring of a dive after two seconds", slope(w, 0.0, 0.0, 2.5, 6.0), 0.05, WaterRipples.SLOPE_MAX);

            // Land from x = 2 on: nothing gets through, no step at the bank.
            w.reset(-32, -32);
            for (int z = 0; z < 64; z++) {
                for (int x = 0; x < 64; x++) {
                    w.columns[z * 64 + x] = x - 32 < 2 ? 62.9F : WaterRipples.DRY;
                }
            }
            w.columnsChanged = true;
            swim(w, -3.0, 0.0, 1.0, 0.45, 0.2, 180);
            check(q + "behind the bank", slope(w, 12.0, 0.0, 0.0, 10.0), 0.0, 0.0);
            check(q + "in front of the bank", slope(w, 1.0, 3.0, 0.0, 0.9), 0.005, WaterRipples.SLOPE_MAX);

            // A small pool comes to rest, also when its water ends up a little off its level.
            w.reset(-32, -32);
            for (int i = 0; i < 64 * 64; i++) {
                w.columns[i] = (i & 63) >> 1 == 16 && i >> 7 == 16 ? 62.9F : WaterRipples.DRY;
            }
            w.columnsChanged = true;
            w.step();
            w.push(1.0, 1.0, 0.4, 0.3);
            for (steps = 0; w.writeSlopes() && steps < 3600; steps++) {
                w.step();
            }
            check(q + "seconds until a small pool is still", steps * WaterRipples.STEP, 0.1, 30.0);

            // The pool under a waterfall keeps still.
            w.reset(-32, -32);
            for (int z = 0; z < 64; z++) {
                for (int x = 0; x < 64; x++) {
                    w.columns[z * 64 + x] = x - 32 < 2 ? 70.9F : 62.9F;
                }
            }
            w.columnsChanged = true;
            swim(w, -3.0, 0.0, 1.0, 0.45, 0.2, 180);
            check(q + "pool under the waterfall", slope(w, 12.0, 0.0, 0.0, 9.0), 0.0, 0.0);

            // The border swallows waves, and a push half outside the field is fine.
            w.reset(-32, -32);
            swim(w, 20.0, 31.5, 8.0, 0.55, 0.22, 120);
            long start = System.nanoTime();
            for (int i = 0; i < 600; i++) {
                w.step();
                w.writeSlopes();
            }
            System.out.printf("     %sstep and slopes: %.3f ms%n", q, (System.nanoTime() - start) * 1.0E-6 / 600);
            check(q + "left after ten seconds", slope(w, 0.0, 0.0, 0.0, 90.0), 0.0, 0.01);
        }
        if (failures > 0) {
            throw new AssertionError(failures + " checks failed");
        }
        System.out.println("PASS water ripples");
    }
}
