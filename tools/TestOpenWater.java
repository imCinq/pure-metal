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
            w.searchColumn(new OpenWater.Cells() {
                private boolean sheet(final int x, final int z) {
                    return Math.abs(x) <= 3 && Math.abs(z) <= 3;
                }

                @Override public boolean water(final int x, final int y, final int z) {
                    return y < 62 || y == 62 && !sheet(x, z);
                }

                @Override public int sky(final int x, final int y, final int z) {
                    return y >= 63 || y == 62 && sheet(x, z) && (x + z & 1) == 0 ? 15 : 14;
                }
            }, cx, 57, 0, 63);
            if (w.open != 1.0 || w.top != 63) {
                throw new AssertionError("under a hole in the ice at " + cx + ": surface at " + w.top);
            }
        }
        System.out.println("holes in the ice                   ok");
        OpenWater wall = new OpenWater();
        // A deep lake and a sealed flooded shaft both extend past the scan
        // limit. Neither has a vertical face exposed to air.
        for (int surface : new int[] {63, 45}) {
            OpenWater.Cells deep = new OpenWater.Cells() {
                @Override public boolean water(int x, int y, int z) {
                    return y >= -60 && y < surface;
                }

                @Override public int sky(int x, int y, int z) {
                    return y >= 63 ? 15 : 0;
                }
            };
            for (int depth : new int[] {63, 64, 65, 66, 100, 65, 64, 63}) {
                wall.searchColumn(deep, 0, surface - depth, 0, 63);
                if (wall.hasWall() || wall.insideSheet() || wall.above != surface
                        || (surface == 63 ? wall.open != 1.0 || wall.top != 63 : wall.open != 0.0)) {
                    throw new AssertionError("incorrect water surface at depth " + depth + " under " + surface);
                }
            }
        }
        System.out.println("deep lake and flooded shaft crossings ok");
        OpenWater.Cells lake = new OpenWater.Cells() {
            @Override public boolean water(int x, int y, int z) {
                return y < 63 || x == 0 && y < 107;
            }

            @Override public int sky(int x, int y, int z) {
                return water(x, y, z) ? 12 : 15;
            }
        };
        for (int y = 61; y <= 63; y++) {
            wall.search(lake, 0, y, 0);
            check("water wall above lake at " + y, wall.top, 63, 63);
            check("top of the wall", wall.above, 107, 107);
        }
        // A broad wall has no exposed lake in any adjacent column. The
        // camera can rise through multiple blocks before leaving the wall.
        OpenWater.Cells broad = new OpenWater.Cells() {
            @Override public boolean water(int x, int y, int z) {
                return y < 63 || Math.abs(x) <= 2 && y < 180;
            }

            @Override public int sky(int x, int y, int z) {
                return water(x, y, z) ? 0 : 15;
            }
        };
        for (int y = 62; y < 180; y++) {
            wall.search(broad, 0, y, 0);
            if (!wall.hasWall()) throw new AssertionError("missing lake wall at " + y);
            check("wide waterfall at " + y, wall.top, 63, 63);
        }
        // Hold x/z fixed and cross both the fractional surface and the
        // integer block boundary, including the old 64-block scan limit.
        for (OpenWater.Cells column : new OpenWater.Cells[] {lake, broad}) {
            for (double eye : new double[] {55, 61.99, 62.888, 62.890, 63, 64, 80, 64, 63, 62.890, 62.888, 61.99, 55}) {
                wall.searchColumn(column, 0, (int)Math.floor(eye), 0, 63);
                if (!wall.insideSheet() || wall.top != 63) throw new AssertionError("sheet changed at " + eye);
            }
            wall.searchColumn(column, 4, 60, 0, 63);
            if (wall.insideSheet() || wall.top != 63) throw new AssertionError("adjacent lake lost refraction");
        }
        System.out.println("vertical sheet crossings and adjacent lake ok");
        // A freestanding diagonal sheet over stepped land. There is no
        // horizontal pool and the top moves in and out of the scan range.
        OpenWater.Cells sheet = new OpenWater.Cells() {
            @Override public boolean water(int x, int y, int z) {
                return Math.abs(x + z) <= 4 && y >= 67 + Math.floorMod(x, 3) && y < 190;
            }
            @Override public int sky(int x, int y, int z) {
                return y >= 67 + Math.floorMod(x, 3) && !water(x, y, z) ? 15 : 0;
            }
        };
        for (int y = 69; y < 190; y++) {
            wall.searchColumn(sheet, 0, y, 0, 63);
            if (!wall.standaloneWall()) throw new AssertionError("lost exposed wall at " + y);
        }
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
        java.util.Arrays.fill(roof, 70.0F);
        roof[9 * 64 + 8] = 90.0F;
        check("hill blocks low sun above lake", WaterShade.height(roof, 64, 4, 9, 2, 0, Float.POSITIVE_INFINITY), 88, 88);
        check("hill behind sheet", WaterShade.height(roof, 64, 4, 9, -2, 0, Float.POSITIVE_INFINITY), 70, 70);
        System.out.println("PASS");
    }
}
