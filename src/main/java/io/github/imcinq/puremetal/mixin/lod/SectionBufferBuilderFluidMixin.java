package io.github.imcinq.puremetal.mixin.lod;

import com.mojang.blaze3d.vertex.SectionBufferBuilder;
import io.github.imcinq.puremetal.lod.FluidCornerLight;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.ModifyArg;

/** Per-corner light for the merged LOD water top (see FluidCornerLight); every other fluid quad keeps vanilla's value. */
@Mixin(SectionBufferBuilder.class)
public abstract class SectionBufferBuilderFluidMixin {
    @ModifyArg(
        method = "addFluidQuad",
        at = @At(value = "INVOKE", target = "Lcom/mojang/blaze3d/vertex/SectionBufferBuilder;addQuad(Lnet/minecraft/client/resources/model/geometry/BakedQuad;FFFIIJ)V"),
        index = 6
    )
    private long puremetal$lodCornerLight(final long lights) {
        return FluidCornerLight.apply(lights);
    }
}
