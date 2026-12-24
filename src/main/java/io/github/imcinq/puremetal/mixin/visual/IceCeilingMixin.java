package io.github.imcinq.puremetal.mixin.visual;

import com.llamalad7.mixinextras.injector.ModifyExpressionValue;
import com.llamalad7.mixinextras.sugar.Local;
import io.github.imcinq.puremetal.visual.IceCeiling;
import net.minecraft.client.renderer.block.BlockAndTintGetter;
import net.minecraft.client.renderer.block.FluidRenderer;
import net.minecraft.core.BlockPos;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;

/** Vanilla fluid renderer: no water underside right under ice while Water Effects are on (see IceCeiling). */
@Mixin(FluidRenderer.class)
public abstract class IceCeilingMixin {
    @ModifyExpressionValue(
        method = "tesselate",
        at = @At(value = "INVOKE", target = "Lnet/minecraft/world/level/material/FluidState;shouldRenderBackwardUpFace(Lnet/minecraft/world/level/BlockGetter;Lnet/minecraft/core/BlockPos;)Z")
    )
    private boolean puremetal$iceCeiling(final boolean backward, @Local(argsOnly = true) final BlockAndTintGetter level, @Local(argsOnly = true) final BlockPos pos) {
        return backward && !IceCeiling.hides(level, pos);
    }
}
