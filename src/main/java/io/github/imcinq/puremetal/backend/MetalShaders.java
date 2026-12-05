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
     * Splits the pass behind {@code backend} (store, the P1 light pass, reload, state replay). Returns false when the native pass skipped (the pass is
     * reopened and replayed anyway), or, with nothing changed, when the backend is not a Pure Metal pass or the pass does not meet the segment contract.
     * {@code flags}: bit 0 = show the decoded light as color (debug view).
     */
    public static boolean segmentLight(final RenderPassBackend backend, final int flags) {
        return segmentLight(backend, flags, false);
    }

    /** As above; {@code voxelDebug}: after the light pass the voxel debug view runs in the same gap (it only paints the world color, so a failure of it changes nothing else). */
    public static boolean segmentLight(final RenderPassBackend backend, final int flags, final boolean voxelDebug) {
        return segmentLight(backend, flags, voxelDebug, false);
    }

    /** As above; {@code sun}: after the light pass the sun pass (shadows and relight) runs in the same gap, its parameter blocks already filled for this frame. */
    public static boolean segmentLight(final RenderPassBackend backend, final int flags, final boolean voxelDebug, final boolean sun) {
        return backend instanceof MetalRenderPass pass && pass.segment((device, color, depth) -> {
            boolean light = MetalNative.shadersLightPass(device, color, depth, flags) != 0;
            if (voxelDebug) {
                MetalVoxels.debugPass(device, color, depth);
            } else if (sun && light) {
                MetalVoxels.sunPass(device, color, depth);
            }
            return light;
        });
    }

    /**
     * The P1 light pass as a standalone step (no render pass open): decodes the packed alpha of {@code color} (it is loaded and stored by the step, only its
     * alpha written, and read through the pass itself) with the geometry mask from {@code depth}. Returns the size as {@code width << 32 | height}, or 0
     * when it was not encoded.
     */
    public static long standaloneLight(final GpuTextureView color, final GpuTextureView depth, final int flags) {
        return standaloneLight(color, depth, flags, false);
    }

    /** As above with the voxel debug view run after the light pass. */
    public static long standaloneLight(final GpuTextureView color, final GpuTextureView depth, final int flags, final boolean voxelDebug) {
        return standaloneLight(color, depth, flags, voxelDebug, false);
    }

    /** As above with the sun pass run after the light pass (parameter blocks filled for this frame). */
    public static long standaloneLight(final GpuTextureView color, final GpuTextureView depth, final int flags, final boolean voxelDebug, final boolean sun) {
        if (!(color instanceof MetalTextureView c) || !(depth instanceof MetalTextureView d) || c.isClosed() || d.isClosed()) {
            return 0L;
        }
        MetalDevice device = MetalDevice.current;
        if (device == null) {
            return 0L;
        }
        // The color is loaded and written: a presented target must be on its current native texture first (same as a pass that loads it).
        c.metalTexture().beforeWrite(false);
        if (MetalNative.shadersLightPass(device.handle(), c.handle(), d.handle(), flags) == 0) {
            return 0L;
        }
        if (voxelDebug) {
            MetalVoxels.debugPass(device.handle(), c.handle(), d.handle());
        } else if (sun) {
            MetalVoxels.sunPass(device.handle(), c.handle(), d.handle());
        }
        return ((long)d.getWidth(0) << 32) | (d.getHeight(0) & 0xFFFFFFFFL);
    }

    /** Stages the phase 6 sky parameter block for the next light pass with the sky flag (it is copied). False: refused (nothing staged). */
    public static boolean skyParams(final java.nio.ByteBuffer block, final int bytes) {
        MetalDevice device = MetalDevice.current;
        return device != null && block.isDirect() && MetalNative.shadersSkyParams(device.handle(), MemoryUtil.memAddress(block), bytes) == 1;
    }

    /** Releases the half resolution sun targets (reallocated on demand). */
    public static void releaseSun() {
        MetalDevice device = MetalDevice.current;
        if (device != null) {
            MetalNative.shadersSunRelease(device.handle());
        }
    }

    /** Releases the private light texture (it is reallocated on demand). */
    public static void releaseLight() {
        MetalDevice device = MetalDevice.current;
        if (device != null) {
            MetalNative.shadersLightRelease(device.handle());
        }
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
     * to the native side. Must run outside a render pass. {@code keepDepth}: something still reads the world depth afterwards. {@code dither} is the dither amplitude in color units (1/255 in the game).
     * False: nothing was encoded.
     */
    public static boolean resolve(
        final GpuTextureView source, final GpuTextureView destination, final float[] frame, final int frameIndex, final float dither,
        final boolean keepDepth
    ) {
        return resolve(source, destination, frame, frameIndex, dither, keepDepth, null);
    }

    /** As above with the phase 6 grading ({@code grade}: 12 floats, see SkyModel.grading; null: no grading, the plain resolve). */
    public static boolean resolve(
        final GpuTextureView source, final GpuTextureView destination, final float[] frame, final int frameIndex, final float dither,
        final boolean keepDepth, final float @org.jspecify.annotations.Nullable [] grade
    ) {
        MetalDevice device = MetalDevice.current;
        if (device == null || !(source instanceof MetalTextureView src) || !(destination instanceof MetalTextureView dst) || frame.length < FRAME_FLOATS) {
            return false;
        }
        dst.metalTexture().beforeWrite(true);
        try (MemoryStack stack = MemoryStack.stackPush()) {
            FloatBuffer data = stack.mallocFloat(FRAME_FLOATS);
            data.put(frame, 0, FRAME_FLOATS).flip();
            if (grade == null || grade.length < 12) {
                return MetalNative.shadersResolve(device.handle(), src.handle(), dst.handle(), MemoryUtil.memAddress(data), frameIndex, dither, keepDepth ? 1 : 0) == 1;
            }
            FloatBuffer g = stack.mallocFloat(12);
            g.put(grade, 0, 12).flip();
            return MetalNative.shadersResolveGraded(device.handle(), src.handle(), dst.handle(), MemoryUtil.memAddress(data), frameIndex, dither, keepDepth ? 1 : 0,
                MemoryUtil.memAddress(g)) == 1;
        }
    }
}
