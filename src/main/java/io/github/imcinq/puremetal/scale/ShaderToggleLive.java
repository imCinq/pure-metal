package io.github.imcinq.puremetal.scale;

import io.github.imcinq.puremetal.visual.Shaders;
import java.util.Locale;
import java.util.Map;
import net.caffeinemc.mods.sodium.client.config.structure.Config;
import net.caffeinemc.mods.sodium.client.config.structure.Option;
import net.caffeinemc.mods.sodium.client.config.structure.StatefulOption;
import net.minecraft.resources.Identifier;

/**
 * Sodium page: picking a preset sets the four toggles' pending values to that preset's defaults, so the boxes show them before Apply.
 * Called by the optional mixin on StatefulOption.modifyValue (mixin/ui/sodium/ShaderToggleLiveMixin), only for the preset option.
 */
public final class ShaderToggleLive {
    private ShaderToggleLive() {
    }

    /** The same ids SodiumScaleOptions registers: puremetal:shaders_shadows, _clouds, _water and _glow. */
    public static Identifier toggleId(final Shaders.Toggle toggle) {
        return Identifier.fromNamespaceAndPath("puremetal", "shaders_" + toggle.name().toLowerCase(Locale.ROOT));
    }

    /** Id path of the Waving Leaves option (SodiumScaleOptions registers puremetal:shaders_waving). */
    public static final String WAVE_PATH = "shaders_waving";

    @SuppressWarnings("unchecked")
    public static void presetPicked(final Config config, final Shaders.Preset preset) {
        for (Map.Entry<Shaders.Toggle, Boolean> entry : Shaders.presetPlan(preset).entrySet()) {
            Option option = config.getOption(toggleId(entry.getKey()));
            if (option instanceof StatefulOption<?> stateful) {
                ((StatefulOption<Boolean>) stateful).modifyValue(entry.getValue());
            }
        }
        // Waving Leaves follows the preset default too, unless the preset greys it out (Off keeps the player's value).
        if (Shaders.waveBlocked(preset) == Shaders.Blocked.NONE && config.getOption(Identifier.fromNamespaceAndPath("puremetal", WAVE_PATH)) instanceof StatefulOption<?> wave) {
            ((StatefulOption<Shaders.Wave>) wave).modifyValue(Shaders.waveDefault(preset));
        }
    }
}
