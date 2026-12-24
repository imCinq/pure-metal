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
    /** Per height over the camera's block: columns with full sky light right over their water. */
    private final int[] votes = new int[HEIGHT + 1];

    public void search(final Cells cells, final int x, final int y, final int z) {
        this.open = 0.0;
        this.top = y;
        java.util.Arrays.fill(this.votes, 0);
        this.above = column(cells, x, y, z, 1.0);
        for (int[] d : DIRS) {
            double step = Math.sqrt(d[0] * d[0] + d[1] * d[1]) * 0.5;
            for (int i = 1; i * step <= REACH; i++) {
                double weight = Math.min(1.0, (REACH - i * step) / (REACH - FULL));
                if (weight <= this.open && i * step > FULL) {
                    break; // nothing further out can be better; closer by every column has a vote
                }
                int cx = x + Math.floorDiv(d[0] * i, 2), cz = z + Math.floorDiv(d[1] * i, 2);
                if (!cells.water(cx, y, cz)) {
                    break;
                }
                column(cells, cx, y, cz, weight);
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

    private int column(final Cells cells, final int x, final int y, final int z, final double weight) {
        int t = y;
        while (t < y + HEIGHT && cells.water(x, t, z)) {
            t++;
        }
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
