package io.github.imcinq.puremetal.mixin.ui.reese;

import io.github.imcinq.puremetal.scale.ShaderStyleUi;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/**
 * Reese's Sodium Options lays a page out only when it opens, so a changed Shader Style rebuilds the scrolled content (as its group collapse does, which
 * keeps the scroll offset). Before drawing, never inside a click. Optional.
 */
@Pseudo
@Mixin(targets = "me.flashyreese.mods.reeses_sodium_options.client.gui.frame.ScrollableFrame", remap = false)
public abstract class ScrollableFrameMixin {
    @Unique private boolean puremetal$levelHidden;

    @Shadow
    public abstract void rebuildContentFrame();

    @Inject(method = "setupFrame", at = @At("HEAD"), require = 0)
    private void puremetal$noteLevel(final CallbackInfo ci) {
        this.puremetal$levelHidden = ShaderStyleUi.levelHidden();
    }

    @Inject(method = "extractRenderState", at = @At("HEAD"), require = 0)
    private void puremetal$followStyle(final net.minecraft.client.gui.GuiGraphicsExtractor graphics, final int mouseX, final int mouseY, final float delta,
                                       final CallbackInfo ci) {
        if (ShaderStyleUi.levelHidden() != this.puremetal$levelHidden) {
            this.rebuildContentFrame();
        }
    }
}
