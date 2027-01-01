package io.github.imcinq.puremetal.scale;

import io.github.imcinq.puremetal.Lang;
import io.github.imcinq.puremetal.backend.Metal4Config;
import io.github.imcinq.puremetal.lod.LodOptions;
import io.github.imcinq.puremetal.perf.GenerationCapOptions;
import java.util.List;
import net.minecraft.client.Options;
import net.minecraft.client.OptionInstance;
import net.minecraft.client.gui.components.AbstractCycleButton;
import net.minecraft.client.gui.components.Button;
import net.minecraft.client.gui.components.FocusableTextWidget;
import net.minecraft.client.gui.screens.Screen;
import net.minecraft.client.gui.screens.options.OptionsSubScreen;
import net.minecraft.network.chat.Component;

/** Pure Metal's own screen, opened from Video Settings: Resolution, Terrain, a button to the Shaders page, Display, Performance and Advanced (Sodium's pages group the same options). */
public final class PureMetalOptionsScreen extends OptionsSubScreen {
    private OptionInstance<?>[] lodOptions = {};
    private OptionInstance<Metal4Config.Version> metalApi;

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
        // One per row: the distance label needs the width.
        this.lodOptions = LodOptions.vanilla(this::refreshLodDistance);
        for (var option : this.lodOptions) {
            this.list.addBig(option);
        }
        this.list.addHeader(Lang.text("puremetal.options.shaders"));
        this.list.addSmall(List.of(Button.builder(Lang.text("puremetal.options.shaders.button"),
            button -> this.minecraft.gui.setScreen(new PureMetalShadersScreen(this, this.options))).width(this.list.getRowWidth()).build()));
        this.list.addHeader(Lang.text("puremetal.options.section.display"));
        var hdr = io.github.imcinq.puremetal.perf.HdrHighlightsOptions.vanilla();
        this.list.addSmall(hdr, ScaleOptions.vanillaColorSpace());
        this.lock(hdr, io.github.imcinq.puremetal.perf.HdrHighlights.forced());
        this.list.addSmall(io.github.imcinq.puremetal.perf.FramePacingOptions.vanilla(), io.github.imcinq.puremetal.perf.AllowTearingOptions.vanilla());
        this.list.addHeader(Lang.text("puremetal.options.section.performance"));
        this.list.addSmall(io.github.imcinq.puremetal.perf.BatterySaverOptions.vanilla(), GenerationCapOptions.vanilla());
        this.list.addHeader(Lang.text("puremetal.options.section.advanced"));
        this.metalApi = ScaleOptions.vanillaMetalApi();
        this.list.addSmall(this.metalApi);
        this.lock(this.metalApi, !Metal4Config.supported());
    }

    /** A switch of the Metal version happens after the click. When it fails, the button goes back to what still runs. */
    @Override
    @SuppressWarnings("unchecked")
    public void tick() {
        super.tick();
        Metal4Config.Version now = Metal4Config.version();
        if (this.list != null && this.metalApi != null && this.metalApi.get() != now) {
            this.metalApi.set(now);
            if (this.list.findOption(this.metalApi) instanceof AbstractCycleButton<?> button) {
                ((AbstractCycleButton<Metal4Config.Version>) button).setValue(now);
            }
        }
    }

    /** Full Detail Distance shows whether Terrain LOD is on, in its label and its tooltip. */
    private void refreshLodDistance() {
        var slider = this.list == null ? null : this.list.findOption(this.lodOptions[1]);
        if (slider != null) {
            LodOptions.refreshRatio(slider);
        }
    }

    /** Greys an option out when it cannot be changed here. */
    private void lock(final OptionInstance<?> option, final boolean locked) {
        var widget = locked ? this.list.findOption(option) : null;
        if (widget != null) {
            widget.active = false;
        }
    }
}
