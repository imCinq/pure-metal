package io.github.imcinq.puremetal.mixin.perf;

import com.mojang.blaze3d.vertex.ByteBufferBuilder;
import com.mojang.blaze3d.vertex.MeshData;
import com.mojang.blaze3d.vertex.SectionBufferBuilder;
import io.github.imcinq.puremetal.perf.TerrainFaceCulling;
import io.github.imcinq.puremetal.perf.TerrainLayerBounds;
import io.github.imcinq.puremetal.perf.TerrainRangeBounds;
import java.util.Arrays;
import net.minecraft.client.renderer.chunk.ChunkSectionLayer;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import org.jspecify.annotations.Nullable;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/**
 * Classifies SOLID and CUTOUT terrain quads by exact geometric cardinal normal during section meshing and sorts
 * the face-instance array into contiguous directional buckets in {@link SectionBufferBuilder#build()} right before
 * the baked-quad table is appended.
 */
@Mixin(SectionBufferBuilder.class)
public abstract class SectionBufferBuilderCullingMixin {
    @Shadow @Final private ByteBufferBuilder buffer;
    @Shadow @Final private ChunkSectionLayer layer;
    @Shadow private int vertices;

    @Unique private byte @Nullable [] puremetal$faceBuckets;
    @Unique private int puremetal$faceCount;
    @Unique private @Nullable TerrainRangeBounds puremetal$bounds;
    @Unique private TerrainLayerBounds.@Nullable Builder puremetal$layerBounds;
    @Unique private int @Nullable [] puremetal$bucketCounts;
    @Unique private float puremetal$maxDownY = -Float.MAX_VALUE;
    @Unique private float puremetal$maxNorthZ = -Float.MAX_VALUE;
    @Unique private float puremetal$maxWestX = -Float.MAX_VALUE;
    @Unique private float puremetal$minEastX = Float.MAX_VALUE;
    @Unique private float puremetal$minSouthZ = Float.MAX_VALUE;
    @Unique private float puremetal$minUpY = Float.MAX_VALUE;
    @Unique private TerrainFaceCulling.@Nullable Buckets puremetal$builtBuckets;

    @Inject(
        method = "addQuad(Lnet/minecraft/client/resources/model/geometry/BakedQuad;FFFIIJ)V",
        at = @At("TAIL")
    )
    private void puremetal$recordFaceBucket(
        final BakedQuad quad, final float x, final float y, final float z,
        final int color, final int brightness, final long light, final CallbackInfo ci
    ) {
        if (this.layer == ChunkSectionLayer.TRANSLUCENT) {
            return;
        }
        int idx = this.puremetal$faceCount++;
        byte[] buckets = this.puremetal$faceBuckets;
        if (buckets == null) {
            buckets = new byte[256];
            this.puremetal$faceBuckets = buckets;
            this.puremetal$bucketCounts = new int[TerrainFaceCulling.BUCKET_COUNT];
        } else if (idx >= buckets.length) {
            buckets = Arrays.copyOf(buckets, buckets.length << 1);
            this.puremetal$faceBuckets = buckets;
        }
        if (this.puremetal$layerBounds == null) this.puremetal$layerBounds = new TerrainLayerBounds.Builder();
        byte bucket = this.puremetal$layerBounds.add(x, y, z, quad);
        buckets[idx] = bucket;
        if (TerrainRangeBounds.ENABLED) {
            if (this.puremetal$bounds == null) this.puremetal$bounds = new TerrainRangeBounds();
            this.puremetal$bounds.add(bucket, this.puremetal$bucketCounts[bucket], x, y, z, quad);
        }
        this.puremetal$bucketCounts[bucket]++;
        switch (bucket) {
            case TerrainFaceCulling.BUCKET_DOWN -> {
                float planeY = y + quad.position0().y();
                if (planeY > this.puremetal$maxDownY) this.puremetal$maxDownY = planeY;
            }
            case TerrainFaceCulling.BUCKET_NORTH -> {
                float planeZ = z + quad.position0().z();
                if (planeZ > this.puremetal$maxNorthZ) this.puremetal$maxNorthZ = planeZ;
            }
            case TerrainFaceCulling.BUCKET_WEST -> {
                float planeX = x + quad.position0().x();
                if (planeX > this.puremetal$maxWestX) this.puremetal$maxWestX = planeX;
            }
            case TerrainFaceCulling.BUCKET_EAST -> {
                float planeX = x + quad.position0().x();
                if (planeX < this.puremetal$minEastX) this.puremetal$minEastX = planeX;
            }
            case TerrainFaceCulling.BUCKET_SOUTH -> {
                float planeZ = z + quad.position0().z();
                if (planeZ < this.puremetal$minSouthZ) this.puremetal$minSouthZ = planeZ;
            }
            case TerrainFaceCulling.BUCKET_UP -> {
                float planeY = y + quad.position0().y();
                if (planeY < this.puremetal$minUpY) this.puremetal$minUpY = planeY;
            }
            default -> {
            }
        }
    }

    @Inject(
        method = "build",
        at = @At(value = "INVOKE", target = "Ljava/util/ArrayList;iterator()Ljava/util/Iterator;")
    )
    private void puremetal$sortFacesBeforeBakedQuads(final CallbackInfoReturnable<@Nullable MeshData> cir) {
        this.puremetal$builtBuckets = null;
        if (this.layer == ChunkSectionLayer.TRANSLUCENT || this.puremetal$faceCount <= 0
            || this.puremetal$faceBuckets == null || this.puremetal$bucketCounts == null) {
            return;
        }
        int faceCount = this.puremetal$faceCount;
        if (this.vertices != faceCount * 4 || !(this.buffer instanceof ByteBufferBuilderAccessor accessor)) {
            return;
        }
        int faceSize = this.layer.vertexBufferFaceSize();
        long start = accessor.puremetal$nextResultOffset();
        long end = accessor.puremetal$writeOffset();
        if (end - start != (long) faceCount * faceSize) {
            return;
        }
        // Only sort if faces span multiple buckets (a single-bucket section is already sorted, just keep its metadata).
        int nonEmpty = 0;
        for (int b = 0; b < TerrainFaceCulling.BUCKET_COUNT; b++) {
            if (this.puremetal$bucketCounts[b] > 0) {
                nonEmpty++;
            }
        }
        if (nonEmpty <= 1 || TerrainFaceCulling.sortFacesInPlace(
            accessor.puremetal$pointer() + start, faceCount, faceSize, this.puremetal$faceBuckets, this.puremetal$bucketCounts
        )) {
            this.puremetal$builtBuckets = new TerrainFaceCulling.Buckets(
                this.puremetal$bucketCounts,
                this.puremetal$maxDownY, this.puremetal$maxNorthZ, this.puremetal$maxWestX,
                this.puremetal$minEastX, this.puremetal$minSouthZ, this.puremetal$minUpY,
                this.puremetal$bounds, this.puremetal$layerBounds == null ? null : this.puremetal$layerBounds.bounds()
            );
        }
    }

    @Inject(method = "build", at = @At("RETURN"))
    private void puremetal$attachBuckets(final CallbackInfoReturnable<@Nullable MeshData> cir) {
        MeshData mesh = cir.getReturnValue();
        if (mesh instanceof TerrainFaceCulling.MeshBucketsHolder holder && this.puremetal$builtBuckets != null) {
            holder.puremetal$setFaceBuckets(this.puremetal$builtBuckets);
        }
        this.puremetal$builtBuckets = null;
        this.puremetal$bounds = null;
        this.puremetal$layerBounds = null;
        this.puremetal$faceBuckets = null;
        this.puremetal$bucketCounts = null;
    }
}
