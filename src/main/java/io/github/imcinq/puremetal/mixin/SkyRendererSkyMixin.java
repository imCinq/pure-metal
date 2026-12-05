package io.github.imcinq.puremetal.mixin;

import io.github.imcinq.puremetal.visual.ShaderPasses;
import net.minecraft.client.renderer.SkyRenderer;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/**
 * Shaders phase 6: while the analytic sky runs (Low, Medium and High, overworld sky, not in a fluid, no blindness or darkness; ShaderPasses.captureFrame decides
 * per frame), vanilla's sky disc and sunrise fan are left out, so the sky pixels hold vanilla's clear color plus the sun, moon, stars and dark disc; the P1 light
 * pass then replaces the clear color with the analytic sky and keeps what vanilla added (ShaderPasses.prepareSky, pm_sh_light_sky_fs). The sun, moon and stars
 * are drawn as today. Optional: when an injection does not apply, nothing is left out and the sky step does not run (it needs {@link ShaderPasses#noteSkySuppressed}).
 * Off: one static check per call.
 */
@Mixin(SkyRenderer.class)
public abstract class SkyRendererSkyMixin {
    @Inject(method = "renderSkyDisc", at = @At("HEAD"), cancellable = true, require = 0)
    private void puremetal$analyticSkyDisc(final CallbackInfo ci) {
        if (ShaderPasses.skyReplaceActive()) {
            ShaderPasses.noteSkySuppressed();
            ci.cancel();
        }
    }

    @Inject(method = "renderSunriseAndSunset", at = @At("HEAD"), cancellable = true, require = 0)
    private void puremetal$analyticSunrise(final CallbackInfo ci) {
        if (ShaderPasses.skyReplaceActive()) {
            ci.cancel();
        }
    }
}
