package io.github.imcinq.puremetal.scale;

import com.mojang.blaze3d.platform.Window;
import com.mojang.serialization.Codec;
import io.github.imcinq.puremetal.Lang;
import io.github.imcinq.puremetal.backend.Metal4Config;
import io.github.imcinq.puremetal.backend.MetalUpscaler;
import java.lang.ref.WeakReference;
import java.util.List;
import java.util.Locale;
import java.util.Optional;
import java.util.function.Function;
import net.minecraft.client.Minecraft;
import net.minecraft.client.OptionInstance;
import net.minecraft.client.Options;
import net.minecraft.client.gui.components.AbstractWidget;
import net.minecraft.client.gui.components.Tooltip;
import net.minecraft.network.chat.CommonComponents;
import net.minecraft.network.chat.Component;

/** Names, tooltips and the vanilla Pure Metal screen entries for render scale and the upscaler (Sodium's page reuses the text). */
public final class ScaleOptions {
    private ScaleOptions() {
    }

    public static Component scaleName() {
        return Lang.text("puremetal.options.renderScale");
    }

    public static Component autoName() {
        return Lang.text("puremetal.options.autoRenderScale");
    }

    public static Component autoTooltip() {
        return Lang.text("puremetal.options.autoRenderScale.tooltip");
    }

    public static Component metal4Name() {
        return Lang.text("puremetal.options.metal4");
    }

    public static Component metal4Tooltip() {
        return Lang.experimentalTooltip(Lang.text("puremetal.options.metal4.tooltip"),
            Metal4Config.supported() ? null : Lang.text("puremetal.options.metal4.unsupported"));
    }

    public static Component upscalerName() {
        return Lang.text("puremetal.options.upscaler");
    }

    /** Value label: "Native" or the percentage. */
    public static Component scaleLabel(final int percent) {
        return percent >= ScaleConfig.MAX_SCALE ? Lang.text("puremetal.options.renderScale.native") : Component.literal(percent + "%");
    }

    /** Where the percentage lands on this display, e.g. "Renders at 1707×1067 → 2560×1600" (live while the slider moves). */
    public static Component scaleReadout(final int percent) {
        Window window = Minecraft.getInstance().getWindow();
        int width = window.getWidth();
        int height = window.getHeight();
        if (percent >= ScaleConfig.MAX_SCALE) {
            boolean nativeAa = ScaleConfig.effectiveUpscaler() == ScaleConfig.Upscaler.TEMPORAL
                && ScaleConfig.nativeAaEligible() && TemporalUpscaler.nativeAaSupported();
            return Lang.text(
                nativeAa ? "puremetal.options.renderScale.readout.nativeAa" : "puremetal.options.renderScale.readout.native",
                width, height
            );
        }
        return Lang.text("puremetal.options.renderScale.readout", scaledSize(width, percent), scaledSize(height, percent), width, height);
    }

    /** The slider's value text: the percentage plus the size the world is drawn at. */
    public static Component scaleValue(final int percent) {
        if (percent >= ScaleConfig.MAX_SCALE) {
            return scaleLabel(percent);
        }
        Window window = Minecraft.getInstance().getWindow();
        return Component.empty().append(scaleLabel(percent)).append(Component.literal(
            " (" + scaledSize(window.getWidth(), percent) + "×" + scaledSize(window.getHeight(), percent) + ")"
        ));
    }

    private static int scaledSize(final int size, final int percent) {
        return Math.max(1, Math.round(size * ScaleConfig.worldFraction(percent)));
    }

    public static Component upscalerLabel(final ScaleConfig.Upscaler value) {
        Component name = Lang.text("puremetal.options.upscaler." + value.name().toLowerCase(Locale.ROOT));
        return value == ScaleConfig.Upscaler.TEMPORAL && TemporalUpscaler.unavailableReason() != null
            ? Component.empty().append(name).append(Lang.text("puremetal.options.upscaler.unavailable"))
            : name;
    }

    public static Component scaleTooltip(final int percent) {
        Component text = Component.empty()
            .append(scaleReadout(percent)).append("\n")
            .append(Lang.text("puremetal.options.renderScale.tooltip"));
        if (ScaleConfig.autoActive()) {
            text = Component.empty().append(text).append("\n").append(Lang.text("puremetal.options.renderScale.auto", ScaleConfig.scale() + "%"));
        }
        return withInactiveNote(text);
    }

    /** The upscaler's description; when it is Temporal and unavailable, also why Bilinear is used instead. */
    public static Component upscalerTooltip(final ScaleConfig.Upscaler value) {
        Component text = Lang.text("puremetal.options.upscaler.tooltip");
        String reason = value == ScaleConfig.Upscaler.TEMPORAL ? TemporalUpscaler.unavailableReason() : null;
        if (reason != null) {
            text = Component.empty().append(Lang.text(reason)).append("\n").append(text);
        }
        if (ScaleConfig.scale() >= ScaleConfig.MAX_SCALE) {
            String noteKey;
            if (!TemporalUpscaler.nativeAaSupported()) {
                noteKey = "puremetal.options.upscaler.note100";
            } else if (ScaleConfig.nativeAaEligible()) {
                noteKey = ScaleConfig.isRetinaDisplay()
                    ? "puremetal.options.upscaler.note100.nativeAa"
                    : "puremetal.options.upscaler.note100.nativeAaDisplay";
            } else {
                noteKey = "puremetal.options.upscaler.note100.retina";
            }
            text = Component.empty().append(text).append("\n").append(Lang.text(noteKey));
        }
        return withInactiveNote(text);
    }

