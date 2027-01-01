package io.github.imcinq.puremetal.visual;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.ShortBuffer;
import java.util.Arrays;

/**
 * The ripples swimming players, mobs and boats leave on the water: a height field of {@link #SPAN} x {@link #SPAN} blocks that follows the wave equation in fixed
 * steps. Something moving through the surface lifts the water where it was and lowers it where it is now; the rings and the wake follow from that. Banks reflect the
 * waves, the border of the field swallows them. The result is the slope of the surface (pairs of half floats) for the water shader. No Minecraft classes, one thread at
 * a time.
 */
public final class WaterRipples {
    public static final int SPAN = 64;
    public static final double STEP = 1.0 / 60.0;
    /** Blocks per second: a slow swimmer pushes rings ahead, a boat is faster than its waves and draws a V. */
    private static final double SPEED = 2.0;
    /** Share of its motion a wave keeps per step: rings halve in about a second and a half. */
    private static final float KEEP = 0.987F;
    /** The steepest slope, approached softly. */
    public static final float SLOPE_MAX = 0.50F;
    /** Below this the water counts as still. */
    private static final float STILL = 0.0015F;
    private static final int BORDER = 5;

    /** Columns of the field, row by row: not known yet, no water, or the height of the surface. */
    public static final float UNKNOWN = Float.NaN;
    public static final float DRY = Float.NEGATIVE_INFINITY;
    public final float[] columns = new float[SPAN * SPAN];
    public boolean columnsChanged = true;

    public final int cells;
    public final int size;
    /** The half float slopes of the last {@link #writeSlopes}, x then z. */
    public final ByteBuffer data;
    private final ShortBuffer shorts;
    private final short[] row;
    private float[] height;
    private float[] before;
    /** 1 over water and 0 over land, the number of neighbors that are water, and what a wave keeps here (0 on land, falling off at the border). */
    private final float[] wet;
    private final float[] around;
    private final float[] open;
    private final float[] weightX;
    private final float[] weightZ;
    /** World block of the field's corner. */
    public int originX;
    public int originZ;

    /** {@code cells} per block: 4 on High, 8 on Ultra. */
    public WaterRipples(final int cells) {
        this.cells = cells;
        size = SPAN * cells;
        int n = size * size;
        height = new float[n];
        before = new float[n];
        wet = new float[n];
        around = new float[n];
        open = new float[n];
        weightX = new float[size];
        weightZ = new float[size];
        row = new short[size * 2];
        data = ByteBuffer.allocateDirect(n * 4).order(ByteOrder.nativeOrder());
        shorts = data.asShortBuffer();
        Arrays.fill(columns, UNKNOWN);
    }

    /** Still water everywhere around a new corner. */
    public void reset(final int x, final int z) {
        originX = x;
        originZ = z;
        Arrays.fill(height, 0.0F);
        Arrays.fill(before, 0.0F);
        Arrays.fill(columns, UNKNOWN);
        columnsChanged = true;
    }

    /** Moves the field to another corner; the waves stay where they are in the world. */
    public void move(final int x, final int z) {
        int dx = x - originX, dz = z - originZ;
        if (Math.abs(dx) >= SPAN || Math.abs(dz) >= SPAN) {
            reset(x, z);
            return;
        }
        shift(height, size, dx * cells, dz * cells, 0.0F);
        shift(before, size, dx * cells, dz * cells, 0.0F);
        shift(columns, SPAN, dx, dz, UNKNOWN);
        originX = x;
        originZ = z;
        columnsChanged = true;
    }

    private static void shift(final float[] a, final int n, final int dx, final int dz, final float fill) {
        int from = Math.max(dx, 0), to = Math.max(-dx, 0), length = n - Math.abs(dx);
        for (int i = 0; i < n; i++) {
            int z = dz >= 0 ? i : n - 1 - i, s = z + dz;
            if (s < 0 || s >= n) {
                Arrays.fill(a, z * n, z * n + n, fill);
                continue;
            }
            System.arraycopy(a, s * n + from, a, z * n + to, length);
            Arrays.fill(a, z * n + (dx > 0 ? length : 0), z * n + (dx > 0 ? n : to), fill);
        }
    }

    /** Waves do not pass from a lake to the pool under its waterfall: a column next to a much higher surface counts as land. */
    private boolean water(final int x, final int z) {
        float y = columns[z * SPAN + x];
        if (y == DRY) {
            return false;
        }
        return Float.isNaN(y) || !(x > 0 && columns[z * SPAN + x - 1] > y + 1.0F || x < SPAN - 1 && columns[z * SPAN + x + 1] > y + 1.0F
            || z > 0 && columns[(z - 1) * SPAN + x] > y + 1.0F || z < SPAN - 1 && columns[(z + 1) * SPAN + x] > y + 1.0F);
    }

