package io.github.imcinq.puremetal.visual;

/**
 * Finds the water surface around the camera. One look straight up is not enough: a single block overhead would hide the surface of a lake. So it also
 * walks sideways through the connected water and looks up from there. Water behind rock does not count. Where the sun gets to is up to WaterFloor. No Minecraft classes.
 */
public final class OpenWater {
    /** The world as this search sees it. */
    public interface Cells {
        boolean water(int x, int y, int z);

        /** Sky light 0..15. */
        int sky(int x, int y, int z);
    }

    private static final int REACH = 26;
    /** Open water up to this far away counts in full, from there it fades out until {@link #REACH}. */
    private static final int FULL = 12;
    private static final int HEIGHT = 64;
    private static final int[][] DIRS = {
        {2, 0}, {2, 1}, {2, 2}, {1, 2}, {0, 2}, {-1, 2}, {-2, 2}, {-2, 1}, {-2, 0}, {-2, -1}, {-2, -2}, {-1, -2}, {0, -2}, {1, -2}, {2, -2}, {2, -1}
    };

    /** 0 (closed in) to 1 (open sky over the water here or close by). */
    public double open;
    /**
     * The first block over the water, at the height most columns under the open sky around here agree on: a hole in the ice or a block taken out of the surface has
     * its own, lower one, and swimming under it moved the whole surface. Without such a column that of the best one. Only meaningful when {@link #open} is above 0. */
    public int top;
    /** The first block over the water straight above the camera. */
    public int above;
    private int highest;
    private boolean exposedSide;

    private boolean risesAboveLake() {
        return open > 0.0 && highest >= top + 3;
    }

    public boolean standaloneWall() {
        return exposedSide && !risesAboveLake();
    }

    public boolean hasWall() {
        return exposedSide || risesAboveLake();
    }

    /** The water directly overhead continues through the basin surface. */
    public boolean insideSheet() {
        return standaloneWall() || (risesAboveLake() && above > top + 1);
    }

    /** Sample the same cross section on either side of the waterline.
     * Stop at the first gap so a cave cannot inherit the lake above it. */
    public void searchColumn(Cells cells, int x, int y, int z, int seaLevel) {
        int anchor = y;
        if (cells.water(x, y, z)) {
            while (anchor > seaLevel - 1 && cells.water(x, anchor - 1, z)) anchor--;
            while (anchor < seaLevel - 1 && cells.water(x, anchor + 1, z)) anchor++;
        }
        if (anchor <= seaLevel - 1) {
            if (anchor == seaLevel - 1 && cells.water(x, seaLevel, z)) {
                // Start inside a rising column so the basin probe visits sea level.
                anchor = seaLevel;
            } else {
                // Stay at eye level unless the first dry cell is beyond the
                // scan. Only move through water already traced above the eye.
                anchor = Math.max(y, anchor + 1 - HEIGHT);
            }
        }
        search(cells, x, anchor, z);
        // A broad column may fill the entire search radius. The scan limit
        // is not a surface and must never become the ceiling for shafts.
        if (anchor >= seaLevel && above == anchor + HEIGHT && cells.water(x, above, z) && open == 0.0) exposedSide = true;
    }

    /** Per height over the camera's block: columns with full sky light right over their water. */
    private final int[] votes = new int[HEIGHT + 1];

    public void search(final Cells cells, final int x, final int y, final int z) {
        this.open = 0.0;
        this.top = y;
        this.highest = y;
        exposedSide = false;
        java.util.Arrays.fill(this.votes, 0);
        this.above = column(cells, x, y, z, 1.0);
        boolean edge = false;
        for (int[] d : DIRS) {
            double step = Math.sqrt(d[0] * d[0] + d[1] * d[1]) * 0.5;
            int lastX = x, lastZ = z;
            for (int i = 1; i * step <= REACH; i++) {
                double weight = Math.min(1.0, (REACH - i * step) / (REACH - FULL));
                if (weight <= this.open && i * step > FULL) {
                    break; // nothing further out can be better; closer by every column has a vote
                }
                int cx = x + Math.floorDiv(d[0] * i, 2), cz = z + Math.floorDiv(d[1] * i, 2);
                if (!cells.water(cx, y, cz)) {
                    edge |= i * step <= FULL;
                    // Over land a sheet has an exposed edge but no lake to vote
                    // for. Check the same edge above or below the eye as well.
                    if (!exposedSide && i * step <= FULL && above > y) {
                        // A bank can cover the bottom of the sheet. Probe above
                        // it as well, without mistaking a normal shoreline for air.
                        int start = cells.sky(cx, y, cz) >= 14 ? y : y + 3;
                        if (start == y || exposed(cells, lastX, lastZ, cx, cz, start)) {
                            exposedSide = exposed(cells, lastX, lastZ, cx, cz, start + 3)
                                || (start == y && exposed(cells, lastX, lastZ, cx, cz, y - 3));
                        }
                    }
                    break;
                }
                column(cells, cx, y, cz, weight);
                lastX = cx;
                lastZ = cz;
            }
        }
        // A wall can be several blocks thick and continue beyond the
        // vertical search limit. Follow connected water down to its basin.
        if (this.above > y && (this.above > y + 3 || edge)) {
            for (int level = y; level > y - 256 && cells.water(x, level - 1, z); level--) {
                int lake = 0;
                for (int i = 0; i < DIRS.length; i += 4) {
                    int dx = DIRS[i][0] / 2, dz = DIRS[i][1] / 2;
                    for (int r = 1; r <= FULL; r++) {
                        int cx = x + r * dx, cz = z + r * dz;
                        if (!cells.water(cx, level - 1, cz)) break;
                        if (cells.water(cx, level, cz)) continue;
                        if (cells.sky(cx, level, cz) < 15) break;
                        if (++lake >= 2) {
                            this.open = 1.0;
                            this.top = level;
                            return;
                        }
                    }
                }
            }
        }
        int most = 0;
        for (int i = 0; i <= HEIGHT; i++) {
            if (this.votes[i] > 0 && this.votes[i] >= most) {
                most = this.votes[i];
                this.top = y + i;
            }
        }
    }

    private static boolean exposed(Cells cells, int x, int z, int outsideX, int outsideZ, int y) {
        return cells.water(x, y, z) && !cells.water(outsideX, y, outsideZ) && cells.sky(outsideX, y, outsideZ) >= 14;
    }

    private int column(final Cells cells, final int x, final int y, final int z, final double weight) {
        int t = y;
        while (t < y + HEIGHT && cells.water(x, t, z)) {
            t++;
        }
        if (weight == 1.0) this.highest = Math.max(this.highest, t);
        if (t == y + HEIGHT && cells.water(x, t, z)) return t;
        int sky = cells.sky(x, t, z);
        if (sky >= 15 && weight >= 1.0) {
            this.votes[t - y]++;
        }
        double value = weight * sky / 15.0;
        if (value > this.open) {
            this.open = value;
            this.top = t;
        }
        return t;
    }
}
