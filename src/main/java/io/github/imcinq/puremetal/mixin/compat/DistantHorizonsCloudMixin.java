package io.github.imcinq.puremetal.mixin.compat;

import io.github.imcinq.puremetal.visual.ShaderPasses;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.ModifyArg;

/** DH shares its draw pipeline and pass name across clouds, beacons and custom objects. */
@Pseudo
@Mixin(targets = "com.seibel.distanthorizons.core.render.renderer.CloudRenderHandler", remap = false)
abstract class DistantHorizonsCloudMixin {
    @ModifyArg(method = "preRender", at = @At(value = "INVOKE",
        target = "Lcom/seibel/distanthorizons/api/interfaces/render/IDhApiRenderableBoxGroup;setActive(Z)V"),
        index = 0, require = 0)
    private boolean puremetal$dhCloudActive(boolean active) {
        return active && !ShaderPasses.dhHideClouds();
    }
}
