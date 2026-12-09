package io.github.imcinq.puremetal.scale;

import io.github.imcinq.puremetal.visual.Shaders;
import java.util.ArrayList;
import java.util.List;
import net.caffeinemc.mods.sodium.client.config.ConfigManager;
import net.caffeinemc.mods.sodium.client.config.structure.Config;
import net.caffeinemc.mods.sodium.client.config.structure.Option;
import net.caffeinemc.mods.sodium.client.config.structure.StatefulOption;
import net.minecraft.resources.Identifier;

/**
 * Sodium settings (its own screen and Reese's Sodium Options): the Shaders level is listed only under Shader Style Pure Metal Shaders, read from the
 * style's pending value so the row goes the moment the style is picked, before Apply. Only loaded by the optional settings mixins.
 */
public final class ShaderStyleUi {
    private static final Identifier STYLE = Identifier.fromNamespaceAndPath("puremetal", "shaders_style");
    private static final Identifier LEVEL = Identifier.fromNamespaceAndPath("puremetal", "shaders");

    private ShaderStyleUi() {
    }

    /** The Shaders level option while the pending Shader Style is Vibrant Visuals, else null. */
    public static Option hiddenLevel() {
        Config config = ConfigManager.CONFIG;
        if (config == null || !(config.getOption(STYLE) instanceof StatefulOption<?> style) || style.getValidatedValue() != Shaders.Style.VIBRANT_VISUALS) {
            return null;
        }
        return config.getOption(LEVEL);
    }

    public static boolean levelHidden() {
        return hiddenLevel() != null;
    }

    /** {@code options} of one option group without the hidden Shaders level (the same list when nothing is hidden). */
    public static List<Option> listed(final List<Option> options) {
        Option level = hiddenLevel();
        if (level == null || !options.contains(level)) {
            return options;
        }
        List<Option> shown = new ArrayList<>(options);
        shown.remove(level);
        return shown;
    }
}
