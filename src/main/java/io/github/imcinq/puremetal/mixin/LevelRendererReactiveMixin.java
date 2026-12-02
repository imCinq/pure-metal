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

/** Marks the solid pass, then clears world alpha after translucent terrain so particles, clouds and weather (not water, glass or translucent entities drawn before them) feed MetalFX's reactive mask. */
@Mixin(LevelRenderer.class)
public abstract class LevelRendererReactiveMixin {
    @Shadow
    @Final
    private GameRenderer gameRenderer;

    @Inject(method = "executeSolid", at = @At("TAIL"), require = 0)
    private void puremetal$markOpaqueForTemporal(final CallbackInfo ci) {
        RenderScale.afterSolid(this.gameRenderer.mainRenderTarget());
    }

    @Inject(method = "executeClassicTransparency", at = @At(value = "INVOKE",
        target = "Lnet/minecraft/client/renderer/feature/FeatureRenderDispatcher$PreparedFrame;executeTranslucentAfterTerrain(Lcom/mojang/renderpearl/api/commands/RenderPass;)V"), require = 0)
    private void puremetal$markTranslucentTerrainForTemporal(final CallbackInfo ci) {
        RenderScale.afterTranslucentTerrain(this.gameRenderer.mainRenderTarget());
    }

    @Inject(method = "executeOit", at = @At("HEAD"), require = 0)
    private void puremetal$oitForTemporal(final CallbackInfo ci) {
        RenderScale.oitPass();
    }
}
