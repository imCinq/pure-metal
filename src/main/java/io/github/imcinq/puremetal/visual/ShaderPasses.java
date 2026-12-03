package io.github.imcinq.puremetal.visual;

import com.mojang.renderpearl.api.commands.RenderPass;
import io.github.imcinq.puremetal.backend.MetalShaders;
import io.github.imcinq.puremetal.mixin.FrontendRenderPassAccessor;
import org.joml.Matrix4f;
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

    private ShaderPasses() {
    }

    /** True when the Shaders plumbing must run. Cheap: a static boolean and a volatile read. */
    public static boolean enabled() {
        return SEGMENT_TEST || Shaders.ao();
    }

    /**
     * After the opaque geometry, on the classic transparency path (the solid and the transparency stages share one render
     * pass there): splits the pass and runs the identity probe in the gap. The OIT path has a real pass boundary instead.
     * TODO phase 1: run AO here on the classic path and at the end of the solid pass on the OIT path (nothing runs on OIT yet).
     */
    public static void afterOpaqueClassic(final RenderPass pass) {
        if (!enabled()) {
            return;
        }
        boolean done = pass instanceof FrontendRenderPassAccessor accessor && MetalShaders.segmentProbe(accessor.puremetal$backend());
        if (!done && !warnedNoSegment) {
            warnedNoSegment = true;
            LOGGER.warn("Pure Metal: the shaders pass segment was not available for this frame's world pass; the effects that need it stay off (logged once)");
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
}
