package io.github.imcinq.puremetal.mixin.ui.reese;

import com.llamalad7.mixinextras.injector.ModifyExpressionValue;
import io.github.imcinq.puremetal.scale.ShaderStyleUi;
import java.util.List;
import net.caffeinemc.mods.sodium.client.config.structure.Option;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.injection.At;

/** Reese's Sodium Options: its page layout leaves the Shaders level out under Shader Style Vibrant Visuals (ShaderStyleUi). Optional. */
@Pseudo
@Mixin(targets = "me.flashyreese.mods.reeses_sodium_options.client.gui.frame.option.PageLayout", remap = false)
public abstract class PageLayoutMixin {
    @ModifyExpressionValue(method = {"visibleGroups", "lambda$visibleGroups$0"},
        at = @At(value = "INVOKE", target = "Lnet/caffeinemc/mods/sodium/client/config/structure/OptionGroup;options()Ljava/util/List;"), require = 0)
    private static List<Option> puremetal$hideLevel(final List<Option> options) {
        return ShaderStyleUi.listed(options);
    }
}
