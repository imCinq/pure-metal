package io.github.imcinq.puremetal.lod;

import com.mojang.blaze3d.vertex.QuadInstance;
import java.util.Arrays;
import java.util.IdentityHashMap;
import net.minecraft.client.renderer.block.BlockQuadOutput;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.core.Direction;
import org.joml.Vector3f;
import org.joml.Vector3fc;

/** Face merging for the vanilla mesher: collects what a section's block models write. Everything it cannot merge passes through as it is. */
public final class FaceMerger extends FaceGrid<BakedQuad> {
    private static final int MAX_CACHED_QUADS = 256;

    private final BlockQuadOutput[] targets = new BlockQuadOutput[2];
    private final BlockQuadOutput[] collectors = new BlockQuadOutput[2];
    private final IdentityHashMap<BakedQuad, Boolean> eligible = new IdentityHashMap<>();
    /** Faces of blocks that the game turns at random: they merge whichever way their texture lies. */
    private final IdentityHashMap<BakedQuad, Boolean> anyTurn = new IdentityHashMap<>();
    private final IdentityHashMap<BakedQuad, BakedQuad[]> scaled = new IdentityHashMap<>();
    private final QuadInstance instance = new QuadInstance();
    private final int[] cellShade = new int[4];
    private final int[] cellLight = new int[4];

    @Override
    protected void begin() {
        super.begin();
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
        if (x != fx || y != fy || z != fz || (x | y | z) < 0 || x > 15 || y > 15 || z > 15 || !this.isEligible(quad, x, y, z)) {
            return false;
        }
        Direction d = quad.direction();
        int axis = d.getAxis().ordinal();
        if (this.mesher != null && quad.position(0).get(axis) == (d.getAxisDirection() == Direction.AxisDirection.POSITIVE ? 1.0F : 0.0F)
            && this.mesher.hidesFace(x, y, z, d)) {
            return true;
        }
        int shade = 0;
        long lit = 0L;
        for (int v = 0; v < 4; v++) {
            int corner = corner(d, quad.position(v));
            shade |= (light.getBrightness(v) & 0xFF) << corner * 8;
            int coords = light.getLightCoords(v);
            lit |= (long) (coords & 0xFF | (coords >>> 16 & 0xFF) << 8) << corner * 16;
        }
        this.record(output, d, axis == 0 ? x : axis == 1 ? y : z, axis == 0 ? y : x, axis == 2 ? y : z, quad, light.getColor(), shade, lit);
        return true;
    }

    /** A full face whose texture is one whole sprite, so it can repeat. */
    private boolean isEligible(final BakedQuad quad, final int x, final int y, final int z) {
        Boolean known = this.eligible.get(quad);
        if (known == null) {
            known = canMerge(quad);
            if (this.eligible.size() >= MAX_CACHED_QUADS * 4) {
                this.eligible.clear();
                this.anyTurn.clear();
            }
            if (known && this.mesher != null && !this.mesher.keepsTurn(x, y, z)) {
                this.anyTurn.put(quad, true);
            }
            this.eligible.put(quad, known);
        }
        return known;
    }

    /** Also true for a face inside its block, such as the top of a snow layer. */
    static boolean canMerge(final BakedQuad quad) {
        BakedQuad.MaterialInfo material = quad.materialInfo();
        if (material == null || material.lightEmission() != 0 || material.layer().translucent()) {
            return false;
        }
        float plane = quad.position(0).get(quad.direction().getAxis().ordinal());
        return plane >= 0.0F && plane <= 1.0F && CoarseMesher.isFullTile(quad, quad.direction(), plane) && LodTextureRepeat.eligible(quad);
    }

    @Override
    protected void recordDark(final Direction d, final int x, final int y, final int z, final BakedQuad quad, final int shade) {
        if (this.targets[0] != null) {
            this.recordDark((byte) 0, d, x, y, z, quad, shade);
        }
    }

    @Override
    protected boolean sameLook(final BakedQuad a, final BakedQuad b) {
        return a.materialInfo().sprite() == b.materialInfo().sprite() && a.materialInfo().layer() == b.materialInfo().layer()
            && a.position0().get(a.direction().getAxis().ordinal()) == b.position0().get(b.direction().getAxis().ordinal())
            && (sameTurn(a, b) || this.anyTurn.containsKey(a) && this.anyTurn.containsKey(b));
    }

    /** Does the texture lie the same way on both faces? */
    private static boolean sameTurn(final BakedQuad a, final BakedQuad b) {
        for (int v = 0; v < 4; v++) {
            int corner = corner(a.direction(), a.position(v));
            for (int w = 0; w < 4; w++) {
                if (corner(b.direction(), b.position(w)) == corner && a.packedUV(v) != b.packedUV(w)) {
                    return false;
                }
            }
        }
        return true;
    }

    @Override
    protected void write(final byte output, final BakedQuad quad, final int x, final int y, final int z, final int w, final int h) {
        this.instance.setColor(this.cornerTint[0]);
        for (int v = 0; v < 4; v++) {
            int corner = corner(quad.direction(), quad.position(v));
            this.instance.setBrightness(v, (short) this.cornerShade[corner]);
            this.instance.setLightCoords(v, this.cornerLight[corner]);
        }
        this.targets[output].put(x, y, z, w == 1 && h == 1 ? quad : this.scale(quad, w, h), this.instance);
    }

    private BakedQuad scale(final BakedQuad q, final int w, final int h) {
        int axis = q.direction().getAxis().ordinal();
        int first = axis == 0 ? 1 : 0;
        int second = axis == 2 ? 1 : 2;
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

    /** Takes a side of a merged leaf cell. False: the caller has to draw it. */
    boolean addCell(final BlockQuadOutput target, final int x, final int y, final int z, final BakedQuad quad, final int tint, final short[] shade, final int[] light) {
        if (!this.isEligible(quad, x, y, z)) {
            return false;
        }
        this.collect(target);
        int output = this.targets[0] == target ? 0 : this.targets[1] == target ? 1 : -1;
        if (output < 0) {
            return false;
        }
        for (int v = 0; v < 4; v++) {
            int corner = corner(quad.direction(), quad.position(v));
            this.cellShade[corner] = shade[v] & 0xFF;
            this.cellLight[corner] = light[v];
        }
        this.recordCell((byte) output, quad.direction(), x, y, z, quad, tint, this.cellShade, this.cellLight);
        return true;
    }
}
