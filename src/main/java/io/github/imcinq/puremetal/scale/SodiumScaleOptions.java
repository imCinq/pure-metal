package io.github.imcinq.puremetal.scale;

import io.github.imcinq.puremetal.Redact;
import net.caffeinemc.mods.sodium.api.config.ConfigEntryPoint;
import net.caffeinemc.mods.sodium.api.config.ConfigState;
import io.github.imcinq.puremetal.Lang;
import io.github.imcinq.puremetal.lod.LodOptions;
import io.github.imcinq.puremetal.backend.Metal4Config;
import io.github.imcinq.puremetal.lod.TerrainLodConfig;
import io.github.imcinq.puremetal.perf.GenerationCapOptions;
import io.github.imcinq.puremetal.perf.GenerationFpsCap;
import net.caffeinemc.mods.sodium.api.config.option.OptionFlag;
import net.caffeinemc.mods.sodium.api.config.option.OptionImpact;
import net.caffeinemc.mods.sodium.api.config.structure.BooleanOptionBuilder;
import net.caffeinemc.mods.sodium.api.config.structure.ConfigBuilder;
import net.minecraft.resources.Identifier;

/** Render-scale and terrain LOD pages in Sodium's settings screen. Only loaded by Sodium (the sodium:config_api_user entrypoint). */
public final class SodiumScaleOptions implements ConfigEntryPoint {
    @Override
    public void registerConfigLate(final ConfigBuilder builder) {
        if (Boolean.getBoolean("puremetal.mixinAudit")) preloadForAudit();
        builder.registerOwnModOptions()
            .setName("Pure Metal")
            .formatVersion(v -> v.split("\\+", 2)[0])
            .addPage(builder.createOptionPage()
                .setName(Lang.text("puremetal.options.page"))
                .addOptionGroup(withOutputSize(builder, builder.createOptionGroup()
                    .setName(Lang.text("puremetal.options.section.resolution"))
                    .addOption(builder.createIntegerOption(id("render_scale"))
                        .setName(ScaleOptions.scaleName())
                        .setTooltip(ScaleOptions::scaleTooltip)
                        .setImpact(OptionImpact.HIGH)
                        .setRange(ScaleConfig.MIN_SCALE, ScaleConfig.MAX_SCALE, 1)
                        .setValueFormatter(ScaleOptions::scaleValue)
                        .setDefaultValue(ScaleConfig.MAX_SCALE)
                        .setEnabledProvider(state -> !state.readBooleanOption(id("auto_render_scale")), id("auto_render_scale"))
                        .setStorageHandler(() -> {
                        })
                        .setBinding(ScaleConfig::setScale, ScaleConfig::savedScale))
                    .addOption(builder.createBooleanOption(id("auto_render_scale"))
                        .setName(ScaleOptions.autoName())
                        .setTooltip(ScaleOptions.autoTooltip())
                        .setImpact(OptionImpact.HIGH)
                        .setDefaultValue(false)
                        .setStorageHandler(() -> {
                        })
                        .setBinding(ScaleConfig::setAutoScale, ScaleConfig::autoScale))
                    .addOption(builder.createEnumOption(id("upscaler"), ScaleConfig.Upscaler.class)
                        .setName(ScaleOptions.upscalerName())
                        .setTooltip(ScaleOptions::upscalerTooltip)
                        .setImpact(OptionImpact.LOW)
                        .setElementNameProvider(ScaleOptions::upscalerLabel)
                        .setDefaultValue(ScaleConfig.Upscaler.BILINEAR)
                        .setStorageHandler(() -> {
                        })
                        .setBinding(ScaleConfig::setUpscaler, ScaleConfig::upscaler))))
                .addOptionGroup(builder.createOptionGroup()
                    .setName(Lang.text("puremetal.options.section.terrain"))
                    .addOption(builder.createBooleanOption(id("terrain_lod"))
                        .setName(LodOptions.enabledName())
                        .setTooltip(LodOptions.enabledTooltip())
                        .setImpact(OptionImpact.MEDIUM)
                        .setFlags(OptionFlag.REQUIRES_RENDERER_RELOAD)
                        .setDefaultValue(true)
                        .setStorageHandler(() -> {
                        })
                        .setBinding(TerrainLodConfig::setEnabled, TerrainLodConfig::enabled))
                    .addOption(builder.createIntegerOption(id("terrain_lod_ratio"))
                        .setName(LodOptions.ratioName())
                        .setTooltip(LodOptions.ratioTooltip())
                        .setImpact(OptionImpact.MEDIUM)
                        .setFlags(OptionFlag.REQUIRES_RENDERER_RELOAD)
                        .setRange(TerrainLodConfig.MIN_RATIO, TerrainLodConfig.MAX_RATIO, 5)
                        .setValueFormatter(LodOptions::ratioLabel)
                        .setDefaultValue(TerrainLodConfig.DEFAULT_RATIO)
                        .setStorageHandler(() -> {
                        })
                        .setBinding(TerrainLodConfig::setRatioPercent, TerrainLodConfig::ratioPercent)))
                .addOptionGroup(builder.createOptionGroup()
                    .setName(Lang.text("puremetal.options.section.visuals"))
                    .addOption(builder.createEnumOption(id("shaders"), io.github.imcinq.puremetal.visual.Shaders.Preset.class)
                        .setName(io.github.imcinq.puremetal.visual.ShadersOptions.name())
                        .setTooltip(value -> io.github.imcinq.puremetal.visual.ShadersOptions.tooltip())
                        .setImpact(OptionImpact.MEDIUM)
                        .setElementNameProvider(io.github.imcinq.puremetal.visual.ShadersOptions::label)
                        .setDefaultValue(io.github.imcinq.puremetal.visual.Shaders.Preset.OFF)
                        .setEnabled(!io.github.imcinq.puremetal.visual.Shaders.forced())
                        .setStorageHandler(io.github.imcinq.puremetal.visual.Shaders::commitStaged)
                        .setBinding(io.github.imcinq.puremetal.visual.Shaders::stagePreset, io.github.imcinq.puremetal.visual.Shaders::preset))
                    .addOption(shaderToggle(builder, io.github.imcinq.puremetal.visual.Shaders.Toggle.SHADOWS, "shaders_shadows"))
                    .addOption(shaderToggle(builder, io.github.imcinq.puremetal.visual.Shaders.Toggle.CLOUDS, "shaders_clouds"))
                    .addOption(shaderToggle(builder, io.github.imcinq.puremetal.visual.Shaders.Toggle.WATER, "shaders_water"))
                    .addOption(shaderToggle(builder, io.github.imcinq.puremetal.visual.Shaders.Toggle.GLOW, "shaders_glow"))
                    .addOption(windStrengthOption(builder))
                    .addOption(coloredLightOption(builder))
                    .addOption(auroraOption(builder)))
                .addOptionGroup(builder.createOptionGroup()
                    .setName(Lang.text("puremetal.options.section.misc"))
                    .addOption(builder.createBooleanOption(id("generation_fps_cap"))
                        .setName(GenerationCapOptions.name())
                        .setTooltip(GenerationCapOptions.tooltip())
                        .setImpact(OptionImpact.LOW)
                        .setDefaultValue(false)
                        .setStorageHandler(() -> {
                        })
                        .setBinding(GenerationFpsCap::setEnabled, GenerationFpsCap::enabled))
                    .addOption(builder.createBooleanOption(id("battery_saver"))
                        .setName(io.github.imcinq.puremetal.perf.BatterySaverOptions.name())
                        .setTooltip(io.github.imcinq.puremetal.perf.BatterySaverOptions.tooltip())
                        .setImpact(OptionImpact.LOW)
                        .setDefaultValue(false)
                        .setStorageHandler(() -> {
                        })
                        .setBinding(io.github.imcinq.puremetal.perf.BatterySaver::setEnabled, io.github.imcinq.puremetal.perf.BatterySaver::enabled))
                    .addOption(builder.createBooleanOption(id("hdr_highlights"))
                        .setName(io.github.imcinq.puremetal.perf.HdrHighlightsOptions.name())
                        .setTooltip(value -> io.github.imcinq.puremetal.perf.HdrHighlightsOptions.tooltip())
                        .setImpact(OptionImpact.LOW)
                        .setDefaultValue(false)
                        .setEnabled(!io.github.imcinq.puremetal.perf.HdrHighlights.forced())
                        .setStorageHandler(() -> {
                        })
                        .setBinding(io.github.imcinq.puremetal.perf.HdrHighlights::setEnabled, io.github.imcinq.puremetal.perf.HdrHighlights::enabled))
                    .addOption(builder.createBooleanOption(id("smooth_frame_pacing"))
                        .setName(io.github.imcinq.puremetal.perf.FramePacingOptions.name())
                        .setTooltip(value -> io.github.imcinq.puremetal.perf.FramePacingOptions.tooltip())
                        .setImpact(OptionImpact.LOW)
                        .setDefaultValue(false)
                        .setStorageHandler(() -> {
                        })
                        .setBinding(io.github.imcinq.puremetal.perf.FramePacing::setEnabled, io.github.imcinq.puremetal.perf.FramePacing::enabled)))
                .addOptionGroup(builder.createOptionGroup()
                    .setName(Lang.text("puremetal.options.section.experimental"))
                    .addOption(metal4Option(builder))
                    .addOption(builder.createBooleanOption(id("high_refresh_boost"))
                        .setName(io.github.imcinq.puremetal.perf.HighRefreshBoostOptions.name())
                        .setTooltip(value -> io.github.imcinq.puremetal.perf.HighRefreshBoostOptions.tooltip())
                        .setImpact(OptionImpact.LOW)
                        .setDefaultValue(false)
                        // This page is built at startup, before the refresh rate is known, so the check runs each time the screen opens.
                        .setEnabledProvider(state -> !io.github.imcinq.puremetal.perf.FramePacing.boostForced()
                            && io.github.imcinq.puremetal.perf.FramePacing.boostDisplay(), ConfigState.UPDATE_ON_REBUILD)
                        .setStorageHandler(() -> {
                        })
                        .setBinding(io.github.imcinq.puremetal.perf.FramePacing::setBoostEnabled, io.github.imcinq.puremetal.perf.FramePacing::boostEnabled))));
    }

