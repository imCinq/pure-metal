package io.github.imcinq.puremetal.perf;

import java.util.List;
import net.minecraft.client.renderer.culling.Frustum;
import net.minecraft.core.BlockPos;
import net.minecraft.world.phys.Vec3;
import net.minecraft.client.renderer.DynamicGpuData;
import net.minecraft.client.renderer.chunk.ChunkSectionLayer;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import org.joml.Vector3fc;
import org.jspecify.annotations.Nullable;
import org.lwjgl.system.MemoryUtil;

/**
 * Vanilla terrain directional back-face culling for unsorted cull-enabled chunk layers ({@code SOLID} and {@code CUTOUT}).
 *
 * <p>During section meshing on worker threads, each emitted quad is classified by its exact geometric triangle winding
 * into one of 6 cardinal normal buckets (or an always-drawn unassigned bucket), and faces are counting-sorted into
 * contiguous bucket ranges before the baked-quad table is appended. At draw-group extraction time, any cardinal bucket
 * whose plane bound is strictly behind the camera (with a conservative margin absorbing position-packing quantization)
 * is guaranteed to be back-face culled by the GPU and is omitted. Adjacent visible buckets (skipping empty buckets) are
 * merged into minimal indirect draw ranges using {@code baseVertex = startQuad * 4}, which preserves the shared
 * sequential quad index buffer and the section's baked-quad table offsets verbatim.
 *
 * <p>Opt-out: {@code -Dpuremetal.disableTerrainFaceCulling=true}.
 */
public final class TerrainFaceCulling {
    public static final boolean ENABLED = !Boolean.getBoolean("puremetal.disableTerrainFaceCulling");

    // Bucket order minimizes draw splits: DOWN is rarely visible outdoors, UP + UNASSIGNED sit in the middle between
    // (SOUTH, EAST) and (WEST, NORTH), so 2 of the 4 horizontal quadrants emit a single contiguous draw and the other 2
    // emit at most 2 draws (and 1 draw whenever the single interior culled bucket is empty or <= GAP_BRIDGE_QUADS).
    public static final int BUCKET_DOWN = 0;       // -Y: visible when relY <= maxDownY + EPS
    public static final int BUCKET_SOUTH = 1;      // +Z: visible when relZ >= minSouthZ - EPS
    public static final int BUCKET_EAST = 2;       // +X: visible when relX >= minEastX - EPS
    public static final int BUCKET_UP = 3;         // +Y: visible when relY >= minUpY - EPS
    public static final int BUCKET_UNASSIGNED = 4; // always visible (non-axis-aligned or non-planar)
    public static final int BUCKET_WEST = 5;       // -X: visible when relX <= maxWestX + EPS
    public static final int BUCKET_NORTH = 6;      // -Z: visible when relZ <= maxNorthZ + EPS
    public static final int BUCKET_COUNT = 7;
    /** Ints per range of {@link Buckets#ranges}, and room for the most ranges 7 buckets can split into. */
    static final int RANGE_STRIDE = 4;
    static final int RANGE_WORDS = 4 * RANGE_STRIDE;

    /**
     * Maximum culled quads in an interior gap between two visible buckets that we bridge to emit 1 draw instead of 2.
     * Bridging back-facing quads has zero visual effect (the GPU still back-face culls them) and avoids extra draw overhead.
     */
    private static final int GAP_BRIDGE_QUADS = Integer.getInteger("puremetal.terrainGapBridgeQuads", 96);

    /** Conservative margin (1/16 block) absorbing SectionBufferBuilder.packPositionChannel (1/30) and float rounding. */
    private static final float EPS = 0.0625F;
    private static final float PLANAR_EPS = 1.0E-5F;
    private static final float AREA_EPS = 1.0E-7F;

    private TerrainFaceCulling() {
    }

    /** Attached to {@code MeshData} during {@code SectionBufferBuilder.build()}. */
    public interface MeshBucketsHolder {
        @Nullable Buckets puremetal$faceBuckets();

