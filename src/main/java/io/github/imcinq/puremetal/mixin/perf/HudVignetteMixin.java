package io.github.imcinq.puremetal.mixin.perf;

import com.llamalad7.mixinextras.injector.v2.WrapWithCondition;
import net.minecraft.client.gui.GuiGraphicsExtractor;
import net.minecraft.client.gui.GuiPipeline;
import net.minecraft.client.gui.Hud;
import net.minecraft.resources.Identifier;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;

/**
 * The vignette blends dst * (1 - texture * color), keeping alpha. Under open sky in daylight its color is black, so the
 * fullscreen draw writes back what was there. -Dpuremetal.skipBlackVignette=false draws it anyway.
 */
@Mixin(Hud.class)
public abstract class HudVignetteMixin {
    @WrapWithCondition(method = "extractVignette", at = @At(value = "INVOKE",
        target = "Lnet/minecraft/client/gui/GuiGraphicsExtractor;blit(Lnet/minecraft/client/gui/GuiPipeline;Lnet/minecraft/resources/Identifier;IIFFIIIII)V"))
    private boolean puremetal$skipBlackVignette(GuiGraphicsExtractor graphics, GuiPipeline pipeline, Identifier texture,
                                                int x, int y, float u, float v, int width, int height,
                                                int textureWidth, int textureHeight, int color) {
        return (color & 0x00FFFFFF) != 0 || "false".equals(System.getProperty("puremetal.skipBlackVignette"));
    }
}
