package io.github.imcinq.puremetal.visual.voxel;

import java.lang.invoke.MethodHandles;
import java.lang.invoke.VarHandle;
import java.nio.ByteOrder;

/**
 * Pure integer math of the voxel volume (Shaders phase 3), no Minecraft or Metal types so it is testable offline.
 *
 * <p>Layout. The volume is a 3D texture of 256 x 256 x 384 texels, texel (x, z, y) = block (x mod 256, z mod 256, y - volumeMinY), one byte
 * per block (the shape id). The texture's own x, y, z are the block's x, z, y: a 16 x 16 x 16 section stored in the order Minecraft's
 * PalettedContainer indexes it (y * 256 + z * 16 + x) is then one contiguous box in memory and in the texture, and a whole 16 x 16 column of
 * 24 sections is one contiguous box of 98304 bytes. X and Z are toroidal: because 256 is a multiple of 16, a chunk always maps onto one 16 x 16
 * block of texels, never across the wrap. The window is the 16 x 16 chunks [center - 8, center + 7] around the camera chunk. A "slot" is the
 * (cx mod 16, cz mod 16) cell: it holds exactly one chunk of the window at a time.
 *
 * <p>The coarse grid is 32 x 32 x 48 (one byte per 8 x 8 x 8 cell, same toroidal rule with 32 cells), the heightmap 512 x 512 (32 x 32 chunks,
 * center - 16 .. center + 15, 16 bit values).
 */
public final class VoxelMath {
    public static final int WINDOW_CHUNKS = 16;
    public static final int WINDOW_BLOCKS = 256;
    public static final int HEIGHT_Y = 384;
    public static final int SECTIONS = 24;
    public static final int SLOTS = WINDOW_CHUNKS * WINDOW_CHUNKS;
    public static final int COARSE_XZ = 32;
    public static final int COARSE_Y = 48;
    public static final int HEIGHT_CHUNKS = 32;
    public static final int HEIGHT_BLOCKS = 512;
    public static final int HEIGHT_SLOTS = HEIGHT_CHUNKS * HEIGHT_CHUNKS;
    public static final int SECTION_BYTES = 4096;
    public static final int COLUMN_BYTES = SECTION_BYTES * SECTIONS;
    /** Coarse cells of one section (2 x 2 x 2) and of one column (2 x 2 x 48), x fastest then z then y. */
    public static final int SECTION_COARSE_BYTES = 8;
    public static final int COLUMN_COARSE_BYTES = 2 * 2 * COARSE_Y;

    private VoxelMath() {
    }

    /** Slot of chunk (cx, cz) in the 16 x 16 volume window; the same for negative chunk coordinates (two's complement masking). */
    public static int slot(final int cx, final int cz) {
        return ((cz & 15) << 4) | (cx & 15);
    }

    public static int slotX(final int slot) {
        return slot & 15;
    }

    public static int slotZ(final int slot) {
        return slot >> 4;
    }

    public static int heightSlot(final int cx, final int cz) {
        return ((cz & 31) << 5) | (cx & 31);
    }

    /** The first chunk coordinate of the window centered on {@code center}. */
    public static int windowMin(final int center) {
        return center - WINDOW_CHUNKS / 2;
    }

    public static boolean inWindow(final int chunk, final int center) {
        return chunk >= center - WINDOW_CHUNKS / 2 && chunk <= center + WINDOW_CHUNKS / 2 - 1;
    }

    public static boolean inHeightWindow(final int chunk, final int center) {
        return chunk >= center - HEIGHT_CHUNKS / 2 && chunk <= center + HEIGHT_CHUNKS / 2 - 1;
    }

    /** The single chunk coordinate inside the window that maps onto slot coordinate {@code slotCoord} (0..15). */
    public static int chunkOfSlotCoord(final int slotCoord, final int center) {
        int min = windowMin(center);
        return min + ((slotCoord - min) & 15);
    }

    /** Same for the 32 wide heightmap window. */
    public static int chunkOfHeightCoord(final int slotCoord, final int center) {
        int min = center - HEIGHT_CHUNKS / 2;
        return min + ((slotCoord - min) & 31);
    }

    /** Chunk coordinate of a block coordinate. */
    public static int chunkOf(final int block) {
        return block >> 4;
    }

    /** Texel x (or z) of a block coordinate in the volume. */
    public static int texel(final int block) {
        return block & (WINDOW_BLOCKS - 1);
    }

    /** Texel x (or z) of a block coordinate in the heightmap. */
    public static int heightTexel(final int block) {
        return block & (HEIGHT_BLOCKS - 1);
    }

    /** Coarse grid texel x (or z) of a block coordinate. */
    public static int coarseTexel(final int block) {
        return (block >> 3) & (COARSE_XZ - 1);
    }

    /**
     * The world Y of the volume's first layer. Worlds of 384 blocks or less use their own minimum (a shorter world leaves the layers above it
     * empty); a taller one (modded) is followed with the camera: the 384 layers are chosen on whole sections, centered on the camera section and
     * clamped to the world, so a change of the result (rare) means a full reset.
     */
    public static int volumeMinY(final int levelMinY, final int levelHeight, final int cameraBlockY) {
        if (levelHeight <= HEIGHT_Y) {
            return levelMinY;
        }
        int maxStart = levelMinY + levelHeight - HEIGHT_Y;
        int centered = ((cameraBlockY >> 4) << 4) - HEIGHT_Y / 2;
        centered = Math.floorDiv(centered, 16) * 16;
        int start = Math.max(levelMinY, Math.min(centered, maxStart));
        // Keep section alignment relative to the level's own minimum (it is a multiple of 16 in vanilla).
        return start - Math.floorMod(start - levelMinY, 16);
    }

