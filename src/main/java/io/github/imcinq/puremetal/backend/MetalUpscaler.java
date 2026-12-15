package io.github.imcinq.puremetal.backend;

import com.mojang.renderpearl.api.textures.GpuTextureView;
import java.nio.ByteBuffer;
import org.jspecify.annotations.Nullable;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/** Render-scale upscaling on the running Metal device, recorded in order with the frame's other commands. */
public final class MetalUpscaler {
    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    private static MetalDevice temporalDevice;
    private static boolean temporalSupported;
    private static boolean temporalNativeAaSupported;
    private static boolean temporalFailureLogged;

    private MetalUpscaler() {
    }

    /** True while Minecraft renders through Pure Metal (render scale does nothing on other backends). */
    public static boolean active() {
        return MetalDevice.current != null;
    }

    /** Called on the render thread when render scale becomes inactive. */
    public static void releaseResources() {
        MetalDevice device = MetalDevice.current;
        if (device != null) MetalNative.upscaleReset(device.handle());
    }

    /** HDR Highlights: zeroes the alpha channel of {@code colorView} at the world/HUD boundary before GuiRenderer draws. */
    public static void clearHdrWorldAlpha(final GpuTextureView colorView) {
        clearHdrWorldAlpha(colorView, false, null);
    }

    /** {@code graded}: the Shaders P2b resolve graded the world this frame, so the weight is taken from the pre-tonemap value. */
    public static void clearHdrWorldAlpha(final GpuTextureView colorView, final boolean graded, final @Nullable GpuTextureView scene) {
        MetalDevice device = MetalDevice.current;
        if (device != null && colorView instanceof MetalTextureView view) {
            if (graded && scene instanceof MetalTextureView source && !source.isClosed() && !source.metalTexture().isClosed()) {
                MetalNative.clearAlphaScene(device.handle(), view.handle(), source.handle());
            } else if (graded) {
                MetalNative.clearAlphaGraded(device.handle(), view.handle(), 1);
            } else {
                MetalNative.clearAlpha(device.handle(), view.handle());
            }
        }
    }

    /** Called on the render thread when the player returns to menus: parked buffers the GPU has finished are released. */
    public static void trimPoolIfActive() {
        MetalDevice device = MetalDevice.current;
        if (device != null) device.trimBufferPool();
    }

    /**
     * Diagnostics counter since the last call (see TemporalUpscaler): 0 scaler creations, 1 resets, 2 encoders added by the
     * temporal path, 3 command buffer splits, 4 span GPU ns, 5 spans timed, 6 frames the scaler wrote the target directly,
     * 7 chain ns (first stage start to last stage end), 8-13 GPU ns per stage (world flush, motion, hand pass, hand patch,
     * scaler, copy).
     */
    public static long takeTemporalStat(final int which) {
        MetalDevice device = MetalDevice.current;
        return device == null ? 0L : MetalNative.takeStat(device.handle(), 12 + which);
    }

    /** What the temporal scaler was last created with (sizes, formats), once per creation; null when nothing new. */
    public static String takeTemporalInfo() {
        MetalDevice device = MetalDevice.current;
        if (device == null) {
            return null;
        }
        try (MemoryStack stack = MemoryStack.stackPush()) {
            ByteBuffer out = stack.calloc(768);
            return MetalNative.temporalInfo(device.handle(), MemoryUtil.memAddress(out), out.capacity()) == 1
                ? MemoryUtil.memUTF8(MemoryUtil.memAddress(out)) : null;
        }
    }

    /** The device can run MetalFX temporal upscaling (it may still turn itself off if the scaler cannot be built). */
    public static boolean temporalSupported() {
        MetalDevice device = MetalDevice.current;
        if (device == null) {
            return false;
        }
        refreshTemporalSupport(device);
        return temporalSupported;
    }

    /** True when the device supports 1:1 MetalFX Temporal anti-aliasing (input size == output size). */
    public static boolean temporalNativeAaSupported() {
        MetalDevice device = MetalDevice.current;
        if (device == null) {
            return false;
        }
        refreshTemporalSupport(device);
        return temporalNativeAaSupported;
    }

    /** Re-reads 1:1 support from native after a 1:1 attempt failed (MetalFX may refuse it only when the scaler is built). */
    public static void recheckTemporalNativeAa() {
        MetalDevice device = MetalDevice.current;
        if (device != null && temporalDevice == device) {
            temporalNativeAaSupported = MetalNative.temporalNativeAaSupported(device.handle());
        }
    }

    private static void refreshTemporalSupport(final MetalDevice device) {
        if (temporalDevice != device) {
            temporalDevice = device;
            temporalSupported = MetalNative.temporalSupported(device.handle());
            temporalNativeAaSupported = MetalNative.temporalNativeAaSupported(device.handle());
        }
    }

    /** Marks opaque pixels in {@code colorView} by clearing alpha to 0 in-pass for MetalFX reactive mask capture. */
    public static boolean temporalMarkOpaque(final GpuTextureView colorView) {
        MetalDevice device = MetalDevice.current;
        return device != null && colorView instanceof MetalTextureView view
            && MetalNative.temporalMarkOpaque(device.handle(), view.handle()) == 1;
    }