        void puremetal$setFaceBuckets(@Nullable Buckets buckets);
    }

    /** Attached to {@code CompiledSectionMesh} from {@code SectionCompiler.Results}. */
    public interface CompiledMeshBucketsHolder {
        @Nullable Buckets puremetal$faceBuckets(ChunkSectionLayer layer);
    }

    /**
     * Classifies a {@link BakedQuad} strictly from its 4 vertex positions and CCW triangle winding of both
     * {@code (p0, p1, p2)} and {@code (p0, p2, p3)}. Any non-planar, tilted, or mixed-winding quad returns
     * {@link #BUCKET_UNASSIGNED} so it is never culled.
     */
    public static byte classifyQuad(final BakedQuad quad) {
        Vector3fc p0 = quad.position0();
        Vector3fc p1 = quad.position1();
        Vector3fc p2 = quad.position2();
        Vector3fc p3 = quad.position3();

        float e1x = p1.x() - p0.x();
        float e1y = p1.y() - p0.y();
        float e1z = p1.z() - p0.z();

        float e2x = p2.x() - p0.x();
        float e2y = p2.y() - p0.y();
        float e2z = p2.z() - p0.z();

        float e3x = p3.x() - p0.x();
        float e3y = p3.y() - p0.y();
        float e3z = p3.z() - p0.z();

        if (Math.abs(e1x) < PLANAR_EPS && Math.abs(e2x) < PLANAR_EPS && Math.abs(e3x) < PLANAR_EPS) {
            float nx1 = e1y * e2z - e1z * e2y;
            float nx2 = e2y * e3z - e2z * e3y;
            if (nx1 >= 0.0F && nx2 >= 0.0F && (nx1 + nx2) > AREA_EPS) {
                return BUCKET_EAST;
            }
            if (nx1 <= 0.0F && nx2 <= 0.0F && (nx1 + nx2) < -AREA_EPS) {
                return BUCKET_WEST;
            }
            return BUCKET_UNASSIGNED;
        }
        if (Math.abs(e1y) < PLANAR_EPS && Math.abs(e2y) < PLANAR_EPS && Math.abs(e3y) < PLANAR_EPS) {
            float ny1 = e1z * e2x - e1x * e2z;
            float ny2 = e2z * e3x - e2x * e3z;
            if (ny1 >= 0.0F && ny2 >= 0.0F && (ny1 + ny2) > AREA_EPS) {
                return BUCKET_UP;
            }
            if (ny1 <= 0.0F && ny2 <= 0.0F && (ny1 + ny2) < -AREA_EPS) {
                return BUCKET_DOWN;
            }
            return BUCKET_UNASSIGNED;
        }
        if (Math.abs(e1z) < PLANAR_EPS && Math.abs(e2z) < PLANAR_EPS && Math.abs(e3z) < PLANAR_EPS) {
            float nz1 = e1x * e2y - e1y * e2x;
            float nz2 = e2x * e3y - e2y * e3x;
            if (nz1 >= 0.0F && nz2 >= 0.0F && (nz1 + nz2) > AREA_EPS) {
                return BUCKET_SOUTH;
            }
            if (nz1 <= 0.0F && nz2 <= 0.0F && (nz1 + nz2) < -AREA_EPS) {
                return BUCKET_NORTH;
            }
            return BUCKET_UNASSIGNED;
        }
        return BUCKET_UNASSIGNED;
    }

