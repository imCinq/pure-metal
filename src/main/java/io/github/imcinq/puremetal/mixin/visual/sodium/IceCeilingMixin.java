package io.github.imcinq.puremetal.mixin.visual.sodium;

import com.llamalad7.mixinextras.injector.ModifyReturnValue;
import com.llamalad7.mixinextras.sugar.Local;
import io.github.imcinq.puremetal.visual.IceCeiling;
import net.caffeinemc.mods.sodium.client.render.chunk.compile.pipeline.DefaultFluidRenderer;
import net.minecraft.client.renderer.block.BlockAndTintGetter;
import net.minecraft.core.BlockPos;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;

/** Sodium fluid renderer: no water underside right under ice while Water Effects are on (see IceCeiling). A Sodium without this method keeps it. */
@Mixin(value = DefaultFluidRenderer.class, remap = false)
public abstract class IceCeilingMixin {
    /** 0: the top is hidden, 1: only its upper side shows, 3: both sides. */
    @ModifyReturnValue(method = "getUpFaceExposureByNeighbors", at = @At("RETURN"), require = 0)
    private int puremetal$iceCeiling(final int exposure, @Local(argsOnly = true) final BlockAndTintGetter level, @Local(argsOnly = true) final BlockPos pos) {
        return exposure == 3 && IceCeiling.hides(level, pos) ? 1 : exposure;
    }
}
