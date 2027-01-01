package io.github.imcinq.puremetal.lod;

import java.util.Arrays;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.core.Direction;
import org.joml.Vector3fc;

/**
 * Merges the visible block faces of a far section. Full faces next to each other in one plane, with the same textures and nearly the same tint and light,
 * become one rectangle of up to 16 by 16 blocks whose texture repeats once per block (see lod_repeat.glsl). The outline of the terrain does not change.
 *
 * <p>Faces that share a place (a grass side and its tinted overlay) are merged as one stack, so all of them get the same rectangle and the same depth.
 *
 * <p>The vanilla mesher uses {@link FaceMerger}, Sodium's uses SodiumFaceMerger. One instance per mesher thread; {@link #flush} has to run before the
 * section's layers are built.
 */
public abstract class FaceGrid<F> {
    /** -Dpuremetal.lodFaceMerge=false: far blocks merge only as 2x2x2 cells. */
    public static final boolean ENABLED = Boolean.parseBoolean(System.getProperty("puremetal.lodFaceMerge", "true"));
    /** Largest difference (0..255) between a corner's own shade and what the merged face shows there. */
    private static final int SHADE_TOLERANCE = Integer.getInteger("puremetal.lodShadeTolerance", 28);
    /** The same for block and sky light, in light coordinate units (16 per light level). */
    static final int LIGHT_TOLERANCE = Integer.getInteger("puremetal.lodLightTolerance", 24);
    private static final int TINT_TOLERANCE = 8;
    private static final int PLANES = 6 * 16;

    /** Per place of a plane: first record + 1, or 0. Index: direction, distance along its axis, then the two axes of the plane in x, y, z order. */
    private final int[] heads = new int[PLANES * 256];
    private final int[] planeCounts = new int[PLANES];
    private int count;
    private Object[] faces = new Object[1024];
    private byte[] outputs = new byte[1024];
    private int[] tints = new int[1024];
    /** Shade of the four corners, one byte each. Corner: 2 * (far along the plane's first axis) + (far along its second axis). */
    private int[] shades = new int[1024];
    /** Block light and sky light of the four corners, one byte each. */
    private long[] lights = new long[1024];
    private int[] next = new int[1024];

    /** Tells which faces look into filled space; null keeps every face. */
    protected CoarseMesher mesher;
    private final int[] corners = new int[4];
    protected final int[] cornerTint = new int[4];
    protected final int[] cornerShade = new int[4];
    protected final int[] cornerLight = new int[4];

    /** Drops whatever an interrupted build left behind. */
    protected void begin() {
        for (int plane = 0; plane < PLANES; plane++) {
            if (this.planeCounts[plane] != 0) {
                Arrays.fill(this.heads, plane * 256, plane * 256 + 256, 0);
                this.planeCounts[plane] = 0;
            }
        }
        Arrays.fill(this.faces, 0, this.count, null);
        this.count = 0;
    }

    /** Keeps one block face: {@code depth} along its axis, then its place (a, b) in the plane. */
    protected final void record(final byte output, final Direction d, final int depth, final int a, final int b, final F face, final int tint, final int shade, final long light) {
        int r = this.count++;
        if (r == this.faces.length) {
            int size = r * 2;
            this.faces = Arrays.copyOf(this.faces, size);
            this.outputs = Arrays.copyOf(this.outputs, size);
            this.tints = Arrays.copyOf(this.tints, size);
            this.shades = Arrays.copyOf(this.shades, size);
            this.lights = Arrays.copyOf(this.lights, size);
            this.next = Arrays.copyOf(this.next, size);
        }
        this.faces[r] = face;
        this.outputs[r] = output;
        this.tints[r] = tint;
        this.shades[r] = shade;
        this.lights[r] = light;
        this.next[r] = 0;
        int plane = d.ordinal() * 16 + depth;
        this.planeCounts[plane]++;
        int place = plane * 256 + a * 16 + b;
        int at = this.heads[place];
        if (at == 0) {
            this.heads[place] = r + 1;
            return;
        }
        // Keep the order in which the block drew them.
        while (this.next[at - 1] != 0) {
            at = this.next[at - 1];
        }
        this.next[at - 1] = r + 1;
    }

