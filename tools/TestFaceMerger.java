import com.mojang.blaze3d.vertex.QuadInstance;
import io.github.imcinq.puremetal.lod.FaceMerger;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Random;
import net.minecraft.client.model.geom.builders.UVPair;
import net.minecraft.client.renderer.block.BlockQuadOutput;
import net.minecraft.client.renderer.chunk.ChunkSectionLayer;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.core.Direction;
import org.joml.Vector3f;

/** Headless: merged far faces cover every block face exactly once, keep its texture and stay close to its light. */
public final class TestFaceMerger {
    private record Unit(Direction d, int depth, int a, int b, ChunkSectionLayer layer) {
    }

    private static BakedQuad quad(Direction d, ChunkSectionLayer layer) {
        int axis = d.getAxis().ordinal(), t1 = axis == 0 ? 1 : 0, t2 = axis == 2 ? 1 : 2;
        Vector3f[] p = new Vector3f[4];
        long[] uv = new long[4];
        int[][] order = {{0, 0}, {0, 1}, {1, 1}, {1, 0}};
        for (int i = 0; i < 4; i++) {
            p[i] = new Vector3f();
            p[i].setComponent(axis, d.getAxisDirection() == Direction.AxisDirection.POSITIVE ? 1 : 0);
            p[i].setComponent(t1, order[i][0]);
            p[i].setComponent(t2, order[i][1]);
            uv[i] = UVPair.pack(0.25F + 0.25F * order[i][0], 0.5F + 0.25F * order[i][1]);
        }
        return new BakedQuad(p[0], p[1], p[2], p[3], uv[0], uv[1], uv[2], uv[3], d, new BakedQuad.MaterialInfo(null, layer, null, null, null, -1, null, 0));
    }

    private static void check(boolean ok, String why) {
        if (!ok) throw new AssertionError(why);
    }

