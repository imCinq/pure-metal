package io.github.imcinq.puremetal.mixin.lod;

import com.llamalad7.mixinextras.injector.v2.WrapWithCondition;
import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import com.llamalad7.mixinextras.injector.wrapoperation.WrapOperation;
import com.llamalad7.mixinextras.sugar.Local;
import io.github.imcinq.puremetal.lod.CoarseMesher;
import io.github.imcinq.puremetal.lod.FaceGrid;
import io.github.imcinq.puremetal.lod.FaceMerger;
import io.github.imcinq.puremetal.lod.LodState;
import io.github.imcinq.puremetal.lod.LodTextureRepeat;
import io.github.imcinq.puremetal.lod.TerrainLod;
import io.github.imcinq.puremetal.lod.VanillaEmitter;
import net.minecraft.client.color.block.BlockColors;
import net.minecraft.client.renderer.block.BlockAndTintGetter;
import net.minecraft.client.renderer.block.BlockQuadOutput;
import net.minecraft.client.renderer.block.BlockStateModelSet;
import net.minecraft.client.renderer.block.FluidRenderer;
import net.minecraft.client.renderer.block.FluidStateModelSet;
import net.minecraft.client.renderer.block.ModelBlockRenderer;
import net.minecraft.client.renderer.block.dispatch.BlockStateModel;
import net.minecraft.client.renderer.chunk.RenderSectionRegion;
import net.minecraft.client.renderer.chunk.SectionCompiler;
import net.minecraft.core.BlockPos;
import net.minecraft.core.SectionPos;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.material.FluidState;
import org.objectweb.asm.Opcodes;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/** Vanilla section mesher: merged cells replace their blocks' normal geometry in the outer LOD band. */
@Mixin(SectionCompiler.class)
public abstract class SectionCompilerMixin {
    @Shadow @Final private boolean ambientOcclusion;
    @Shadow @Final private BlockStateModelSet blockModelSet;
    @Shadow @Final private BlockColors blockColors;
    @Shadow @Final private FluidStateModelSet fluidModelSet;

    // Anchored on SectionPos.origin() so NeoForge's 4-arg delegator is skipped while both Fabric's 4-arg
    // and NeoForge's 5-arg compile bodies are hooked without descriptor mismatch.
    @Inject(
        method = "compile",
        at = @At(value = "INVOKE", target = "Lnet/minecraft/core/SectionPos;origin()Lnet/minecraft/core/BlockPos;")
    )
    private void puremetal$beginLod(
        final CallbackInfoReturnable<SectionCompiler.Results> cir,
        @Local(argsOnly = true) final SectionPos sectionPos,
        @Local(argsOnly = true) final RenderSectionRegion region
    ) {
        if (io.github.imcinq.puremetal.perf.HiddenTerrain.ENABLED) io.github.imcinq.puremetal.perf.HiddenTerrain.meshing(region, sectionPos);
        if (!io.github.imcinq.puremetal.MixinHooks.vanillaLodReady()) return;
        CoarseMesher.begin(region, sectionPos.x(), sectionPos.y(), sectionPos.z(), this.ambientOcclusion, this.blockModelSet, this.blockColors,
            io.github.imcinq.puremetal.MixinHooks.vanillaWaterReady() ? this.fluidModelSet : null,
            FaceGrid.ENABLED && io.github.imcinq.puremetal.MixinHooks.vanillaFacesReady() && LodTextureRepeat.ready(false));
    }

