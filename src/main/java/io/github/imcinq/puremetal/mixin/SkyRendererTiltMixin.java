package io.github.imcinq.puremetal.mixin;

import com.mojang.blaze3d.vertex.PoseStack;
import com.mojang.math.Axis;
import io.github.imcinq.puremetal.visual.ShaderPasses;
import io.github.imcinq.puremetal.visual.SunModel;
import net.minecraft.client.renderer.SkyRenderer;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/**
 * Shaders phase 4b: tilts the vanilla sun, moon and stars about the east-west axis by the same angle the shadow trace uses ({@link SunModel#TILT_DEGREES}), so the
 * visible sun agrees with its shadows. The rotation is applied in the sky's base frame before vanilla's own turn about Y, which for a body at (-sin a, cos a, 0) gives
 * (-sin a, cos a cos t, cos a sin t) exactly as {@link SunModel#direction}. Medium and High only (the flag is set per frame in ShaderPasses.captureFrame); Off and Low
 * draw vanilla's sky. One static check otherwise.
 */
@Mixin(SkyRenderer.class)
public abstract class SkyRendererTiltMixin {
    @Inject(method = "renderSunMoonAndStars", at = @At(value = "INVOKE", target = "Lcom/mojang/blaze3d/vertex/PoseStack;rotateDegrees(Lcom/mojang/math/Axis;F)V", ordinal = 0), require = 0)
    private void puremetal$tiltSky(final com.mojang.renderpearl.api.commands.RenderPass pass, final PoseStack pose, final float sunAngle, final float moonAngle, final float starAngle,
        final net.minecraft.world.level.MoonPhase moonPhase, final float rainBrightness, final float starBrightness, final CallbackInfo ci) {
        if (ShaderPasses.skyTiltActive()) {
            pose.rotate(Axis.XP, (float)Math.toRadians(SunModel.TILT_DEGREES));
        }
    }
}