    /** MetalFX Output Size, only on a large 1x display or monitor (checked once, when Sodium builds its pages), greyed unless Temporal is picked. */
    private static net.caffeinemc.mods.sodium.api.config.structure.OptionGroupBuilder withOutputSize(final ConfigBuilder builder,
            final net.caffeinemc.mods.sodium.api.config.structure.OptionGroupBuilder group) {
        if (!ScaleConfig.outputSizeChoiceOnMonitor()) {
            return group;
        }
        return group.addOption(builder.createEnumOption(id("output_size"), ScaleConfig.OutputSize.class)
            .setName(ScaleOptions.outputSizeName())
            .setTooltip(ScaleOptions::outputSizeTooltip)
            .setImpact(OptionImpact.MEDIUM)
            .setElementNameProvider(ScaleOptions::outputSizeLabel)
            .setDefaultValue(ScaleConfig.OutputSize.HALF)
            .setEnabledProvider(state -> state.readEnumOption(id("upscaler"), ScaleConfig.Upscaler.class) == ScaleConfig.Upscaler.TEMPORAL, id("upscaler"))
            .setStorageHandler(() -> {
            })
            .setBinding(ScaleConfig::setOutputSize, ScaleConfig::outputSize));
    }

    private static Identifier id(final String path) {
        return Identifier.fromNamespaceAndPath("puremetal", path);
    }

