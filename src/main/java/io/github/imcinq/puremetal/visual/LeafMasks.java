package io.github.imcinq.puremetal.visual;

import com.mojang.blaze3d.platform.NativeImage;
import java.io.InputStream;
import java.util.HashMap;
import java.util.Map;
import net.minecraft.client.Minecraft;
import net.minecraft.resources.Identifier;
import net.minecraft.server.packs.resources.ReloadableResourceManager;
import net.minecraft.server.packs.resources.Resource;
import net.minecraft.server.packs.resources.ResourceManagerReloadListener;
import net.minecraft.server.packs.resources.ResourceManager;
import net.minecraft.world.level.block.Block;
import net.minecraft.core.registries.BuiltInRegistries;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Leaf shadow masks (Shaders phase 4b): one 16 x 16 opacity bitmask per leaf texture, captured from the resource packs, so the sun trace shadows with the real
 * cutout of the texture (the pixels the player sees) instead of a made up pattern. A leaf block with a known texture gets its own voxel shape id (64 and up, see
 * {@link #variantOf}); every other leaf block keeps the generic id 2 with the generic mask in slot 0.
 *
 * <p>Layout of {@link #fill}: 64 slots of 8 ints (plants use slots 32..63, see {@link #plantVariantOf}). Slot 0 is the generic leaf, slot k the variant with id {@code 63 + k}. A slot holds 16 rows of 16 bits, two rows per int
 * (row y in int {@code y >> 1}, bit {@code ((y & 1) << 4) + x}); a set bit is an opaque texel. Texture sampling is the center of each 1/16 cell, alpha above
 * {@link #ALPHA_CUTOUT} counts as opaque. {@link #variantOf} is pure (a static table) so voxel worker threads may call it; {@link #fill} runs on the render thread
 * and reloads when the selected resource packs change.
 */
public final class LeafMasks {
    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    /** First variant id; slot k of the masks belongs to id FIRST_VARIANT + k - 1. */
    public static final int FIRST_VARIANT = 64;
    public static final int GENERIC = 2;
    /** Alpha (0..255) above which a texel casts shadow. */
    public static final int ALPHA_CUTOUT = 26;
    /** Leaf blocks with their own mask, registry path = texture name under textures/block. At most 31. */
    static final String[] PATHS = {
        "oak_leaves", "spruce_leaves", "birch_leaves", "jungle_leaves", "acacia_leaves", "dark_oak_leaves", "mangrove_leaves", "cherry_leaves", "azalea_leaves",
        "flowering_azalea_leaves", "pale_oak_leaves"
    };
    /** First plant variant id (96); slot 32 + k belongs to id FIRST_PLANT + k. 26 is the generic plant (slot 63). Ids 95 and 127 are unused. */
    public static final int FIRST_PLANT = 96;
    public static final int GENERIC_PLANT = 26;
    public static final int GENERIC_PLANT_SLOT = 63;
    /** Plant textures (cross models) with their own mask, texture name under textures/block; at most 31. Double plants use the _bottom and _top halves. */
    static final String[] PLANT_PATHS = {
        "short_grass", "fern", "tall_grass_bottom", "tall_grass_top", "large_fern_bottom", "large_fern_top", "sugar_cane", "dead_bush",
        "oak_sapling", "spruce_sapling", "birch_sapling", "jungle_sapling", "acacia_sapling", "dark_oak_sapling", "cherry_sapling",
        "dandelion", "poppy", "blue_orchid", "allium", "azure_bluet", "red_tulip", "orange_tulip", "white_tulip", "pink_tulip",
        "oxeye_daisy", "cornflower", "lily_of_the_valley", "brown_mushroom", "red_mushroom", "wither_rose", "torchflower"
    };
    private static final Map<String, Integer> PLANT_VARIANTS = new HashMap<>();
    private static final Map<String, Integer> VARIANTS = new HashMap<>();

    static {
        for (int i = 0; i < PATHS.length; i++) {
            VARIANTS.put(PATHS[i], FIRST_VARIANT + i);
        }
        for (int i = 0; i < PLANT_PATHS.length; i++) {
            PLANT_VARIANTS.put(PLANT_PATHS[i], FIRST_PLANT + i);
        }
    }

    /** The published masks (replaced as a whole after each resource reload). */
    private static volatile int[] masks;
    /** Bit (slot - 32) set when the plant block of that slot has vanilla's XZ offset function (see {@link #computeOffsetFlags}); published with the masks. */
    private static volatile int offsetFlags;
    /** The subset of {@link #offsetFlags} that also moves down (OffsetType.XYZ: short grass, ferns and similar). */
    private static volatile int offsetYFlags;
    private static boolean listening;

    private LeafMasks() {
    }

    /** The voxel shape id of a leaf block: its variant id, or {@link #GENERIC}. */
    public static int variantOf(final Block block) {
        try {
            Integer id = VARIANTS.get(BuiltInRegistries.BLOCK.getKey(block).getPath());
            return id == null || !"minecraft".equals(BuiltInRegistries.BLOCK.getKey(block).getNamespace()) ? GENERIC : id;
        } catch (RuntimeException error) {
            return GENERIC;
        }
    }

    /** The voxel shape id of a plant by its texture name (see {@link #PLANT_PATHS}), or {@link #GENERIC_PLANT}. Pure, any thread. */
    public static int plantVariantOf(final String textureName) {
        Integer id = PLANT_VARIANTS.get(textureName);
        return id == null ? GENERIC_PLANT : id;
    }

    /** The generic plant pattern (about 3/8 opaque, texel scale, grows thinner toward the top like a tuft) for slot 63 and for textures that cannot be read. */
    static int genericPlantBit(final int x, final int y) {
        int h = x * 83492791 ^ y * 28411073;
        h ^= h >>> 13;
        h *= 0x5bd1e995;
        h ^= h >>> 15;
        return (h & 7) < 3 && Math.abs(x - 8) < 2 + y / 3 ? 1 : 0;
    }

    /** The generic leaf pattern (about 5/8 opaque, texel scale) used for slot 0 and for textures that cannot be read. */
    static int genericBit(final int x, final int y) {
        int h = x * 73856093 ^ y * 19349663;
        h ^= h >>> 13;
        h *= 0x5bd1e995;
        h ^= h >>> 15;
        return (h & 7) < 5 ? 1 : 0;
    }

    /** Sets texel (x, y) of slot {@code slot} in {@code masks}. */
    static void set(final int[] masks, final int slot, final int x, final int y, final boolean opaque) {
        if (opaque) {
            masks[slot * 8 + (y >> 1)] |= 1 << (((y & 1) << 4) + x);
        }
    }

    /** True when texel (x, y) of slot {@code slot} is opaque. */
    public static boolean get(final int[] masks, final int slot, final int x, final int y) {
        return (masks[slot * 8 + (y >> 1)] >>> (((y & 1) << 4) + x) & 1) != 0;
    }

    /** Builds the mask of one texture image into {@code masks}; the image is sampled at the cell centers. */
    static void fromImage(final int[] masks, final int slot, final NativeImage image) {
        int w = image.getWidth();
        // Animated sheets are a vertical strip of frames: the first frame is the square at the top (width x width).
        int h = Math.min(image.getHeight(), w);
        for (int y = 0; y < 16; y++) {
            for (int x = 0; x < 16; x++) {
                int px = Math.min(w - 1, (x * 2 + 1) * w / 32);
                int py = Math.min(h - 1, (y * 2 + 1) * h / 32);
                int alpha = image.getPixel(px, py) >>> 24 & 0xFF;
                set(masks, slot, x, y, alpha > ALPHA_CUTOUT);
            }
        }
    }

    /**
     * Copies the 256 mask ints into {@code out}. The masks are built once at first use and then rebuilt by a reload listener registered on the client's
     * ReloadableResourceManager: every resource reload (F3+T, a pack selection change, a language or server pack reload) goes through createReload and runs the listener
     * with the new resources, on the apply executor, then the result is published atomically. No polling, no file reads per frame. Render thread.
     */
    public static void fill(final int[] out) {
        int[] current = masks;
        if (current == null) {
            ResourceManager manager = Minecraft.getInstance().getResourceManager();
            current = build(manager, true);
            masks = current;
            computeOffsetFlags();
            if (!listening && manager instanceof ReloadableResourceManager reloadable) {
                listening = true;
                reloadable.registerReloadListener((ResourceManagerReloadListener)LeafMasks::onReload);
            }
        }
        System.arraycopy(current, 0, out, 0, 512);
    }

    private static void onReload(final ResourceManager manager) {
        int[] fresh = build(manager, false);
        int[] old = masks;
        if (old != null && !java.util.Arrays.equals(old, fresh)) {
            LOGGER.info("Pure Metal: leaf shadow masks rebuilt after a resource reload");
        }
        masks = fresh;
        computeOffsetFlags();
    }

    /** Which plant slots (bit = slot - 32) shift per block like vanilla's XZ offset: asked of the registry's default states, so modded or changed blocks follow. Render thread. */
    public static int plantOffsetFlags() {
        return offsetFlags;
    }

    public static int plantOffsetYFlags() {
        return offsetYFlags;
    }

    private static void computeOffsetFlags() {
        int flags = 0;
        int yFlags = 0;
        for (int i = 0; i < PLANT_PATHS.length; i++) {
            String name = PLANT_PATHS[i];
            if (name.endsWith("_bottom") || name.endsWith("_top")) {
                name = name.substring(0, name.lastIndexOf('_'));
            }
            try {
                java.util.Optional<Block> block = BuiltInRegistries.BLOCK.getOptional(Identifier.fromNamespaceAndPath("minecraft", name));
                if (block.isPresent() && block.get().defaultBlockState().hasOffsetFunction()) {
                    flags |= 1 << i;
                    for (int k = 0; k < 16; k++) {
                        if (block.get().defaultBlockState().getOffset(new net.minecraft.core.BlockPos(k * 7 + 1, 0, k * 13 + 2)).y != 0.0) {
                            yFlags |= 1 << i;
                            break;
                        }
                    }
                }
            } catch (RuntimeException error) {
                // no offset for this one
            }
        }
        offsetFlags = flags;
        offsetYFlags = yFlags;
    }

    private static int[] build(final ResourceManager manager, final boolean log) {
        int[] fresh = new int[512];
        load(manager, fresh, log);
        return fresh;
    }

    private static void load(final ResourceManager manager, final int[] masks, final boolean log) {
        for (int y = 0; y < 16; y++) {
            for (int x = 0; x < 16; x++) {
                set(masks, 0, x, y, genericBit(x, y) != 0);
            }
        }
        int loaded = 0;
        for (int i = 0; i < PATHS.length; i++) {
            int slot = i + 1;
            boolean ok = false;
            java.util.Optional<Resource> resource = manager.getResource(Identifier.fromNamespaceAndPath("minecraft", "textures/block/" + PATHS[i] + ".png"));
            if (resource.isPresent()) {
                try (InputStream in = resource.get().open(); NativeImage image = NativeImage.read(in)) {
                    fromImage(masks, slot, image);
                    ok = true;
                    loaded++;
                } catch (java.io.IOException | RuntimeException error) {
                    if (log) LOGGER.warn("Pure Metal: leaf mask of {} could not be read ({}); using the generic pattern", PATHS[i], error.toString());
                }
            }
            if (!ok) {
                for (int y = 0; y < 16; y++) {
                    for (int x = 0; x < 16; x++) {
                        set(masks, slot, x, y, genericBit(x, y) != 0);
                    }
                }
            }
        }
        for (int y = 0; y < 16; y++) {
            for (int x = 0; x < 16; x++) {
                set(masks, GENERIC_PLANT_SLOT, x, y, genericPlantBit(x, y) != 0);
            }
        }
        int plants = 0;
        for (int i = 0; i < PLANT_PATHS.length; i++) {
            int slot = 32 + i;
            boolean ok = false;
            java.util.Optional<Resource> resource = manager.getResource(Identifier.fromNamespaceAndPath("minecraft", "textures/block/" + PLANT_PATHS[i] + ".png"));
            if (resource.isPresent()) {
                try (InputStream in = resource.get().open(); NativeImage image = NativeImage.read(in)) {
                    fromImage(masks, slot, image);
                    ok = true;
                    plants++;
                } catch (java.io.IOException | RuntimeException error) {
                    if (log) LOGGER.warn("Pure Metal: plant mask of {} could not be read ({}); using the generic pattern", PLANT_PATHS[i], error.toString());
                }
            }
            if (!ok) {
                for (int y = 0; y < 16; y++) {
                    for (int x = 0; x < 16; x++) {
                        set(masks, slot, x, y, genericPlantBit(x, y) != 0);
                    }
                }
            }
        }
        if (log) {
            LOGGER.info("Pure Metal: leaf shadow masks loaded for {} of {} leaf textures and {} of {} plant textures", loaded, PATHS.length, plants, PLANT_PATHS.length);
        }
    }
}
