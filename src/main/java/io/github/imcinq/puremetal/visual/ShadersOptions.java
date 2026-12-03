package io.github.imcinq.puremetal.visual;

import com.mojang.serialization.Codec;
import io.github.imcinq.puremetal.Lang;
import java.util.List;
import java.util.Locale;
import net.minecraft.client.OptionInstance;
import net.minecraft.client.gui.components.Tooltip;
import net.minecraft.network.chat.Component;

/** Name, tooltip and the vanilla Pure Metal screen entry for Shaders (Sodium's page reuses the text). */
public final class ShadersOptions {
    private ShadersOptions() {
    }

    public static Component name() {
        return Lang.text("puremetal.options.shaders");
    }

    public static Component tooltip() {
        return Lang.text("puremetal.options.shaders.tooltip");
    }

    public static Component label(final Shaders.Preset value) {
        return Lang.text("puremetal.options.shaders." + value.name().toLowerCase(Locale.ROOT));
    }

    /** Built on each call so the initial value is read from the live setting. */
    public static OptionInstance<Shaders.Preset> vanilla() {
        return Lang.withCaption(new OptionInstance<>(
            "puremetal.options.shaders",
            value -> Tooltip.create(tooltip()),
            (caption, value) -> label(value),
            new OptionInstance.Enum<>(
                List.of(Shaders.Preset.OFF, Shaders.Preset.LOW, Shaders.Preset.MEDIUM, Shaders.Preset.HIGH),
                Codec.STRING.xmap(name -> Shaders.Preset.valueOf(name), Shaders.Preset::name)
            ),
            Shaders.preset(),
            Shaders::setPreset
        ), name());
    }
}
