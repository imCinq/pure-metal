import io.github.imcinq.puremetal.lod.sodium.SodiumFaceMerger;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.HashMap;
import java.util.Map;
import java.util.Random;
import net.caffeinemc.mods.sodium.client.model.quad.properties.ModelQuadFacing;
import net.caffeinemc.mods.sodium.client.render.chunk.compile.ChunkBuildBuffers;
import net.caffeinemc.mods.sodium.client.render.chunk.data.BuiltSectionInfo;
import net.caffeinemc.mods.sodium.client.render.chunk.terrain.DefaultTerrainRenderPasses;
import net.caffeinemc.mods.sodium.client.render.chunk.terrain.TerrainRenderPass;
import net.caffeinemc.mods.sodium.client.render.chunk.vertex.format.ChunkMeshFormats;
import net.caffeinemc.mods.sodium.client.render.chunk.vertex.format.ChunkVertexEncoder;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.core.Direction;

/** Headless: sends far block faces through Sodium's own vertex buffers and decodes the stored bytes as the patched vertex shader does. */
public final class TestSodiumFaceMerger {
    private record Unit(Direction d, int plane, int a, int b, int pass) {
    }

    private static void check(boolean ok, String why) {
        if (!ok) throw new AssertionError(why);
    }

    private static TextureAtlasSprite sprite() throws Exception {
        var field = Class.forName("sun.misc.Unsafe").getDeclaredField("theUnsafe");
        field.setAccessible(true);
        var unsafe = (sun.misc.Unsafe) field.get(null);
        TextureAtlasSprite sprite = (TextureAtlasSprite) unsafe.allocateInstance(TextureAtlasSprite.class);
        float[] uv = {0.25F, 0.5F, 0.5F, 0.75F};
        String[] names = {"u0", "u1", "v0", "v1"};
        for (int i = 0; i < 4; i++) {
            var f = TextureAtlasSprite.class.getDeclaredField(names[i]);
            f.setAccessible(true);
            unsafe.putFloat(sprite, unsafe.objectFieldOffset(f), uv[i]);
        }
        return sprite;
    }

    private static void set(ChunkVertexEncoder.Vertex v, int axis, float value) {
        if (axis == 0) v.x = value;
        else if (axis == 1) v.y = value;
        else v.z = value;
    }

