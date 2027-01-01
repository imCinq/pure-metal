package io.github.imcinq.puremetal.lod.sodium;

import io.github.imcinq.puremetal.lod.CoarseMesher;
import io.github.imcinq.puremetal.lod.FaceGrid;
import io.github.imcinq.puremetal.lod.LodTextureRepeat;
import java.util.IdentityHashMap;
import net.caffeinemc.mods.sodium.api.util.ColorARGB;
import net.caffeinemc.mods.sodium.client.model.quad.properties.ModelQuadFacing;
import net.caffeinemc.mods.sodium.client.render.chunk.compile.ChunkBuildBuffers;
import net.caffeinemc.mods.sodium.client.render.chunk.compile.ChunkBuildContext;
import net.caffeinemc.mods.sodium.client.render.chunk.terrain.TerrainRenderPass;
import net.caffeinemc.mods.sodium.client.render.chunk.terrain.material.DefaultMaterials;
import net.caffeinemc.mods.sodium.client.render.chunk.terrain.material.Material;
import net.caffeinemc.mods.sodium.client.render.chunk.vertex.format.ChunkVertexEncoder;
import net.minecraft.client.model.geom.builders.UVPair;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.core.Direction;

/**
 * Face merging for Sodium's mesher. Takes the finished vertices of full block faces just before Sodium stores them.
 *
 * <p>Sodium's vertices have no room for the size of a merged face, but their positions have 15 bits below one block. Block faces lie on whole blocks, so
 * both plane axes carry {@code (size - 1) * 2 + far} in the lowest bits; the material byte says which axes those are. The vertex shader reads the bits
 * and removes them again (LodShaderPatch). A shader that does not know them draws the face less than a thousandth of a block off.
 */
public final class SodiumFaceMerger extends FaceGrid<SodiumFaceMerger.Look> {
    /** Material bits 5 and 6: 1 + the axis a merged face points along. Sodium itself uses bits 0 to 2 (mipmaps, alpha cutoff). */
    private static final int AXIS_SHIFT = 5;
    private static final int SODIUM_BITS = 7;
    /** One step of a stored position, in blocks. */
    private static final float STEP = 1.0F / 32768.0F;
    private static final float UV_EPS = 1.0E-6F;
    private static final Direction[] DIRECTIONS = Direction.values();
    private static final ThreadLocal<SodiumFaceMerger> LOCAL = ThreadLocal.withInitial(SodiumFaceMerger::new);

    /** What a face shows. {@code offset} is where it lies in its block. {@code order} has four bits per vertex: its corner of the face (2 bits), then whether it is at the sprite's far U and far V.
     * {@code turn} is which way the texture lies, or -1 for a block that the game turns at random: those merge whichever way they lie. */
    public record Look(TextureAtlasSprite sprite, TerrainRenderPass pass, int bits, Direction direction, float offset, int order, int turn, Look next) {
    }

    private final IdentityHashMap<TextureAtlasSprite, Look> looks = new IdentityHashMap<>();
    private final ChunkVertexEncoder.Vertex[] vertices = ChunkVertexEncoder.Vertex.uninitializedQuad();
    private final int[] cellShade = new int[4];
    private final int[] cellLight = new int[4];
    private ChunkBuildBuffers buffers;

    /** Starts a section on this thread. */
    public static SodiumFaceMerger start(final ChunkBuildBuffers buffers, final CoarseMesher mesher) {
        SodiumFaceMerger m = LOCAL.get();
        m.begin();
        m.buffers = buffers;
        m.mesher = mesher;
        return m;
    }

    /** Connects the section's block renderer to the merger, or disconnects it with null. */
    public static void attach(final ChunkBuildContext context, final SodiumFaceMerger merger) {
        SodiumEmitter.merger(merger);
        if (context.cache.getBlockRenderer() instanceof FaceMergeHost host) {
            host.puremetal$setFaceMerger(merger);
        }
    }

    public static SodiumFaceMerger current() {
        return LOCAL.get();
    }

