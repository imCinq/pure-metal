package io.github.imcinq.puremetal.backend;

import com.mojang.renderpearl.api.textures.GpuTextureView;
import com.mojang.renderpearl.backend.api.RenderPassBackend;
import java.nio.FloatBuffer;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;

/** Entry points of the Shaders feature into the Metal backend; everything else here stays package private. */
public final class MetalShaders {
    /** Floats of frame data handed to the native side with the resolve (see {@code PMShFrame} in puremetal.m). */
    public static final int FRAME_FLOATS = 40;

    private MetalShaders() {
    }

    /**
     * Splits the pass behind {@code backend} (store, identity compute probe, reload, state replay). Returns false when the native
     * probe skipped (the pass is reopened and replayed anyway), or, with nothing changed, when the backend is not a Pure Metal pass or the pass does not meet the segment contract.
     */
    public static boolean segmentProbe(final RenderPassBackend backend) {
        return backend instanceof MetalRenderPass pass && pass.segment((device, color, depth) -> MetalNative.shadersSegmentProbe(device, color, depth) != 0);
    }

    /** The size of the pass behind {@code backend} as {@code width << 32 | height}, or 0 when it is not a Pure Metal pass. */
    public static long passSize(final RenderPassBackend backend) {
        return backend instanceof MetalRenderPass pass ? ((long)pass.passWidth() << 32) | (pass.passHeight() & 0xFFFFFFFFL) : 0L;
    }

    /** Builds the resolve pipeline for the 8-bit main target ahead of the first HDR frame. False: the HDR world target must stay off. */
    public static boolean resolveReady() {
        MetalDevice device = MetalDevice.current;
        return device != null && MetalNative.shadersResolvePrepare(device.handle()) == 1;
    }

    /**
     * P2b: resolves the RGBA16F {@code source} into the 8-bit {@code destination} (same size) as one render pass and hands the frame data
     * to the native side. Must run outside a render pass. {@code dither} is the dither amplitude in color units (1/255 in the game).
     * False: nothing was encoded.
     */
    public static boolean resolve(
        final GpuTextureView source, final GpuTextureView destination, final float[] frame, final int frameIndex, final float dither
    ) {
        MetalDevice device = MetalDevice.current;
        if (device == null || !(source instanceof MetalTextureView src) || !(destination instanceof MetalTextureView dst) || frame.length < FRAME_FLOATS) {
            return false;
        }
        dst.metalTexture().beforeWrite(true);
        try (MemoryStack stack = MemoryStack.stackPush()) {
            FloatBuffer data = stack.mallocFloat(FRAME_FLOATS);
            data.put(frame, 0, FRAME_FLOATS).flip();
            return MetalNative.shadersResolve(device.handle(), src.handle(), dst.handle(), MemoryUtil.memAddress(data), frameIndex, dither) == 1;
        }
    }
}