    /**
     * Counting-sorts {@code faceCount} fixed-size face records at {@code baseAddress} into contiguous bucket ranges
     * {@code 0..6}. Returns false if scratch memory cannot be allocated (caller leaves faces unsorted).
     */
    public static boolean sortFacesInPlace(
        final long baseAddress, final int faceCount, final int faceSize, final byte[] faceBuckets, final int[] bucketCounts
    ) {
        long totalBytes = (long) faceCount * faceSize;
        if (totalBytes <= 0L) {
            return false;
        }
        int[] writePos = new int[BUCKET_COUNT];
        int offset = 0;
        for (int b = 0; b < BUCKET_COUNT; b++) {
            writePos[b] = offset;
            offset += bucketCounts[b];
        }
        long scratch = MemoryUtil.nmemAlloc(totalBytes);
        if (scratch == 0L) {
            return false;
        }
        try {
            if (faceSize == 32) {
                // Vanilla face records are four words. Avoid a variable-size native copy per face.
                for (int i = 0; i < faceCount; i++) {
                    long src = baseAddress + i * 32L;
                    long dst = scratch + writePos[faceBuckets[i]]++ * 32L;
                    MemoryUtil.memPutLong(dst, MemoryUtil.memGetLong(src));
                    MemoryUtil.memPutLong(dst + 8, MemoryUtil.memGetLong(src + 8));
                    MemoryUtil.memPutLong(dst + 16, MemoryUtil.memGetLong(src + 16));
                    MemoryUtil.memPutLong(dst + 24, MemoryUtil.memGetLong(src + 24));
                }
            } else {
                for (int i = 0; i < faceCount; i++) {
                    int dstIndex = writePos[faceBuckets[i]]++;
                    MemoryUtil.memCopy(baseAddress + (long) i * faceSize, scratch + (long) dstIndex * faceSize, faceSize);
                }
            }
            MemoryUtil.memCopy(scratch, baseAddress, totalBytes);
            return true;
        } finally {
            MemoryUtil.nmemFree(scratch);
        }
    }

    /** Per-section, per-layer directional bucket counts and tight plane bounds (section-local coordinates). */
    public static final class Buckets {
        // Only benchmark sessions need a mutable limit. Normal draws use the original constant.
        private static final boolean TEST_GAPS = "terrainGaps".equals(System.getProperty("puremetal.benchAB"));
        private static volatile int testLimit = GAP_BRIDGE_QUADS;

        public static void setBenchmarkGapLimit(boolean enabled, int candidate) {
            testLimit = enabled ? candidate : GAP_BRIDGE_QUADS;
        }

        private final @Nullable TerrainRangeBounds bounds;
        private final @Nullable TerrainLayerBounds layerBounds;
        private final int c0, c1, c2, c3, c4, c5, c6;
        private final int nonEmptyMask;
        private final float maxDownY;
        private final float maxNorthZ;
        private final float maxWestX;
        private final float minEastX;
        private final float minSouthZ;
        private final float minUpY;

        public Buckets(
            final int[] counts,
            final float maxDownY, final float maxNorthZ, final float maxWestX,
            final float minEastX, final float minSouthZ, final float minUpY, @Nullable TerrainRangeBounds bounds
        ) {
            this(counts, maxDownY, maxNorthZ, maxWestX, minEastX, minSouthZ, minUpY, bounds, null);
        }

        public boolean layerVisible(Frustum frustum, BlockPos origin, Vec3 cam, double sway) {
            return layerBounds == null || layerBounds.visible(frustum, origin, cam, sway);
        }

        public Buckets(
            final int[] counts,
            final float maxDownY, final float maxNorthZ, final float maxWestX,
            final float minEastX, final float minSouthZ, final float minUpY, @Nullable TerrainRangeBounds bounds,
            @Nullable TerrainLayerBounds layerBounds
        ) {
            this.layerBounds = layerBounds;
            this.bounds = bounds;
            this.c0 = counts[0];
            this.c1 = counts[1];
            this.c2 = counts[2];
            this.c3 = counts[3];
            this.c4 = counts[4];
            this.c5 = counts[5];
            this.c6 = counts[6];
            int mask = 0;
            for (int b = 0; b < BUCKET_COUNT; b++) {
                if (counts[b] > 0) {
                    mask |= 1 << b;
                }
            }
            this.nonEmptyMask = mask;
            this.maxDownY = maxDownY;
            this.maxNorthZ = maxNorthZ;
            this.maxWestX = maxWestX;
            this.minEastX = minEastX;
            this.minSouthZ = minSouthZ;
            this.minUpY = minUpY;
        }

