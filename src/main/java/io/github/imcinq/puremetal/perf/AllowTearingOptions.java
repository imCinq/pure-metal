package io.github.imcinq.puremetal.perf;

import io.github.imcinq.puremetal.Lang;
import io.github.imcinq.puremetal.scale.ScaleOptions;
import net.minecraft.client.Minecraft;
import net.minecraft.client.OptionInstance;
import net.minecraft.client.gui.components.Tooltip;
import net.minecraft.network.chat.CommonComponents;
import net.minecraft.network.chat.Component;

/** Name, tooltip and the vanilla Pure Metal screen entry for Allow Tearing (Sodium's page reuses the text). */
public final class AllowTearingOptions {
    private AllowTearingOptions() {
    }

    public static Component name() {
        return Lang.text("puremetal.options.allowTearing");
    }

    public static Component tooltip() {
        Component description = Lang.text("puremetal.options.allowTearing.tooltip");
        Component status = status();
        return status == null ? description : Component.empty().append(description).append("\n\n").append(status);
    }

    /** Why the option does nothing right now, or null when it can act. */
    private static Component status() {
        if (FramePacing.tearingForced()) {
            return Lang.text("puremetal.options.allowTearing.forced");
        }
        if (Minecraft.getInstance().options.enableVsync().get()) {
            return Lang.text("puremetal.options.allowTearing.vsyncOn");
        }
        return null;
    }

    /**
     * Built on each call so the initial value is read from the live option (Sodium's page can change it). The button is
     * inactive while -Dpuremetal.allowTearing decides instead.
     */
    public static OptionInstance<Boolean> vanilla() {
        return Lang.withCaption(new OptionInstance<>(
            "puremetal.options.allowTearing",
            value -> Tooltip.create(tooltip()),
            (caption, value) -> value ? CommonComponents.OPTION_ON : CommonComponents.OPTION_OFF,
            FramePacing.tearingForced() ? new ScaleOptions.LockedBooleanValues() : OptionInstance.BOOLEAN_VALUES,
            FramePacing.tearingEnabled(),
            FramePacing::setTearingEnabled
        ), name());
    }
}