    /** One of the four Shaders toggles: its default follows the preset, and it is greyed out while the preset is Off or Low (or it is blocked). */
    private static BooleanOptionBuilder shaderToggle(final ConfigBuilder builder, final io.github.imcinq.puremetal.visual.Shaders.Toggle toggle,
                                                     final String path) {
        final var presetId = id("shaders");
        return builder.createBooleanOption(id(path))
            .setName(io.github.imcinq.puremetal.visual.ShadersOptions.toggleName(toggle))
            .setTooltip(value -> io.github.imcinq.puremetal.visual.ShadersOptions.toggleTooltip(toggle))
            .setImpact(OptionImpact.MEDIUM)
            .setDefaultProvider(state -> io.github.imcinq.puremetal.visual.Shaders.presetDefault(
                state.readEnumOption(presetId, io.github.imcinq.puremetal.visual.Shaders.Preset.class), toggle), presetId)
            .setEnabledProvider(state -> io.github.imcinq.puremetal.visual.Shaders.blocked(toggle,
                state.readEnumOption(presetId, io.github.imcinq.puremetal.visual.Shaders.Preset.class)) == io.github.imcinq.puremetal.visual.Shaders.Blocked.NONE,
                presetId, ConfigState.UPDATE_ON_REBUILD)
            .setStorageHandler(io.github.imcinq.puremetal.visual.Shaders::commitStaged)
            .setBinding(value -> io.github.imcinq.puremetal.visual.Shaders.stageToggle(toggle, value),
                () -> io.github.imcinq.puremetal.visual.Shaders.isOn(toggle));
    }

    private static BooleanOptionBuilder auroraOption(final ConfigBuilder builder) {
        var preset = id("shaders");
        return builder.createBooleanOption(id("shaders_aurora"))
            .setName(io.github.imcinq.puremetal.visual.ShadersOptions.auroraName())
            .setTooltip(value -> io.github.imcinq.puremetal.visual.ShadersOptions.auroraTooltip())
            .setImpact(OptionImpact.LOW)
            .setDefaultValue(true)
            .setEnabledProvider(state -> io.github.imcinq.puremetal.visual.Shaders.auroraEnabled(
                state.readEnumOption(preset, io.github.imcinq.puremetal.visual.Shaders.Preset.class)), preset, ConfigState.UPDATE_ON_REBUILD)
            .setStorageHandler(io.github.imcinq.puremetal.visual.Shaders::commitStaged)
            .setBinding(io.github.imcinq.puremetal.visual.Shaders::stageAurora, io.github.imcinq.puremetal.visual.Shaders::auroraOn);
    }

