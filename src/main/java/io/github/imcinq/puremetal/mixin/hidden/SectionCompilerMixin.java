package io.github.imcinq.puremetal.mixin.hidden;

import com.llamalad7.mixinextras.sugar.Local;
import io.github.imcinq.puremetal.perf.HiddenTerrain;
import net.minecraft.client.renderer.chunk.RenderSectionRegion;
import net.minecraft.client.renderer.chunk.SectionCompiler;
import net.minecraft.core.SectionPos;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/** Record the copy used by Minecraft's mesher independently of the LOD hooks. */
@Mixin(SectionCompiler.class)
public abstract class SectionCompilerMixin {
    // A bare "compile" selects only the first overload. Only the body calls origin(), never the delegator.
    @Inject(
        method = {
            "compile(Lnet/minecraft/core/SectionPos;Lnet/minecraft/client/renderer/chunk/RenderSectionRegion;Lcom/mojang/blaze3d/vertex/VertexSorting;Lnet/minecraft/client/renderer/SectionBufferBuilderPack;)Lnet/minecraft/client/renderer/chunk/SectionCompiler$Results;",
            "compile(Lnet/minecraft/core/SectionPos;Lnet/minecraft/client/renderer/chunk/RenderSectionRegion;Lcom/mojang/blaze3d/vertex/VertexSorting;Lnet/minecraft/client/renderer/SectionBufferBuilderPack;Ljava/util/List;)Lnet/minecraft/client/renderer/chunk/SectionCompiler$Results;"
        },
        at = @At(value = "INVOKE", target = "Lnet/minecraft/core/SectionPos;origin()Lnet/minecraft/core/BlockPos;", ordinal = 0)
    )
    private void puremetal$solidGround(
        final CallbackInfoReturnable<SectionCompiler.Results> cir,
        @Local(argsOnly = true) final SectionPos sectionPos,
        @Local(argsOnly = true) final RenderSectionRegion region
    ) {
        HiddenTerrain.meshing(region, sectionPos);
    }
}
