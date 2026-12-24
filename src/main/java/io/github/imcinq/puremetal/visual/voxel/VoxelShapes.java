package io.github.imcinq.puremetal.visual.voxel;

import it.unimi.dsi.fastutil.objects.Reference2ShortOpenHashMap;
import java.util.List;
import net.minecraft.core.BlockPos;
import net.minecraft.tags.BlockTags;
import net.minecraft.util.CommonColors;
import net.minecraft.world.item.DyeColor;
import net.minecraft.world.level.EmptyBlockGetter;
import net.minecraft.world.level.block.AmethystClusterBlock;
import net.minecraft.world.level.block.Block;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.FlowerBedBlock;
import net.minecraft.world.level.block.LeafLitterBlock;
import net.minecraft.world.level.block.LeavesBlock;
import net.minecraft.world.level.block.LiquidBlock;
import net.minecraft.world.level.block.PointedDripstoneBlock;
import net.minecraft.world.level.block.RenderShape;
import net.minecraft.world.level.block.SnowLayerBlock;
import net.minecraft.world.level.block.StainedGlassBlock;
import net.minecraft.world.level.block.StainedGlassPaneBlock;
import net.minecraft.world.level.block.TintedGlassBlock;
import net.minecraft.world.level.block.TransparentBlock;
import net.minecraft.world.level.block.VegetationBlock;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.phys.AABB;
import net.minecraft.world.phys.shapes.VoxelShape;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Shape ids of block states (Shaders phase 3) and the table of boxes behind them. One byte per block in the volume.
 *
 * <pre>
 *   0        empty: air, invisible blocks, water and lava, anything without collision (grass, flowers, crops, torches, rails, vines, cobweb),
 *            glass blocks, ice, slime and honey (TransparentBlock except tinted glass), glass panes. They cast no sun shadow.
 *   1        full opaque cube: a full-cube collision shape that occludes or does not let skylight through (stone, spawner, tinted glass)
 *   2        leaves (tag minecraft:leaves): full cube geometry, the later trace applies a world-locked hash mask for dappled light
 *   3..10    bottom box, full width, height id - 2 eighths (3 = 1/8 ... 10 = 15/16, also used for taller non-cube boxes), rounded UP:
 *            carpet (1/16 -> 3), snow layers, slabs, path and farmland (15/16 -> 10), chests (14/16 -> 9), cakes, beds, soul sand
 *   11       top slab (y 8..16, full width): top slabs, top trapdoors, anything wide that starts at y >= 8/16 and reaches the top
 *   12..25   stairs and other half-block plus quadrants shapes: bottom half full plus a nonempty, not full set q of the four upper quadrants
 *            (id = 11 + q, q = 1..14; quadrant bits: 1 = x half 0 z half 0, 2 = x half 1 z half 0, 4 = x half 0 z half 1, 8 = x half 1 z half 1):
 *            straight stairs (2 quadrants), outer corner (1), inner corner (3) of every facing; at most 3 boxes
 *   26       upright plant without collision (VegetationBlock: grass, ferns, flowers, saplings, crops): empty for every shadow trace, the sun pass gives its pixels plant lighting
 *   27       flat ground cover without collision (leaf litter, pink petals, wildflowers): empty for every shadow trace, its pixels shade exactly like the ground
 *   28..41   the same for upside-down stairs: top half full plus lower quadrants q (id = 27 + q)
 *   42..57   pillar with arms: post 4/16 wide (x, z 6..10), full height; id = 42 + mask, mask bit 0 = arm toward +x, 1 = -x, 2 = +z, 3 = -z
 *            (arm 2/16 thick, full height, from the post to the block edge). Fences, walls, panes, iron bars, chains, rods, anvils (post only)
 *            and every narrow tall shape not matched earlier
 *   58..61   side panel 4/16 thick, full height: 58 = at -x, 59 = +x, 60 = -z, 61 = +z. Doors, open trapdoors, shelves against a wall
 *   62       small object: 8/16 x 8/16 wide, 8/16 high, centered (flower pots, candles, lanterns, narrow short things)
 *   63       unused
 *   64..94   leaf variants (a leaf block with its own texture mask, see LeafMasks; 2 is the generic leaf of any other leaf block)
 *   95       Ultra tinted glass (neutral attenuation)
 *   96..111  Ultra stained glass in dye id order
 *   112..239 Ultra stained panes, dye id plus 16 per arm mask (west 1, east 2, north 4). South uses bit 8 in a separate bit plane.
 * </pre>
 *
 * Classification uses the state's collision shape in an empty world (EmptyBlockGetter, no context), the same query vanilla's chunk-meshing
 * threads make; only a snow layer uses its outline shape (layer 1 has no collision). Boxes are quantized to 1/16 and clipped to the block,
 * so everything the table says is a rounded UP or exact box (never smaller than the real shape except pillars and arms, which are thin on purpose).
 * Not thread safe: the cache belongs to the one thread that classifies (the voxel worker, or a test).
 */
