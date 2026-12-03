package io.github.imcinq.puremetal.visual;

import org.joml.Matrix4f;
import org.joml.Vector4f;

/**
 * Position reconstruction from the camera the level geometry really goes through. Vanilla's renderLevel builds the matrix it uploads as
 * {@code projection * bobHurt * bobView * nausea/portal distortion} (plus the Temporal jitter, applied by the mod's hook on that very matrix) and the
 * terrain, entities and everything else are drawn with {@code clip = uploaded * viewRotation * (world - cameraPosition)}. Bobbing contains a
 * translation, so a view space direction recovered from the projection alone, or from the projection and the camera rotation, is wrong while walking
 * with View Bobbing on. Every pass that reconstructs world positions must use the product returned by {@link #viewProjection}, the camera position
 * (captured separately, it is not part of any bob) and nothing else. Pure: plain arrays.
 */
public final class EffectiveCamera {
    private EffectiveCamera() {
    }

    /** {@code out = uploadedProjection * viewRotation} (column-major, 16 floats): camera-relative world position to clip space. */
    public static void viewProjection(final float[] uploadedProjection, final float[] viewRotation, final float[] out) {
        new Matrix4f().set(uploadedProjection).mul(new Matrix4f().set(viewRotation)).get(out);
    }

    /** The inverse of {@link #viewProjection}'s result into {@code out}; false (out untouched) when it is singular or not finite. */
    public static boolean inverse(final float[] viewProjection, final float[] out) {
        float[] tmp = new float[16];
        new Matrix4f().set(viewProjection).invert().get(tmp);
        for (float f : tmp) {
            if (!Float.isFinite(f)) {
                return false;
            }
        }
        System.arraycopy(tmp, 0, out, 0, 16);
        return true;
    }

    /**
     * The camera-relative world position of the pixel (ndcX, ndcY) with clip depth ndcZ (the depth buffer value, reverse-Z or not), in double
     * precision: {@code out[0..2]}. Add the camera position for the world position.
     */
    public static void unproject(final float[] inverseViewProjection, final double ndcX, final double ndcY, final double ndcZ, final double[] out) {
        Vector4f v = new Matrix4f().set(inverseViewProjection).transform(new Vector4f((float)ndcX, (float)ndcY, (float)ndcZ, 1.0F));
        out[0] = (double)v.x / v.w;
        out[1] = (double)v.y / v.w;
        out[2] = (double)v.z / v.w;
    }
}
