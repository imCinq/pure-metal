package io.github.imcinq.puremetal.visual;

import com.mojang.serialization.Codec;
import io.github.imcinq.puremetal.Lang;
import java.util.List;
import java.util.Locale;
import net.minecraft.client.OptionInstance;
import net.minecraft.client.Options;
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

    public static Component colorName() {
        return Lang.text("puremetal.options.shaders.coloredLight");
    }

    public static Component colorTooltip() {
        return Lang.text("puremetal.options.shaders.coloredLight.tooltip");
    }

    public static Component colorLabel(int value) {
        return value == 0 ? CommonComponents.OPTION_OFF : Component.literal(value + "%");
    }

    public static OptionInstance<Integer> colorVanilla() {
        return new OptionInstance<>("puremetal.options.shaders.coloredLight",
            value -> Tooltip.create(colorTooltip()),
            (caption, value) -> Options.genericValueLabel(colorName(), colorLabel(value)),
            new OptionInstance.IntRange(0, 100, false), Shaders.coloredLightPercent(), Shaders::setColoredLightPercent);
    }

    public static Component auroraName() {
        return Lang.text("puremetal.options.shaders.aurora");
    }

    public static Component auroraTooltip() {
        return Lang.text("puremetal.options.shaders.aurora.tooltip");
    }

    public static OptionInstance<Boolean> auroraVanilla() {
        return Lang.withCaption(OptionInstance.createBoolean(
            "puremetal.options.shaders.aurora",
            value -> Tooltip.create(auroraTooltip()),
            (caption, value) -> value ? CommonComponents.OPTION_ON : CommonComponents.OPTION_OFF,
            Shaders.auroraOn(),
            Shaders::setAurora
        ), auroraName());
    }

    public static Component windStrengthName() {
        return Lang.text("puremetal.options.shaders.windStrength");
    }

    public static Component windStrengthTooltip() {
        return Lang.text("puremetal.options.shaders.windStrength.tooltip");
    }

    public static Component windStrengthLabel(final int percent) {
        return percent == 0 ? CommonComponents.OPTION_OFF : Component.literal(percent + "%");
    }

    /** The one-line tooltip, plus the reason when Wind Strength is greyed out, for the live preset (vanilla screen). */
    public static Component windStrengthTooltipWithReason() {
        Component base = windStrengthTooltip();
        Shaders.Blocked reason = Shaders.waveBlocked();
        if (reason != Shaders.Blocked.NONE) {
            String key = reason == Shaders.Blocked.PRESET ? "wave" : reason.name().toLowerCase(Locale.ROOT);
            return Component.empty().append(base).append("\n").append(Lang.text("puremetal.options.shaders.blocked." + key));
        }
        return base;
    }

    /** Built on each call so the initial value is read from the live setting. */
    public static OptionInstance<Integer> windStrengthVanilla() {
        return new OptionInstance<>(
            "puremetal.options.shaders.windStrength",
            value -> Tooltip.create(windStrengthTooltipWithReason()),
            (caption, value) -> Options.genericValueLabel(windStrengthName(), windStrengthLabel(value)),
            new OptionInstance.IntRange(Shaders.MIN_WAVE_STRENGTH, Shaders.MAX_WAVE_STRENGTH, false),
            Shaders.waveStrengthPercent(),
            Shaders::setWaveStrengthPercent
        );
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