        private int count(final int bucket) {
            return switch (bucket) {
                case 0 -> this.c0;
                case 1 -> this.c1;
                case 2 -> this.c2;
                case 3 -> this.c3;
                case 4 -> this.c4;
                case 5 -> this.c5;
                default -> this.c6;
            };
        }

        /** Bitmask of non-empty buckets that may contain front-facing quads for camera at section-relative {@code (relX, relY, relZ)}. */
        public int visibleMask(final float relX, final float relY, final float relZ) {
            int mask = 1 << BUCKET_UNASSIGNED;
            if (relY <= this.maxDownY + EPS) mask |= 1 << BUCKET_DOWN;
            if (relZ <= this.maxNorthZ + EPS) mask |= 1 << BUCKET_NORTH;
            if (relX <= this.maxWestX + EPS) mask |= 1 << BUCKET_WEST;
            if (relX >= this.minEastX - EPS) mask |= 1 << BUCKET_EAST;
            if (relZ >= this.minSouthZ - EPS) mask |= 1 << BUCKET_SOUTH;
            if (relY >= this.minUpY - EPS) mask |= 1 << BUCKET_UP;
            return mask & this.nonEmptyMask;
        }

        /** Emits minimal merged indirect draw ranges for every visible bucket, bridging tiny interior culled gaps. */
        public void emitDraws(
            final List<DynamicGpuData.IndexedDraw> draws,
            final float relX, final float relY, final float relZ, final int baseInstance, @Nullable Frustum view, BlockPos origin
        ) {
            int[] out = new int[RANGE_WORDS];
            int n = this.ranges(this.visibleMask(relX, relY, relZ), out);
            for (int i = 0; i < n; i += RANGE_STRIDE) {
                emitRange(draws, out[i], out[i + 1], baseInstance, out[i + 2], out[i + 3], relX, relY, relZ, view, origin);
            }
        }

        /** The merged ranges for a {@link #visibleMask}: start quad, quad count, first and last bucket of each. Returns the ints written. */
        int ranges(final int vis, final int[] out) {
            if (vis == 0) {
                return 0;
            }
            int gapLimit = TEST_GAPS ? testLimit : GAP_BRIDGE_QUADS;
            int quadOffset = 0;
            int n = 0;
            int runCount = 0;
            int gapCount = 0;
            for (int b = 0; b < BUCKET_COUNT; b++) {
                int c = this.count(b);
                if (c == 0) {
                    continue;
                }
                if ((vis & (1 << b)) != 0) {
                    if (runCount == 0) {
                        out[n] = quadOffset;
                        out[n + 2] = b;
                        runCount = c;
                    } else if (gapCount == 0 || gapCount <= gapLimit) {
                        runCount += gapCount + c;
                    } else {
                        out[n + 1] = runCount;
                        n += RANGE_STRIDE;
                        out[n] = quadOffset;
                        out[n + 2] = b;
                        runCount = c;
                    }
                    gapCount = 0;
                    out[n + 3] = b;
                } else if (runCount > 0) {
                    gapCount += c;
                }
                quadOffset += c;
            }
            out[n + 1] = runCount;
            return n + RANGE_STRIDE;
        }

        private void emitRange(List<DynamicGpuData.IndexedDraw> draws, int start, int count, int instance,
                               int first, int last, float x, float y, float z, @Nullable Frustum view, BlockPos origin) {
            if (TerrainRangeBounds.ENABLED && view != null && bounds != null) {
                int left = bounds.trim(first, count(first), true, x, y, z, view, origin);
                int right = bounds.trim(last, count(last), false, x, y, z, view, origin);
                // Both scans may cover the entire same bucket.
                if (left + right >= count) return;
                start += left;
                count -= left + right;
            }
            draws.add(new DynamicGpuData.IndexedDraw(count * 6, 1, 0, start * 4, instance));
        }
    }
}