    /** Writes the merged faces into the section's buffers. */
    public void finish() {
        if (this.mesher != null) {
            this.mesher.emitDarkFaces(this);
        }
        this.flush();
        this.buffers = null;
        this.mesher = null;
    }

    @Override
    protected void begin() {
        super.begin();
        // Sprites change with the resource packs, so nothing is kept for longer than a section.
        this.looks.clear();
    }

    /** True when the face is kept back until {@link #finish}; false when Sodium has to store it as usual. */
    public boolean add(final ChunkVertexEncoder.Vertex[] quad, final TerrainRenderPass pass, final int bits, final ModelQuadFacing facing, final TextureAtlasSprite sprite) {
        if (this.buffers == null || sprite == null || !facing.isAligned() || pass.isTranslucent() || (bits & ~SODIUM_BITS) != 0) {
            return false;
        }
        Direction d = direction(facing);
        int axis = d.getAxis().ordinal();
        float plane = at(quad[0], axis);
        int first = axis == 0 ? 1 : 0;
        int second = axis == 2 ? 1 : 2;
        float a = Math.min(at(quad[0], first), at(quad[2], first));
        float b = Math.min(at(quad[0], second), at(quad[2], second));
        int depth = (int) plane;
        boolean edge = plane == depth;
        if (edge && d.getAxisDirection() == Direction.AxisDirection.POSITIVE) {
            depth--;
        }
        // The shader clears the bits below 1/1024 of a block.
        if (plane < 0.0F || plane * 1024.0F != (int) (plane * 1024.0F) || a != (int) a || b != (int) b || depth < 0 || depth > 15 || a < 0.0F || a > 15.0F || b < 0.0F || b > 15.0F) {
            return false;
        }
        int order = 0;
        int shade = 0;
        long lit = 0L;
        int tint = quad[0].color;
        for (int v = 0; v < 4; v++) {
            ChunkVertexEncoder.Vertex p = quad[v];
            float pa = at(p, first) - a;
            float pb = at(p, second) - b;
            if (at(p, axis) != plane || pa != 0.0F && pa != 1.0F || pb != 0.0F && pb != 1.0F || !near(tint, p.color)) {
                return false;
            }
            int corner = (pa == 1.0F ? 2 : 0) | (pb == 1.0F ? 1 : 0);
            int uv = spriteCorner(sprite, p.u, p.v);
            if (uv < 0) {
                return false;
            }
            order |= (corner | uv << 2) << v * 4;
            shade |= Math.clamp(Math.round(p.ao * 255.0F), 0, 255) << corner * 8;
            lit |= (long) (p.light & 0xFF | (p.light >>> 16 & 0xFF) << 8) << corner * 16;
        }
        if (!isRectangle(order)) {
            return false;
        }
        if (edge && this.mesher != null && this.mesher.hidesFace(axis == 0 ? depth : (int) a, axis == 1 ? depth : axis == 0 ? (int) a : (int) b, axis == 2 ? depth : (int) b, d)) {
            return true;
        }
        boolean anyTurn = this.mesher != null && !this.mesher.keepsTurn(axis == 0 ? depth : (int) a, axis == 1 ? depth : axis == 0 ? (int) a : (int) b, axis == 2 ? depth : (int) b);
        this.record((byte) 0, d, depth, (int) a, (int) b, this.look(sprite, pass, bits, d, plane - depth, order, anyTurn ? -1 : turn(order)), tint, shade, lit);
        return true;
    }

    /** Takes a side of a merged leaf cell. False: the caller has to draw it. */
    boolean addCell(final int x, final int y, final int z, final BakedQuad q, final int tint, final short[] shade, final int[] light) {
        TextureAtlasSprite sprite = q.materialInfo().sprite();
        Material material = DefaultMaterials.forChunkLayer(q.materialInfo().layer());
        if (this.buffers == null || q.materialInfo().lightEmission() != 0 || (material.bits() & ~SODIUM_BITS) != 0 || !LodTextureRepeat.eligible(q)) {
            return false;
        }
        Look look = this.look(q, material);
        if (look == null) {
            return false;
        }
        for (int v = 0; v < 4; v++) {
            int corner = corner(q.direction(), q.position(v));
            this.cellShade[corner] = shade[v] & 0xFF;
            this.cellLight[corner] = light[v];
        }
        this.recordCell((byte) 0, q.direction(), x, y, z, look, ColorARGB.toABGR(tint), this.cellShade, this.cellLight);
        this.buffers.get(material.pass).addSprite(sprite);
        return true;
    }

