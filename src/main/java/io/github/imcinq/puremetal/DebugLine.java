package io.github.imcinq.puremetal;

import com.mojang.blaze3d.systems.RenderSystem;
import io.github.imcinq.puremetal.backend.DistantHorizonsExperiment;
import io.github.imcinq.puremetal.backend.MetalInfo;
import io.github.imcinq.puremetal.perf.BatterySaver;
import io.github.imcinq.puremetal.scale.RenderScale;
import io.github.imcinq.puremetal.scale.ScaleConfig;
import net.minecraft.client.gui.components.debug.DebugScreenDisplayer;
import net.minecraft.client.gui.components.debug.DebugScreenEntry;
import net.minecraft.resources.Identifier;
import net.minecraft.world.level.Level;
import net.minecraft.world.level.chunk.LevelChunk;
import org.jspecify.annotations.Nullable;

/** The "Pure Metal: ..." line of the F3 screen. The text is rebuilt only when one of its inputs changes. */
public final class DebugLine implements DebugScreenEntry {
    public static final Identifier ID = Identifier.fromNamespaceAndPath("puremetal", "pure_metal");
    /** 26.4 keys F3 entries and their saved statuses by registry key. */
    public static final net.minecraft.resources.ResourceKey<DebugScreenEntry> KEY =
        net.minecraft.resources.ResourceKey.create(net.minecraft.client.core.registries.ClientRegistries.DEBUG_SCREEN_ENTRY, ID);
    public static final DebugLine INSTANCE = new DebugLine();
    private static final String INACTIVE = "Pure Metal: inactive (OpenGL)";
    /** 26.4 F3 lines live in groups; an untitled group keeps the Pure Metal lines together as one block, as in 26.3. */
    private static final net.minecraft.client.gui.components.debug.DebugGroup GROUP = net.minecraft.client.gui.components.debug.DebugGroup.Builder.titleless().build();

    private @Nullable String backend;
    private String gpu = "";
    private int scale = -1;
    private boolean auto;
    private int battery;
    private ScaleConfig.@Nullable Upscaler upscaler;
    private boolean nativeAa;
    private String text = INACTIVE;

    private DebugLine() {
    }

    @Override
    public void display(final DebugScreenDisplayer displayer, final @Nullable Level level, final @Nullable LevelChunk clientChunk,
                        final @Nullable LevelChunk serverChunk) {
        try {
            displayer.addToGroup(GROUP, line());
            if (MetalInfo.backend() != null) {
                String fps = io.github.imcinq.puremetal.perf.ShownFps.debugLine();
                if (fps != null) {
                    displayer.addToGroup(GROUP, fps);
                }
                displayer.addToGroup(GROUP, io.github.imcinq.puremetal.perf.TerrainMathStatus.line().getString());
                displayer.addToGroup(GROUP, io.github.imcinq.puremetal.visual.Shaders.debugLine());
                String hdr = io.github.imcinq.puremetal.perf.HdrHighlights.debugLine();
                if (hdr != null) {
                    displayer.addToGroup(GROUP, hdr);
                }
            }
        } catch (Throwable t) {
            displayer.addToGroup(GROUP, "Pure Metal: unavailable");
        }
    }

    private static String inactiveLine() {
        String activeBackend = "OpenGL";
        try {
            var device = RenderSystem.getDevice();
            if (device != null && device.getDeviceInfo() != null && device.getDeviceInfo().backendName() != null
                && !device.getDeviceInfo().backendName().isEmpty()) {
                activeBackend = device.getDeviceInfo().backendName();
            }
        } catch (RuntimeException ignored) {
        }
        return "Pure Metal: inactive (" + activeBackend + ")";
    }

    private String line() {
        String now = MetalInfo.backend();
        if (now == null) {
            this.backend = null;
            String base = inactiveLine();
            String dh = DistantHorizonsExperiment.debugNote();
            // "DH: on" describes the preflight, which is misleading when Pure Metal is not the one rendering.
            return dh == null || !dh.startsWith("DH: off") ? base : base + " | " + dh;
        }
        String name = MetalInfo.gpuName();
        int percent = ScaleConfig.scale();
        boolean autoScale = ScaleConfig.autoActive();
        int batteryState = BatterySaver.debugState();
        ScaleConfig.Upscaler kind = RenderScale.lastUsedUpscaler();
        boolean isNativeAa = RenderScale.lastUsedNativeAa();
        if (!now.equals(this.backend) || !name.equals(this.gpu) || percent != this.scale || autoScale != this.auto
                || batteryState != this.battery || kind != this.upscaler || isNativeAa != this.nativeAa) {
            this.backend = now;
            this.gpu = name;
            this.scale = percent;
            this.auto = autoScale;
            this.battery = batteryState;
            this.upscaler = kind;
            this.nativeAa = isNativeAa;
            String scaler = percent >= ScaleConfig.MAX_SCALE
                ? (isNativeAa && kind == ScaleConfig.Upscaler.TEMPORAL ? "Temporal (1:1)" : "Native")
                : (kind == null ? "Native" : switch (kind) {
                    case METALFX -> "Spatial";
                    case TEMPORAL -> "Temporal";
                    case BILINEAR -> "Bilinear";
                });
            String dh = DistantHorizonsExperiment.debugNote();
            this.text = "Pure Metal: " + now + (name.isEmpty() ? "" : " | " + name) + " | " + scaler + (autoScale ? " Auto " : " ") + percent + "%" + (batteryState == 0 ? "" : batteryState == 1 ? " | Battery Saver: on" : " | Battery Saver: backing off") + (dh == null ? "" : " | " + dh);
        }
        return this.text;
    }
}
