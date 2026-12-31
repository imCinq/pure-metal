package io.github.imcinq.puremetal.lod;

import com.mojang.blaze3d.vertex.QuadInstance;
import java.util.IdentityHashMap;
import net.minecraft.client.renderer.block.BlockQuadOutput;
import net.minecraft.client.renderer.block.FluidModel;
import net.minecraft.client.renderer.block.FluidRenderer;
import net.minecraft.client.model.geom.builders.UVPair;
import net.minecraft.core.Direction;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import org.joml.Vector3f;
import org.joml.Vector3fc;

/**
 * Writes merged faces through vanilla's section quad output (same layers and vertex format as normal blocks), and merged
 * water tops through the fluid renderer's layer builders (same vertices as its own water tops).
 */
public final class VanillaEmitter implements CoarseMesher.Emitter, CoarseMesher.WaterEmitter {
    private static final ThreadLocal<VanillaEmitter> LOCAL = ThreadLocal.withInitial(VanillaEmitter::new);
    private final QuadInstance instance = new QuadInstance();
    private final IdentityHashMap<BakedQuad, BakedQuad> scaledQuads = new IdentityHashMap<>();
    private BlockQuadOutput output;
    private FluidRenderer.Output fluidOutput;

    public static VanillaEmitter of(final BlockQuadOutput output) {
        VanillaEmitter e = LOCAL.get();
        if (e.output != output) {
            e.scaledQuads.clear();
        }
        e.output = output;
        return e;
    }

    public static VanillaEmitter ofFluid(final FluidRenderer.Output output) {
        VanillaEmitter e = LOCAL.get();
        e.fluidOutput = output;
        return e;
    }

    public static VanillaEmitter current() {
        return LOCAL.get();
    }

    /** Release section outputs and geometry references after a worker finishes the section. */
    public static void end() {
        VanillaEmitter e = LOCAL.get();
        e.output = null;
        e.fluidOutput = null;
        e.scaledQuads.clear();
    }

    @Override
    public void quad(final BakedQuad q, final int cellX, final int cellY, final int cellZ, final int[] colors, final int[] lights, final int tint, final short[] brightness) {
        CoarseMesher mesher = CoarseMesher.current();
        FaceMerger merger = mesher == null ? null : mesher.merger();
        if (merger != null && merger.addCell(this.output, cellX, cellY, cellZ, q, tint, brightness, lights)) {
            return;
        }
        // 26.4 sections store one tint per quad and a 0..255 shade per corner, exactly what the vanilla block renderer writes.
        this.instance.setColor(tint);
        for (int v = 0; v < 4; v++) {
            this.instance.setBrightness(v, brightness[v]);
            this.instance.setLightCoords(v, lights[v]);
        }
        BakedQuad scaled = this.scaledQuads.get(q);
        if (scaled == null) {
            boolean repeat = LodTextureRepeat.ready(false) && LodTextureRepeat.eligible(q);
            scaled = new BakedQuad(
                doubled(q.position0()), doubled(q.position1()), doubled(q.position2()), doubled(q.position3()),
                repeat ? LodTextureRepeat.mark(q.packedUV0()) : q.packedUV0(),
                repeat ? LodTextureRepeat.mark(q.packedUV1()) : q.packedUV1(),
                repeat ? LodTextureRepeat.mark(q.packedUV2()) : q.packedUV2(),
                repeat ? LodTextureRepeat.mark(q.packedUV3()) : q.packedUV3(), q.direction(), q.materialInfo()
            );
            // Resource packs may supply many distinct faces: keep worker memory bounded.
            if (this.scaledQuads.size() >= 128) {
                this.scaledQuads.clear();
            }
            this.scaledQuads.put(q, scaled);
        }
        this.output.put(cellX, cellY, cellZ, scaled, this.instance);
    }