    private void rebuild() {
        int n = size;
        for (int z = 0; z < SPAN; z++) {
            for (int x = 0; x < SPAN; x++) {
                float w = water(x, z) ? 1.0F : 0.0F;
                for (int i = 0; i < cells; i++) {
                    int at = (z * cells + i) * n + x * cells;
                    Arrays.fill(wet, at, at + cells, w);
                }
            }
        }
        int border = BORDER * cells;
        for (int z = 1; z < n - 1; z++) {
            for (int x = 1; x < n - 1; x++) {
                int i = z * n + x;
                around[i] = wet[i - 1] + wet[i + 1] + wet[i - n] + wet[i + n];
                int edge = Math.min(Math.min(x, n - 1 - x), Math.min(z, n - 1 - z));
                float d = edge >= border ? 0.0F : 1.0F - (float)edge / border;
                open[i] = wet[i] * (1.0F - 0.15F * d * d);
            }
        }
    }

    /** One step of {@link #STEP} seconds. */
    public void step() {
        if (columnsChanged) {
            columnsChanged = false;
            rebuild();
        }
        float[] h = height, p = before, s = around, o = open;
        int n = size;
        float k = (float)(SPEED * STEP * cells * (SPEED * STEP * cells));
        for (int z = 1; z < n - 1; z++) {
            int r = z * n;
            for (int i = r + 1; i < r + n - 1; i++) {
                p[i] = o[i] * (h[i] + (h[i] - p[i]) * KEEP + k * (h[i - 1] + h[i + 1] + h[i - n] + h[i + n] - s[i] * h[i]));
            }
        }
        height = p;
        before = h;
    }

    /** Raises the water around a world position by a smooth bump ({@code amount} blocks high, negative: a dent) without giving it speed. */
    public void push(final double x, final double z, final double radius, final double amount) {
        double s = Math.max(radius, 1.6 / cells), cx = (x - originX) * cells - 0.5, cz = (z - originZ) * cells - 0.5, c = s * cells;
        int reach = (int)Math.ceil(3.0 * c);
        int x0 = Math.max((int)Math.floor(cx) - reach, 1), x1 = Math.min((int)Math.floor(cx) + reach, size - 2);
        int z0 = Math.max((int)Math.floor(cz) - reach, 1), z1 = Math.min((int)Math.floor(cz) + reach, size - 2);
        if (amount == 0.0 || x0 > x1 || z0 > z1) {
            return;
        }
        for (int i = x0; i <= x1; i++) {
            weightX[i] = (float)Math.exp(-0.5 * (i - cx) * (i - cx) / (c * c));
        }
        for (int i = z0; i <= z1; i++) {
            weightZ[i] = (float)(amount * Math.exp(-0.5 * (i - cz) * (i - cz) / (c * c)));
        }
        for (int j = z0; j <= z1; j++) {
            for (int i = x0; i <= x1; i++) {
                int at = j * size + i;
                float a = weightX[i] * weightZ[j] * wet[at];
                height[at] += a;
                before[at] += a;
            }
        }
    }

    /** Writes the slopes to {@link #data}; false when the water is still everywhere. */
    public boolean writeSlopes() {
        float[] h = height, w = wet;
        int n = size;
        float half = cells * 0.5F, limit = 1.0F / (SLOPE_MAX * SLOPE_MAX), most = 0.0F;
        Arrays.fill(row, (short)0);
        shorts.put(0, row);
        shorts.put((n - 1) * n * 2, row);
        for (int z = 1; z < n - 1; z++) {
            int r = z * n;
            for (int x = 1; x < n - 1; x++) {
                int i = r + x;
                // A neighbor on land stands as high as the water here, or every bank would be a step.
                float c = h[i], gx = (h[i + 1] - h[i - 1] + (w[i - 1] - w[i + 1]) * c) * half, gz = (h[i + n] - h[i - n] + (w[i - n] - w[i + n]) * c) * half;
                float g = gx * gx + gz * gz, soft = (float)(1.0 / Math.sqrt(1.0F + g * limit)) * w[i];
                most = Math.max(most, g * w[i]); // land shows no waves: water at rest a little off its level must not count there
                row[2 * x] = Float.floatToFloat16(gx * soft);
                row[2 * x + 1] = Float.floatToFloat16(gz * soft);
            }
            shorts.put(r * 2, row);
        }
        return most > STILL * STILL;
    }

    /** Height over the still water at a world position (tests). */
    public float heightAt(final double x, final double z) {
        return height[(int)Math.floor((z - originZ) * cells) * size + (int)Math.floor((x - originX) * cells)];
    }
}