public final class VoxelShapes {
    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    public static final int EMPTY = 0;
    public static final int FULL = 1;
    public static final int LEAVES = 2;
    public static final int BOTTOM_BASE = 2;
    public static final int TOP_SLAB = 11;
    public static final int STAIR_BASE = 11;
    public static final int STAIR_INVERTED_BASE = 27;
    public static final int PILLAR_BASE = 42;
    public static final int PANEL_BASE = 58;
    public static final int UPRIGHT_PLANT = 26;
    public static final int FLAT_COVER = 27;
    public static final int SMALL = 62;
    public static final int COUNT = 64;
    /** Shape ids use 9 bits (Ultra panes set bit 8 for their south arm); {@link #packedOf} keeps the material level above them. */
    static final int ID_MASK = 511;
    static final int MATERIAL_SHIFT = 9;
    public static final int MAX_BOXES = 3;
    /** Box table for the debug march and the later trace: shape id * 3 + box, each min xyz then max xyz in 1/16 block (min >= max: unused). */
    private static final byte[] BOXES = new byte[COUNT * MAX_BOXES * 6];

    static {
        buildTable();
    }

    private final Reference2ShortOpenHashMap<BlockState> cache = new Reference2ShortOpenHashMap<>(512);
    private int failures;
    private final boolean glass;

    VoxelShapes(final boolean glass) {
        this.glass = glass;
        this.cache.defaultReturnValue((short)-1);
    }

    public VoxelShapes() {
        this(false);
    }

    /** A copy of the box table (COUNT * MAX_BOXES * 6 bytes). */
    public static byte[] boxTable() {
        return BOXES.clone();
    }

    // ---- table -------------------------------------------------------------------------------------------------------------

    private static void box(final int id, final int slot, final int x0, final int y0, final int z0, final int x1, final int y1, final int z1) {
        int base = (id * MAX_BOXES + slot) * 6;
        BOXES[base] = (byte)x0;
        BOXES[base + 1] = (byte)y0;
        BOXES[base + 2] = (byte)z0;
        BOXES[base + 3] = (byte)x1;
        BOXES[base + 4] = (byte)y1;
        BOXES[base + 5] = (byte)z1;
    }

