package io.github.imcinq.puremetal.perf;

import com.mojang.blaze3d.vertex.SectionBufferBuilder;
import net.minecraft.client.renderer.culling.Frustum;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.core.BlockPos;
import net.minecraft.world.phys.AABB;
import net.minecraft.world.phys.Vec3;
import org.jspecify.annotations.Nullable;

/** Built with a section's solid or cutout mesh, then read only for that mesh's lifetime. */
public final class TerrainLayerBounds {
    private static final double GUARD = 0.125;
    private float minX = Float.POSITIVE_INFINITY, minY = minX, minZ = minX;
    private float maxX = Float.NEGATIVE_INFINITY, maxY = maxX, maxZ = maxX;

    /** Local to one mesh build. Only the bounds survive, never the cached model references. */
    public static final class Builder {
        private final Shape[] shapes = new Shape[64];
        private final TerrainLayerBounds bounds = new TerrainLayerBounds();

        public byte add(float x, float y, float z, BakedQuad quad) {
            // Vanilla reuses baked models across block positions. Hash collisions only cause recomputation.
            int slot = System.identityHashCode(quad) & (shapes.length - 1);
            Shape shape = shapes[slot];
            if (shape == null) shapes[slot] = shape = new Shape();
            if (shape.quad != quad) shape.set(quad);
            bounds.include(x, y, z, shape);
            return shape.bucket;
        }

        public TerrainLayerBounds bounds() {
            return bounds;
        }
    }

    private static final class Shape {
        private @Nullable BakedQuad quad;
        private byte bucket;
        private float minX, minY, minZ, maxX, maxY, maxZ;

        private void set(BakedQuad quad) {
            this.quad = quad;
            bucket = TerrainFaceCulling.classifyQuad(quad);
            var p0 = quad.position0();
            var p1 = quad.position1();
            var p2 = quad.position2();
            var p3 = quad.position3();
            minX = Math.min(Math.min(p0.x(), p1.x()), Math.min(p2.x(), p3.x()));
            maxX = Math.max(Math.max(p0.x(), p1.x()), Math.max(p2.x(), p3.x()));
            minY = Math.min(Math.min(p0.y(), p1.y()), Math.min(p2.y(), p3.y()));
            maxY = Math.max(Math.max(p0.y(), p1.y()), Math.max(p2.y(), p3.y()));
            minZ = Math.min(Math.min(p0.z(), p1.z()), Math.min(p2.z(), p3.z()));
            maxZ = Math.max(Math.max(p0.z(), p1.z()), Math.max(p2.z(), p3.z()));
        }
    }

    private void include(float x, float y, float z, Shape shape) {
        // Use the translation the vertex shader sees, including quantization and byte wrapping.
        x = SectionBufferBuilder.unpackPositionChannel(SectionBufferBuilder.packPositionChannel(x));
        y = SectionBufferBuilder.unpackPositionChannel(SectionBufferBuilder.packPositionChannel(y));
        z = SectionBufferBuilder.unpackPositionChannel(SectionBufferBuilder.packPositionChannel(z));
        minX = Math.min(minX, x + shape.minX);
        maxX = Math.max(maxX, x + shape.maxX);
        minY = Math.min(minY, y + shape.minY);
        maxY = Math.max(maxY, y + shape.maxY);
        minZ = Math.min(minZ, z + shape.minZ);
        maxZ = Math.max(maxZ, z + shape.maxZ);
    }

    /** sway: see {@link CullSway}; it widens the guard with the distance of the farthest corner. */
    public boolean visible(Frustum frustum, BlockPos origin, Vec3 cam, double sway) {
        if (sway < 0.0) return true;
        if (!Float.isFinite(minX + minY + minZ + maxX + maxY + maxZ)) return true;
        double x = origin.getX(), y = origin.getY(), z = origin.getZ();
        double guard = GUARD;
        if (sway > 0.0) {
            double dx = Math.max(Math.abs(x + minX - cam.x), Math.abs(x + maxX - cam.x));
            double dy = Math.max(Math.abs(y + minY - cam.y), Math.abs(y + maxY - cam.y));
            double dz = Math.max(Math.abs(z + minZ - cam.z), Math.abs(z + maxZ - cam.z));
            guard += sway * Math.sqrt(dx * dx + dy * dy + dz * dz);
        }
        return frustum.isVisible(new AABB(
            x + minX - guard, y + minY - guard, z + minZ - guard,
            x + maxX + guard, y + maxY + guard, z + maxZ + guard));
    }
}