    /** Writes the merged faces. */
    public final void flush() {
        for (int plane = 0; plane < PLANES; plane++) {
            if (this.planeCounts[plane] == 0) {
                continue;
            }
            Direction d = Direction.values()[plane >> 4];
            int base = plane * 256;
            for (int a = 0; a < 16; a++) {
                for (int b = 0; b < 16; b++) {
                    if (this.heads[base + a * 16 + b] == 0) {
                        continue;
                    }
                    int h = 1;
                    while (b + h < 16 && this.matches(base, a, b, a, b + h) && this.shadesFit(base, a, b, 1, h + 1)) {
                        h++;
                    }
                    int w = 1;
                    while (a + w < 16 && this.rowMatches(base, a, b, a + w, h) && this.shadesFit(base, a, b, w + 1, h)) {
                        w++;
                    }
                    this.emit(d, plane & 15, base, a, b, w, h);
                    for (int i = 0; i < w; i++) {
                        Arrays.fill(this.heads, base + (a + i) * 16 + b, base + (a + i) * 16 + b + h, 0);
                    }
                }
            }
            this.planeCounts[plane] = 0;
        }
        this.begin();
    }

    private boolean rowMatches(final int base, final int a, final int b, final int row, final int h) {
        for (int i = 0; i < h; i++) {
            if (!this.matches(base, a, b, row, b + i)) {
                return false;
            }
        }
        return true;
    }

    /** Do two places show the same textures in nearly the same colors? */
    @SuppressWarnings("unchecked")
    private boolean matches(final int base, final int a0, final int b0, final int a1, final int b1) {
        int p = this.heads[base + a0 * 16 + b0];
        int q = this.heads[base + a1 * 16 + b1];
        while (p != 0 && q != 0) {
            Object x = this.faces[p - 1];
            Object y = this.faces[q - 1];
            if (this.outputs[p - 1] != this.outputs[q - 1] || !near(this.tints[p - 1], this.tints[q - 1])
                || x != y && !this.sameLook((F) x, (F) y)) {
                return false;
            }
            p = this.next[p - 1];
            q = this.next[q - 1];
        }
        return p == q;
    }

    public static boolean near(final int a, final int b) {
        return a == b || Math.abs((a >> 16 & 0xFF) - (b >> 16 & 0xFF)) <= TINT_TOLERANCE
            && Math.abs((a >> 8 & 0xFF) - (b >> 8 & 0xFF)) <= TINT_TOLERANCE && Math.abs((a & 0xFF) - (b & 0xFF)) <= TINT_TOLERANCE;
    }

    /** Is the light of every face in the rectangle close to what its four outer corners give? */
    private boolean shadesFit(final int base, final int a, final int b, final int w, final int h) {
        int s0 = 0;
        long l0 = 0L;
        for (int corner = 0; corner < 4; corner++) {
            int r = this.heads[base + (a + (corner >> 1) * (w - 1)) * 16 + b + (corner & 1) * (h - 1)] - 1;
            s0 |= (this.shades[r] >>> corner * 8 & 0xFF) << corner * 8;
            l0 |= (this.lights[r] >>> corner * 16 & 0xFFFFL) << corner * 16;
        }
        boolean flat = s0 == Integer.rotateLeft(s0, 8) && l0 == Long.rotateLeft(l0, 16);
        int area = w * h;
        for (int i = 0; i < w; i++) {
            for (int j = 0; j < h; j++) {
                int r = this.heads[base + (a + i) * 16 + b + j] - 1;
                int s = this.shades[r];
                long l = this.lights[r];
                if (flat && s == s0 && l == l0) {
                    continue;
                }
                for (int corner = 0; corner < 4; corner++) {
                    int u = i + (corner >> 1);
                    int v = j + (corner & 1);
                    int w0 = (w - u) * (h - v), w1 = (w - u) * v, w2 = u * (h - v), w3 = u * v;
                    int shade = (s0 & 0xFF) * w0 + (s0 >>> 8 & 0xFF) * w1 + (s0 >>> 16 & 0xFF) * w2 + (s0 >>> 24) * w3;
                    if (Math.abs(shade - (s >>> corner * 8 & 0xFF) * area) > SHADE_TOLERANCE * area) {
                        return false;
                    }
                    int own = (int) (l >>> corner * 16) & 0xFFFF;
                    for (int part = 0; part < 16; part += 8) {
                        int light = (int) (l0 >>> part & 0xFF) * w0 + (int) (l0 >>> 16 + part & 0xFF) * w1
                            + (int) (l0 >>> 32 + part & 0xFF) * w2 + (int) (l0 >>> 48 + part & 0xFF) * w3;
                        if (Math.abs(light - (own >>> part & 0xFF) * area) > LIGHT_TOLERANCE * area) {
                            return false;
                        }
                    }
                }
            }
        }
        return true;
    }

