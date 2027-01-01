package io.github.imcinq.puremetal.mixin.compat;

import com.mojang.renderpearl.api.commands.RenderPass;
import io.github.imcinq.puremetal.visual.ShaderPasses;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/**
 * DH draws its terrain over the pixels Minecraft left empty, at the same two places the Shaders light pass runs, and leaves Minecraft's depth empty there. The
 * analytic sky adds itself to every pixel with no depth, so it must be drawn before DH's terrain, not over it (issue #44).
 */
@Pseudo
@Mixin(targets = "com.seibel.distanthorizons.common.render.blaze.apply.BlazeDhMcCompositeRenderer", remap = false)
abstract class DistantHorizonsSkyMixin {
    /** Classic transparency: inside the open world pass. */
    @Inject(method = "tryRenderIntoMcRenderPass", at = @At("HEAD"), require = 0, remap = false)
    private void puremetal$skyBeforeDh(RenderPass pass, CallbackInfo callback) {
        ShaderPasses.skyBeforeDh(pass);
    }

    /** OIT: the world pass has closed and DH opens its own. */
    @Inject(method = "tryRenderWithOwnRenderPass", at = @At("HEAD"), require = 0, remap = false)
    private void puremetal$skyBeforeDhOit(CallbackInfo callback) {
        ShaderPasses.skyBeforeDh(null);
    }
}
