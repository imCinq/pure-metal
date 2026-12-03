package io.github.imcinq.puremetal.visual;

import com.mojang.renderpearl.api.commands.RenderPass;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import io.github.imcinq.puremetal.backend.MetalShaders;
import io.github.imcinq.puremetal.mixin.FrontendRenderPassAccessor;
import net.minecraft.world.phys.Vec3;
import org.joml.Matrix4f;
import org.jspecify.annotations.Nullable;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Where the Shaders passes plug into the frame (phase 0: the pass segment with an identity compute, and the level projection
 * capture; no effect is drawn yet). With the switch off nothing here runs beyond {@link #enabled()}.
 */
public final class ShaderPasses {
    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    /**
     * -Dpuremetal.shadersSegmentTest=true turns the phase 0 plumbing on without the Shaders setting (tests, A/B). The setting itself
     * ({@link Shaders#ao()}) is the real switch.
     */
    private static final boolean SEGMENT_TEST = Boolean.getBoolean("puremetal.shadersSegmentTest");

    // The effective level projection of the current frame: exactly the matrix handed to the level's projection buffer, jitter
    // included, column-major (JOML order). No consumer yet (AO reconstructs depth with it in phase 1).
    private static final float[] LEVEL_PROJECTION = new float[16];
    private static long levelProjectionFrame;
    private static boolean warnedNoSegment;
    private static boolean loggedSegment;
    private static boolean warnedNoSegmentOit;
    private static boolean loggedSegmentOit;

    /** Triangular dither amplitude of the P2b resolve: one step of the 8-bit target. */
    private static final float DITHER = 1.0F / 255.0F;
    // Per-frame data for the native side (layout: see MetalShaders.FRAME_FLOATS and PMShFrame in puremetal.m): [0] seconds on a real
    // time clock wrapped to [0, 4096), [1] unused, [2..3] render size, [4..6] camera position fraction, [7] unused, [8..23] the captured
    // level projection, [24..39] its inverse (column-major). The frame index goes as its own integer.
    private static final float[] FRAME = new float[MetalShaders.FRAME_FLOATS];
    private static final Matrix4f FRAME_MATRIX = new Matrix4f();
    private static final long START_NANOS = System.nanoTime();
    private static int frameIndex;

    private ShaderPasses() {
    }

    /** True when the Shaders plumbing must run. Cheap: a static boolean and a volatile read. */
    public static boolean enabled() {
        return SEGMENT_TEST || Shaders.ao();
    }

    /**
     * After the opaque geometry, on the classic transparency path (the solid and the transparency stages share one render
     * pass there): splits the pass and runs the identity probe in the gap. The OIT path has a real pass boundary instead (afterOpaqueOit).
     * TODO later phases: run AO here on the classic path and at the OIT boundary.
     */
    public static void afterOpaqueClassic(final RenderPass pass) {
        if (!enabled()) {
            return;
        }
        boolean done = pass instanceof FrontendRenderPassAccessor accessor && MetalShaders.segmentProbe(accessor.puremetal$backend());
        if (done && !loggedSegment) {
            loggedSegment = true;
            long size = MetalShaders.passSize(((FrontendRenderPassAccessor)pass).puremetal$backend());
            LOGGER.info("Pure Metal: shaders segment active ({}x{})", size >>> 32, size & 0xFFFFFFFFL);
        }
        if (!done && !warnedNoSegment) {
            warnedNoSegment = true;
            LOGGER.warn("Pure Metal: the shaders pass segment was not available for this frame's world pass; the effects that need it stay off (logged once)");
        }
    }

    /**
     * OIT path: the opaque world pass has just closed (all opaque draws are in the main target and its depth) and no translucent draw has
     * happened, so the probe runs as a standalone compute step against the main target's depth, no pass segment needed.
     */
    public static void afterOpaqueOit(final GpuTextureView color, final GpuTextureView depth) {
        if (!enabled()) {
            return;
        }
        long size = MetalShaders.standaloneProbe(color, depth);
        if (size != 0 && !loggedSegmentOit) {
            loggedSegmentOit = true;
            LOGGER.info("Pure Metal: shaders segment active ({}x{}) (OIT)", size >>> 32, size & 0xFFFFFFFFL);
        }
        if (size == 0 && !warnedNoSegmentOit) {
            warnedNoSegmentOit = true;
            LOGGER.warn("Pure Metal: the shaders probe was not available on the OIT path; the effects that need it stay off (logged once)");
        }
    }

    /** Records the matrix the level projection buffer is about to upload (jitter included). Read-only: the matrix is not changed. */
    public static void captureLevelProjection(final Matrix4f uploaded) {
        if (!enabled()) {
            return;
        }
        uploaded.get(LEVEL_PROJECTION);
        levelProjectionFrame++;
    }

    /** The captured projection (column-major, 16 floats) for later phases; the array is reused, so copy what must outlive the frame. */
    public static float[] levelProjection() {
        return LEVEL_PROJECTION;
    }

    /** Incremented each time the projection is captured; 0 means never. */
    public static long levelProjectionFrame() {
        return levelProjectionFrame;
    }

    /**
     * P2b: resolves the RGBA16F world {@code source} into the 8-bit {@code destination} (one pass: clamp to [0, 1], triangular dither
     * of one 8-bit step, alpha carried through; the place bloom, the filmic curve, white balance and grading take over later) and
     * hands the frame data to the native side. Called by {@link WorldHdr} after the hand, outside any render pass. False: nothing was encoded.
     */
    static boolean resolveWorld(final GpuTextureView source, final GpuTextureView destination, final int width, final int height, final @Nullable Vec3 camera, final boolean keepDepth) {
        fillFrame(width, height, camera);
        return MetalShaders.resolve(source, destination, FRAME, ++frameIndex, DITHER, keepDepth);
    }

    private static void fillFrame(final int width, final int height, final @Nullable Vec3 camera) {
        float[] f = FRAME;
        f[0] = (float)(((System.nanoTime() - START_NANOS) * 1.0e-9) % 4096.0);
        f[1] = 0.0F;
        f[2] = width;
        f[3] = height;
        f[4] = camera == null ? 0.0F : (float)(camera.x - Math.floor(camera.x));
        f[5] = camera == null ? 0.0F : (float)(camera.y - Math.floor(camera.y));
        f[6] = camera == null ? 0.0F : (float)(camera.z - Math.floor(camera.z));
        f[7] = 0.0F;
        boolean haveProjection = levelProjectionFrame > 0;
        if (haveProjection) {
            System.arraycopy(LEVEL_PROJECTION, 0, f, 8, 16);
            FRAME_MATRIX.set(LEVEL_PROJECTION).invert().get(f, 24);
            for (int i = 8; i < 40; i++) {
                if (!Float.isFinite(f[i])) {
                    haveProjection = false;
                    break;
                }
            }
        }
        if (!haveProjection) {
            // No projection captured yet (or a singular one): identity, so the data is always finite.
            FRAME_MATRIX.identity().get(f, 8);
            FRAME_MATRIX.get(f, 24);
        }
    }
}
