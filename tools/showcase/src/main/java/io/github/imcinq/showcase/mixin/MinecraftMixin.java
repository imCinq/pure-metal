package io.github.imcinq.showcase.mixin;

import io.github.imcinq.showcase.Showcase;
import net.minecraft.client.Minecraft;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(Minecraft.class)
abstract class MinecraftMixin {
    // One call per frame: frame timing, keys, and the pose (again after the tick, in render).
    @Inject(method = "runTick", at = @At("HEAD"))
    private void showcase$frame(final boolean advanceGameTime, final CallbackInfo ci) {
        Showcase.frame((Minecraft) (Object) this);
    }
}
