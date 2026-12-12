package io.github.imcinq.puremetal.scale;

import io.github.imcinq.puremetal.Lang;
import io.github.imcinq.puremetal.lod.LodOptions;
import io.github.imcinq.puremetal.perf.GenerationCapOptions;
import java.util.ArrayList;
import java.util.List;
import net.minecraft.client.Options;
import net.minecraft.client.OptionInstance;
import net.minecraft.client.gui.components.CycleButton;
import net.minecraft.client.gui.components.FocusableTextWidget;
import net.minecraft.client.gui.components.Tooltip;
import net.minecraft.client.gui.screens.Screen;
import net.minecraft.client.gui.screens.options.OptionsSubScreen;
import net.minecraft.network.chat.Component;

/** Pure Metal's own screen, opened from Video Settings: Resolution, Terrain, Visuals, Miscellaneous and Experimental (Sodium's page groups the same options). */
public final class PureMetalOptionsScreen extends OptionsSubScreen {
    private List<OptionInstance<Boolean>> shaderToggles = List.of();
    private OptionInstance<Integer> windStrengthOption, colorOption;
    private OptionInstance<Boolean> auroraOption;

    public PureMetalOptionsScreen(final Screen lastScreen, final Options options) {
        super(lastScreen, options, Component.literal("Pure Metal"));
    }

    @SuppressWarnings("unchecked")
    private void refreshShaderControls() {
        if (this.list == null) {
            return;
        }
        if (this.colorOption != null) {
            var w = this.list.findOption(this.colorOption);
            if (w != null) {
                w.active = io.github.imcinq.puremetal.visual.Shaders.coloredLightEnabled(
                    io.github.imcinq.puremetal.visual.Shaders.preset(), io.github.imcinq.puremetal.visual.Shaders.shadows());
            }
        }
        if (this.auroraOption != null) {
            var w = this.list.findOption(this.auroraOption);
            if (w != null) {
                w.active = io.github.imcinq.puremetal.visual.Shaders.auroraEnabled(io.github.imcinq.puremetal.visual.Shaders.preset());
            }
        }
        if (this.windStrengthOption != null) {
            var w = this.list.findOption(this.windStrengthOption);
            if (w != null) {
                w.active = io.github.imcinq.puremetal.visual.Shaders.waveBlocked() == io.github.imcinq.puremetal.visual.Shaders.Blocked.NONE;
                w.setTooltip(Tooltip.create(io.github.imcinq.puremetal.visual.ShadersOptions.windStrengthTooltipWithReason()));
            }
        }
        var all = io.github.imcinq.puremetal.visual.Shaders.Toggle.values();
        for (int i = 0; i < this.shaderToggles.size() && i < all.length; i++) {
            var toggle = all[i];
            boolean on = io.github.imcinq.puremetal.visual.Shaders.isOn(toggle);
            this.shaderToggles.get(i).set(on);
            var w = this.list.findOption(this.shaderToggles.get(i));
            if (w != null) {
                if (w instanceof CycleButton<?> cb) {
                    ((CycleButton<Boolean>) cb).setValue(on);
                }
                w.active = io.github.imcinq.puremetal.visual.Shaders.blocked(toggle) == io.github.imcinq.puremetal.visual.Shaders.Blocked.NONE;
                w.setTooltip(Tooltip.create(io.github.imcinq.puremetal.visual.ShadersOptions.toggleTooltipWithReason(toggle)));
            }
        }
    }

    @Override
    protected void addOptions() {
        FocusableTextWidget note = FocusableTextWidget.builder(MetalOffNoteText.withMetalOff(io.github.imcinq.puremetal.perf.TerrainMathStatus.noteWithStatus()),this.getFont(), 4)
            .maxWidth(this.list.getRowWidth())
            .alwaysShowBorder(false)
            .backgroundFill(FocusableTextWidget.BackgroundFill.NEVER)
            .build();
        note.setCentered(true);
        final NoteEntry entry = new NoteEntry(note);
        this.list.addEntry(entry, entry.rowHeight());
        this.list.addHeader(Lang.text("puremetal.options.section.resolution"));
        this.list.addSmall(ScaleOptions.vanillaResolution());
        this.list.addHeader(Lang.text("puremetal.options.section.terrain"));
        this.list.addSmall(LodOptions.vanilla());
        this.list.addHeader(Lang.text("puremetal.options.section.visuals"));
        var shaders = io.github.imcinq.puremetal.visual.ShadersOptions.vanilla(this::refreshShaderControls);
        this.list.addSmall(shaders);
        if (io.github.imcinq.puremetal.visual.Shaders.forced()) {
            var shadersWidget = this.list.findOption(shaders);
            if (shadersWidget != null) {
                shadersWidget.active = false;
            }
        }
        var toggles = new ArrayList<OptionInstance<Boolean>>();
        for (var toggle : io.github.imcinq.puremetal.visual.Shaders.Toggle.values()) {
            toggles.add(io.github.imcinq.puremetal.visual.ShadersOptions.toggleVanilla(toggle));
        }
        this.shaderToggles = toggles;
        this.list.addSmall(toggles.get(0), toggles.get(1));
        this.list.addSmall(toggles.get(2), toggles.get(3));
        var windStrength = io.github.imcinq.puremetal.visual.ShadersOptions.windStrengthVanilla();
        this.windStrengthOption = windStrength;
        this.colorOption = io.github.imcinq.puremetal.visual.ShadersOptions.colorVanilla();
        this.list.addSmall(windStrength, this.colorOption);
        this.auroraOption = io.github.imcinq.puremetal.visual.ShadersOptions.auroraVanilla();
        this.list.addSmall(this.auroraOption, null);
        this.refreshShaderControls();
        this.list.addHeader(Lang.text("puremetal.options.section.misc"));
        this.list.addSmall(GenerationCapOptions.vanilla(), io.github.imcinq.puremetal.perf.BatterySaverOptions.vanilla());
        var hdr = io.github.imcinq.puremetal.perf.HdrHighlightsOptions.vanilla();
        this.list.addSmall(hdr, io.github.imcinq.puremetal.perf.FramePacingOptions.vanilla());
        if (io.github.imcinq.puremetal.perf.HdrHighlights.forced()) {
            var widget = this.list.findOption(hdr);
            if (widget != null) {
                widget.active = false;
            }
        }
        this.list.addHeader(Lang.text("puremetal.options.section.experimental"));
        // This screen is rebuilt on each open, so High Refresh Boost is only listed on a display it can act on.
        this.list.addSmall(ScaleOptions.vanillaMetal4(),
            io.github.imcinq.puremetal.perf.FramePacing.boostDisplay() ? io.github.imcinq.puremetal.perf.HighRefreshBoostOptions.vanilla() : null);
    }
}
