package io.github.imcinq.puremetal.mixin.perf;

import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import com.llamalad7.mixinextras.injector.wrapoperation.WrapOperation;
import com.llamalad7.mixinextras.sugar.Local;
import io.github.imcinq.puremetal.perf.CullSway;
import io.github.imcinq.puremetal.perf.TerrainFaceCulling;
import io.github.imcinq.puremetal.perf.TerrainRangeBounds;
import io.github.imcinq.puremetal.perf.TerrainShaderProof;
import io.github.imcinq.puremetal.visual.Shaders;
import java.util.List;
import net.minecraft.client.renderer.DynamicGpuData;
import net.minecraft.client.renderer.LevelRenderer;
import net.minecraft.client.renderer.chunk.ChunkSectionLayer;
import net.minecraft.client.renderer.chunk.SectionMesh;
import net.minecraft.client.renderer.state.level.LevelRenderState;
import net.minecraft.core.BlockPos;
import net.minecraft.world.phys.Vec3;
import org.jspecify.annotations.Nullable;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Slice;

/**
 * Emits only front-facing directional face buckets for SOLID and CUTOUT vanilla terrain sections during
 * {@code LevelRenderer.extractSectionDrawGroups}, skipping sections whose every non-empty bucket is back-facing.
 */
@Mixin(LevelRenderer.class)
public abstract class LevelRendererFaceCullingMixin {
    @Shadow @Final private LevelRenderState levelRenderState;

    @WrapOperation(
        method = "extractSectionDrawGroups",
        at = @At(
            value = "INVOKE",
            target = "Lnet/minecraft/client/renderer/chunk/SectionMesh;getSectionDraw(Lnet/minecraft/client/renderer/chunk/ChunkSectionLayer;)Lnet/minecraft/client/renderer/chunk/SectionMesh$SectionDraw;"
        )
    )
    private SectionMesh.@Nullable SectionDraw puremetal$skipCulledSection(
        final SectionMesh mesh, final ChunkSectionLayer layer, final Operation<SectionMesh.SectionDraw> original,
        @Local final BlockPos renderOrigin
    ) {
        SectionMesh.SectionDraw draw = original.call(mesh, layer);
        if (draw == null || draw.hasCustomIndexBuffer() || layer == ChunkSectionLayer.TRANSLUCENT
            || !(mesh instanceof TerrainFaceCulling.CompiledMeshBucketsHolder holder)) {
            return draw;
        }
        TerrainFaceCulling.Buckets buckets = holder.puremetal$faceBuckets(layer);
        if (buckets == null) {
            return draw;
        }
        Vec3 cam = this.levelRenderState.cameraRenderState.pos;
        if (cam == null) {
            return draw;
        }
        float relX = (float) (cam.x - renderOrigin.getX());
        float relY = (float) (cam.y - renderOrigin.getY());
        float relZ = (float) (cam.z - renderOrigin.getZ());
        if (buckets.visibleMask(relX, relY, relZ) == 0) return null;
        var camera = this.levelRenderState.cameraRenderState;
        if (!camera.isFrustumCaptured && camera.cullFrustum != null && TerrainShaderProof.stockTerrain()
            && Shaders.preset() == Shaders.Preset.OFF && !buckets.layerVisible(camera.cullFrustum, renderOrigin, cam,
                CullSway.of(camera, this.levelRenderState.playerRenderState))) {
            return null;
        }
        return draw;
    }

    @WrapOperation(
        method = "extractSectionDrawGroups",
        slice = @Slice(from = @At(value = "NEW", target = "net/minecraft/client/renderer/DynamicGpuData$IndexedDraw")),
        at = @At(value = "INVOKE", target = "Ljava/util/List;add(Ljava/lang/Object;)Z", ordinal = 0)
    )
    @SuppressWarnings("unchecked")
    private boolean puremetal$emitCulledDraws(
        final List<DynamicGpuData.IndexedDraw> draws, final Object element, final Operation<Boolean> original,
        @Local final SectionMesh mesh, @Local final BlockPos renderOrigin,
        @Local final ChunkSectionLayer layer, @Local final SectionMesh.SectionDraw sectionDraw
    ) {
        if (layer == ChunkSectionLayer.TRANSLUCENT || sectionDraw.hasCustomIndexBuffer()
            || !(mesh instanceof TerrainFaceCulling.CompiledMeshBucketsHolder holder)) {
            return original.call(draws, element);
        }
        TerrainFaceCulling.Buckets buckets = holder.puremetal$faceBuckets(layer);
        if (buckets == null) {
            return original.call(draws, element);
        }
        Vec3 cam = this.levelRenderState.cameraRenderState.pos;
        if (cam == null) {
            return original.call(draws, element);
        }
        float relX = (float) (cam.x - renderOrigin.getX());
        float relY = (float) (cam.y - renderOrigin.getY());
        float relZ = (float) (cam.z - renderOrigin.getZ());
        var camera = this.levelRenderState.cameraRenderState;
        boolean trim = TerrainRangeBounds.active()
            && !camera.isFrustumCaptured && TerrainShaderProof.stockTerrain() && Shaders.preset() == Shaders.Preset.OFF
            && CullSway.of(camera, this.levelRenderState.playerRenderState) == 0.0;
        buckets.emitDraws(draws, relX, relY, relZ, ((DynamicGpuData.IndexedDraw) element).baseInstance(),
            trim ? camera.cullFrustum : null, renderOrigin);
        return true;
    }
}