    private static void buildTable() {
        box(FULL, 0, 0, 0, 0, 16, 16, 16);
        box(LEAVES, 0, 0, 0, 0, 16, 16, 16);
        for (int e = 1; e <= 8; e++) {
            // The top step is 15/16: as a full cube, a path or farmland block shades a line onto its neighbour's top along every edge.
            box(BOTTOM_BASE + e, 0, 0, 0, 0, 16, Math.min(15, 2 * e), 16);
        }
        box(TOP_SLAB, 0, 0, 8, 0, 16, 16, 16);
        for (int q = 1; q <= 14; q++) {
            // Upright: the bottom slab plus the upper quadrants; inverted: the top slab plus the lower quadrants.
            box(STAIR_BASE + q, 0, 0, 0, 0, 16, 8, 16);
            quadrantBoxes(STAIR_BASE + q, 1, q, 8, 16);
            box(STAIR_INVERTED_BASE + q, 0, 0, 8, 0, 16, 16, 16);
            quadrantBoxes(STAIR_INVERTED_BASE + q, 1, q, 0, 8);
        }
        for (int mask = 0; mask < 16; mask++) {
            int id = PILLAR_BASE + mask;
            box(id, 0, 6, 0, 6, 10, 16, 10);
            boolean px = (mask & 1) != 0, nx = (mask & 2) != 0, pz = (mask & 4) != 0, nz = (mask & 8) != 0;
            if (px || nx) {
                box(id, 1, nx ? 0 : 10, 0, 7, px ? 16 : 6, 16, 9);
            }
            if (pz || nz) {
                box(id, 2, 7, 0, nz ? 0 : 10, 9, 16, pz ? 16 : 6);
            }
        }
        box(PANEL_BASE, 0, 0, 0, 0, 4, 16, 16);
        box(PANEL_BASE + 1, 0, 12, 0, 0, 16, 16, 16);
        box(PANEL_BASE + 2, 0, 0, 0, 0, 16, 16, 4);
        box(PANEL_BASE + 3, 0, 0, 0, 12, 16, 16, 16);
        box(SMALL, 0, 4, 0, 4, 12, 8, 12);
    }

    /** Covers the quadrant set q (bit 0: x half 0 z half 0, bit 1: x half 1 z half 0, bit 2: x half 0 z half 1, bit 3: x half 1 z half 1) with at most 2 boxes starting at {@code slot}. */
    private static void quadrantBoxes(final int id, final int slot, final int q, final int y0, final int y1) {
        int row0 = q & 3;
        int row1 = (q >> 2) & 3;
        if (row0 == row1) {
            int[] r = span(row0);
            box(id, slot, r[0], y0, 0, r[1], y1, 16);
            return;
        }
        int next = slot;
        if (row0 != 0) {
            int[] r = span(row0);
            box(id, next++, r[0], y0, 0, r[1], y1, 8);
        }
        if (row1 != 0) {
            int[] r = span(row1);
            box(id, next, r[0], y0, 8, r[1], y1, 16);
        }
    }

    private static int[] span(final int rowMask) {
        return rowMask == 3 ? new int[] {0, 16} : rowMask == 1 ? new int[] {0, 8} : new int[] {8, 16};
    }

    // ---- classification ---------------------------------------------------------------------------------------------------

    /** The shape id of {@code state}, cached by identity. */
    public int idOf(final BlockState state) {
        return packedOf(state) & ID_MASK;
    }

    /** The shape id with the reflective material level ({@link ReflectiveBlocks}) above {@link #MATERIAL_SHIFT}, cached by identity. */
    int packedOf(final BlockState state) {
        short cached = this.cache.getShort(state);
        if (cached != -1) {
            return cached;
        }
        int id;
        try {
            id = this.glass ? classifyGlass(state) : classify(state);
        } catch (RuntimeException | LinkageError error) {
            // A block whose shape query needs a real level (modded): the safe answer is the occlusion flag.
            id = state.canOcclude() ? FULL : EMPTY;
            if (this.failures++ < 3) {
                LOGGER.warn("Pure Metal: shape of {} could not be classified for the voxel volume ({}); using {}", state, error.toString(), id);
            }
        }
        id |= ReflectiveBlocks.level(state) << MATERIAL_SHIFT;
        this.cache.put(state, (short)id);
        return id;
    }

    /** Drops every cached id (a data reload can change shapes). */
    public void clear() {
        this.cache.clear();
    }