    private static Component withInactiveNote(final Component text) {
        return MetalUpscaler.active() ? text : Component.empty().append(text).append("\n").append(Lang.text("puremetal.options.inactive"));
    }

    /** The Resolution section of Pure Metal's vanilla settings screen. Built on each call so the values are read from the live config. */
    public static OptionInstance<?>[] vanillaResolution() {
        return new OptionInstance<?>[]{
            new OptionInstance<>(
                "puremetal.options.renderScale",
                value -> Tooltip.create(scaleTooltip(value)),
                (caption, value) -> Options.genericValueLabel(scaleName(), scaleLabel(value)),
                new AutoLockedValues<>(new OptionInstance.IntRange(ScaleConfig.MIN_SCALE, ScaleConfig.MAX_SCALE, false)),
                ScaleConfig.savedScale(),
                ScaleConfig::setScale
            ),
            Lang.withCaption(OptionInstance.createBoolean(
                "puremetal.options.autoRenderScale",
                value -> Tooltip.create(autoTooltip()),
                (caption, value) -> value ? CommonComponents.OPTION_ON : CommonComponents.OPTION_OFF,
                ScaleConfig.autoScale(),
                value -> {
                    ScaleConfig.setAutoScale(value);
                    AutoLockedValues.refresh();
                }
            ), autoName()),
            Lang.withCaption(new OptionInstance<>(
                "puremetal.options.upscaler",
                value -> Tooltip.create(upscalerTooltip(value)),
                (caption, value) -> upscalerLabel(value),
                new OptionInstance.Enum<>(
                    List.of(ScaleConfig.Upscaler.BILINEAR, ScaleConfig.Upscaler.METALFX, ScaleConfig.Upscaler.TEMPORAL),
                    enumCodec(ScaleConfig.Upscaler.class)
                ),
                ScaleConfig.upscaler(),
                ScaleConfig::setUpscaler
            ), upscalerName())
        };
    }

    /** Built on each call so the initial value is read from the live Metal 4 config. */
    public static OptionInstance<Boolean> vanillaMetal4() {
        return Lang.withCaption(new OptionInstance<>(
            "puremetal.options.metal4",
            value -> Tooltip.create(metal4Tooltip()),
            (caption, value) -> value ? CommonComponents.OPTION_ON : CommonComponents.OPTION_OFF,
            Metal4Config.supported() ? OptionInstance.BOOLEAN_VALUES : new LockedBooleanValues(),
            Metal4Config.enabled(),
            Metal4Config::setEnabled
        ), metal4Name());
    }

    /**
     * The vanilla boolean value set with its button left inactive: the option stays visible and keeps reading and writing its saved value,
     * but cannot be clicked: Metal 4 on a Mac without it, High Refresh Boost while -Dpuremetal.allowTearing decides instead.
     */
    public record LockedBooleanValues(OptionInstance.ValueSet<Boolean> values) implements OptionInstance.ValueSet<Boolean> {
        public LockedBooleanValues() {
            this(OptionInstance.BOOLEAN_VALUES);
        }

        @Override
        public Function<OptionInstance<Boolean>, AbstractWidget> createButton(
            final OptionInstance.TooltipSupplier<Boolean> tooltip, final Options options, final int x, final int y, final int width,
            final OptionInstance.ValueUpdateListener<? super Boolean> onValueUpdate
        ) {
            final Function<OptionInstance<Boolean>, AbstractWidget> create = values.createButton(tooltip, options, x, y, width, onValueUpdate);
            return option -> {
                AbstractWidget widget = create.apply(option);
                widget.active = false;
                return widget;
            };
        }

        @Override
        public Optional<Boolean> validateValue(final Boolean value) {
            return values.validateValue(value);
        }

        @Override
        public Codec<Boolean> codec() {
            return values.codec();
        }
    }

    /** The Render Scale slider, greyed out while Auto Render Scale picks the scale (it keeps showing the saved value). */
    private record AutoLockedValues<T>(OptionInstance.ValueSet<T> values) implements OptionInstance.ValueSet<T> {
        private static WeakReference<AbstractWidget> slider = new WeakReference<>(null);

        static void refresh() {
            AbstractWidget widget = slider.get();
            if (widget != null) {
                widget.active = !ScaleConfig.autoActive();
            }
        }

        @Override
        public Function<OptionInstance<T>, AbstractWidget> createButton(
            final OptionInstance.TooltipSupplier<T> tooltip, final Options options, final int x, final int y, final int width,
            final OptionInstance.ValueUpdateListener<? super T> onValueUpdate
        ) {
            final Function<OptionInstance<T>, AbstractWidget> create = values.createButton(tooltip, options, x, y, width, onValueUpdate);
            return option -> {
                AbstractWidget widget = create.apply(option);
                slider = new WeakReference<>(widget);
                refresh();
                return widget;
            };
        }

        @Override
        public Optional<T> validateValue(final T value) {
            return values.validateValue(value);
        }

        @Override
        public Codec<T> codec() {
            return values.codec();
        }
    }

    private static <E extends Enum<E>> Codec<E> enumCodec(final Class<E> type) {
        return Codec.STRING.xmap(name -> Enum.valueOf(type, name), Enum::name);
    }
}