    public static void main(String[] args) throws Exception {
        TextureAtlasSprite sprite = sprite();
        TerrainRenderPass[] passes = {DefaultTerrainRenderPasses.SOLID, DefaultTerrainRenderPasses.CUTOUT};
        int[] bits = {1, 3};
        ChunkBuildBuffers buffers = new ChunkBuildBuffers(ChunkMeshFormats.COMPACT);
        ChunkVertexEncoder.Vertex[] quad = ChunkVertexEncoder.Vertex.uninitializedQuad();
        int[][] order = {{0, 0}, {0, 1}, {1, 1}, {1, 0}};
        Random random = new Random(9);
        long unmerged = 0, merged = 0;
        for (int round = 0; round < 300; round++) {
            boolean flat = round == 0;
            int spread = round % 3 == 0 ? 0 : round % 3 == 1 ? 40 : 200;
            buffers.init(new BuiltSectionInfo.Builder(), 0);
            SodiumFaceMerger merger = SodiumFaceMerger.start(buffers, null);
            Map<Unit, int[]> wanted = new HashMap<>();
            for (Direction d : Direction.values()) for (int depth = 0; depth < 16; depth += 5) for (int a = 0; a < 16; a++) for (int b = 0; b < 16; b++) {
                if (!flat && random.nextInt(8) == 0) continue;
                int axis = d.getAxis().ordinal(), t1 = axis == 0 ? 1 : 0, t2 = axis == 2 ? 1 : 2;
                int plane = depth + (d.getAxisDirection() == Direction.AxisDirection.POSITIVE ? 1 : 0);
                int[] own = new int[8];
                for (int c = 0; c < 4; c++) {
                    own[c] = 255 - (spread == 0 ? 0 : random.nextInt(spread));
                    own[4 + c] = 232 - (spread == 0 ? 0 : random.nextInt(spread / 2));
                }
                int turn = random.nextInt(4);
                int stack = flat ? 1 : random.nextInt(6) == 0 ? 2 : 1;
                for (int p = 0; p < stack; p++) {
                    for (int v = 0; v < 4; v++) {
                        int[] at = order[v], uv = order[v + (flat ? 0 : turn) & 3];
                        int corner = at[0] * 2 + at[1];
                        set(quad[v], axis, plane);
                        set(quad[v], t1, a + at[0]);
                        set(quad[v], t2, b + at[1]);
                        quad[v].color = -1;
                        quad[v].ao = own[corner] / 255.0F;
                        quad[v].u = 0.25F + 0.25F * uv[0];
                        quad[v].v = 0.5F + 0.25F * uv[1];
                        quad[v].light = own[4 + corner] | 224 << 16;
                    }
                    wanted.put(new Unit(d, plane, a, b, p), own);
                    check(merger.add(quad, passes[p], bits[p], ModelQuadFacing.fromDirection(d), sprite), "full face refused");
                }
            }
            // What must stay with Sodium: half faces, other textures, translucent faces, bits this format does not know.
            quad[0].u += 0.01F;
            check(!merger.add(quad, passes[0], 1, ModelQuadFacing.POS_Z, sprite) && !merger.add(quad, passes[0], 1, ModelQuadFacing.UNASSIGNED, sprite), "wrong texture taken");
            quad[0].u -= 0.01F;
            check(!merger.add(quad, passes[0], 9, ModelQuadFacing.fromDirection(Direction.SOUTH), sprite), "unknown material taken");
            check(!merger.add(quad, DefaultTerrainRenderPasses.TRANSLUCENT, 1, ModelQuadFacing.fromDirection(Direction.SOUTH), sprite), "translucent face taken");
            merger.finish();
            Map<Unit, Integer> covered = new HashMap<>();
            int out = 0;
            for (int p = 0; p < 2; p++) for (Direction d : Direction.values()) {
                var stored = buffers.get(passes[p]).getVertexBuffer(ModelQuadFacing.fromDirection(d));
                if (stored.isEmpty()) continue;
                ByteBuffer data = stored.slice().order(ByteOrder.nativeOrder());
                int axis = d.getAxis().ordinal(), t1 = axis == 0 ? 1 : 0, t2 = axis == 2 ? 1 : 2;
                for (int at = 0; at < stored.count() * 20; at += 80) {
                    out++;
                    int[] shade = new int[4], light = new int[4], lo = {99, 99, 99}, hi = {-99, -99, -99};
                    int[][] origin = new int[4][2];
                    int w = 1, h = 1;
                    for (int v = 0; v < 4; v++) {
                        int high = data.getInt(at + v * 20), low = data.getInt(at + v * 20 + 4), last = data.getInt(at + v * 20 + 16);
                        int material = last >>> 16 & 255;
                        int[] steps = new int[3], position = new int[3], size = {1, 1, 1}, far = new int[3];
                        for (int i = 0; i < 3; i++) steps[i] = (high >>> i * 10 & 1023) << 10 | low >>> i * 10 & 1023;
                        check((material & 7) == bits[p], "Sodium's material bits changed");
                        if ((material & 128) != 0) {
                            check((material >> 5 & 3) == axis + 1, "wrong axis");
                            for (int i = 0; i < 3; i++) {
                                int extra = steps[i] & 31;
                                steps[i] -= extra;
                                size[i] = (extra >> 1) + 1;
                                far[i] = extra & 1;
                            }
                            check(size[axis] == 1 && far[axis] == 0, "plane moved");
                        } else check(material == bits[p], "stray bits");
                        for (int i = 0; i < 3; i++) {
                            check((steps[i] & 32767) == 0, "not on a whole block");
                            position[i] = (steps[i] >> 15) - 8;
                            lo[i] = Math.min(lo[i], position[i]);
                            hi[i] = Math.max(hi[i], position[i]);
                        }
                        if (v == 0) { w = size[t1]; h = size[t2]; }
                        check(w == size[t1] && h == size[t2], "vertices disagree about the size");
                        if ((material & 128) != 0) {
                            origin[v][0] = position[t1] - far[t1] * w;
                            origin[v][1] = position[t2] - far[t2] * h;
                            shade[far[t1] * 2 + far[t2]] = data.get(at + v * 20 + 8) & 255;
                            light[far[t1] * 2 + far[t2]] = (last & 255) - 8;
                        }
                    }
                    check(hi[axis] == lo[axis] && hi[t1] - lo[t1] == w && hi[t2] - lo[t2] == h, "size does not match the corners");
                    for (int v = 0; v < 4 && w * h > 1; v++) check(origin[v][0] == lo[t1] && origin[v][1] == lo[t2], "corner bits do not match the position");
                    for (int v = 0; v < 4 && w * h == 1; v++) {
                        int[] c = order[v];
                        shade[c[0] * 2 + c[1]] = data.get(at + v * 20 + 8) & 255;
                        light[c[0] * 2 + c[1]] = (data.getInt(at + v * 20 + 16) & 255) - 8;
                    }
                    for (int i = 0; i < w; i++) for (int j = 0; j < h; j++) {
                        Unit unit = new Unit(d, lo[axis], lo[t1] + i, lo[t2] + j, p);
                        covered.merge(unit, 1, Integer::sum);
                        int[] own = wanted.get(unit);
                        check(own != null, "face that no block has");
                        for (int corner = 0; corner < 4; corner++) {
                            double u = (i + (corner >> 1)) / (double) w, v = (j + (corner & 1)) / (double) h;
                            double s = (shade[0] * (1 - v) + shade[1] * v) * (1 - u) + (shade[2] * (1 - v) + shade[3] * v) * u;
                            double b = (light[0] * (1 - v) + light[1] * v) * (1 - u) + (light[2] * (1 - v) + light[3] * v) * u;
                            check(Math.abs(s - own[corner]) <= 29.5 && Math.abs(b - own[4 + corner]) <= 24.001, "light too far off");
                        }
                    }
                }
            }
            check(covered.keySet().equals(wanted.keySet()), "faces lost: " + covered.size() + " of " + wanted.size());
            for (int times : covered.values()) check(times == 1, "face drawn twice");
            if (flat) check(out == 24, "a flat plane must become one face, got " + out);
            unmerged += wanted.size();
            merged += out;
        }
        // Two faces side by side: with the texture turned they stay apart, with another first vertex they still merge.
        for (int way = 0; way < 4; way++) {
            buffers.init(new BuiltSectionInfo.Builder(), 0);
            SodiumFaceMerger merger = SodiumFaceMerger.start(buffers, null);
            int turn = way & 1, start = way >> 1;
            for (int a = 0; a < 2; a++) {
                for (int v = 0; v < 4; v++) {
                    int from = v + a * start & 3;
                    int[] at = order[from], uv = order[from + a * turn & 3];
                    set(quad[v], 1, 1);
                    set(quad[v], 0, a + at[0]);
                    set(quad[v], 2, at[1]);
                    quad[v].color = -1;
                    quad[v].ao = 1.0F;
                    quad[v].u = 0.25F + 0.25F * uv[0];
                    quad[v].v = 0.5F + 0.25F * uv[1];
                    quad[v].light = 232 | 224 << 16;
                }
                check(merger.add(quad, passes[0], bits[0], ModelQuadFacing.POS_Y, sprite), "full face refused");
            }
            merger.finish();
            int faces = buffers.get(passes[0]).getVertexBuffer(ModelQuadFacing.POS_Y).count() / 4;
            check(faces == 1 + turn, "turned " + turn + ", other first vertex " + start + ": " + faces + " faces");
        }
        buffers.destroy();
        System.out.println("PASS: Sodium's stored far faces decode to every block face once (" + unmerged + " to " + merged + ")");
    }
}
