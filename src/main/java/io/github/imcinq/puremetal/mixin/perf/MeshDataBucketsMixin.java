package io.github.imcinq.puremetal.mixin.perf;

import com.mojang.blaze3d.vertex.MeshData;
import io.github.imcinq.puremetal.perf.TerrainFaceCulling;
import org.jspecify.annotations.Nullable;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Unique;

/** Carries directional face bucket metadata from SectionBufferBuilder.build() to CompiledSectionMesh. */
@Mixin(MeshData.class)
public abstract class MeshDataBucketsMixin implements TerrainFaceCulling.MeshBucketsHolder {
    @Unique
    private TerrainFaceCulling.@Nullable Buckets puremetal$faceBuckets;

    @Override
    public TerrainFaceCulling.@Nullable Buckets puremetal$faceBuckets() {
        return this.puremetal$faceBuckets;
    }

    @Override
    public void puremetal$setFaceBuckets(final TerrainFaceCulling.@Nullable Buckets buckets) {
        this.puremetal$faceBuckets = buckets;
    }
}
