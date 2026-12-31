package io.github.imcinq.puremetal.lod;

import com.mojang.blaze3d.vertex.QuadInstance;
import java.util.Arrays;
import java.util.IdentityHashMap;
import net.minecraft.client.renderer.block.BlockQuadOutput;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.core.Direction;
import org.joml.Vector3f;
import org.joml.Vector3fc;

/**
 * Merges the visible block faces of a far section (vanilla mesher). Full faces next to each other in one plane, with the same textures and nearly the same
 * tint and light, become one rectangle of up to 16 by 16 blocks whose texture repeats once per block (see lod_repeat.glsl). The outline of the terrain does
 * not change. Everything else passes through as it is.
 *
 * <p>Faces that share a place (a grass side and its tinted overlay) are merged as one stack, so all of them get the same rectangle and the same depth.
 *
 * <p>One instance per mesher thread. {@link #flush} has to run before the section's layers are built.
 */
public final class FaceMerger {
    /** Largest difference (0..255) between a corner's own shade and what the merged face shows there. */
    private static final int SHADE_TOLERANCE = Integer.getInteger("puremetal.lodShadeTolerance", 28);
    /** The same for block and sky light, in light coordinate units (16 per light level). */
    static final int LIGHT_TOLERANCE = Integer.getInteger("puremetal.lodLightTolerance", 24);
    private static final int TINT_TOLERANCE = 8;
    private static final int MAX_CACHED_QUADS = 256;
    private static final int PLANES = 6 * 16;

    /** Per place of a plane: first record + 1, or 0. Index: direction, distance along its axis, then the two axes of the plane in x, y, z order. */
    private final int[] heads = new int[PLANES * 256];
    private final int[] planeCounts = new int[PLANES];
    private int count;
    private BakedQuad[] quads = new BakedQuad[1024];
    private byte[] outputs = new byte[1024];
    private int[] tints = new int[1024];
    /** Shade of the four corners, one byte each. Corner: 2 * (far along the plane's first axis) + (far along its second axis). */
    private int[] shades = new int[1024];
    /** Block light and sky light of the four corners, one byte each. */
    private long[] lights = new long[1024];
    private int[] next = new int[1024];

    private final BlockQuadOutput[] targets = new BlockQuadOutput[2];
    private final BlockQuadOutput[] collectors = new BlockQuadOutput[2];
    private final IdentityHashMap<BakedQuad, Boolean> eligible = new IdentityHashMap<>();
    private final IdentityHashMap<BakedQuad, BakedQuad[]> scaled = new IdentityHashMap<>();
    private final QuadInstance instance = new QuadInstance();
    private final int[] corners = new int[4];

    /** Drops whatever an interrupted build left behind. */
    void begin() {
        for (int plane = 0; plane < PLANES; plane++) {
            if (this.planeCounts[plane] != 0) {
                Arrays.fill(this.heads, plane * 256, plane * 256 + 256, 0);
                this.planeCounts[plane] = 0;
            }
        }
        Arrays.fill(this.quads, 0, this.count, null);
        this.count = 0;
        Arrays.fill(this.targets, null);
        Arrays.fill(this.collectors, null);
    }

    /** An output that keeps mergeable faces back until {@link #flush} and passes everything else on to {@code target}. */
    public BlockQuadOutput collect(final BlockQuadOutput target) {
        for (int i = 0; i < this.targets.length; i++) {
            if (this.targets[i] == target) {
                return this.collectors[i];
            }
            if (this.targets[i] == null) {
                byte index = (byte) i;
                this.targets[i] = target;
                return this.collectors[i] = (x, y, z, quad, light) -> {
                    if (!this.add(index, x, y, z, quad, light)) {
                        target.put(x, y, z, quad, light);
                    }
                };
            }
        }
        return target;
    }