    /** Pre-builds the temporal pipelines and dynamic Auto scaler at 100% before the first downshift frame. */
    public static boolean temporalPrewarm(
        final GpuTextureView source, final GpuTextureView destination, final float outScale, final boolean reactive
    ) {
        MetalDevice device = MetalDevice.current;
        if (device == null) {
            return false;
        }
        int result = MetalNative.temporalPrewarm(
            device.handle(), ((MetalTextureView)source).handle(), ((MetalTextureView)destination).handle(), outScale, reactive ? 1 : 0
        );
        return temporalResult(result, "prewarm the temporal scaler");
    }

    /**
     * Before the hand is drawn: derives motion vectors, depth copy and optional reactive mask from {@code depth} and
     * {@code source} for the temporal scaler. {@code params}: inverse unjittered view-projection (16), previous frame's
     * view-projection (16), camera delta xyz + reactive strength w (4), output scale (1), diagnostics flag (1).
     * {@code flags}: bit 0 = dynamic scaler, bit 1 = allow reactive mask, bit 2 = opaque alpha cleared in-pass.
     * Returns false when temporal upscaling is unavailable.
     */
    public static boolean temporalPrepare(
        final GpuTextureView depth, final GpuTextureView source, final GpuTextureView destination, final float[] params, final int flags
    ) {
        return temporalPrepare(depth, source, null, destination, params, flags);
    }

    /**
     * As {@link #temporalPrepare(GpuTextureView, GpuTextureView, GpuTextureView, float[], int)}, with {@code spec}: the texture the
     * scaler is built against when it differs from {@code source} (the Shaders HDR world is drawn into a 16F {@code source} but
     * resolved into an 8-bit texture of the same size before the scaler runs; the scaler must match that one). Null means {@code source}.
     */
    public static boolean temporalPrepare(
        final GpuTextureView depth, final GpuTextureView source, final @org.jspecify.annotations.Nullable GpuTextureView spec,
        final GpuTextureView destination, final float[] params, final int flags
    ) {
        MetalDevice device = MetalDevice.current;
        if (device == null) {
            return false;
        }
        try (MemoryStack stack = MemoryStack.stackPush()) {
            java.nio.FloatBuffer buffer = stack.mallocFloat(params.length);
            buffer.put(params).flip();
            int result = spec == null
                ? MetalNative.temporalPrepare(
                    device.handle(), ((MetalTextureView)depth).handle(), ((MetalTextureView)source).handle(),
                    ((MetalTextureView)destination).handle(), MemoryUtil.memAddress(buffer), flags)
                : MetalNative.temporalPrepareSpec(
                    device.handle(), ((MetalTextureView)depth).handle(), ((MetalTextureView)source).handle(),
                    ((MetalTextureView)spec).handle(), ((MetalTextureView)destination).handle(), MemoryUtil.memAddress(buffer), flags);
            return temporalResult(result, "prepare the temporal upscale");
        }
    }

    /**
     * At the end of the world: scales {@code source} into {@code destination} with MetalFX temporal upscaling.
     * {@code handDepth} is the world depth after the hand was drawn (or null). Returns false if nothing was drawn
     * and the caller must upscale another way.
     */
    public static boolean temporalUpscale(
        final GpuTextureView source, final GpuTextureView handDepth, final GpuTextureView destination, final float jitterX, final float jitterY, final boolean reset
    ) {
        MetalDevice device = MetalDevice.current;
        if (device == null) {
            return false;
        }
        ((MetalTextureView)destination).metalTexture().beforeWrite(true);
        int result = MetalNative.temporalUpscale(
            device.handle(), ((MetalTextureView)source).handle(), handDepth == null ? 0L : ((MetalTextureView)handDepth).handle(),
            ((MetalTextureView)destination).handle(), jitterX, jitterY, reset ? 1 : 0
        );
        return temporalResult(result, "temporally upscale the world");
    }

    /**
     * Temporal results never throw: -1 means this frame falls back to bilinear (logged once); 0 means nothing was done, and
     * the device may have just marked temporal unsupported, so the cached answer is asked for again.
     */
    private static boolean temporalResult(final int result, final String action) {
        if (result < 0) {
            if (!temporalFailureLogged) {
                temporalFailureLogged = true;
                LOGGER.warn("Pure Metal could not {} (see the native log); using Bilinear for the frames it fails", action);
            }
            return false;
        }
        if (result == 0) {
            temporalDevice = null;
        }
        return result == 1;
    }

    /**
     * Fills {@code destination} with {@code source} scaled up, using MetalFX spatial upscaling when {@code metalFx} is set
     * and supported (bilinear otherwise); {@code sharpness} 0 disables sharpening, up to 1. Must be called outside a
     * render pass. Returns whether MetalFX was used.
     */
    public static boolean upscale(
        final GpuTextureView source, final GpuTextureView destination, final boolean metalFx, final float sharpness, final boolean keepTemporal
    ) {
        MetalDevice device = MetalDevice.current;
        if (device == null) {
            return false;
        }
        ((MetalTextureView)destination).metalTexture().beforeWrite(true);
        int result = MetalNative.upscale(
            device.handle(), ((MetalTextureView)source).handle(), ((MetalTextureView)destination).handle(),
            metalFx ? 1 : 0, sharpness, keepTemporal ? 1 : 0
        );
        if (result < 0) {
            try (MemoryStack stack = MemoryStack.stackPush()) {
                ByteBuffer out = stack.calloc(512);
                MetalNative.deviceLastError(device.handle(), MemoryUtil.memAddress(out), out.capacity());
                throw new IllegalStateException("Pure Metal could not upscale the world: " + MemoryUtil.memUTF8(MemoryUtil.memAddress(out)));
            }
        }
        return result == 1;
    }
}
