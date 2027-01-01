package io.github.imcinq.puremetal.mixin.lod;

import com.llamalad7.mixinextras.injector.ModifyExpressionValue;
import com.llamalad7.mixinextras.sugar.Local;
import io.github.imcinq.puremetal.lod.LodState;
import io.github.imcinq.puremetal.lod.TerrainLod;
import net.minecraft.client.renderer.chunk.CompiledSectionMesh;
import net.minecraft.client.renderer.chunk.SectionMesh;
import org.objectweb.asm.Opcodes;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;

/**
 * A far section whose dark caves were all filled can have nothing left to draw. Minecraft then drops its mesh for one that all empty sections share, and the
 * LOD level with it, so the cave walls would stay away up close. Such a section keeps its own mesh, as one with only block entities does.
 */
@Mixin(targets = "net.minecraft.client.renderer.chunk.SectionRenderDispatcher$RenderSection$CompileTask")
public abstract class CompileTaskMixin {
    @ModifyExpressionValue(
        method = "doTask",
        at = @At(value = "FIELD", target = "Lnet/minecraft/client/renderer/chunk/CompiledSectionMesh;EMPTY:Lnet/minecraft/client/renderer/chunk/SectionMesh;", opcode = Opcodes.GETSTATIC)
    )
    private SectionMesh puremetal$keepCoarse(final SectionMesh empty, @Local final CompiledSectionMesh own) {
        return (Object) own instanceof LodState lod && lod.puremetal$lodState() == TerrainLod.COARSE ? own : empty;
    }
}
