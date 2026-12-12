package io.github.imcinq.puremetal.visual;

import com.mojang.blaze3d.platform.InputConstants;
import net.minecraft.client.Minecraft;
import net.minecraft.network.chat.Component;

/**
 * Dev only: -Dpuremetal.hazeReview=true makes F7 (in game, no screen open) cycle the overworld haze levels Current, Stronger, Strongest and shows the active
 * one on the action bar. Nothing is saved. Without the flag the haze always uses {@link AtmosModel#HAZE_LEVEL_DEFAULT}.
 */
public final class HazeReview {
    public static final boolean ENABLED = Boolean.getBoolean("puremetal.hazeReview");
    private static volatile int level = AtmosModel.HAZE_LEVEL_DEFAULT;
    private static boolean wasDown;

    private HazeReview() {
    }

    public static int level() {
        return ENABLED ? level : AtmosModel.HAZE_LEVEL_DEFAULT;
    }

    /** Once per frame on the client thread (MinecraftBenchMixin, loaded with the flag). */
    public static void frame(final Minecraft minecraft) {
        if (!ENABLED) {
            return;
        }
        boolean down = InputConstants.isKeyDown(InputConstants.KEY_F7);
        boolean pressed = down && !wasDown;
        wasDown = down;
        if (!pressed || minecraft.player == null || minecraft.gui.screen() != null) {
            return;
        }
        int next = (level + 1) % AtmosModel.HAZE_LEVEL_NAMES.length;
        level = next;
        minecraft.player.sendOverlayMessage(Component.literal("Atmospheric Haze: " + AtmosModel.HAZE_LEVEL_NAMES[next]));
    }
}
