package io.github.imcinq.puremetal.mixin.lod.sodium;

import com.llamalad7.mixinextras.injector.v2.WrapWithCondition;
import com.llamalad7.mixinextras.sugar.Local;
import io.github.imcinq.puremetal.lod.CoarseMesher;
import io.github.imcinq.puremetal.lod.FaceGrid;
import io.github.imcinq.puremetal.lod.LodState;
import io.github.imcinq.puremetal.lod.LodTextureRepeat;
import io.github.imcinq.puremetal.lod.TerrainLod;
import io.github.imcinq.puremetal.lod.sodium.FaceMergeHost;
import io.github.imcinq.puremetal.lod.sodium.SodiumEmitter;
import io.github.imcinq.puremetal.lod.sodium.SodiumFaceMerger;
import io.github.imcinq.puremetal.MixinHooks;
import net.caffeinemc.mods.sodium.client.render.chunk.compile.ChunkBuildBuffers;
import net.caffeinemc.mods.sodium.client.render.chunk.compile.ChunkBuildContext;
import net.caffeinemc.mods.sodium.client.render.chunk.compile.ChunkBuildOutput;
import net.caffeinemc.mods.sodium.client.render.chunk.compile.pipeline.BlockRenderer;
import net.caffeinemc.mods.sodium.client.render.chunk.compile.pipeline.FluidRenderer;
import net.caffeinemc.mods.sodium.client.render.chunk.compile.tasks.ChunkBuilderMeshingTask;
import net.caffeinemc.mods.sodium.client.render.chunk.translucent_sorting.TranslucentGeometryCollector;
import net.caffeinemc.mods.sodium.client.util.task.CancellationToken;
import net.caffeinemc.mods.sodium.client.world.LevelSlice;
import net.caffeinemc.mods.sodium.client.world.cloned.ChunkRenderContext;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.block.dispatch.BlockStateModel;
import net.minecraft.core.BlockPos;
import net.minecraft.core.SectionPos;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.material.FluidState;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/** Sodium section mesher: merged cells replace their blocks' normal geometry in the outer LOD band. */
@Mixin(value = ChunkBuilderMeshingTask.class, remap = false)
public abstract class ChunkBuilderMeshingTaskMixin {
    private static final String EXECUTE = "execute(Lnet/caffeinemc/mods/sodium/client/render/chunk/compile/ChunkBuildContext;Lnet/caffeinemc/mods/sodium/client/util/task/CancellationToken;)Lnet/caffeinemc/mods/sodium/client/render/chunk/compile/ChunkBuildOutput;";

    @Shadow @Final private ChunkRenderContext renderContext;

    @Inject(
        method = EXECUTE,
        at = @At(value = "INVOKE", target = "Lnet/caffeinemc/mods/sodium/client/render/chunk/compile/pipeline/BlockRenderer;prepare(Lnet/caffeinemc/mods/sodium/client/render/chunk/compile/ChunkBuildBuffers;Lnet/caffeinemc/mods/sodium/client/world/LevelSlice;Lnet/caffeinemc/mods/sodium/client/render/chunk/translucent_sorting/TranslucentGeometryCollector;)V", shift = At.Shift.AFTER)
    )
    private void puremetal$beginLod(final ChunkBuildContext context, final CancellationToken token, final CallbackInfoReturnable<ChunkBuildOutput> cir) {
        if (!MixinHooks.sodiumLodReady()) return;
        SectionPos origin = this.renderContext.getOrigin();
        Minecraft mc = Minecraft.getInstance();
        CoarseMesher mesher = CoarseMesher.begin(
            context.cache.getWorldSlice(), origin.x(), origin.y(), origin.z(),
            mc.options.ambientOcclusion().get(), context.cache.getBlockModels(), mc.getBlockColors(),
            MixinHooks.sodiumWaterReady() ? mc.getModelManager().getFluidStateModelSet() : null,
            FaceGrid.ENABLED && MixinHooks.sodiumFacesReady() && LodTextureRepeat.ready(true)
        );
        puremetal$merge(context, mesher != null && mesher.mergesFaces() ? SodiumFaceMerger.start(context.buffers, mesher) : null);
    }

    @Unique
    private static void puremetal$merge(final ChunkBuildContext context, final SodiumFaceMerger merger) {
        SodiumEmitter.merger(merger);
        if (context.cache.getBlockRenderer() instanceof FaceMergeHost host) {
            host.puremetal$setFaceMerger(merger);
        }
    }