    @Override
    protected void recordDark(final Direction d, final int x, final int y, final int z, final BakedQuad q, final int shade) {
        Look look = this.look(q, DefaultMaterials.forChunkLayer(q.materialInfo().layer()));
        if (look != null) {
            this.recordDark((byte) 0, d, x, y, z, look, shade);
        }
    }

    /** What a full block face shows, or null when its texture is not one whole sprite. */
    private Look look(final BakedQuad q, final Material material) {
        TextureAtlasSprite sprite = q.materialInfo().sprite();
        int order = 0;
        for (int v = 0; v < 4; v++) {
            int uv = spriteCorner(sprite, UVPair.unpackU(q.packedUV(v)), UVPair.unpackV(q.packedUV(v)));
            if (uv < 0) {
                return null;
            }
            order |= (corner(q.direction(), q.position(v)) | uv << 2) << v * 4;
        }
        return !isRectangle(order) ? null
            : this.look(sprite, material.pass, material.bits(), q.direction(), q.direction().getAxisDirection() == Direction.AxisDirection.POSITIVE ? 1.0F : 0.0F, order, turn(order));
    }

    private Look look(final TextureAtlasSprite sprite, final TerrainRenderPass pass, final int bits, final Direction d, final float offset, final int order, final int turn) {
        Look head = this.looks.get(sprite);
        for (Look l = head; l != null; l = l.next) {
            if (l.order == order && l.turn == turn && l.direction == d && l.pass == pass && l.bits == bits && l.offset == offset) {
                return l;
            }
        }
        Look l = new Look(sprite, pass, bits, d, offset, order, turn, head);
        this.looks.put(sprite, l);
        return l;
    }

    /** 2 * (far V) + (far U) when the coordinates are a corner of the sprite, otherwise -1. */
    private static int spriteCorner(final TextureAtlasSprite s, final float u, final float v) {
        int corner = 0;
        if (Math.abs(u - s.getU1()) < UV_EPS) {
            corner = 1;
        } else if (!(Math.abs(u - s.getU0()) < UV_EPS)) {
            return -1;
        }
        if (Math.abs(v - s.getV1()) < UV_EPS) {
            return corner | 2;
        }
        return Math.abs(v - s.getV0()) < UV_EPS ? corner : -1;
    }

    /** The sprite corner at each corner of the face, whichever vertex comes first. */
    private static int turn(final int order) {
        int turn = 0;
        for (int i = 0; i < 4; i++) {
            int vertex = order >>> i * 4 & 15;
            turn |= (vertex >> 2) << (vertex & 3) * 2;
        }
        return turn;
    }

    /** All four corners once, going around the face, with the whole sprite turned or mirrored onto them. */
    static boolean isRectangle(final int order) {
        int seen = 0;
        int u = 0;
        int v = 0;
        for (int i = 0; i < 4; i++) {
            int vertex = order >>> i * 4 & 15;
            int corner = vertex & 3;
            if ((corner ^ order >>> (i + 1 & 3) * 4 & 3) == 3) {
                return false;
            }
            seen |= 1 << corner;
            u |= (vertex >> 2 & 1) << corner;
            v |= (vertex >> 3) << corner;
        }
        // Far along the first axis: corners 2 and 3; far along the second: corners 1 and 3.
        boolean uFirst = u == 0b1100 || u == 0b0011;
        boolean uSecond = u == 0b1010 || u == 0b0101;
        boolean vFirst = v == 0b1100 || v == 0b0011;
        boolean vSecond = v == 0b1010 || v == 0b0101;
        return seen == 15 && (uFirst && vSecond || uSecond && vFirst);
    }

