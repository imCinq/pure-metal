package io.github.imcinq.puremetal.mixin.visual.sodium;

import com.llamalad7.mixinextras.sugar.Local;
import io.github.imcinq.puremetal.visual.Shaders;
import net.caffeinemc.mods.sodium.client.render.chunk.compile.pipeline.DefaultFluidRenderer;
import net.caffeinemc.mods.sodium.client.world.LevelSlice;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.tags.FluidTags;
import net.minecraft.world.level.material.FluidState;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Constant;
import org.spongepowered.asm.mixin.injection.ModifyConstant;
import org.spongepowered.asm.mixin.injection.Slice;

@Mixin(value = DefaultFluidRenderer.class, remap = false)
public abstract class WaterEdgeMixin {
    // At a concave corner the insets on perpendicular faces leave an open
    // slit. Only snap sides facing air, retaining the inset against blocks
    // and leaving the separate top and bottom offsets alone.
    @ModifyConstant(method = "render", require = 0, allow = 4,
        slice = @Slice(from = @At(value = "FIELD", target = "Lnet/caffeinemc/mods/sodium/client/util/DirectionUtil;HORIZONTAL_DIRECTIONS:[Lnet/minecraft/core/Direction;")),
        constant = {@Constant(floatValue = 0.001F), @Constant(floatValue = 0.999F)})
    private float puremetal$joinWaterEdges(float inset, @Local(argsOnly = true) LevelSlice slice,
            @Local(argsOnly = true) FluidState fluid, @Local(argsOnly = true, ordinal = 0) BlockPos pos,
            @Local Direction side) {
        if (Shaders.water() && fluid.is(FluidTags.WATER) && slice.getBlockState(pos.relative(side)).isAir()) {
            return inset < 0.5F ? 0.0F : 1.0F;
        }
        return inset;
    }
}
