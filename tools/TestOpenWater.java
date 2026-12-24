import io.github.imcinq.puremetal.visual.OpenWater;
import io.github.imcinq.puremetal.visual.WaterShade;

/** Offline test of the open water search and the shade heights (pure Java): a lake, a ledge, one block overhead, a flooded cave next to a lake, a cave mouth. */
public final class TestOpenWater {
    interface Rock {
        boolean at(int x, int y, int z);
    }

    private static double open(final Rock rock, final int x, final int y, final int z) {
        OpenWater w = new OpenWater();
        w.search(new OpenWater.Cells() {
            @Override public boolean water(final int cx, final int cy, final int cz) {
                return cy < 63 && !rock.at(cx, cy, cz);
            }

            @Override public int sky(final int cx, final int cy, final int cz) {
                return cy >= 63 && !rock.at(cx, cy, cz) ? 15 : 0;
            }
        }, x, y, z);
        if (w.open > 0.0 && w.top != 63) {
            throw new AssertionError("surface at " + w.top);
        }
        return w.open;
    }

    private static void check(final String name, final double v, final double lo, final double hi) {
        System.out.printf("%-34s %.2f%n", name, v);
        if (v < lo || v > hi) {
            throw new AssertionError(name);
        }
    }

    public static void main(final String[] args) {
        check("open lake", open((x, y, z) -> false, 0, 50, 0), 1, 1);
        check("one block overhead", open((x, y, z) -> x == 0 && y == 55 && z == 0, 0, 50, 0), 1, 1);
        check("ledge, 8 blocks deep in", open((x, y, z) -> x > -8 && y == 55, 0, 50, 0), 1, 1);
        check("wall behind, ledge above", open((x, y, z) -> x > 1 || x > -5 && y == 52, 0, 50, 0), 1, 1);
        check("flooded cave under the lake", open((x, y, z) -> y > 52 && y < 56 || y < 48, 0, 50, 0), 0, 0);
        check("cave, lake behind rock", open((x, y, z) -> x > -4 && y > 52 || x >= -4 && x <= -3, 0, 50, 0), 0, 0);
        // Ice in the surface (sky light 14 in it) with holes of air in it, the camera under one of them: the surface is still that of the lake.
        for (int cx = -8; cx <= 8; cx++) {
            OpenWater w = new OpenWater();
            w.search(new OpenWater.Cells() {
                private boolean sheet(final int x, final int z) {
                    return Math.abs(x) <= 3 && Math.abs(z) <= 3;
                }

                @Override public boolean water(final int x, final int y, final int z) {
                    return y < 62 || y == 62 && !sheet(x, z);
                }

                @Override public int sky(final int x, final int y, final int z) {
                    return y >= 63 || y == 62 && sheet(x, z) && (x + z & 1) == 0 ? 15 : 14;
                }
            }, cx, 57, 0);
            if (w.open != 1.0 || w.top != 63) {
                throw new AssertionError("under a hole in the ice at " + cx + ": surface at " + w.top);
            }
        }
        System.out.println("holes in the ice                   ok");
        double last = 1.0;
        for (int d = 10; d <= 28; d += 3) {
            int edge = -d;
            double v = open((x, y, z) -> x > edge && y > 52, 0, 50, 0);
            check("cave mouth " + d + " blocks away", v, 0, last);
            if (last - v > 0.25) {
                throw new AssertionError("jump");
            }
            last = v;
        }
        check("deep in the cave", last, 0, 0);
        // A block of roof (top at 58) over x 0..9 in water up to 63, floor at 40, light from the +x side, one block sideways per two blocks up.
        float[] roof = new float[64 * 64];
        for (int i = 0; i < roof.length; i++) {
            roof[i] = (i & 63) < 10 ? 58.0F : 40.0F;
        }
        check("shade under the roof", WaterShade.height(roof, 64, 4, 9, 0.5, 0.0, 62.9F), 58, 58);
        check("light slants in under its edge", WaterShade.height(roof, 64, 12, 9, 0.5, 0.0, 62.9F), 40, 40);
        check("shade beside it", WaterShade.height(roof, 64, 62, 9, 0.5, 0.0, 62.9F), 54, 55);
        check("no shade far beside it", WaterShade.height(roof, 64, 50, 9, 0.5, 0.0, 62.9F), 40, 40);
        java.util.Arrays.fill(roof, 90.0F);
        check("land over the water", WaterShade.height(roof, 64, 4, 9, 0.5, 0.0, 62.9F), 63, 64);
        System.out.println("PASS");
    }
}
