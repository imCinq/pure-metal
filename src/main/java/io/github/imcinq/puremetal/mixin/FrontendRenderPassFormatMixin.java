package io.github.imcinq.puremetal.mixin;

import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import com.llamalad7.mixinextras.injector.wrapoperation.WrapOperation;
import com.mojang.renderpearl.api.GpuFormat;
import com.mojang.renderpearl.api.textures.GpuTexture;
import io.github.imcinq.puremetal.visual.WorldHdr;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;

/**
 * Shaders HDR world target: the main target's color texture is RGBA16F during the level render, while every world pipeline
 * declares RGBA8. The Metal backend draws those pipelines through their RGBA16F state variant (MetalPipeline), so the frontend's
 * "attachment format matches the render pass layout" checks must see the format the layouts were written for. Since 26.4 the
 * format lives in the RenderPassLayout and is checked twice: RenderPassDescriptor.Builder.withAttachment and
 * FrontendCommandEncoder.createRenderPass (ordinal 0 is the comparison, ordinal 1 only builds the error message). Only the
 * WorldHdr texture, only while it is swapped in, and only in these checks; every other texture and caller sees its real format.
 */
@Mixin(targets = {"com.mojang.renderpearl.frontend.FrontendCommandEncoder", "com.mojang.renderpearl.api.commands.RenderPassDescriptor$Builder"})
public abstract class FrontendRenderPassFormatMixin {
    @WrapOperation(method = {"createRenderPass", "withAttachment(Lcom/mojang/renderpearl/api/commands/RenderPassDescriptor$Attachment;)V"}, require = 1,
        at = @At(value = "INVOKE", target = "Lcom/mojang/renderpearl/api/textures/GpuTexture;getFormat()Lcom/mojang/renderpearl/api/GpuFormat;", ordinal = 0))
    private GpuFormat puremetal$worldHdrFormat(final GpuTexture texture, final Operation<GpuFormat> original) {
        GpuFormat format = original.call(texture);
        if (format == GpuFormat.RGBA16_FLOAT && WorldHdr.isHdrTexture(texture)) {
            return GpuFormat.RGBA8_UNORM;
        }
        return format;
    }
}