    @SuppressWarnings("unchecked")
    private void emit(final Direction d, final int depth, final int base, final int a, final int b, final int w, final int h) {
        int axis = d.getAxis().ordinal();
        int x = axis == 0 ? depth : a;
        int y = axis == 1 ? depth : axis == 0 ? a : b;
        int z = axis == 2 ? depth : b;
        for (int corner = 0; corner < 4; corner++) {
            this.corners[corner] = this.heads[base + (a + (corner >> 1) * (w - 1)) * 16 + b + (corner & 1) * (h - 1)];
        }
        while (this.corners[0] != 0) {
            int r = this.corners[0] - 1;
            for (int corner = 0; corner < 4; corner++) {
                int from = this.corners[corner] - 1;
                int light = (int) (this.lights[from] >>> corner * 16) & 0xFFFF;
                this.cornerTint[corner] = this.tints[from];
                this.cornerShade[corner] = this.shades[from] >>> corner * 8 & 0xFF;
                this.cornerLight[corner] = light & 0xFF | light >>> 8 << 16;
                this.corners[corner] = this.next[from];
            }
            this.write(this.outputs[r], (F) this.faces[r], x, y, z, w, h);
        }
    }

    /** Do two faces show the same texture in the same layer? */
    protected abstract boolean sameLook(F a, F b);

    /** Draws a face of {@code w} by {@code h} blocks at block (x, y, z); its colors and light are in the corner arrays. */
    protected abstract void write(byte output, F face, int x, int y, int z, int w, int h);

    /** Keeps a dark face of the block at (x, y, z), which closes filled space (CoarseMesher). */
    protected abstract void recordDark(Direction d, int x, int y, int z, BakedQuad quad, int shade);

    protected final void recordDark(final byte output, final Direction d, final int x, final int y, final int z, final F face, final int shade) {
        int axis = d.getAxis().ordinal();
        this.record(output, d, axis == 0 ? x : axis == 1 ? y : z, axis == 0 ? y : x, axis == 2 ? y : z, face, -1, shade * 0x01010101, 0L);
    }

    /** Splits a merged 2x2 leaf cell side into its four block faces, so it can join its neighbors. Shade and light are per corner. */
    protected final void recordCell(final byte output, final Direction d, final int x, final int y, final int z, final F face, final int tint, final int[] shades, final int[] lights) {
        int axis = d.getAxis().ordinal();
        int depth = (axis == 0 ? x : axis == 1 ? y : z) + (d.getAxisDirection() == Direction.AxisDirection.POSITIVE ? 1 : 0);
        int a = axis == 0 ? y : x;
        int b = axis == 2 ? y : z;
        for (int part = 0; part < 4; part++) {
            int packedShade = 0;
            long packedLight = 0L;
            for (int corner = 0; corner < 4; corner++) {
                int u = (part >> 1) + (corner >> 1);
                int v = (part & 1) + (corner & 1);
                packedShade |= middle(shades, 0, u, v) << corner * 8;
                packedLight |= (long) (middle(lights, 0, u, v) | middle(lights, 16, u, v) << 8) << corner * 16;
            }
            this.record(output, d, depth, a + (part >> 1), b + (part & 1), face, tint, packedShade, packedLight);
        }
    }

    /** Bilinear value at (u, v) halves of a cell side, of the byte at {@code shift}. */
    private static int middle(final int[] c, final int shift, final int u, final int v) {
        return ((c[0] >>> shift & 0xFF) * (2 - u) * (2 - v) + (c[1] >>> shift & 0xFF) * (2 - u) * v
            + (c[2] >>> shift & 0xFF) * u * (2 - v) + (c[3] >>> shift & 0xFF) * u * v) / 4;
    }

    /** 2 * (far along the plane's first axis) + (far along its second axis), for a position inside one block face. */
    protected static int corner(final Direction d, final Vector3fc p) {
        int axis = d.getAxis().ordinal();
        return (p.get(axis == 0 ? 1 : 0) > 0.5F ? 2 : 0) | (p.get(axis == 2 ? 1 : 2) > 0.5F ? 1 : 0);
    }
}
