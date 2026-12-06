package io.github.imcinq.puremetal.mixin.ui.sodium;

import net.caffeinemc.mods.sodium.client.config.structure.Config;
import net.caffeinemc.mods.sodium.client.config.structure.Option;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.gen.Accessor;

/** Reaches the package-private Config an option belongs to (Option.state), for the Shaders page mixins. */
@Pseudo
@Mixin(value = Option.class, remap = false)
public interface ShaderToggleOptionAccessor {
    @Accessor("state")
    Config puremetal$state();
}
