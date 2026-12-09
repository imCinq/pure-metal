package io.github.imcinq.puremetal.mixin.lod;

import com.mojang.blaze3d.pipeline.PipelineBuilder;
import com.mojang.blaze3d.pipeline.ShaderSource;
import io.github.imcinq.puremetal.backend.PureMetalBackend;
import io.github.imcinq.puremetal.lod.LodTextureRepeat;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.ModifyVariable;

/**
 * 26.4 compiles GLSL in PipelineBuilder (the device only receives SPIR-V), and the async overload runs through this
 * synchronous one, so this is the single place every pipeline's source passes. One device per launch: Metal or not.
 */
@Mixin(PipelineBuilder.class)
public abstract class LodTextureShaderMixin {
    @ModifyVariable(method = "compilePipeline(Lcom/mojang/blaze3d/pipeline/RenderPipeline;Lcom/mojang/renderpearl/api/pipeline/RenderPassLayout$Subpass;Lcom/mojang/blaze3d/pipeline/ShaderSource;)Lcom/mojang/renderpearl/api/pipeline/CompiledRenderPipeline$Pending;",
        at = @At("HEAD"), argsOnly = true)
    private ShaderSource puremetal$repeatSource(ShaderSource source) {
        return PureMetalBackend.metalRunning() ? LodTextureRepeat.wrap(source) : source;
    }
}
