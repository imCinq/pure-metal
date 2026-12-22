package io.github.imcinq.puremetal.visual.voxel;

import java.util.Map;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.resources.Identifier;
import net.minecraft.world.level.block.state.BlockState;

/**
 * Reflective Materials: which blocks mirror their surroundings, and how well. By registry name, so a block that a Minecraft version does not have is simply absent.
 * Exposed, weathered and oxidized copper is covered in patina and does not reflect.
 */
final class ReflectiveBlocks {
    static final int NONE = 0;
    static final int GEM = 1;
    static final int SATIN = 2;
    static final int POLISHED = 3;

    private static final Map<String, Integer> LEVELS = Map.ofEntries(
        Map.entry("iron_block", POLISHED),
        Map.entry("gold_block", POLISHED),
        Map.entry("diamond_block", GEM),
        Map.entry("emerald_block", GEM),
        Map.entry("netherite_block", SATIN),
        Map.entry("copper_block", SATIN),
        Map.entry("cut_copper", SATIN),
        Map.entry("cut_copper_stairs", SATIN),
        Map.entry("cut_copper_slab", SATIN),
        Map.entry("chiseled_copper", SATIN)
    );

    private ReflectiveBlocks() {
    }

    static int level(final BlockState state) {
        Identifier id = BuiltInRegistries.BLOCK.getKey(state.getBlock());
        return "minecraft".equals(id.getNamespace()) ? level(id.getPath()) : NONE;
    }

    /** The level of a vanilla block name; waxed copper reflects like the same copper without wax. */
    static int level(final String path) {
        return LEVELS.getOrDefault(path.startsWith("waxed_") ? path.substring("waxed_".length()) : path, NONE);
    }
}
