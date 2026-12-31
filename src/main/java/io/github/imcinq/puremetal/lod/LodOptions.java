package io.github.imcinq.puremetal.lod;

import io.github.imcinq.puremetal.Lang;
import net.minecraft.client.Minecraft;
import net.minecraft.client.OptionInstance;
import net.minecraft.client.Options;
import net.minecraft.client.gui.components.Tooltip;
import net.minecraft.network.chat.CommonComponents;
import net.minecraft.network.chat.Component;

/** Names, tooltips and the vanilla Pure Metal screen entries for terrain LOD (Sodium's page reuses the text). */
public final class LodOptions {
    private LodOptions() {
    }

    public static Component enabledName() {
        return Lang.text("puremetal.options.terrainLod");
    }

    public static Component ratioName() {
        return Lang.text("puremetal.options.terrainLodRatio");
    }

    public static Component enabledTooltip() {
        return Lang.text("puremetal.options.terrainLod.tooltip");
    }

    /** What the distance means, then how the current Render Distance is split at this value (nothing when all of it stays in full detail). */
    public static Component ratioTooltip(final int percent) {
        Component text = Lang.text("puremetal.options.terrainLodRatio.tooltip");
        int distance = renderDistance();
        int chunks = TerrainLod.fullRadius(distance, TerrainLodConfig.enabled(), percent);
        return chunks < 0 ? text : Component.empty().append(text).append("\n\n")
            .append(Lang.text("puremetal.options.terrainLodRatio.split", chunks, distance - chunks));
    }

    /** The distance in chunks at the current Render Distance, or why nothing is simplified right now. */
    public static Component ratioLabel(final int percent) {
        if (!TerrainLodConfig.enabled()) {
            return CommonComponents.OPTION_OFF;
        }
        int distance = renderDistance();
        if (distance < TerrainLod.MIN_RENDER_DISTANCE) {
            return Lang.text("puremetal.options.terrainLodRatio.needsDistance", TerrainLod.MIN_RENDER_DISTANCE);
        }
        int chunks = TerrainLod.fullRadius(distance, true, percent);
        return Lang.text("puremetal.options.terrainLodRatio.value", chunks < 0 ? distance : chunks, percent);
    }

    private static int renderDistance() {
        return Minecraft.getInstance().options.getEffectiveRenderDistance();
    }

    /** Rebuilds all loaded chunks with the new setting (vanilla; Sodium's page reloads its renderer itself). */
    private static void reloadChunks() {
        Minecraft mc = Minecraft.getInstance();
        if (mc.levelExtractor != null) {
            mc.levelExtractor.allChanged();
        }
    }

    /** Entries for the Terrain section of the Pure Metal screen. Built on each call so the values are read from the live config. */
    public static OptionInstance<?>[] vanilla() {
        return new OptionInstance<?>[]{
            Lang.withCaption(OptionInstance.createBoolean(
                "puremetal.options.terrainLod",
                value -> Tooltip.create(enabledTooltip()),
                (caption, value) -> value ? CommonComponents.OPTION_ON : CommonComponents.OPTION_OFF,
                TerrainLodConfig.enabled(),
                value -> {
                    if (TerrainLodConfig.setEnabled(value)) {
                        reloadChunks();
                    }
                }
            ), enabledName()),
            new OptionInstance<>(
                "puremetal.options.terrainLodRatio",
                value -> Tooltip.create(ratioTooltip(value)),
                (caption, value) -> Options.genericValueLabel(ratioName(), ratioLabel(value)),
                new OptionInstance.IntRange(TerrainLodConfig.MIN_RATIO, TerrainLodConfig.MAX_RATIO, false),
                TerrainLodConfig.ratioPercent(),
                value -> {
                    if (TerrainLodConfig.setRatioPercent(value) && TerrainLodConfig.enabled()) {
                        reloadChunks();
                    }
                }
            )
        };
    }
}