    // 26.4 exposes the beam color as packed RGB. Resolve it once per cached block state.
    private static int dyeId(final int rgb) {
        for (DyeColor dye : DyeColor.VALUES) {
            if (CommonColors.TEXTURE_TINT_COLORS.pick(dye) == rgb) return dye.getId();
        }
        return 0;
    }

    private static int classifyGlass(final BlockState state) {
        Block block = state.getBlock();
        if (block instanceof TintedGlassBlock) return 95;
        if (block instanceof StainedGlassBlock stained) return 96 + dyeId(stained.getColor());
        if (block instanceof StainedGlassPaneBlock pane) {
            return 112 + dyeId(pane.getColor())
                + (state.getValue(StainedGlassPaneBlock.WEST) ? 16 : 0)
                + (state.getValue(StainedGlassPaneBlock.EAST) ? 32 : 0)
                + (state.getValue(StainedGlassPaneBlock.NORTH) ? 64 : 0)
                + (state.getValue(StainedGlassPaneBlock.SOUTH) ? 256 : 0);
        }
        return classify(state);
    }

    /** The uncached classification, see the class comment. */
    public static int classify(final BlockState state) {
        if (state.isAir() || state.getRenderShape() == RenderShape.INVISIBLE) {
            return EMPTY;
        }
        Block block = state.getBlock();
        if (block instanceof LiquidBlock) {
            return EMPTY;
        }
        if (block instanceof LeavesBlock || state.is(BlockTags.LEAVES)) {
            return io.github.imcinq.puremetal.visual.LeafMasks.variantOf(block);
        }
        if ((block instanceof TransparentBlock && !(block instanceof TintedGlassBlock)) || block == Blocks.GLASS_PANE || block instanceof StainedGlassPaneBlock) {
            return EMPTY;
        }
        // Diagonal cross-quad blocks that have collision shapes (pointed dripstone, amethyst clusters): their 45-degree depth normal flips between X and Z
        // faces per pixel/frame if treated as a pillar/small box, causing severe shadow and cave-AO flicker. Classify as upright cross-model (26).
        if (block instanceof PointedDripstoneBlock || block instanceof AmethystClusterBlock) {
            return UPRIGHT_PLANT;
        }
        // Snow: the collision shape is one layer lower than what is drawn (layers - 1), so the outline gives the real height (2 layers trace as 2, 8 as a block).
        VoxelShape shape = block instanceof SnowLayerBlock ? state.getShape(EmptyBlockGetter.INSTANCE, BlockPos.ZERO) : state.getCollisionShape(EmptyBlockGetter.INSTANCE, BlockPos.ZERO);
        if (shape.isEmpty()) {
            if (block instanceof VegetationBlock) {
                return block instanceof FlowerBedBlock || block instanceof LeafLitterBlock ? FLAT_COVER : UPRIGHT_PLANT;
            }
            return EMPTY;
        }
        return classifyShape(shape.toAabbs(), state.canOcclude() || !state.propagatesSkylightDown());
    }

