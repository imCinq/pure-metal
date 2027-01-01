package io.github.imcinq.puremetal.mixin.compat;

import io.github.imcinq.puremetal.visual.ShaderPasses;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Coerce;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.ModifyArg;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** DH blends the last loaded chunks into its own terrain, whose color already has our haze: the atmosphere pass must not haze that share again. */
@Pseudo
@Mixin(targets = "com.seibel.distanthorizons.common.render.blaze.postProcessing.BlazeVanillaFadeRenderer", remap = false)
abstract class DistantHorizonsFadeMixin {
    @Unique
    private float puremetal$fadeStart;
    @Unique
    private float puremetal$fadeEnd;

    @ModifyArg(method = "render", at = @At(value = "INVOKE", ordinal = 0,
        target = "Lcom/seibel/distanthorizons/common/render/blaze/wrappers/uniform/BlazeUniformBufferWrapper;putFloat(F)Lcom/seibel/distanthorizons/common/render/blaze/wrappers/uniform/BlazeUniformBufferWrapper;"),
        index = 0, require = 0, remap = false)
    private float puremetal$start(float value) {
        this.puremetal$fadeStart = value;
        return value;
    }

    @ModifyArg(method = "render", at = @At(value = "INVOKE", ordinal = 1,
        target = "Lcom/seibel/distanthorizons/common/render/blaze/wrappers/uniform/BlazeUniformBufferWrapper;putFloat(F)Lcom/seibel/distanthorizons/common/render/blaze/wrappers/uniform/BlazeUniformBufferWrapper;"),
        index = 0, require = 0, remap = false)
    private float puremetal$end(float value) {
        this.puremetal$fadeEnd = value;
        return value;
    }

    @Inject(method = "render", at = @At(value = "INVOKE",
        target = "Lcom/seibel/distanthorizons/common/render/blaze/postProcessing/BlazeVanillaFadeRenderer;renderFadeToTexture()V"), require = 0, remap = false)
    private void puremetal$faded(@Coerce Object param, CallbackInfo callback) {
        ShaderPasses.noteDhFade(this.puremetal$fadeStart, this.puremetal$fadeEnd);
    }
}