    /** Volume layer of a world Y, or -1 when it is outside the volume. */
    public static int layer(final int blockY, final int volumeMinY) {
        int y = blockY - volumeMinY;
        return y >= 0 && y < HEIGHT_Y ? y : -1;
    }

    /**
     * True when {@code count} payloads of {@code len} bytes, each starting on an {@code align} boundary, fit in a slot of {@code slotBytes} whose
     * first {@code used} bytes are taken (the last payload is not padded, but every earlier one is).
     */
    public static boolean stagingFits(final int used, final int slotBytes, final int align, final int len, final int count) {
        if (len <= 0 || count <= 0 || used < 0) {
            return false;
        }
        long step = ((long)len + align - 1) & -(long)align;
        return (long)used + step * (count - 1) + len <= slotBytes;
    }

    /** Section index (0..23) inside the volume of a world section Y (blockY >> 4), or -1 when it is outside. */
    public static int sectionIndex(final int sectionY, final int volumeMinY) {
        int s = sectionY - (volumeMinY >> 4);
        return s >= 0 && s < SECTIONS ? s : -1;
    }

    /** Distance score of a slot from the center (chunks, squared): nearest columns are served first. */
    public static int distanceSquared(final int cx, final int cz, final int centerX, final int centerZ) {
        int dx = cx - centerX;
        int dz = cz - centerZ;
        return dx * dx + dz * dz;
    }

    // On by default; PUREMETAL_SHADOW_TOPS=0 restores the legacy occupied byte. Must match the native trace.
    private static final boolean SHADOW_TOPS = !"0".equals(System.getenv("PUREMETAL_SHADOW_TOPS"));

    // Coarse grid with per-cell top heights. Zero is still empty, 1 is the legacy occupied byte. Otherwise
    // subtract 1, then read the highest occupied Y + 1 in each class (0 = class absent).
    // Low nibble: stationary, including ALL glass and panes. High nibble: wind-displaced leaves.
    // Debug probes only test nonzero. No texture, staging layout or extra upload is needed.
    private static final class ShadowTops {
        private static final VarHandle ROW = MethodHandles.byteArrayViewVarHandle(long[].class, ByteOrder.nativeOrder());

        private static int cell(byte[] data, int at) {
            int fixed = 0, leaves = 0;
            for (int y = 7; y >= 0; y--) {
                int row = at + (y << 8);
                for (int z = 0; z < 8; z++, row += 16) {
                    long ids = (long) ROW.get(data, row);
                    if (ids == 0L) continue;
                    if (ids == 0x0101010101010101L) {
                        if (fixed == 0) fixed = y + 1;
                    } else {
                        // Byte order is immaterial: every id on the row has the same Y.
                        while (ids != 0L) {
                            int id = (int) ids & 255;
                            ids >>>= 8;
                            if (id == 0) continue;
                            if (leaves == 0 && (id == 2 || (id >= 64 && id < 95) || id >= 240)) leaves = y + 1;
                            if (fixed == 0 && id != 2 && (id < 64 || id >= 95)) fixed = y + 1;
                        }
                    }
                    if (fixed != 0 && leaves != 0) return 1 + (leaves << 4) + fixed;
                }
            }
            return fixed == 0 && leaves == 0 ? 0 : 1 + (leaves << 4) + fixed;
        }
    }

    /** Fills 2 x 2 x 2 coarse bytes, x fastest, then z and y. Nonzero iff any of the cell's 512 ids is nonzero. */
    public static void coarseOfSection(final byte[] data, final int offset, final byte[] coarse, final int coarseOffset) {
        if (SHADOW_TOPS) {
            for (int i = 0; i < SECTION_COARSE_BYTES; i++) {
                int base = offset + (i & 1) * 8 + ((i >> 1) & 1) * 128 + (i >> 2) * 2048;
                coarse[coarseOffset + i] = (byte) ShadowTops.cell(data, base);
            }
            return;
        }
        int bits = 0;
        for (int y = 0; y < 16; y++) {
            int cy = y >> 3;
            for (int z = 0; z < 16; z++) {
                int cz = z >> 3;
                int row = offset + (y << 8) + (z << 4);
                long lo = 0L;
                long hi = 0L;
                for (int x = 0; x < 8; x++) {
                    lo |= data[row + x];
                    hi |= data[row + 8 + x];
                }
                if (lo != 0L) {
                    bits |= 1 << ((cy << 2) | (cz << 1));
                }
                if (hi != 0L) {
                    bits |= 1 << ((cy << 2) | (cz << 1) | 1);
                }
            }
        }
        for (int i = 0; i < SECTION_COARSE_BYTES; i++) {
            coarse[coarseOffset + i] = (byte)((bits >> i) & 1);
        }
    }

    // Keep the existing peak falloff and range. Subtracting the same amount
    // from every channel turned orange torchlight red and cyan light blue.
    static int attenuateLight(int r, int g, int b, int falloff) {
        int peak = Math.max(r, Math.max(g, b));
        int next = peak - falloff;
        if (next <= 0) return 0;
        int half = peak / 2;
        return ((r * next + half) / peak << 16) | ((g * next + half) / peak << 8) | (b * next + half) / peak;
    }
}
