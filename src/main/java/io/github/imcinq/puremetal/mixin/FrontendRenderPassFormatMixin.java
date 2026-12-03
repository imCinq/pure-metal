package io.github.imcinq.puremetal.mixin;

import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import com.llamalad7.mixinextras.injector.wrapoperation.WrapOperation;
import com.mojang.renderpearl.api.GpuFormat;
import com.mojang.renderpearl.api.textures.GpuTexture;
import com.mojang.renderpearl.frontend.FrontendRenderPass;
import io.github.imcinq.puremetal.visual.WorldHdr;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;

/**
 * Shaders HDR world target: the main target's color texture is RGBA16F during the level render, while every world pipeline
 * declares RGBA8. The Metal backend draws those pipelines through their RGBA16F state variant (MetalPipeline), so the frontend's
 * "attachment format matches pipeline format" check must see the format the pipelines were written for. Only the WorldHdr
 * texture, only while it is swapped in, and only in this check; every other texture and caller sees its real format.
 */
@Mixin(FrontendRenderPass.class)
public abstract class FrontendRenderPassFormatMixin {
    @WrapOperation(method = "setPipeline", require = 1, at = @At(value = "INVOKE", target = "Lcom/mojang/renderpearl/api/textures/GpuTexture;getFormat()Lcom/mojang/renderpearl/api/GpuFormat;"))
    private GpuFormat puremetal$worldHdrFormat(final GpuTexture texture, final Operation<GpuFormat> original) {
        GpuFormat format = original.call(texture);
        if (format == GpuFormat.RGBA16_FLOAT && WorldHdr.isHdrTexture(texture)) {
            return GpuFormat.RGBA8_UNORM;
        }
        return format;
    }
}
