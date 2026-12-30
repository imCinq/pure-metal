import com.mojang.blaze3d.vertex.SectionBufferBuilder;
import io.github.imcinq.puremetal.perf.TerrainFaceCulling;
import io.github.imcinq.puremetal.perf.TerrainLayerBounds;
import java.util.Random;
import net.minecraft.client.renderer.culling.Frustum;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.core.BlockPos;
import net.minecraft.world.phys.AABB;
import org.joml.Matrix4f;
import org.joml.Vector3f;

public class TestTerrainLayerBounds {
    private static class Probe extends Frustum {
        AABB observed;
        Probe() { super(new Matrix4f(), new Matrix4f()); }
        @Override public boolean isVisible(AABB box) {
            observed = box;
            return false;
        }
    }

    private static double packed(float value) {
        return SectionBufferBuilder.unpackPositionChannel(SectionBufferBuilder.packPositionChannel(value));
    }

    public static void main(String[] args) {
        Random random = new Random(3226);
        Probe probe = new Probe();
        if (!new TerrainLayerBounds().visible(probe, BlockPos.ZERO)) throw new AssertionError("empty");
        for (int i = 0; i < 5000; i++) {
            var origin = new BlockPos(random.nextInt(60000000) - 30000000, -64, random.nextInt(60000000) - 30000000);
            var bounds = new TerrainLayerBounds.Builder();
            AABB previous = null;
            for (int q = 0; q < 8; q++) {
                Vector3f[] points = new Vector3f[4];
                for (int j = 0; j < points.length; j++) {
                    points[j] = new Vector3f(random.nextFloat(-2, 3), random.nextFloat(-2, 3), random.nextFloat(-2, 3));
                }
                var quad = new BakedQuad(points[0], points[1], points[2], points[3], 0, 0, 0, 0, null, null);
                float x = random.nextFloat(-3, 19), y = random.nextFloat(-3, 19), z = random.nextFloat(-3, 19);
                bounds.add(x, y, z, quad);
                if (bounds.bounds().visible(probe, origin)) throw new AssertionError("missed rejection");
                var box = probe.observed;
                for (var v : points) {
                    if (!box.contains(origin.getX() + packed(x) + v.x, origin.getY() + packed(y) + v.y,
                        origin.getZ() + packed(z) + v.z)) throw new AssertionError("lost corner");
                }
                if (previous != null && (previous.minX < box.minX || previous.minY < box.minY || previous.minZ < box.minZ
                    || previous.maxX > box.maxX || previous.maxY > box.maxY || previous.maxZ > box.maxZ))
                    throw new AssertionError("shrinking bounds");
                previous = box;
            }
        }
        // More identities than cache slots, with repeated hits and alternating winding.
        var models = new BakedQuad[256];
        var repeated = new TerrainLayerBounds.Builder();
        for (int i = 0; i < models.length; i++) {
            var a = new Vector3f(0, 0, i);
            var b = new Vector3f(1, 0, i);
            var c = new Vector3f(1, 1, i);
            var d = new Vector3f(0, 1, i);
            models[i] = new BakedQuad(a, i % 2 == 0 ? b : d, c, i % 2 == 0 ? d : b, 0, 0, 0, 0, null, null);
        }
        for (int pass = 0; pass < 3; pass++) {
            for (var model : models) {
                for (int x = 0; x < 3; x++) {
                    if (repeated.add(x, 0, pass, model) != TerrainFaceCulling.classifyQuad(model))
                        throw new AssertionError("incorrect cached winding");
                }
            }
        }
        repeated.bounds().visible(probe, BlockPos.ZERO);
        if (!probe.observed.contains(3, 1, 257) || !probe.observed.contains(0, 0, 0))
            throw new AssertionError("lost bounds after cache replacement");
        var invalid = new TerrainLayerBounds.Builder();
        var v = new Vector3f(Float.NaN, 0, 0);
        invalid.add(0, 0, 0, new BakedQuad(v, v, v, v, 0, 0, 0, 0, null, null));
        if (!invalid.bounds().visible(probe, BlockPos.ZERO)) throw new AssertionError("invalid");
        System.out.println("40,000 additions and 160,000 transformed corners passed");
    }
}