    @SuppressWarnings("unchecked")
    public static void main(String[] args) throws Exception {
        var constructor = FaceMerger.class.getDeclaredConstructors()[0];
        constructor.setAccessible(true);
        FaceMerger merger = (FaceMerger) constructor.newInstance();
        var known = FaceMerger.class.getDeclaredField("eligible");
        known.setAccessible(true);
        var begin = FaceMerger.class.getDeclaredMethod("begin");
        begin.setAccessible(true);
        ChunkSectionLayer[] layers = {ChunkSectionLayer.SOLID, ChunkSectionLayer.CUTOUT};
        BakedQuad[][] quads = new BakedQuad[6][2];
        for (Direction d : Direction.values()) for (int l = 0; l < 2; l++) {
            quads[d.ordinal()][l] = quad(d, layers[l]);
            // The test quads have no atlas sprite, which the real check needs.
            ((Map<BakedQuad, Boolean>) known.get(merger)).put(quads[d.ordinal()][l], true);
        }
        Random random = new Random(4);
        for (int round = 0; round < 300; round++) {
            begin.invoke(merger);
            boolean flat = round == 0;
            int spread = round % 3 == 0 ? 0 : round % 3 == 1 ? 40 : 200;
            Map<Unit, int[]> wanted = new HashMap<>();
            Map<Unit, Integer> covered = new HashMap<>();
            int[] out = new int[1];
            BlockQuadOutput target = (x, y, z, q, light) -> {
                out[0]++;
                Direction d = q.direction();
                int axis = d.getAxis().ordinal(), t1 = axis == 0 ? 1 : 0, t2 = axis == 2 ? 1 : 2;
                float[] pos = {x, y, z};
                int w = 0, h = 0;
                int[] shade = new int[4], block = new int[4];
                for (int v = 0; v < 4; v++) {
                    w = Math.max(w, (int) q.position(v).get(t1));
                    h = Math.max(h, (int) q.position(v).get(t2));
                }
                for (int v = 0; v < 4; v++) {
                    int corner = (q.position(v).get(t1) > 0 ? 2 : 0) | (q.position(v).get(t2) > 0 ? 1 : 0);
                    shade[corner] = light.getBrightness(v);
                    block[corner] = light.getLightCoords(v) & 0xFF;
                    float mu = w == 1 && h == 1 ? 0 : 2 * w, mv = w == 1 && h == 1 ? 0 : 2 * h;
                    long uv = quads[d.ordinal()][0].packedUV(v);
                    check(UVPair.unpackU(q.packedUV(v)) - mu == UVPair.unpackU(uv) && UVPair.unpackV(q.packedUV(v)) - mv == UVPair.unpackV(uv), "marker");
                }
                check(q.position(0).get(axis) == (d.getAxisDirection() == Direction.AxisDirection.POSITIVE ? 1 : 0), "plane moved");
                check(pos[t1] + w <= 16 && pos[t2] + h <= 16, "left the section");
                for (int i = 0; i < w; i++) for (int j = 0; j < h; j++) {
                    Unit unit = new Unit(d, (int) pos[axis], (int) pos[t1] + i, (int) pos[t2] + j, q.materialInfo().layer());
                    covered.merge(unit, 1, Integer::sum);
                    int[] own = wanted.get(unit);
                    check(own != null, "face that no block has");
                    for (int corner = 0; corner < 4; corner++) {
                        double u = (i + (corner >> 1)) / (double) w, v = (j + (corner & 1)) / (double) h;
                        double s = (shade[0] * (1 - v) + shade[1] * v) * (1 - u) + (shade[2] * (1 - v) + shade[3] * v) * u;
                        double b = (block[0] * (1 - v) + block[1] * v) * (1 - u) + (block[2] * (1 - v) + block[3] * v) * u;
                        check(Math.abs(s - own[corner]) <= 28.001 && Math.abs(b - own[4 + corner]) <= 24.001, "light too far off");
                    }
                }
            };
            BlockQuadOutput in = merger.collect(target);
            check(in == merger.collect(target), "one collector per output");
            QuadInstance light = new QuadInstance();
            for (Direction d : Direction.values()) for (int depth = 0; depth < 16; depth += 5) for (int a = 0; a < 16; a++) for (int b = 0; b < 16; b++) {
                if (!flat && random.nextInt(8) == 0) continue;
                int axis = d.getAxis().ordinal(), t1 = axis == 0 ? 1 : 0, t2 = axis == 2 ? 1 : 2;
                float[] pos = new float[3];
                pos[axis] = depth; pos[t1] = a; pos[t2] = b;
                int stack = flat ? 1 : random.nextInt(6) == 0 ? 2 : 1;
                int[] own = new int[8];
                for (int c = 0; c < 4; c++) {
                    own[c] = 255 - (spread == 0 ? 0 : random.nextInt(spread));
                    own[4 + c] = 240 - (spread == 0 ? 0 : random.nextInt(spread / 2));
                }
                for (int l = 0; l < stack; l++) {
                    BakedQuad q = quads[d.ordinal()][l];
                    light.setColor(-1);
                    for (int v = 0; v < 4; v++) {
                        int corner = (q.position(v).get(t1) > 0 ? 2 : 0) | (q.position(v).get(t2) > 0 ? 1 : 0);
                        light.setBrightness(v, (short) own[corner]);
                        light.setLightCoords(v, own[4 + corner] | 240 << 16);
                    }
                    wanted.put(new Unit(d, depth, a, b, layers[l]), own);
                    in.put(pos[0], pos[1], pos[2], q, light);
                }
            }
            merger.flush();
            check(covered.keySet().equals(wanted.keySet()), "faces lost: " + covered.size() + " of " + wanted.size());
            for (int times : covered.values()) check(times == 1, "face drawn twice");
            if (flat) check(out[0] == 6 * 4, "a flat plane must become one face, got " + out[0]);
        }
        // A turned texture stays apart, unless the game itself turns that block at random.
        BakedQuad one = quads[Direction.UP.ordinal()][0];
        BakedQuad turned = new BakedQuad(one.position0(), one.position1(), one.position2(), one.position3(),
            one.packedUV1(), one.packedUV2(), one.packedUV3(), one.packedUV0(), one.direction(), one.materialInfo());
        BakedQuad moved = new BakedQuad(one.position1(), one.position2(), one.position3(), one.position0(),
            one.packedUV1(), one.packedUV2(), one.packedUV3(), one.packedUV0(), one.direction(), one.materialInfo());
        ((Map<BakedQuad, Boolean>) known.get(merger)).put(turned, true);
        ((Map<BakedQuad, Boolean>) known.get(merger)).put(moved, true);
        var anyTurn = FaceMerger.class.getDeclaredField("anyTurn");
        anyTurn.setAccessible(true);
        for (int way = 0; way < 3; way++) {
            if (way == 2) for (BakedQuad q : List.of(one, turned)) ((Map<BakedQuad, Boolean>) anyTurn.get(merger)).put(q, true);
            begin.invoke(merger);
            int[] out = new int[1];
            BlockQuadOutput in = merger.collect((x, y, z, q, l) -> out[0]++);
            QuadInstance light = new QuadInstance();
            light.setColor(-1);
            in.put(0, 0, 0, one, light);
            in.put(1, 0, 0, way == 1 ? moved : turned, light);
            merger.flush();
            check(out[0] == (way == 0 ? 2 : 1), "turned faces, case " + way + ": " + out[0]);
        }
        System.out.println("PASS: merged far faces cover every block face once with its texture and light");
    }
}
