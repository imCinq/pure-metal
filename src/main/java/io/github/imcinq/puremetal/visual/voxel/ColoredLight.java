package io.github.imcinq.puremetal.visual.voxel;

import io.github.imcinq.puremetal.backend.MetalVoxels;
import java.util.Arrays;
import java.util.IdentityHashMap;
import java.util.Map;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.world.level.block.Block;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.state.BlockState;

/** Camera-local RGB light, rebuilt only after movement or a nearby edit. Never requests a chunk load. */
final class ColoredLight {
    private static final Map<Block, Integer> COLORS = new IdentityHashMap<>();
    private static final int ORE = 1 << 24;
    static {
        add(0x41caff, Blocks.SOUL_TORCH, Blocks.SOUL_WALL_TORCH, Blocks.SOUL_LANTERN, Blocks.SOUL_FIRE, Blocks.SOUL_CAMPFIRE);
        add(0xff3020, Blocks.REDSTONE_TORCH, Blocks.REDSTONE_WALL_TORCH);
        add(0x9deaff, Blocks.SEA_LANTERN, Blocks.END_ROD, Blocks.BEACON);
        add(0xff7325, Blocks.LAVA, Blocks.FIRE, Blocks.CAMPFIRE, Blocks.MAGMA_BLOCK);
        add(0xad73ff, Blocks.NETHER_PORTAL, Blocks.AMETHYST_CLUSTER, Blocks.LARGE_AMETHYST_BUD,
            Blocks.MEDIUM_AMETHYST_BUD, Blocks.SMALL_AMETHYST_BUD);
        add(0x84ffad, Blocks.VERDANT_FROGLIGHT);
        add(0xffafff, Blocks.PEARLESCENT_FROGLIGHT);
        add(0xffca57, Blocks.OCHRE_FROGLIGHT);
        add(ORE | 0x37dfff, Blocks.DIAMOND_ORE, Blocks.DEEPSLATE_DIAMOND_ORE);
        add(ORE | 0x39ff78, Blocks.EMERALD_ORE, Blocks.DEEPSLATE_EMERALD_ORE);
        add(ORE | 0xffc530, Blocks.GOLD_ORE, Blocks.DEEPSLATE_GOLD_ORE, Blocks.NETHER_GOLD_ORE);
        add(ORE | 0xff3026, Blocks.REDSTONE_ORE, Blocks.DEEPSLATE_REDSTONE_ORE);
        add(ORE | 0x478aff, Blocks.LAPIS_ORE, Blocks.DEEPSLATE_LAPIS_ORE);
        add(ORE | 0xff9360, Blocks.COPPER_ORE, Blocks.DEEPSLATE_COPPER_ORE);
        add(ORE | 0xffcfac, Blocks.IRON_ORE, Blocks.DEEPSLATE_IRON_ORE);
    }

    private static void add(int rgb, Block... blocks) {
        for (Block block : blocks) COLORS.put(block, rgb);
    }

    private int x, y, z, size;
    private boolean dirty = true;
    private long nextUpdate;
    private final byte[] rgba = new byte[32 * 32 * 32 * 4];
    private final boolean[] solid = new boolean[32 * 32 * 32];
    private final boolean[] queued = new boolean[32 * 32 * 32];
    private final int[] queue = new int[32 * 32 * 32];
    private int head, tail, falloff;

    void invalidate(int cx, int cz) {
        if (cx >= (x >> 4) && cx <= ((x + size - 1) >> 4) && cz >= (z >> 4) && cz <= ((z + size - 1) >> 4)) dirty = true;
    }

    void blockChanged(int bx, int by, int bz) {
        if (bx >= x && bx < x + size && by >= y && by < y + size && bz >= z && bz < z + size) dirty = true;
    }

