package io.github.imcinq.puremetal.mixin.perf;

import com.mojang.blaze3d.vertex.MeshData;
import io.github.imcinq.puremetal.perf.TerrainDrawList;
import io.github.imcinq.puremetal.perf.TerrainFaceCulling;
import net.minecraft.client.renderer.chunk.ChunkSectionLayer;
import net.minecraft.client.renderer.chunk.CompiledSectionMesh;
import net.minecraft.client.renderer.chunk.SectionCompiler;
import net.minecraft.client.renderer.chunk.TranslucencyPointOfView;
import org.jspecify.annotations.Nullable;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Stores per-layer directional face buckets directly on CompiledSectionMesh for O(1) lookup during draw extraction. */
@Mixin(CompiledSectionMesh.class)
public abstract class CompiledSectionMeshCullingMixin implements TerrainFaceCulling.CompiledMeshBucketsHolder, TerrainDrawList.Holder {
    @Unique private TerrainDrawList.@Nullable Slots puremetal$slots;
    @Unique private TerrainFaceCulling.@Nullable Buckets puremetal$solidBuckets;
    @Unique private TerrainFaceCulling.@Nullable Buckets puremetal$cutoutBuckets;

    @Inject(
        method = "<init>(Lnet/minecraft/client/renderer/chunk/TranslucencyPointOfView;Lnet/minecraft/client/renderer/chunk/SectionCompiler$Results;J)V",
        at = @At("TAIL")
    )
    private void puremetal$copyFaceBuckets(
        final TranslucencyPointOfView pov, final SectionCompiler.Results results, final long start, final CallbackInfo ci
    ) {
        MeshData solid = results.renderedLayers.get(ChunkSectionLayer.SOLID);
        if (solid instanceof TerrainFaceCulling.MeshBucketsHolder holder) {
            this.puremetal$solidBuckets = holder.puremetal$faceBuckets();
        }
        MeshData cutout = results.renderedLayers.get(ChunkSectionLayer.CUTOUT);
        if (cutout instanceof TerrainFaceCulling.MeshBucketsHolder holder) {
            this.puremetal$cutoutBuckets = holder.puremetal$faceBuckets();
        }
    }

    @Override
    public TerrainDrawList.@Nullable Slots puremetal$slots() {
        return this.puremetal$slots;
    }

    @Override
    public void puremetal$setSlots(final TerrainDrawList.@Nullable Slots slots) {
        this.puremetal$slots = slots;
    }

    @Override
    public TerrainFaceCulling.@Nullable Buckets puremetal$faceBuckets(final ChunkSectionLayer layer) {
        if (layer == ChunkSectionLayer.SOLID) {
            return this.puremetal$solidBuckets;
        }
        if (layer == ChunkSectionLayer.CUTOUT) {
            return this.puremetal$cutoutBuckets;
        }
        return null;
    }
}