    /** The section's blocks are done and its meshes not built yet: write what was kept back. */
    @Inject(
        method = EXECUTE, require = 0,
        at = @At(value = "INVOKE", target = "Lnet/caffeinemc/mods/sodium/client/render/chunk/compile/pipeline/BlockRenderer;release()V")
    )
    private void puremetal$flushFaces(
        final ChunkBuildContext context, final CancellationToken token, final CallbackInfoReturnable<ChunkBuildOutput> cir,
        @Local final TranslucentGeometryCollector collector
    ) {
        CoarseMesher mesher = CoarseMesher.current();
        if (mesher != null && mesher.mergesFaces()) {
            puremetal$merge(context, null);
            SodiumFaceMerger.current().finish();
            SodiumEmitter emitter = SodiumEmitter.of(context.buffers, collector);
            mesher.emitColumns(emitter);
            mesher.emitMergedWater(emitter, true);
        }
    }

    @WrapWithCondition(
        method = EXECUTE,
        at = @At(value = "INVOKE", target = "Lnet/caffeinemc/mods/sodium/client/render/chunk/compile/pipeline/BlockRenderer;renderModel(Lnet/minecraft/client/renderer/block/dispatch/BlockStateModel;Lnet/minecraft/world/level/block/state/BlockState;Lnet/minecraft/core/BlockPos;Lnet/minecraft/core/BlockPos;)V")
    )
    private boolean puremetal$coarseBlock(
        final BlockRenderer renderer, final BlockStateModel model, final BlockState state, final BlockPos pos, final BlockPos modelOffset,
        @Local(argsOnly = true) final ChunkBuildContext context
    ) {
        CoarseMesher mesher = CoarseMesher.current();
        if (mesher != null) {
            int lx = pos.getX() & 15;
            int ly = pos.getY() & 15;
            int lz = pos.getZ() & 15;
            if (mesher.covers(lx, ly, lz)) {
                mesher.emitIfOrigin(lx, ly, lz, SodiumEmitter.of(context.buffers));
                return false;
            }
        }
        // Keep the original invocation and other mods' wrappers intact; no Operation.call varargs array.
        return true;
    }

    /** Snow layers on leaves mesh through the leaf-waving snow alias (SnowOnLeaves); every other block keeps its own model. */
    @org.spongepowered.asm.mixin.injection.ModifyArg(
        method = EXECUTE, index = 0, require = 0,
        at = @At(value = "INVOKE", target = "Lnet/caffeinemc/mods/sodium/client/render/chunk/compile/pipeline/BlockRenderer;renderModel(Lnet/minecraft/client/renderer/block/dispatch/BlockStateModel;Lnet/minecraft/world/level/block/state/BlockState;Lnet/minecraft/core/BlockPos;Lnet/minecraft/core/BlockPos;)V")
    )
    private BlockStateModel puremetal$snowOnLeaves(
        final BlockStateModel model, final BlockState state, final BlockPos pos, final BlockPos modelOffset, @Local final LevelSlice slice
    ) {
        return io.github.imcinq.puremetal.visual.SnowOnLeaves.wrap(model, state, slice, pos);
    }

    /** Emits a merged water top next to the fluid renderer's own faces; DefaultFluidRenderer skips those tops itself. */
    @WrapWithCondition(
        method = EXECUTE,
        at = @At(value = "INVOKE", target = "Lnet/caffeinemc/mods/sodium/client/render/chunk/compile/pipeline/FluidRenderer;render(Lnet/caffeinemc/mods/sodium/client/world/LevelSlice;Lnet/minecraft/world/level/block/state/BlockState;Lnet/minecraft/world/level/material/FluidState;Lnet/minecraft/core/BlockPos;Lnet/minecraft/core/BlockPos;Lnet/caffeinemc/mods/sodium/client/render/chunk/translucent_sorting/TranslucentGeometryCollector;Lnet/caffeinemc/mods/sodium/client/render/chunk/compile/ChunkBuildBuffers;)V")
    )
    private boolean puremetal$coarseWater(
        final FluidRenderer renderer, final LevelSlice level, final BlockState state, final FluidState fluid, final BlockPos pos,
        final BlockPos modelOffset, final TranslucentGeometryCollector collector, final ChunkBuildBuffers buffers
    ) {
        CoarseMesher mesher = CoarseMesher.current();
        if (mesher != null && mesher.startsWaterTop(modelOffset.getX(), modelOffset.getY(), modelOffset.getZ())) {
            mesher.emitWaterTop(modelOffset.getX(), modelOffset.getY(), modelOffset.getZ(), SodiumEmitter.of(buffers, collector));
        }
        return true;
    }

    @Inject(method = EXECUTE, at = @At("RETURN"))
    private void puremetal$endLod(final ChunkBuildContext context, final CancellationToken token, final CallbackInfoReturnable<ChunkBuildOutput> cir) {
        byte state = CoarseMesher.end();
        SodiumEmitter.end();
        ChunkBuildOutput output = cir.getReturnValue();
        if (state == TerrainLod.FULL && output != null && output.meshes.isEmpty()) {
            state = TerrainLod.NONE;
        }
        if ((Object) output instanceof LodState lod) {
            lod.puremetal$setLodState(state);
        }
    }
}
