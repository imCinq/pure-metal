package io.github.imcinq.puremetal.mixin;

import io.github.imcinq.puremetal.scale.RenderScale;
import net.minecraft.client.renderer.GameRenderer;
import net.minecraft.client.renderer.LevelRenderer;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Clears world alpha after opaque geometry so subsequent translucent draws feed MetalFX's reactive mask. */
@Mixin(LevelRenderer.class)
public abstract class LevelRendererReactiveMixin {
    @Shadow
    @Final
    private GameRenderer gameRenderer;

    @Inject(method = "executeSolid", at = @At("TAIL"), require = 0)
    private void puremetal$markOpaqueForTemporal(final CallbackInfo ci) {
        RenderScale.afterSolid(this.gameRenderer.mainRenderTarget());
    }
}
