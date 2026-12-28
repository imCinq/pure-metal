package io.github.imcinq.puremetal.visual;

/** From roof heights to shade heights: below its shade height a column of water gets no direct sun. No Minecraft classes. */
public final class WaterShade {
    private WaterShade() {
    }

    /**
     * Follows the light from column (x, z) up to the surface, one block of height per step.
     *
     * @param roof top of the highest solid block per column, {@code size} x {@code size} (a power of two), wrapped
     * @param slopeX how far the light comes from the side per block of height
     */
    public static float height(final float[] roof, final int size, final int x, final int z, final double slopeX, final double slopeZ, final float surface) {
        float cap = surface + 1.0F; // land over the water counts, but not how high it is
        float best = Math.min(roof[(z & size - 1) * size + (x & size - 1)], cap);
        // Keep shallow sheet rays within the resident roof map instead of
        // sampling unrelated terrain on the far side of the wrapped texture.
        double reach = Float.isInfinite(surface) ? 64.0 / Math.max(1.0, Math.max(Math.abs(slopeX), Math.abs(slopeZ))) : 64.0;
        for (int s = 1; cap - s > best && s < reach; s++) {
            int cx = (int)Math.floor(x + 0.5 + slopeX * s), cz = (int)Math.floor(z + 0.5 + slopeZ * s);
            best = Math.max(best, Math.min(roof[(cz & size - 1) * size + (cx & size - 1)], cap) - s);
        }
        return best;
    }
}
