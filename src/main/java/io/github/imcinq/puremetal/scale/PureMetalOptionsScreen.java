package io.github.imcinq.puremetal.scale;

import io.github.imcinq.puremetal.Lang;
import io.github.imcinq.puremetal.lod.LodOptions;
import io.github.imcinq.puremetal.perf.GenerationCapOptions;
import java.util.ArrayList;
import net.minecraft.client.Options;
import net.minecraft.client.OptionInstance;
import net.minecraft.client.gui.components.FocusableTextWidget;
import net.minecraft.client.gui.screens.Screen;
import net.minecraft.client.gui.screens.options.OptionsSubScreen;
import net.minecraft.network.chat.Component;

/** Pure Metal's own screen, opened from Video Settings: Resolution, Terrain, Visuals, Miscellaneous and Experimental (Sodium's page groups the same options). */
public final class PureMetalOptionsScreen extends OptionsSubScreen {
    public PureMetalOptionsScreen(final Screen lastScreen, final Options options) {
        super(lastScreen, options, Component.literal("Pure Metal"));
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
        var shaders = io.github.imcinq.puremetal.visual.ShadersOptions.vanilla(this::rebuildWidgets);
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
        this.list.addSmall(toggles.get(0), toggles.get(1));
        this.list.addSmall(toggles.get(2), toggles.get(3));
        var waving = io.github.imcinq.puremetal.visual.ShadersOptions.waveVanilla();
        this.list.addSmall(waving);
        if (io.github.imcinq.puremetal.visual.Shaders.waveBlocked() != io.github.imcinq.puremetal.visual.Shaders.Blocked.NONE) {
            var wavingWidget = this.list.findOption(waving);
            if (wavingWidget != null) {
                wavingWidget.active = false;
            }
        }
        for (var toggle : io.github.imcinq.puremetal.visual.Shaders.Toggle.values()) {
            if (io.github.imcinq.puremetal.visual.Shaders.blocked(toggle) != io.github.imcinq.puremetal.visual.Shaders.Blocked.NONE) {
                var toggleWidget = this.list.findOption(toggles.get(toggle.ordinal()));
                if (toggleWidget != null) {
                    toggleWidget.active = false;
                }
            }
        }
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
