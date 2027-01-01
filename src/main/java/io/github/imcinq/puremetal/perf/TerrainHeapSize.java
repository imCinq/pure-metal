package io.github.imcinq.puremetal.perf;

/**
 * Sizes of the buffers Minecraft keeps the chunk meshes in. Minecraft gives every terrain layer a full 64 MB vertex buffer (and 32 MB of indices for the
 * sorted layer) as soon as it holds one section, and Metal keeps all of it in memory, used or not. At 12 chunks most of it stays empty.
 * The opaque layers start with a quarter and get more buffers as they fill, each new one as large as all before it.
 * The translucent layer is drawn back to front and starts a new draw at every change of buffer, so its first buffer is sized to hold the whole layer
 * for the render distance (an ocean world at 12 chunks uses 4.5 MB of vertices).
 * Metal 3 only: with Metal 4 the smaller buffers and the spare release in MetalTexture together measured about 8% slower.
 */
public final class TerrainHeapSize {
    public static final boolean ENABLED = !Boolean.getBoolean("puremetal.fullTerrainBuffers");

    private TerrainHeapSize() {
    }

    /**
     * @param full Minecraft's own size, never exceeded
     * @param existing buffers the layer already has
     * @param allocation the mesh that did not fit in them
     */
    public static long of(final long full, final int existing, final boolean translucent, final int renderDistance, final long allocation) {
        long first = translucent ? renderDistance <= 12 ? full / 4 : renderDistance <= 20 ? full / 2 : full : full / 4;
        long size = existing <= 1 ? first : first << Math.min(existing - 1, 6);
        // The allocator rounds a request up to its size class: twice the request always fits.
        while (size < full && size < allocation * 2L) {
            size *= 2L;
        }
        return Math.min(size, full);
    }
}