    private boolean add(final byte output, final float fx, final float fy, final float fz, final BakedQuad quad, final QuadInstance light) {
        int x = (int) fx, y = (int) fy, z = (int) fz;
        if (x != fx || y != fy || z != fz || (x | y | z) < 0 || x > 15 || y > 15 || z > 15 || !this.isEligible(quad)) {
            return false;
        }
        Direction d = quad.direction();
        int axis = d.getAxis().ordinal();
        int first = axis == 0 ? 1 : 0;
        int second = axis == 2 ? 1 : 2;
        int shade = 0;
        long lit = 0L;
        for (int v = 0; v < 4; v++) {
            Vector3fc p = quad.position(v);
            int corner = (p.get(first) > 0.5F ? 2 : 0) | (p.get(second) > 0.5F ? 1 : 0);
            shade |= (light.getBrightness(v) & 0xFF) << corner * 8;
            int coords = light.getLightCoords(v);
            lit |= (long) (coords & 0xFF | (coords >>> 16 & 0xFF) << 8) << corner * 16;
        }
        this.record(output, d, axis == 0 ? x : axis == 1 ? y : z, first == 0 ? x : y, second == 1 ? y : z, quad, light.getColor(), shade, lit);
        return true;
    }

    private void record(final byte output, final Direction d, final int depth, final int a, final int b, final BakedQuad quad, final int tint, final int shade, final long light) {
        int r = this.count++;
        if (r == this.quads.length) {
            int size = r * 2;
            this.quads = Arrays.copyOf(this.quads, size);
            this.outputs = Arrays.copyOf(this.outputs, size);
            this.tints = Arrays.copyOf(this.tints, size);
            this.shades = Arrays.copyOf(this.shades, size);
            this.lights = Arrays.copyOf(this.lights, size);
            this.next = Arrays.copyOf(this.next, size);
        }
        this.quads[r] = quad;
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

    /** A full face whose texture is one whole sprite, so it can repeat. */
    private boolean isEligible(final BakedQuad quad) {
        Boolean known = this.eligible.get(quad);
        if (known == null) {
            BakedQuad.MaterialInfo material = quad.materialInfo();
            known = material != null && material.lightEmission() == 0 && !material.layer().translucent()
                && CoarseMesher.isFullFace(quad, quad.direction()) && LodTextureRepeat.eligible(quad);
            if (this.eligible.size() >= MAX_CACHED_QUADS * 4) {
                this.eligible.clear();
            }
            this.eligible.put(quad, known);
        }
        return known;
    }

    /** Writes the merged faces. */
    public void flush() {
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
    private boolean matches(final int base, final int a0, final int b0, final int a1, final int b1) {
        int p = this.heads[base + a0 * 16 + b0];
        int q = this.heads[base + a1 * 16 + b1];
        while (p != 0 && q != 0) {
            BakedQuad x = this.quads[p - 1];
            BakedQuad y = this.quads[q - 1];
            if (this.outputs[p - 1] != this.outputs[q - 1] || !near(this.tints[p - 1], this.tints[q - 1])
                || x != y && (x.materialInfo().sprite() != y.materialInfo().sprite() || x.materialInfo().layer() != y.materialInfo().layer())) {
                return false;
            }
            p = this.next[p - 1];
            q = this.next[q - 1];
        }
        return p == q;
    }

    static boolean near(final int a, final int b) {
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

    private void emit(final Direction d, final int depth, final int base, final int a, final int b, final int w, final int h) {
        int axis = d.getAxis().ordinal();
        int first = axis == 0 ? 1 : 0;
        int second = axis == 2 ? 1 : 2;
        int x = axis == 0 ? depth : a;
        int y = axis == 1 ? depth : axis == 0 ? a : b;
        int z = axis == 2 ? depth : b;
        for (int corner = 0; corner < 4; corner++) {
            this.corners[corner] = this.heads[base + (a + (corner >> 1) * (w - 1)) * 16 + b + (corner & 1) * (h - 1)];
        }
        while (this.corners[0] != 0) {
            int r = this.corners[0] - 1;
            BakedQuad quad = this.quads[r];
            this.instance.setColor(this.tints[r]);
            for (int v = 0; v < 4; v++) {
                Vector3fc p = quad.position(v);
                int corner = (p.get(first) > 0.5F ? 2 : 0) | (p.get(second) > 0.5F ? 1 : 0);
                int from = this.corners[corner] - 1;
                int light = (int) (this.lights[from] >>> corner * 16) & 0xFFFF;
                this.instance.setBrightness(v, (short) (this.shades[from] >>> corner * 8 & 0xFF));
                this.instance.setLightCoords(v, light & 0xFF | light >>> 8 << 16);
            }
            this.targets[this.outputs[r]].put(x, y, z, w == 1 && h == 1 ? quad : this.scale(quad, first, second, w, h), this.instance);
            for (int corner = 0; corner < 4; corner++) {
                this.corners[corner] = this.next[this.corners[corner] - 1];
            }
        }
    }

    private BakedQuad scale(final BakedQuad q, final int first, final int second, final int w, final int h) {
        BakedQuad[] sizes = this.scaled.get(q);
        if (sizes == null) {
            // Resource packs may supply many distinct faces: keep worker memory bounded.
            if (this.scaled.size() >= MAX_CACHED_QUADS) {
                this.scaled.clear();
            }
            this.scaled.put(q, sizes = new BakedQuad[256]);
        }
        int size = (w - 1) * 16 + h - 1;
        BakedQuad result = sizes[size];
        if (result == null) {
            result = sizes[size] = new BakedQuad(
                stretch(q.position0(), first, second, w, h), stretch(q.position1(), first, second, w, h),
                stretch(q.position2(), first, second, w, h), stretch(q.position3(), first, second, w, h),
                LodTextureRepeat.mark(q.packedUV0(), w, h), LodTextureRepeat.mark(q.packedUV1(), w, h),
                LodTextureRepeat.mark(q.packedUV2(), w, h), LodTextureRepeat.mark(q.packedUV3(), w, h), q.direction(), q.materialInfo()
            );
        }
        return result;
    }

    private static Vector3f stretch(final Vector3fc p, final int first, final int second, final int w, final int h) {
        Vector3f v = new Vector3f(p);
        v.setComponent(first, p.get(first) * w);
        v.setComponent(second, p.get(second) * h);
        return v;
    }

    /** Splits a merged 2x2 leaf cell side into its four block faces, so it can join its neighbors. False: the caller has to draw it. */
    boolean addCell(final BlockQuadOutput target, final int x, final int y, final int z, final BakedQuad quad, final int tint, final short[] shade, final int[] light) {
        if (!this.isEligible(quad)) {
            return false;
        }
        this.collect(target);
        int output = this.targets[0] == target ? 0 : this.targets[1] == target ? 1 : -1;
        if (output < 0) {
            return false;
        }
        Direction d = quad.direction();
        int axis = d.getAxis().ordinal();
        int first = axis == 0 ? 1 : 0;
        int second = axis == 2 ? 1 : 2;
        int[] shades = new int[4], block = new int[4], sky = new int[4];
        for (int v = 0; v < 4; v++) {
            Vector3fc p = quad.position(v);
            int corner = (p.get(first) > 0.5F ? 2 : 0) | (p.get(second) > 0.5F ? 1 : 0);
            shades[corner] = shade[v] & 0xFF;
            block[corner] = light[v] & 0xFF;
            sky[corner] = light[v] >>> 16 & 0xFF;
        }
        int depth = (axis == 0 ? x : axis == 1 ? y : z) + (d.getAxisDirection() == Direction.AxisDirection.POSITIVE ? 1 : 0);
        int a = first == 0 ? x : y;
        int b = second == 1 ? y : z;
        for (int part = 0; part < 4; part++) {
            int packedShade = 0;
            long packedLight = 0L;
            for (int corner = 0; corner < 4; corner++) {
                int u = (part >> 1) + (corner >> 1);
                int v = (part & 1) + (corner & 1);
                packedShade |= middle(shades, u, v) << corner * 8;
                packedLight |= (long) (middle(block, u, v) | middle(sky, u, v) << 8) << corner * 16;
            }
            this.record((byte) output, d, depth, a + (part >> 1), b + (part & 1), quad, tint, packedShade, packedLight);
        }
        return true;
    }

    /** Bilinear value at (u, v) halves of a cell side. */
    private static int middle(final int[] c, final int u, final int v) {
        return (c[0] * (2 - u) * (2 - v) + c[1] * (2 - u) * v + c[2] * u * (2 - v) + c[3] * u * v) / 4;
    }
}