    @WrapOperation(
        method = "compile",
        at = @At(value = "INVOKE", target = "Lnet/minecraft/client/renderer/block/ModelBlockRenderer;tesselateBlock(Lnet/minecraft/client/renderer/block/BlockQuadOutput;FFFLnet/minecraft/client/renderer/block/BlockAndTintGetter;Lnet/minecraft/core/BlockPos;Lnet/minecraft/world/level/block/state/BlockState;Lnet/minecraft/client/renderer/block/dispatch/BlockStateModel;J)V")
    )
    private void puremetal$coarseBlock(
        final ModelBlockRenderer renderer, final BlockQuadOutput output, final float x, final float y, final float z,
        final BlockAndTintGetter level, final BlockPos pos, final BlockState state, final BlockStateModel model, final long seed,
        final Operation<Void> original
    ) {
        CoarseMesher mesher = CoarseMesher.current();
        BlockQuadOutput target = output;
        if (mesher != null) {
            int lx = pos.getX() & 15;
            int ly = pos.getY() & 15;
            int lz = pos.getZ() & 15;
            FaceMerger merger = mesher.merger();
            if (merger != null) {
                target = merger.collect(output);
            }
            if (mesher.covers(lx, ly, lz)) {
                mesher.emitIfOrigin(lx, ly, lz, VanillaEmitter.of(output));
                return;
            }
        }
        // Snow layers on leaves mesh through the leaf-waving snow alias (SnowOnLeaves); every other block passes its own model.
        original.call(renderer, target, x, y, z, level, pos, state, io.github.imcinq.puremetal.visual.SnowOnLeaves.wrap(model, state, level, pos), seed);
    }

    /** Emits a merged water top next to the fluid renderer's own faces; the renderer skips those tops itself. */
    @WrapWithCondition(
        method = "compile",
        at = @At(value = "INVOKE", target = "Lnet/minecraft/client/renderer/block/FluidRenderer;tesselate(Lnet/minecraft/client/renderer/block/BlockAndTintGetter;Lnet/minecraft/core/BlockPos;Lnet/minecraft/client/renderer/block/FluidRenderer$Output;Lnet/minecraft/world/level/block/state/BlockState;Lnet/minecraft/world/level/material/FluidState;)V")
    )
    private boolean puremetal$coarseWater(
        final FluidRenderer renderer, final BlockAndTintGetter level, final BlockPos pos, final FluidRenderer.Output output,
        final BlockState state, final FluidState fluid
    ) {
        CoarseMesher mesher = CoarseMesher.current();
        if (mesher != null) {
            int lx = pos.getX() & 15;
            int ly = pos.getY() & 15;
            int lz = pos.getZ() & 15;
            if (mesher.merger() != null) {
                VanillaEmitter.ofFluid(output);
            }
            if (mesher.startsWaterTop(lx, ly, lz)) {
                mesher.emitWaterTop(lx, ly, lz, VanillaEmitter.ofFluid(output));
            }
        }
        return true;
    }

    /** The layers are built right after this: write what was kept back. */
    @Inject(
        method = "compile",
        at = @At(value = "INVOKE", target = "Ljava/util/Map;entrySet()Ljava/util/Set;", ordinal = 0)
    )
    private void puremetal$flushFaces(final CallbackInfoReturnable<SectionCompiler.Results> cir) {
        CoarseMesher mesher = CoarseMesher.current();
        FaceMerger merger = mesher == null ? null : mesher.merger();
        if (merger != null) {
            mesher.emitDarkFaces(merger);
            merger.flush();
            mesher.emitColumns(VanillaEmitter.current());
            mesher.emitMergedWater(VanillaEmitter.current(), false);
        }
    }

    @Inject(
        method = "compile",
        at = @At(
            value = "FIELD",
            target = "Lnet/minecraft/client/renderer/chunk/SectionCompiler$Results;visibilitySet:Lnet/minecraft/client/renderer/chunk/VisibilitySet;",
            opcode = Opcodes.PUTFIELD,
            shift = At.Shift.AFTER
        )
    )
    private void puremetal$endLod(
        final CallbackInfoReturnable<SectionCompiler.Results> cir,
        @Local final SectionCompiler.Results results
    ) {
        byte state = CoarseMesher.end();
        if (state == TerrainLod.FULL && results.renderedLayers.isEmpty()) {
            state = TerrainLod.NONE;
        }
        if ((Object) results instanceof LodState lod) {
            lod.puremetal$setLodState(state);
        }
        VanillaEmitter.end();
    }
}
