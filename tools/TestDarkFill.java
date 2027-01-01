import io.github.imcinq.puremetal.lod.CoarseMesher;
import io.github.imcinq.puremetal.lod.TerrainLod;
import io.github.imcinq.puremetal.lod.VanillaEmitter;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Random;
import java.util.Set;
import net.minecraft.SharedConstants;
import net.minecraft.client.color.block.BlockColors;
import net.minecraft.client.model.geom.builders.UVPair;
import net.minecraft.client.renderer.block.BlockQuadOutput;
import net.minecraft.client.renderer.block.BlockStateModelSet;
import net.minecraft.client.renderer.block.dispatch.BlockStateModel;
import net.minecraft.client.renderer.block.dispatch.SingleVariant;
import net.minecraft.client.renderer.block.dispatch.BlockStateModelPart;
import net.minecraft.client.renderer.chunk.ChunkSectionLayer;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.server.Bootstrap;
import net.minecraft.world.level.LightLayer;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.state.BlockState;
import org.joml.Vector3f;

/** Headless: filling dark caves in the outer band leaves exactly one face between lit space and everything else, and tall kelp covers its blocks. */
public final class TestDarkFill {
    private static final class Caves extends TestTerrainLod.World {
        final Map<Long, Integer> light = new HashMap<>();

        @Override
        public int getBrightness(LightLayer layer, BlockPos pos) {
            return layer == LightLayer.SKY ? this.light.getOrDefault(pos.asLong(), 0) : 0;
        }

        boolean solid(int x, int y, int z) {
            return this.at(x, y, z).isSolidRender();
        }

        boolean dark(int x, int y, int z, int below) {
            return y < below && !this.solid(x, y, z) && this.at(x, y, z).getFluidState().isEmpty() && this.light.getOrDefault(BlockPos.asLong(x, y, z), 0) == 0;
        }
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

    private static BakedQuad quad(Vector3f[] p, int first, int second, Direction d, TextureAtlasSprite sprite, ChunkSectionLayer layer) {
        long[] uv = new long[4];
        for (int v = 0; v < 4; v++) uv[v] = UVPair.pack(p[v].get(first) > 0.5F ? 0.5F : 0.25F, p[v].get(second) > 0.5F ? 0.75F : 0.5F);
        return new BakedQuad(p[0], p[1], p[2], p[3], uv[0], uv[1], uv[2], uv[3], d, new BakedQuad.MaterialInfo(sprite, layer, null, null, null, -1, null, 0));
    }

    private static BakedQuad face(Direction d, TextureAtlasSprite sprite) {
        int axis = d.getAxis().ordinal(), t1 = axis == 0 ? 1 : 0, t2 = axis == 2 ? 1 : 2;
        int[][] order = {{0, 0}, {0, 1}, {1, 1}, {1, 0}};
        Vector3f[] p = new Vector3f[4];
        for (int v = 0; v < 4; v++) {
            p[v] = new Vector3f();
            p[v].setComponent(axis, d.getAxisDirection() == Direction.AxisDirection.POSITIVE ? 1 : 0);
            p[v].setComponent(t1, order[v][0]);
            p[v].setComponent(t2, order[v][1]);
        }
        return quad(p, t1, t2, d, sprite, ChunkSectionLayer.SOLID);
    }

    /** A model part: its culled faces, or its free quads. */
    private static BlockStateModel model(Map<Direction, BakedQuad> faces, List<BakedQuad> free) {
        BlockStateModelPart part = (BlockStateModelPart) java.lang.reflect.Proxy.newProxyInstance(TestDarkFill.class.getClassLoader(), new Class<?>[]{BlockStateModelPart.class}, (self, method, args) -> switch (method.getName()) {
            case "getQuads" -> args[0] == null ? free : faces.containsKey(args[0]) ? List.of(faces.get(args[0])) : List.of();
            case "useAmbientOcclusion" -> false;
            case "hashCode" -> System.identityHashCode(self);
            case "equals" -> self == args[0];
            case "toString" -> "part";
            default -> method.getReturnType() == int.class ? (Object) 0 : null;
        });
        return new SingleVariant(part);
    }

