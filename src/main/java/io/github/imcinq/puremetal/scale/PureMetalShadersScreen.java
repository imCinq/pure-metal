package io.github.imcinq.puremetal.scale;

import io.github.imcinq.puremetal.Lang;
import io.github.imcinq.puremetal.visual.Shaders;
import io.github.imcinq.puremetal.visual.ShadersOptions;
import java.util.ArrayList;
import java.util.List;
import net.minecraft.client.OptionInstance;
import net.minecraft.client.Options;
import net.minecraft.client.gui.components.CycleButton;
import net.minecraft.client.gui.components.Tooltip;
import net.minecraft.client.gui.screens.Screen;
import net.minecraft.client.gui.screens.options.OptionsSubScreen;

/** The Shaders page, opened from Pure Metal's own screen: the preset, then what it can be customized with (Sodium has the same page). */
public final class PureMetalShadersScreen extends OptionsSubScreen {
    private List<OptionInstance<Boolean>> shaderToggles = List.of();
    private OptionInstance<Integer> windStrengthOption, colorOption;

    public PureMetalShadersScreen(final Screen lastScreen, final Options options) {
        super(lastScreen, options, Lang.text("puremetal.options.shaders"));
    }

    @SuppressWarnings("unchecked")
    private void refreshShaderControls() {
        if (this.list == null) {
            return;
        }
        if (this.colorOption != null) {
            var w = this.list.findOption(this.colorOption);
            if (w != null) {
                w.active = Shaders.coloredLightEnabled(
                    Shaders.preset(), Shaders.shadows());
            }
        }
        if (this.windStrengthOption != null) {
            var w = this.list.findOption(this.windStrengthOption);
            if (w != null) {
                w.active = Shaders.waveBlocked() == Shaders.Blocked.NONE;
                w.setTooltip(Tooltip.create(ShadersOptions.windStrengthTooltipWithReason()));
            }
        }
        var all = Shaders.Toggle.values();
        for (int i = 0; i < this.shaderToggles.size() && i < all.length; i++) {
            var toggle = all[i];
            boolean on = Shaders.isOn(toggle);
            this.shaderToggles.get(i).set(on);
            var w = this.list.findOption(this.shaderToggles.get(i));
            if (w != null) {
                if (w instanceof CycleButton<?> cb) {
                    ((CycleButton<Boolean>) cb).setValue(on);
                }
                w.active = Shaders.blocked(toggle) == Shaders.Blocked.NONE;
                w.setTooltip(Tooltip.create(ShadersOptions.toggleTooltipWithReason(toggle)));
            }
        }
    }

    @Override
    protected void addOptions() {
        this.list.addHeader(Lang.text("puremetal.options.section.preset"));
        var shaders = ShadersOptions.vanilla(this::refreshShaderControls);
        this.list.addBig(shaders);
        if (Shaders.forced()) {
            var shadersWidget = this.list.findOption(shaders);
            if (shadersWidget != null) {
                shadersWidget.active = false;
            }
        }
        this.list.addHeader(Lang.text("puremetal.options.section.customize"));
        var toggles = new ArrayList<OptionInstance<Boolean>>();
        for (var toggle : Shaders.Toggle.values()) {
            toggles.add(ShadersOptions.toggleVanilla(toggle, this::refreshShaderControls));
        }
        this.shaderToggles = toggles;
        this.list.addSmall(toggles.get(0), toggles.get(1));
        this.list.addSmall(toggles.get(2), toggles.get(3));
        var windStrength = ShadersOptions.windStrengthVanilla();
        this.windStrengthOption = windStrength;
        this.colorOption = ShadersOptions.colorVanilla();
        this.list.addSmall(toggles.get(4), windStrength);
        this.list.addSmall(this.colorOption);
        this.refreshShaderControls();
    }
}