    private static net.caffeinemc.mods.sodium.api.config.structure.IntegerOptionBuilder coloredLightOption(final ConfigBuilder builder) {
        var preset = id("shaders");
        var shadows = id("shaders_shadows");
        return builder.createIntegerOption(id("shaders_colored_light"))
            .setName(io.github.imcinq.puremetal.visual.ShadersOptions.colorName())
            .setTooltip(value -> io.github.imcinq.puremetal.visual.ShadersOptions.colorTooltip())
            .setImpact(OptionImpact.LOW)
            .setRange(0, 100, 1)
            .setValueFormatter(io.github.imcinq.puremetal.visual.ShadersOptions::colorLabel)
            .setDefaultValue(io.github.imcinq.puremetal.visual.Shaders.DEFAULT_COLORED_LIGHT)
            .setEnabledProvider(state -> io.github.imcinq.puremetal.visual.Shaders.coloredLightEnabled(
                state.readEnumOption(preset, io.github.imcinq.puremetal.visual.Shaders.Preset.class), state.readBooleanOption(shadows)),
                preset, shadows, ConfigState.UPDATE_ON_REBUILD)
            .setStorageHandler(io.github.imcinq.puremetal.visual.Shaders::commitStaged)
            .setBinding(io.github.imcinq.puremetal.visual.Shaders::stageColoredLight,
                io.github.imcinq.puremetal.visual.Shaders::coloredLightPercent);
    }

    private static net.caffeinemc.mods.sodium.api.config.structure.IntegerOptionBuilder windStrengthOption(final ConfigBuilder builder) {
        final var presetId = id("shaders");
        return builder.createIntegerOption(id("shaders_wind_strength"))
            .setName(io.github.imcinq.puremetal.visual.ShadersOptions.windStrengthName())
            .setTooltip(value -> io.github.imcinq.puremetal.visual.ShadersOptions.windStrengthTooltip())
            .setImpact(OptionImpact.LOW)
            .setRange(io.github.imcinq.puremetal.visual.Shaders.MIN_WAVE_STRENGTH,
                io.github.imcinq.puremetal.visual.Shaders.MAX_WAVE_STRENGTH,
                io.github.imcinq.puremetal.visual.Shaders.WAVE_STRENGTH_STEP)
            .setValueFormatter(io.github.imcinq.puremetal.visual.ShadersOptions::windStrengthLabel)
            .setDefaultValue(io.github.imcinq.puremetal.visual.Shaders.DEFAULT_WAVE_STRENGTH)
            .setEnabledProvider(state -> io.github.imcinq.puremetal.visual.Shaders.waveBlocked(
                state.readEnumOption(presetId, io.github.imcinq.puremetal.visual.Shaders.Preset.class)) == io.github.imcinq.puremetal.visual.Shaders.Blocked.NONE,
                presetId, ConfigState.UPDATE_ON_REBUILD)
            .setStorageHandler(io.github.imcinq.puremetal.visual.Shaders::commitStaged)
            .setBinding(io.github.imcinq.puremetal.visual.Shaders::stageWaveStrength,
                io.github.imcinq.puremetal.visual.Shaders::waveStrengthPercent);
    }

    /** The Metal 4 toggle: still bound to its saved value, but greyed out where Metal 4 cannot run. */
    private static BooleanOptionBuilder metal4Option(final ConfigBuilder builder) {
        BooleanOptionBuilder option = builder.createBooleanOption(id("metal4"))
            .setName(Lang.text("puremetal.options.metal4"))
            .setTooltip(ScaleOptions.metal4Tooltip())
            .setImpact(OptionImpact.LOW)
            .setDefaultValue(false)
            .setStorageHandler(() -> {
            })
            .setBinding(Metal4Config::setEnabled, Metal4Config::enabled);
        return Metal4Config.supported() ? option : option.setEnabled(false);
    }

    /** Debug only: loads the mixin targets through the game classloader so a broken mixin fails at startup, not when the screen opens. */
    private static void preloadForAudit() {
        for (final String name : new String[] {
            "net.caffeinemc.mods.sodium.client.gui.widgets.AbstractParentWidget",
            "net.caffeinemc.mods.sodium.client.gui.widgets.OptionListWidget",
            "net.minecraft.client.gui.screens.options.OptionsSubScreen",
            "net.minecraft.client.gui.screens.options.VideoSettingsScreen"
        }) {
            try {
                Class.forName(name, false, SodiumScaleOptions.class.getClassLoader());
                System.out.println("[PureMetal audit] loaded " + name);
            } catch (final Throwable t) {
                System.out.println("[PureMetal audit] FAILED " + name + ": " + Redact.error(t));
            }
        }
    }
}
