package io.github.imcinq.puremetal.visual.vibrantvisuals;

import com.mojang.renderpearl.api.textures.GpuTexture;
import org.jspecify.annotations.Nullable;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

import java.lang.reflect.Field;
import java.lang.reflect.Method;

/**
 * Distant Horizons under Vibrant Visuals. DH draws its LODs into its own color and depth textures and copies the color over the world
 * (BlazeDhMetaRenderer.copyToMcTexture, see mixin/compat/DistantHorizonsCopyMixin), leaving the game's depth empty there. Vibrant Visuals would take
 * those pixels for sky and draw its sky over them, so its depth copy (vibrantvisuals/shaders/passes/depth.fsh) puts DH's depth in where the game drew nothing.
 * DH's classes are read reflectively: Pure Metal does not compile against DH.
 */
public final class VibrantVisualsDh {
    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    private static @Nullable Field depthWrapper, projection, farClip, m22, m23;
    private static @Nullable Method getTexture;
    private static boolean broken;
    private static @Nullable GpuTexture depth;
    private static float depthM22, depthM23, farPlane;
    private static int frame = -1;

    private VibrantVisualsDh() {
    }

    /** DistantHorizonsCopyMixin: DH is about to copy this frame's LODs over the world. */
    public static void capture(final Object renderer, final Object param) {
        if (broken) {
            return;
        }
        try {
            if (getTexture == null) {
                depthWrapper = renderer.getClass().getField("dhDepthTextureWrapper");
                projection = param.getClass().getField("dhProjectionMatrix");
                farClip = param.getClass().getField("farClipPlane");
                Object matrix = projection.get(param);
                m22 = matrix.getClass().getField("m22");
                m23 = matrix.getClass().getField("m23");
                getTexture = depthWrapper.getType().getMethod("getTexture");
            }
            Object wrapper = depthWrapper.get(renderer);
            Object texture = wrapper == null ? null : getTexture.invoke(wrapper);
            Object matrix = projection.get(param);
            if (!(texture instanceof GpuTexture t) || t.isClosed() || matrix == null) {
                return;
            }
            // DhApiMat4f is row major: m22 and m23 are the depth row (d = (m22 z + m23) / -z, the same shape as the game's)
            depth = t;
            depthM22 = m22.getFloat(matrix);
            depthM23 = m23.getFloat(matrix);
            farPlane = farClip.getFloat(param);
            frame = VibrantVisuals.frameSerial();
        } catch (ReflectiveOperationException | RuntimeException e) {
            broken = true;
            depth = null;
            LOGGER.warn("Pure Metal: Vibrant Visuals cannot read Distant Horizons' depth ({}); LODs stay hidden under Vibrant Visuals' sky", e.toString());
        }
    }

    /** DH's depth texture when DH copied its LODs this frame, else null. */
    static @Nullable GpuTexture depth() {
        GpuTexture t = depth;
        return frame == VibrantVisuals.frameSerial() && t != null && !t.isClosed() ? t : null;
    }

    static float m22() {
        return depthM22;
    }

    static float m23() {
        return depthM23;
    }

    /** DH's far clip plane in blocks: (LOD render distance + 512) * sqrt(2) (DH's RenderUtil). */
    static float farPlane() {
        return farPlane;
    }
}
