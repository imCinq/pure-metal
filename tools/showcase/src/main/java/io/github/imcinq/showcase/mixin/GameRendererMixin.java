package io.github.imcinq.showcase.mixin;

import io.github.imcinq.showcase.Showcase;
import net.minecraft.client.renderer.GameRenderer;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(GameRenderer.class)
abstract class GameRendererMixin {
    // After the client tick moved the player: put the camera back on the path for this frame.
    @Inject(method = "render", at = @At("HEAD"))
    private void showcase$pose(final CallbackInfo ci) {
        Showcase.pose();
    }
}