    @Override
    public void column(final BakedQuad q, final int x, final int y, final int z, final int height, final int footLight, final int topLight, final short brightness) {
        this.instance.setColor(-1);
        for (int v = 0; v < 4; v++) {
            this.instance.setBrightness(v, brightness);
            this.instance.setLightCoords(v, q.position(v).y() > 0.5F ? topLight : footLight);
        }
        BakedQuad tall = height == 1 ? q : new BakedQuad(
            new Vector3f(q.position0()).mul(1.0F, height, 1.0F), new Vector3f(q.position1()).mul(1.0F, height, 1.0F),
            new Vector3f(q.position2()).mul(1.0F, height, 1.0F), new Vector3f(q.position3()).mul(1.0F, height, 1.0F),
            LodTextureRepeat.mark(q.packedUV0(), height, 1), LodTextureRepeat.mark(q.packedUV1(), height, 1),
            LodTextureRepeat.mark(q.packedUV2(), height, 1), LodTextureRepeat.mark(q.packedUV3(), height, 1), q.direction(), q.materialInfo()
        );
        this.output.put(x, y, z, tall, this.instance);
    }

    /** A water top of {@code w} by {@code h} blocks (east, south). Other sizes than 2 by 2 need the repeat shader. */
    @Override
    public void waterTop(final FluidModel model, final int x, final int y, final int z, final int w, final int h, final float height, final int[] colors, final int[] lights, final int tint, final short brightness) {
        TextureAtlasSprite sprite = model.stillMaterial().sprite();
        // The sprite fills the whole top, so it is always a face the texture repeat shader can tile.
        boolean cell = w == 2 && h == 2;
        float shift = cell ? LodTextureRepeat.ready(false) ? 2.0F : 0.0F : 2.0F * w;
        float shiftV = cell ? 0.0F : 2.0F * h;
        float u0 = sprite.getU0() + shift;
        float u1 = sprite.getU1() + shift;
        float v0 = sprite.getV0() + shiftV;
        float v1 = sprite.getV1() + shiftV;
        // Corner index is 2 * east + south. Front face as in FluidRenderer.addFace, then the back face seen from below
        // (FluidRenderer's reversed order with the opposite direction). Positions are relative to the block (x, y, z).
        Vector3f c0 = new Vector3f(0.0F, height, 0.0F);
        Vector3f c1 = new Vector3f(0.0F, height, h);
        Vector3f c3 = new Vector3f(w, height, h);
        Vector3f c2 = new Vector3f(w, height, 0.0F);
        long uv0 = UVPair.pack(u0, v0);
        long uv1 = UVPair.pack(u0, v1);
        long uv3 = UVPair.pack(u1, v1);
        long uv2 = UVPair.pack(u1, v0);
        // 26.4 fluid quads carry one light value; the merged top keeps 26.3's per-corner light through FluidCornerLight.
        FluidCornerLight.set(packLight(lights[0]) | packLight(lights[1]) << 16 | packLight(lights[3]) << 32 | packLight(lights[2]) << 48);
        try {
            this.fluidOutput.put(model.layer(), x, y, z, new BakedQuad(c0, c1, c3, c2, uv0, uv1, uv3, uv2, Direction.UP, null), tint, brightness, lights[0]);
            FluidCornerLight.set(packLight(lights[0]) | packLight(lights[2]) << 16 | packLight(lights[3]) << 32 | packLight(lights[1]) << 48);
            this.fluidOutput.put(model.layer(), x, y, z, new BakedQuad(c0, c2, c3, c1, uv0, uv2, uv3, uv1, Direction.DOWN, null), tint, brightness, lights[0]);
        } finally {
            FluidCornerLight.clear();
        }
    }

    /** One corner's light as SectionBufferBuilder packs it: block light in the low byte, sky light in the high byte. */
    private static long packLight(final int light) {
        return ((light & 0xFF) | (light >>> 8 & 0xFF00)) & 0xFFFFL;
    }

    private static Vector3f doubled(final Vector3fc p) {
        return new Vector3f(p).mul(2.0F);
    }
}
