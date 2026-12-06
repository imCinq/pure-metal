package io.github.imcinq.puremetal.mixin.ui.sodium;

import io.github.imcinq.puremetal.scale.ShaderToggleLive;
import io.github.imcinq.puremetal.visual.Shaders;
import net.caffeinemc.mods.sodium.client.config.structure.Config;
import net.caffeinemc.mods.sodium.client.config.structure.StatefulOption;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Picking a Shaders preset on the Sodium page updates the four toggle boxes to that preset's defaults before Apply. Optional (see the plugin's shape check). */
@Pseudo
@Mixin(value = StatefulOption.class, remap = false)
public abstract class ShaderToggleLiveMixin {
    @Inject(method = "modifyValue", at = @At("HEAD"))
    private void puremetal$presetPicked(final Object value, final CallbackInfo ci) {
        if (value instanceof Shaders.Preset preset) {
            Config config = ((ShaderToggleOptionAccessor) (Object) this).puremetal$state();
            if (config != null) {
                ShaderToggleLive.presetPicked(config, preset);
            }
        }
    }
}
