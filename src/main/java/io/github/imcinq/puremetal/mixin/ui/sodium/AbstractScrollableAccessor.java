package io.github.imcinq.puremetal.mixin.ui.sodium;

import net.caffeinemc.mods.sodium.client.gui.options.control.AbstractScrollable;
import net.caffeinemc.mods.sodium.client.gui.widgets.ScrollbarWidget;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.gen.Accessor;

/** Reaches the protected scrollbar, so the option list keeps its scroll position when the Shader Style rebuilds it. */
@Pseudo
@Mixin(value = AbstractScrollable.class, remap = false)
public interface AbstractScrollableAccessor {
    @Accessor("scrollbar")
    ScrollbarWidget puremetal$scrollbar();
}
