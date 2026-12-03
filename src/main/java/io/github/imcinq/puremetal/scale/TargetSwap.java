package io.github.imcinq.puremetal.scale;

import com.mojang.blaze3d.pipeline.RenderTarget;

/** Implemented on RenderTarget by a mixin: exchanges size and textures with another target. */
public interface TargetSwap {
    void puremetal$swapWith(RenderTarget other);

    /** Exchanges only the color texture and its view with another target (sizes and depth stay), for the Shaders HDR world target. */
    void puremetal$swapColorWith(RenderTarget other);
}
