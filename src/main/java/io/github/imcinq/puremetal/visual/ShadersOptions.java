package io.github.imcinq.puremetal.visual;

import com.mojang.serialization.Codec;
import io.github.imcinq.puremetal.Lang;
import java.util.List;
import java.util.Locale;
import net.minecraft.client.OptionInstance;
import net.minecraft.client.gui.components.Tooltip;
import net.minecraft.network.chat.CommonComponents;
import net.minecraft.network.chat.Component;

/** Name, tooltip and the vanilla Pure Metal screen entry for Shaders and its four toggles (Sodium's page reuses the text). */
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

    public static Component styleName() {
        return Lang.text("puremetal.options.shaders.style");
    }

    public static Component styleTooltip() {
        return Lang.text("puremetal.options.shaders.style.tooltip");
    }

    public static Component styleLabel(final Shaders.Style value) {
        return Lang.text("puremetal.options.shaders.style." + value.name().toLowerCase(Locale.ROOT));
    }

    /** Built on each call so the initial value is read from the live setting. {@code afterChange} runs after a change (the toggles refresh). */
    public static OptionInstance<Shaders.Style> styleVanilla(final Runnable afterChange) {
        return Lang.withCaption(new OptionInstance<>(
            "puremetal.options.shaders.style",
            value -> Tooltip.create(styleTooltip()),
            (caption, value) -> styleLabel(value),
            new OptionInstance.Enum<>(
                List.of(Shaders.Style.PURE_METAL, Shaders.Style.VIBRANT_VISUALS),
                Codec.STRING.xmap(name -> Shaders.Style.valueOf(name), Shaders.Style::name)
            ),
            Shaders.style(),
            value -> {
                Shaders.setStyle(value);
                afterChange.run();
            }
        ), styleName());
    }

    private static String key(final Shaders.Toggle toggle) {
        return toggle.name().toLowerCase(Locale.ROOT);
    }

    public static Component toggleName(final Shaders.Toggle toggle) {
        return Lang.text("puremetal.options.shaders." + key(toggle));
    }

    /** The one-line tooltip only. Sodium's tooltip cannot see its pending preset, so it never shows a reason. */
    public static Component toggleTooltip(final Shaders.Toggle toggle) {
        return Lang.text("puremetal.options.shaders." + key(toggle) + ".tooltip");
    }

    /** The one-line tooltip, plus the reason when the toggle is greyed out, for the live preset (vanilla screen). */
    public static Component toggleTooltipWithReason(final Shaders.Toggle toggle) {
        Component base = toggleTooltip(toggle);
        Shaders.Blocked reason = Shaders.blocked(toggle);
        if (reason == Shaders.Blocked.NONE) {
            return base;
        }
        return Component.empty().append(base).append("\n")
            .append(Lang.text("puremetal.options.shaders.blocked." + reason.name().toLowerCase(Locale.ROOT)));
    }

    /** Built on each call so the initial value is read from the live setting. */
    public static OptionInstance<Boolean> toggleVanilla(final Shaders.Toggle toggle) {
        return Lang.withCaption(OptionInstance.createBoolean(
            "puremetal.options.shaders." + key(toggle),
            value -> Tooltip.create(toggleTooltipWithReason(toggle)),
            (caption, value) -> value ? CommonComponents.OPTION_ON : CommonComponents.OPTION_OFF,
            Shaders.isOn(toggle),
            value -> Shaders.setToggle(toggle, value)
        ), toggleName(toggle));
    }

    public static Component waveName() {
        return Lang.text("puremetal.options.shaders.waving");
    }

    /** The one-line tooltip only (Sodium's tooltip cannot see its pending preset, so it never shows a reason). */
    public static Component waveTooltip() {
        return Lang.text("puremetal.options.shaders.waving.tooltip");
    }

    public static Component waveLabel(final Shaders.Wave value) {
        return Lang.text("puremetal.options.shaders.waving." + value.name().toLowerCase(Locale.ROOT));
    }

    /** The one-line tooltip, plus the reason when Waving Leaves is greyed out, for the live preset (vanilla screen). */
    public static Component waveTooltipWithReason() {
        Component base = waveTooltip();
        Shaders.Blocked reason = Shaders.waveBlocked();
        if (reason == Shaders.Blocked.NONE) {
            return base;
        }
        String key = reason == Shaders.Blocked.PRESET ? "wave" : reason.name().toLowerCase(Locale.ROOT);
        return Component.empty().append(base).append("\n").append(Lang.text("puremetal.options.shaders.blocked." + key));
    }

    /** Built on each call so the initial value is read from the live setting. */
    public static OptionInstance<Shaders.Wave> waveVanilla() {
        return Lang.withCaption(new OptionInstance<>(
            "puremetal.options.shaders.waving",
            value -> Tooltip.create(waveTooltipWithReason()),
            (caption, value) -> waveLabel(value),
            new OptionInstance.Enum<>(
                List.of(Shaders.Wave.OFF, Shaders.Wave.LEAVES, Shaders.Wave.PLANTS),
                Codec.STRING.xmap(name -> Shaders.Wave.valueOf(name), Shaders.Wave::name)
            ),
            Shaders.wave(),
            Shaders::setWave
        ), waveName());
    }

    /** Built on each call so the initial value is read from the live setting. {@code afterChange} runs after a preset change (the toggles refresh). */
    public static OptionInstance<Shaders.Preset> vanilla(final Runnable afterChange) {
        return Lang.withCaption(new OptionInstance<>(
            "puremetal.options.shaders",
            value -> Tooltip.create(tooltip()),
            (caption, value) -> label(value),
            new OptionInstance.Enum<>(
                List.of(Shaders.Preset.OFF, Shaders.Preset.LOW, Shaders.Preset.MEDIUM, Shaders.Preset.HIGH, Shaders.Preset.ULTRA),
                Codec.STRING.xmap(name -> Shaders.Preset.valueOf(name), Shaders.Preset::name)
            ),
            Shaders.preset(),
            value -> {
                Shaders.setPreset(value);
                afterChange.run();
            }
        ), name());
    }
}
