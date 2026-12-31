package io.github.imcinq.puremetal.mixin.hidden;

import io.github.imcinq.puremetal.perf.HiddenTerrain;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.extract.LevelExtractor;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** {@link HiddenTerrain} lets go of a world as soon as it is left. */
@Mixin(LevelExtractor.class)
public abstract class LevelExtractorMixin {
    @Inject(method = "setLevel", at = @At("HEAD"))
    private void puremetal$enter(final ClientLevel level, final CallbackInfo ci) {
        HiddenTerrain.enter(level);
    }
}
