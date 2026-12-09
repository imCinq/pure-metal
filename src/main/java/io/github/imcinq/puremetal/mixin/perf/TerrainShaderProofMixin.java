package io.github.imcinq.puremetal.mixin.perf;

import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import com.llamalad7.mixinextras.injector.wrapoperation.WrapOperation;
import com.llamalad7.mixinextras.sugar.Local;
import com.mojang.blaze3d.pipeline.RenderPipeline;
import com.mojang.blaze3d.pipeline.ShaderSource;
import com.mojang.renderpearl.api.device.GpuDevice;
import com.mojang.renderpearl.api.pipeline.CompiledRenderPipeline;
import com.mojang.blaze3d.pipeline.PipelineBuilder;
import io.github.imcinq.puremetal.perf.TerrainShaderProof;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;

@Mixin(PipelineBuilder.class)
public abstract class TerrainShaderProofMixin {
    @WrapOperation(method="compilePipeline(Lcom/mojang/blaze3d/pipeline/RenderPipeline;Lcom/mojang/renderpearl/api/pipeline/RenderPassLayout$Subpass;Lcom/mojang/blaze3d/pipeline/ShaderSource;)Lcom/mojang/renderpearl/api/pipeline/CompiledRenderPipeline$Pending;",
        at=@At(value="INVOKE",target="Lcom/mojang/renderpearl/api/device/GpuDevice;compilePipeline(Lcom/mojang/renderpearl/api/pipeline/CompiledRenderPipeline$CreateInfo;)Lcom/mojang/renderpearl/api/pipeline/CompiledRenderPipeline$Pending;"))
    private CompiledRenderPipeline.Pending puremetal$shaderProof(GpuDevice device,CompiledRenderPipeline.CreateInfo info,
        Operation<CompiledRenderPipeline.Pending> original,@Local(argsOnly=true) RenderPipeline pipeline,@Local(argsOnly=true) ShaderSource source) {
        try(var proof=TerrainShaderProof.enter(pipeline,source,info)) {return original.call(device,info);}
    }
}