    void update(ClientLevel level, int px, int py, int pz, boolean ultra, long now) {
        int n = ultra ? 32 : 24;
        int margin = n / 8;
        boolean moved = n != size || Math.abs(px - x - n / 2) >= margin
            || Math.abs(py - y - n / 2) >= margin || Math.abs(pz - z - n / 2) >= margin;
        if (!moved && (!dirty || now < nextUpdate)) return;
        size = n;
        x = px - n / 2;
        y = py - n / 2;
        z = pz - n / 2;
        falloff = ultra ? 32 : 55;
        head = tail = 0;
        int cells = n * n * n;
        Arrays.fill(rgba, 0, cells * 4, (byte)0);
        Arrays.fill(solid, 0, cells, true);
        for (int cz = z >> 4; cz <= (z + n - 1) >> 4; cz++) {
            for (int cx = x >> 4; cx <= (x + n - 1) >> 4; cx++) {
                var chunk = level.getChunkSource().getChunkNow(cx, cz);
                if (chunk == null) continue;
                var sections = chunk.getSections();
                int lo = Math.max(x, cx << 4), hi = Math.min(x + n, (cx + 1) << 4);
                for (int wy = y; wy < y + n; wy++) {
                    int sy = (wy >> 4) - chunk.getMinSectionY();
                    if (sy < 0 || sy >= sections.length) continue;
                    var section = sections[sy];
                    for (int wz = Math.max(z, cz << 4); wz < Math.min(z + n, (cz + 1) << 4); wz++) {
                        int i = lo - x + n * (wy - y + n * (wz - z));
                        if (section.hasOnlyAir()) {
                            Arrays.fill(solid, i, i + hi - lo, false);
                            continue;
                        }
                        for (int wx = lo; wx < hi; wx++, i++) {
                            BlockState state = section.getBlockState(wx & 15, wy & 15, wz & 15);
                            solid[i] = state.isSolidRender() || state.getLightDampening() >= 15;
                            if (state.isAir()) continue;
                            int rgb = COLORS.getOrDefault(state.getBlock(), 0);
                            int light = state.getLightEmission();
                            boolean ore = (rgb & ORE) != 0;
                            if (!ore && light == 0) {
                                // The lightmap packs levels 14 and 15 together. Distinguish
                                // lit walls from actual emitters without another texture.
                                if (solid[i]) rgba[4*i+3] = 64;
                                continue;
                            }
                            if (rgb == 0) rgb = 0xffa648;
                            int power = ore ? (ultra ? 115 : 80) : Math.min(255, light * 18);
                            for (int k = 0; k < 3; k++) rgba[4*i+k] = (byte)(((rgb >> (16-8*k)) & 255) * power / 255);
                            rgba[4*i+3] = ore ? (byte)255 : 0;
                            enqueue(i);
                        }
                    }
                }
            }
        }
        nextUpdate = now + 100_000_000L;
        dirty = false;
        if (tail == 0) {
            MetalVoxels.disableColoredLight();
            return;
        }
        // Per-channel maxima merge overlapping sources without adding unbounded brightness.
        while (head < tail) {
            int i = queue[head++ & (queue.length - 1)];
            queued[i] = false;
            // Attenuate once per cell, before visiting its six neighbours.
            int rgb = VoxelMath.attenuateLight(rgba[4*i] & 255, rgba[4*i+1] & 255, rgba[4*i+2] & 255, falloff);
            if (rgb == 0) continue;
            if (i % n > 0) spread(rgb, i-1);
            if (i % n < n-1) spread(rgb, i+1);
            if (i / n % n > 0) spread(rgb, i-n);
            if (i / n % n < n-1) spread(rgb, i+n);
            if (i >= n*n) spread(rgb, i-n*n);
            if (i < cells-n*n) spread(rgb, i+n*n);
        }
        if (!MetalVoxels.uploadColoredLight(rgba, n, x, y, z)) {
            MetalVoxels.disableColoredLight();
            dirty = true;
        }
    }

    private void enqueue(int i) {
        if (queued[i]) return;
        queued[i] = true;
        queue[tail++ & (queue.length - 1)] = i;
    }

    private void spread(int rgb, int to) {
        if (solid[to]) return;
        for (int k = 0; k < 3; k++) {
            int v = (rgb >> (16 - 8*k)) & 255;
            if (v > (rgba[4*to+k] & 255)) {
                rgba[4*to+k] = (byte)v;
                enqueue(to);
            }
        }
    }
}
