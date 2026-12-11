package io.github.imcinq.puremetal.bench;

import io.github.imcinq.puremetal.scale.ScaleConfig;
import io.github.imcinq.puremetal.visual.Shaders;
import net.minecraft.client.Minecraft;

/**
 * Dev only: -Dpuremetal.demoCycle=seconds rotates four looks in game for side by side viewing, without saving anything:
 * Shaders Ultra at 100%, Shaders Ultra + MetalFX Temporal 50%, Shaders off + MetalFX Temporal 50%, Shaders off at 100%.
 * Needs upscaler=TEMPORAL in the saved settings (the 50% steps use the saved upscaler). The current step is shown on the action bar.
 */
public final class DemoCycle {
    private static final int SECONDS = Integer.getInteger("puremetal.demoCycle", 0);
    private static final String[] NAMES = {"Shaders on, native", "Shaders on, MetalFX Temporal 50%", "Shaders off, MetalFX Temporal 50%", "Shaders off, native"};
    private static long start;
    private static int step = -1;

    private DemoCycle() {
    }

    public static void frame(final Minecraft minecraft) {
        if (SECONDS <= 0 || minecraft.level == null || minecraft.player == null) {
            return;
        }
        long now = System.nanoTime();
        if (start == 0L) {
            start = now;
        }
        int next = (int)((now - start) / (SECONDS * 1_000_000_000L) % NAMES.length);
        if (next == step) {
            return;
        }
        step = next;
        boolean shaders = next < 2;
        boolean temporal = next == 1 || next == 2;
        Shaders.setBenchPreset(shaders ? Shaders.Preset.ULTRA : Shaders.Preset.OFF, false, null);
        ScaleConfig.setScaleTransient(temporal ? 50 : ScaleConfig.MAX_SCALE);
        minecraft.player.sendOverlayMessage(net.minecraft.network.chat.Component.literal(NAMES[next]));
    }
}