    public static void main(String[] args) throws Exception {
        SharedConstants.tryDetectVersion();
        Bootstrap.bootStrap();
        TextureAtlasSprite sprite = sprite();
        BlockState stone = Blocks.STONE.defaultBlockState(), kelp = Blocks.KELP_PLANT.defaultBlockState();
        Map<Direction, BakedQuad> cube = new HashMap<>();
        for (Direction d : Direction.values()) cube.put(d, face(d, sprite));
        List<BakedQuad> cross = new java.util.ArrayList<>();
        for (int i = 0; i < 4; i++) {
            Vector3f[] p = new Vector3f[4];
            int[][] order = i % 2 == 0 ? new int[][]{{0, 0}, {0, 1}, {1, 1}, {1, 0}} : new int[][]{{0, 0}, {1, 0}, {1, 1}, {0, 1}};
            for (int v = 0; v < 4; v++) {
                float along = order[v][0] == 0 ? 0.05F : 0.95F;
                p[v] = new Vector3f(along, order[v][1], i < 2 ? along : 1.0F - along);
            }
            cross.add(quad(p, 2, 1, i % 2 == 0 ? Direction.NORTH : Direction.SOUTH, sprite, ChunkSectionLayer.CUTOUT));
        }
        BlockStateModel solid = model(cube, List.of());
        Map<BlockState, BlockStateModel> models = new HashMap<>();
        models.put(stone, solid);
        models.put(Blocks.DEEPSLATE.defaultBlockState(), solid);
        models.put(kelp, model(Map.of(), cross));
        BlockStateModelSet set = new BlockStateModelSet(models, solid);
        BlockColors colors = BlockColors.createDefault();
        TerrainLod.setForTest(-14, 0, 13);
        Random random = new Random(11);
        int hiddenTotal = 0, plainTotal = 0, columns = 0;
        for (int round = 0; round < 60; round++) {
            Caves w = new Caves();
            int below = round % 3 == 0 ? 16 : round % 3 == 1 ? 9 : 64;
            TerrainLod.setDarkBelowForTest(below);
            double open = 0.15 + 0.6 * random.nextDouble();
            int slope = random.nextInt(24) - 4;
            // The sections below and above are only air in some rounds: those are never meshed.
            boolean airBelow = round % 4 == 1, airAbove = round % 5 == 1;
            for (int x = -2; x < 18; x++) for (int y = -2; y < 18; y++) for (int z = -2; z < 18; z++) {
                if (y < 0 && airBelow || y > 15 && airAbove) continue;
                boolean sea = z > 11 && x < 9;
                if (sea) w.set(x, y, z, y < 11 ? kelp : Blocks.WATER.defaultBlockState());
                else if (random.nextDouble() > open) w.set(x, y, z, stone);
                if (x + z / 2 > slope) w.light.put(BlockPos.asLong(x, y, z), sea ? Math.max(0, y) : 7);
            }
            Map<String, Integer> drawn = new HashMap<>();
            Set<Long> plant = new HashSet<>();
            int[] quads = new int[1];
            BlockQuadOutput target = (x, y, z, q, inst) -> {
                quads[0]++;
                if (q.materialInfo().layer() == ChunkSectionLayer.CUTOUT) {
                    float top = 0;
                    for (int v = 0; v < 4; v++) {
                        top = Math.max(top, q.position(v).y());
                        check(q.position(v).x() == 0 || q.position(v).x() == 1, "kelp does not end on whole blocks");
                    }
                    for (int k = 0; k < top; k++) drawn.merge("kelp " + (int) x + " " + ((int) y + k) + " " + (int) z, 1, Integer::sum);
                    return;
                }
                Direction d = q.direction();
                int axis = d.getAxis().ordinal(), t1 = axis == 0 ? 1 : 0, t2 = axis == 2 ? 1 : 2, a = 0, b = 0;
                for (int v = 0; v < 4; v++) {
                    a = Math.max(a, (int) q.position(v).get(t1));
                    b = Math.max(b, (int) q.position(v).get(t2));
                }
                for (int i = 0; i < a; i++) for (int j = 0; j < b; j++) {
                    int[] at = {(int) x, (int) y, (int) z};
                    at[t1] += i;
                    at[t2] += j;
                    drawn.merge(at[0] + " " + at[1] + " " + at[2] + " " + d, 1, Integer::sum);
                }
            };
            CoarseMesher m = CoarseMesher.begin(w, 0, 0, 0, false, set, colors, null, true);
            check(m != null && m.mergesFaces(), "outer section must merge");
            var light = new com.mojang.blaze3d.vertex.QuadInstance();
            light.setColor(-1);
            for (int v = 0; v < 4; v++) light.setBrightness(v, (short) 255);
            for (int x = 0; x < 16; x++) for (int y = 0; y < 16; y++) for (int z = 0; z < 16; z++) {
                if (w.at(x, y, z).isAir()) continue;
                BlockQuadOutput in = m.merger().collect(target);
                if (m.covers(x, y, z)) {
                    m.emitIfOrigin(x, y, z, VanillaEmitter.of(target));
                    continue;
                }
                if (!w.solid(x, y, z)) continue;
                for (Direction d : Direction.values()) if (!w.solid(x + d.getStepX(), y + d.getStepY(), z + d.getStepZ())) {
                    in.put(x, y, z, cube.get(d), light);
                }
            }
            m.emitDarkFaces(m.merger());
            m.merger().flush();
            m.emitColumns(VanillaEmitter.current());
            check(CoarseMesher.end() == TerrainLod.COARSE, "state");
            VanillaEmitter.end();
            Map<String, Integer> wanted = new HashMap<>();
            for (int x = 0; x < 16; x++) for (int y = 0; y < 16; y++) for (int z = 0; z < 16; z++) {
                if (w.at(x, y, z) == kelp) wanted.put("kelp " + x + " " + y + " " + z, 4);
                boolean dark = w.dark(x, y, z, below), full = w.solid(x, y, z);
                for (Direction d : Direction.values()) {
                    int nx = x + d.getStepX(), ny = y + d.getStepY(), nz = z + d.getStepZ();
                    if (w.solid(nx, ny, nz) || !dark && !full) continue;
                    if (full) plainTotal++;
                    boolean side = nx < 0 || nx > 15 || nz < 0 || nz > 15;
                    side |= ny < 0 && airBelow || ny > 15 && airAbove;
                    if (w.dark(nx, ny, nz, below) && !side) {
                        hiddenTotal++;
                        continue;
                    }
                    wanted.put(x + " " + y + " " + z + " " + d, 1);
                }
            }
            for (var e : wanted.entrySet()) check(e.getValue().equals(drawn.get(e.getKey())), "round " + round + ": hole at " + e.getKey() + ", drawn " + drawn.get(e.getKey()));
            for (var e : drawn.entrySet()) check(wanted.containsKey(e.getKey()), "round " + round + ": extra face " + e.getKey());
            for (String s : drawn.keySet()) if (s.startsWith("kelp")) columns++;
        }
        check(hiddenTotal > 1000 && columns > 1000, "the scenes must contain dark caves and kelp");
        System.out.println("PASS: filled caves leave no hole towards lit or neighboring space, and tall kelp covers every kelp block (" + hiddenTotal + " faces into dark space, " + plainTotal + " plain)");
    }
}