    /**
     * Classifies a collision shape given as boxes in block coordinates (0..1; y may exceed 1, as fences do). {@code opaque}: a full cube blocks
     * the sun (otherwise it is empty).
     */
    public static int classifyShape(final List<AABB> boxes, final boolean opaque) {
        double minX = 1.0, minY = 1.0, minZ = 1.0, maxX = 0.0, maxY = 0.0, maxZ = 0.0;
        int used = 0;
        for (AABB b : boxes) {
            double x0 = Math.max(0.0, b.minX), y0 = Math.max(0.0, b.minY), z0 = Math.max(0.0, b.minZ);
            double x1 = Math.min(1.0, b.maxX), y1 = Math.min(1.0, b.maxY), z1 = Math.min(1.0, b.maxZ);
            if (x1 - x0 < 1.0e-6 || y1 - y0 < 1.0e-6 || z1 - z0 < 1.0e-6) {
                continue;
            }
            used++;
            minX = Math.min(minX, x0);
            minY = Math.min(minY, y0);
            minZ = Math.min(minZ, z0);
            maxX = Math.max(maxX, x1);
            maxY = Math.max(maxY, y1);
            maxZ = Math.max(maxZ, z1);
        }
        if (used == 0) {
            return EMPTY;
        }
        int octants = octants(boxes);
        double width = maxX - minX;
        double depth = maxZ - minZ;
        if (octants == 0xFF && minX <= 0.001 && minY <= 0.001 && minZ <= 0.001 && maxX >= 0.999 && maxY >= 0.999 && maxZ >= 0.999) {
            return opaque ? FULL : EMPTY;
        }
        boolean wide = width >= 0.75 && depth >= 0.75;
        if (used == 1 && wide) {
            if (minY <= 0.01) {
                return BOTTOM_BASE + Math.max(1, Math.min(8, (int)Math.ceil(maxY * 8.0 - 1.0e-6)));
            }
            if (minY >= 0.49 && maxY >= 0.99) {
                return TOP_SLAB;
            }
        }
        // Half block plus quadrants (stairs): one full half and a partial other half.
        int bottom = octants & 0x0F;
        int top = (octants >> 4) & 0x0F;
        if (bottom == 0x0F && top != 0 && top != 0x0F) {
            return STAIR_BASE + top;
        }
        if (top == 0x0F && bottom != 0 && bottom != 0x0F) {
            return STAIR_INVERTED_BASE + bottom;
        }
        // A single thin full-height panel on one side (doors, open trapdoors).
        if (used == 1 && maxY - minY >= 0.9 && minY <= 0.01) {
            if (depth >= 0.9 && width <= 0.3) {
                if (minX <= 0.01) {
                    return PANEL_BASE;
                }
                if (maxX >= 0.99) {
                    return PANEL_BASE + 1;
                }
            }
            if (width >= 0.9 && depth <= 0.3) {
                if (minZ <= 0.01) {
                    return PANEL_BASE + 2;
                }
                if (maxZ >= 0.99) {
                    return PANEL_BASE + 3;
                }
            }
        }
        if (contains(boxes, 0.5, 0.5, 0.5)) {
            int mask = 0;
            if (contains(boxes, 0.95, 0.5, 0.5)) {
                mask |= 1;
            }
            if (contains(boxes, 0.05, 0.5, 0.5)) {
                mask |= 2;
            }
            if (contains(boxes, 0.5, 0.5, 0.95)) {
                mask |= 4;
            }
            if (contains(boxes, 0.5, 0.5, 0.05)) {
                mask |= 8;
            }
            return PILLAR_BASE + mask;
        }
        if (wide) {
            if (minY >= 0.49 && maxY >= 0.99) {
                return TOP_SLAB;
            }
            return BOTTOM_BASE + Math.max(1, Math.min(8, (int)Math.ceil(maxY * 8.0 - 1.0e-6)));
        }
        return maxY <= 0.5 ? SMALL : PILLAR_BASE;
    }

    /** Occupancy of the eight octants (bit = x half | z half << 1 | y half << 2) sampled at 0.3 and 0.7 of each axis. */
    static int octants(final List<AABB> boxes) {
        int mask = 0;
        for (int i = 0; i < 8; i++) {
            double x = (i & 1) == 0 ? 0.3 : 0.7;
            double z = (i & 2) == 0 ? 0.3 : 0.7;
            double y = (i & 4) == 0 ? 0.3 : 0.7;
            if (contains(boxes, x, y, z)) {
                mask |= 1 << i;
            }
        }
        return mask;
    }

    private static boolean contains(final List<AABB> boxes, final double x, final double y, final double z) {
        for (AABB b : boxes) {
            if (x >= b.minX && x <= b.maxX && y >= b.minY && y <= b.maxY && z >= b.minZ && z <= b.maxZ) {
                return true;
            }
        }
        return false;
    }
}
