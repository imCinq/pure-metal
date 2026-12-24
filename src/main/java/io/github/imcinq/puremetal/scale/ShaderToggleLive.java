package io.github.imcinq.puremetal.scale;

import io.github.imcinq.puremetal.visual.Shaders;
import java.util.Locale;
import java.util.Map;
import net.caffeinemc.mods.sodium.client.config.structure.Config;
import net.caffeinemc.mods.sodium.client.config.structure.Option;
import net.caffeinemc.mods.sodium.client.config.structure.StatefulOption;
import net.minecraft.resources.Identifier;

/**
 * Sodium page: picking a preset sets the toggles' pending values to that preset's defaults, so the boxes show them before Apply.
 * Called by the optional mixin on StatefulOption.modifyValue (mixin/ui/sodium/ShaderToggleLiveMixin), only for the preset option.
 */
public final class ShaderToggleLive {
    private ShaderToggleLive() {
    }

    /** The same ids SodiumScaleOptions registers: puremetal:shaders_shadows, _clouds, _water, _glow and _reflective. */
    public static Identifier toggleId(final Shaders.Toggle toggle) {
        return Identifier.fromNamespaceAndPath("puremetal", "shaders_" + toggle.name().toLowerCase(Locale.ROOT));
    }

    @SuppressWarnings("unchecked")
    public static void presetPicked(final Config config, final Shaders.Preset preset) {
        for (Map.Entry<Shaders.Toggle, Boolean> entry : Shaders.presetPlan(preset).entrySet()) {
            Option option = config.getOption(toggleId(entry.getKey()));
            if (option instanceof StatefulOption<?> stateful) {
                ((StatefulOption<Boolean>) stateful).modifyValue(entry.getValue());
            }
        }
    }
}
