package io.github.imcinq.puremetal.perf;

import com.mojang.blaze3d.vertex.SectionBufferBuilder;
import java.util.Arrays;
import net.minecraft.client.renderer.culling.Frustum;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.core.BlockPos;
import net.minecraft.world.phys.AABB;
import org.joml.Vector3fc;

import static io.github.imcinq.puremetal.perf.TerrainFaceCulling.*;

/** Opt-in bounds for consecutive groups in each stably sorted directional bucket. */
public final class TerrainRangeBounds {
    public static final boolean TEST = "terrainTrim".equals(System.getProperty("puremetal.benchAB"));
    public static final boolean ENABLED = TEST || Boolean.getBoolean("puremetal.terrainTrim");
    private static volatile boolean benchmarkActive;

    public static boolean active() {
        return ENABLED && (!TEST || benchmarkActive);
    }

    public static void setBenchmarkActive(boolean value) {
        benchmarkActive = value;
    }

    private static final int GROUP = 16;
    private final float[][] bounds = new float[BUCKET_COUNT][];

    public void add(int b, int index, float x, float y, float z, BakedQuad quad) {
        // Match the encoded translation, including byte wrap for unusual model offsets.
        x = SectionBufferBuilder.unpackPositionChannel(SectionBufferBuilder.packPositionChannel(x));
        y = SectionBufferBuilder.unpackPositionChannel(SectionBufferBuilder.packPositionChannel(y));
        z = SectionBufferBuilder.unpackPositionChannel(SectionBufferBuilder.packPositionChannel(z));
        int i = index / GROUP * 6;
        float[] a = bounds[b];
        if (a == null) bounds[b] = a = new float[6];
        if (i == a.length) bounds[b] = a = Arrays.copyOf(a, i * 2);
        if (index % GROUP == 0) {
            Arrays.fill(a, i, i + 3, Float.POSITIVE_INFINITY);
            Arrays.fill(a, i + 3, i + 6, Float.NEGATIVE_INFINITY);
        }
        include(a, i, x, y, z, quad.position0());
        include(a, i, x, y, z, quad.position1());
        include(a, i, x, y, z, quad.position2());
        include(a, i, x, y, z, quad.position3());
    }

    private static void include(float[] a, int i, float x, float y, float z, Vector3fc p) {
        x += p.x();
        y += p.y();
        z += p.z();
        a[i] = Math.min(a[i], x);
        a[i + 1] = Math.min(a[i + 1], y);
        a[i + 2] = Math.min(a[i + 2], z);
        a[i + 3] = Math.max(a[i + 3], x);
        a[i + 4] = Math.max(a[i + 4], y);
        a[i + 5] = Math.max(a[i + 5], z);
    }

    // Only trim the first and last buckets of an already merged range. Never cut a hole in it.
    int trim(int b, int count, boolean prefix, float x, float y, float z, Frustum view, BlockPos origin) {
        float[] a = bounds[b];
        int removed = 0;
        while (removed < count) {
            int group = prefix ? removed / GROUP : (count - removed - 1) / GROUP;
            int i = group * 6;
            boolean behind = switch (b) {
                case BUCKET_DOWN -> y > a[i + 4] + 0.125f;
                case BUCKET_UP -> y < a[i + 1] - 0.125f;
                case BUCKET_SOUTH -> z < a[i + 2] - 0.125f;
                case BUCKET_NORTH -> z > a[i + 5] + 0.125f;
                case BUCKET_EAST -> x < a[i] - 0.125f;
                case BUCKET_WEST -> x > a[i + 3] + 0.125f;
                default -> false;
            };
            // A one-block guard keeps groups near the frustum edge. Keep invalid bounds too.
            if (!Float.isFinite(a[i] + a[i + 1] + a[i + 2] + a[i + 3] + a[i + 4] + a[i + 5])) break;
            if (!behind && view.isVisible(new AABB(
                    (double) origin.getX() + a[i] - 1, (double) origin.getY() + a[i + 1] - 1, (double) origin.getZ() + a[i + 2] - 1,
                    (double) origin.getX() + a[i + 3] + 1, (double) origin.getY() + a[i + 4] + 1, (double) origin.getZ() + a[i + 5] + 1))) break;
            removed += Math.min(GROUP, count - group * GROUP);
        }
        return removed;
    }
}
