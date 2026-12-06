package io.github.imcinq.puremetal.mixin.ui.sodium;

import net.caffeinemc.mods.sodium.client.config.structure.Config;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** After Apply, reloads the open page from its bindings (what Sodium does when the page opens), so the boxes match what runs. Optional. */
@Pseudo
@Mixin(value = Config.class, remap = false)
public abstract class ShaderToggleReloadMixin {
    @Inject(method = "applyAllOptions", at = @At("RETURN"))
    private void puremetal$reloadAfterApply(final CallbackInfo ci) {
        ((Config) (Object) this).resetAllOptionsFromBindings();
    }
}