    @Override
    protected boolean sameLook(final Look a, final Look b) {
        return a.sprite == b.sprite && a.pass == b.pass && a.bits == b.bits && a.offset == b.offset && a.turn == b.turn;
    }

    @Override
    protected void write(final byte output, final Look look, final int x, final int y, final int z, final int w, final int h) {
        Direction d = look.direction;
        int axis = d.getAxis().ordinal();
        boolean single = w == 1 && h == 1;
        for (int v = 0; v < 4; v++) {
            int vertex = look.order >>> v * 4 & 15;
            int corner = vertex & 3;
            int farA = corner >> 1;
            int farB = corner & 1;
            float a = farA * w + (single ? 0.0F : ((w - 1) * 2 + farA) * STEP);
            float b = farB * h + (single ? 0.0F : ((h - 1) * 2 + farB) * STEP);
            ChunkVertexEncoder.Vertex out = this.vertices[v];
            out.x = x + (axis == 0 ? look.offset : a);
            out.y = y + (axis == 1 ? look.offset : axis == 0 ? a : b);
            out.z = z + (axis == 2 ? look.offset : b);
            out.color = this.cornerTint[corner];
            out.ao = this.cornerShade[corner] / 255.0F;
            out.u = (vertex & 4) != 0 ? look.sprite.getU1() : look.sprite.getU0();
            out.v = (vertex & 8) != 0 ? look.sprite.getV1() : look.sprite.getV0();
            out.light = this.cornerLight[corner];
        }
        int bits = single ? look.bits : look.bits | LodTextureRepeat.SODIUM_FLAG | axis + 1 << AXIS_SHIFT;
        this.buffers.get(look.pass).getVertexBuffer(ModelQuadFacing.fromDirection(d)).push(this.vertices, bits);
    }

    /** A tall plant quad (CoarseMesher.Emitter). It lies across its block; its texture repeats along the height. */
    static void column(final ChunkBuildBuffers buffers, final ChunkVertexEncoder.Vertex[] vertices, final BakedQuad q, final int x, final int y, final int z, final int height, final int footLight, final int topLight, final short brightness) {
        for (int v = 0; v < 4; v++) {
            int farY = q.position(v).y() > 0.5F ? 1 : 0;
            int farZ = q.position(v).z() > 0.5F ? 1 : 0;
            ChunkVertexEncoder.Vertex out = vertices[v];
            out.x = x + q.position(v).x();
            out.y = y + farY * height + (height == 1 ? 0.0F : ((height - 1) * 2 + farY) * STEP);
            out.z = z + farZ + (height == 1 ? 0.0F : farZ * STEP);
            out.color = 0xFF000000 | (brightness & 0xFF) * 0x010101;
            out.ao = 1.0F;
            out.u = UVPair.unpackU(q.packedUV(v));
            out.v = UVPair.unpackV(q.packedUV(v));
            out.light = farY == 1 ? topLight : footLight;
        }
        Material material = DefaultMaterials.forChunkLayer(q.materialInfo().layer());
        int bits = height == 1 || (material.bits() & ~SODIUM_BITS) != 0 ? material.bits() : material.bits() | LodTextureRepeat.SODIUM_FLAG | 1 << AXIS_SHIFT;
        buffers.get(material.pass).getVertexBuffer(ModelQuadFacing.UNASSIGNED).push(vertices, bits);
        buffers.get(material.pass).addSprite(q.materialInfo().sprite());
    }

    private static Direction direction(final ModelQuadFacing facing) {
        for (Direction d : DIRECTIONS) {
            if (ModelQuadFacing.fromDirection(d) == facing) {
                return d;
            }
        }
        throw new IllegalArgumentException();
    }

    private static float at(final ChunkVertexEncoder.Vertex v, final int axis) {
        return axis == 0 ? v.x : axis == 1 ? v.y : v.z;
    }
}
