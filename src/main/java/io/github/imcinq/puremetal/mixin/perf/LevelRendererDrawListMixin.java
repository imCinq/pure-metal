package io.github.imcinq.puremetal.mixin.perf;

import com.llamalad7.mixinextras.injector.ModifyExpressionValue;
import com.llamalad7.mixinextras.injector.wrapmethod.WrapMethod;
import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.renderpearl.api.buffers.GpuBufferSlice;
import com.mojang.renderpearl.api.pipeline.PrimitiveTopology;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import io.github.imcinq.puremetal.perf.CullSway;
import io.github.imcinq.puremetal.perf.TerrainDrawList;
import io.github.imcinq.puremetal.perf.TerrainShaderProof;
import io.github.imcinq.puremetal.visual.Shaders;
import it.unimi.dsi.fastutil.objects.ObjectArrayList;
import java.util.List;
import net.minecraft.client.renderer.DynamicGpuData;
import net.minecraft.client.renderer.LevelRenderer;
import net.minecraft.client.renderer.chunk.ChunkSectionsToRender;
import net.minecraft.client.renderer.chunk.SectionRenderDispatcher;
import net.minecraft.client.renderer.state.OptionsRenderState;
import net.minecraft.client.renderer.state.level.LevelRenderState;
import net.minecraft.client.renderer.texture.TextureAtlas;
import net.minecraft.client.renderer.texture.TextureManager;
import net.minecraft.util.Util;
import org.joml.Matrix4fc;
import org.jspecify.annotations.Nullable;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.ModifyArg;

/** The frame's chunk draws from {@link TerrainDrawList} instead of Minecraft's per-section lookups. */
@Mixin(LevelRenderer.class)
public abstract class LevelRendererDrawListMixin {
    @Shadow @Final private LevelRenderState levelRenderState;
    @Shadow @Final private TextureManager textureManager;
    @Shadow @Final private OptionsRenderState optionsRenderState;
    @Shadow @Final private ObjectArrayList<SectionRenderDispatcher.RenderSection> visibleSections;
    @Shadow private @Nullable SectionRenderDispatcher sectionRenderDispatcher;

    @Unique private final TerrainDrawList puremetal$drawList = new TerrainDrawList();

    @WrapMethod(method = "prepareChunkRendersIndirect")
    private ChunkSectionsToRender puremetal$prepareDrawList(
        final Matrix4fc modelView, final boolean ordered, final Operation<ChunkSectionsToRender> original
    ) {
        long start = TerrainDrawList.Timing.ENABLED ? System.nanoTime() : 0L;
        ChunkSectionsToRender result = TerrainDrawList.ready() ? this.puremetal$buildDrawList(modelView, ordered) : null;
        boolean fast = result != null;
        if (!fast) {
            result = original.call(modelView, ordered);
        }
        if (TerrainDrawList.Timing.ENABLED) {
            TerrainDrawList.Timing.add(fast, System.nanoTime() - start);
        }
        if (fast && TerrainDrawList.CHECK) {
            TerrainDrawList.Check.running = true;
            try {
                original.call(modelView, ordered);
                TerrainDrawList.Check.end();
            } finally {
                TerrainDrawList.Check.running = false;
            }
        }
        return result;
    }

    @Unique
    private @Nullable ChunkSectionsToRender puremetal$buildDrawList(final Matrix4fc modelView, final boolean ordered) {
        SectionRenderDispatcher dispatcher = this.sectionRenderDispatcher;
        var camera = this.levelRenderState.cameraRenderState;
        if (dispatcher == null || camera.pos == null) {
            return null;
        }
        boolean cull = !camera.isFrustumCaptured && camera.cullFrustum != null && TerrainShaderProof.stockTerrain()
            && Shaders.preset() == Shaders.Preset.OFF;
        double sway = cull ? CullSway.of(camera, this.levelRenderState.playerRenderState) : -1.0;
        TerrainDrawList list = this.puremetal$drawList;
        dispatcher.lock();
        try {
            if (!list.collect(this.visibleSections, dispatcher, ordered, Util.getMillis(), Util.toMillis(this.optionsRenderState.chunkSectionFadeInTime),
                camera.pos, sway < 0.0 ? null : camera.cullFrustum, sway)) {
                return null;
            }
        } finally {
            dispatcher.unlock();
        }
        GpuTextureView atlas = this.textureManager.getTexture(TextureAtlas.LOCATION_BLOCKS).textureView();
        var draws = list.writeCommands(ordered);
        GpuBufferSlice transform = RenderSystem.getDynamicUniforms().writeTerrainTransform(modelView, atlas.getWidth(0), atlas.getHeight(0));
        GpuBufferSlice infos = list.writeInfos();
        int largest = list.largestIndexCount();
        var quads = RenderSystem.getSequentialBuffer(PrimitiveTopology.QUADS);
        if (largest != 0) {
            quads.requestIndexCount(largest);
        }
        return new ChunkSectionsToRender.DrawIndirect(transform, draws, largest, infos);
    }

    // The comparison with Minecraft's own list; these run only when Minecraft builds one.

    @ModifyExpressionValue(method = "prepareChunkRendersIndirect", at = @At(value = "INVOKE",
        target = "Lnet/minecraft/client/renderer/LevelRenderer;extractSectionDrawGroups(ZLjava/util/List;Ljava/util/Map;)I"))
    private int puremetal$checkLargest(final int largest) {
        if (TerrainDrawList.CHECK && TerrainDrawList.Check.running) {
            TerrainDrawList.Check.largest(largest, this.puremetal$drawList.largestIndexCount());
        }
        return largest;
    }

    @ModifyArg(method = "prepareChunkRendersIndirect", at = @At(value = "INVOKE",
        target = "Lnet/minecraft/client/renderer/DynamicGpuData;writeChunkSectionCommands(Ljava/util/List;)[Lcom/mojang/renderpearl/api/buffers/GpuBufferSlice;"))
    private List<List<DynamicGpuData.IndexedDraw>> puremetal$checkCommands(final List<List<DynamicGpuData.IndexedDraw>> draws) {
        if (TerrainDrawList.CHECK && TerrainDrawList.Check.running) {
            TerrainDrawList.Check.commands(draws);
        }
        return draws;
    }

    @ModifyArg(method = "prepareChunkRendersIndirect", at = @At(value = "INVOKE",
        target = "Lnet/minecraft/client/renderer/DynamicGpuData;writeChunkSectionsInstanced(Ljava/util/List;)Lcom/mojang/renderpearl/api/buffers/GpuBufferSlice;"))
    private List<DynamicGpuData.ChunkSectionInfo> puremetal$checkInfos(final List<DynamicGpuData.ChunkSectionInfo> infos) {
        if (TerrainDrawList.CHECK && TerrainDrawList.Check.running) {
            TerrainDrawList.Check.infos(infos);
        }
        return infos;
    }

    @ModifyExpressionValue(method = "prepareChunkRendersIndirect", at = @At(value = "NEW",
        target = "net/minecraft/client/renderer/chunk/ChunkSectionsToRender$GpuMultiDrawIndexedIndirect"))
    private ChunkSectionsToRender.GpuMultiDrawIndexedIndirect puremetal$checkBuffers(final ChunkSectionsToRender.GpuMultiDrawIndexedIndirect draw) {
        if (TerrainDrawList.CHECK && TerrainDrawList.Check.running) {
            TerrainDrawList.Check.buffers(draw);
        }
        return draw;
    }
}
