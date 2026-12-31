package io.github.imcinq.puremetal.lod.sodium;

import io.github.imcinq.puremetal.lod.LodOptions;
import io.github.imcinq.puremetal.lod.TerrainLodConfig;
import net.caffeinemc.mods.sodium.api.config.ConfigState;
import net.caffeinemc.mods.sodium.client.config.ConfigManager;
import net.minecraft.client.Minecraft;
import net.minecraft.network.chat.Component;
import net.minecraft.resources.Identifier;

/** Text of Full Detail Distance on Sodium's page: follows Render Distance and Terrain LOD as picked there, also before they are applied. */
public final class SodiumLodText {
    private static final Identifier RENDER_DISTANCE = Identifier.parse("sodium:general.render_distance");

    private SodiumLodText() {
    }

    public static Component label(final int percent, final Identifier terrainLod) {
        return LodOptions.ratioLabel(percent, enabled(terrainLod), renderDistance());
    }

    public static Component tooltip(final int percent, final Identifier terrainLod) {
        return LodOptions.ratioTooltip(percent, enabled(terrainLod), renderDistance());
    }

    private static boolean enabled(final Identifier terrainLod) {
        try {
            ConfigState state = ConfigManager.CONFIG;
            return state.readBooleanOption(terrainLod);
        } catch (RuntimeException | LinkageError changed) {
            return TerrainLodConfig.enabled(); // another Sodium: the applied value
        }
    }

    private static int renderDistance() {
        try {
            ConfigState state = ConfigManager.CONFIG;
            return state.readIntOption(RENDER_DISTANCE);
        } catch (RuntimeException | LinkageError changed) {
            return Minecraft.getInstance().options.renderDistance().get();
        }
    }
}
