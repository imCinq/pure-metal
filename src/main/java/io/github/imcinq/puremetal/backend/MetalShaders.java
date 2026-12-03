package io.github.imcinq.puremetal.backend;

import com.mojang.renderpearl.backend.api.RenderPassBackend;

/** Entry points of the Shaders feature into the Metal backend; everything else here stays package private. */
public final class MetalShaders {
    private MetalShaders() {
    }

    /**
     * Splits the pass behind {@code backend} (store, identity compute probe, reload, state replay). Returns false, with nothing
     * changed, when the backend is not a Pure Metal pass or the pass does not meet the segment contract.
     */
    public static boolean segmentProbe(final RenderPassBackend backend) {
        return backend instanceof MetalRenderPass pass && pass.segment(MetalNative::shadersSegmentProbe);
    }
}
