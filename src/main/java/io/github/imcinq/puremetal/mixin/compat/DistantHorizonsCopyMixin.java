package io.github.imcinq.puremetal.mixin.compat;

import io.github.imcinq.puremetal.visual.vibrantvisuals.VibrantVisualsDh;
import io.github.imcinq.puremetal.visual.Shaders;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Coerce;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Vibrant Visuals: DH copies its LODs over the world here; VibrantVisualsDh takes DH's depth texture and projection of this frame. */
@Mixin(targets = "com.seibel.distanthorizons.common.render.blaze.BlazeDhMetaRenderer", remap = false)
abstract class DistantHorizonsCopyMixin {
    @Inject(method = "copyToMcTexture", at = @At("HEAD"), remap = false, require = 0)
    private void puremetal$vibrantVisualsDhDepth(@Coerce final Object param, final CallbackInfo ci) {
        if (Shaders.vibrantVisuals()) {
            VibrantVisualsDh.capture(this, param);
        }
    }
}
