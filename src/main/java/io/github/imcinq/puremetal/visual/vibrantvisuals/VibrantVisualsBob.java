package io.github.imcinq.puremetal.visual.vibrantvisuals;

import org.joml.Matrix4f;

/**
 * Minecraft 26.3 folds the view bobbing into the level projection (projection * bob, the bob a rigid transform); Iris moves it into
 * gbufferModelView, and Vibrant Visuals relies on that: parts of it read gbufferProjection as a plain perspective. This splits the level projection
 * back into the plain perspective and the bob. Pure (JOML only), so tools/TestVibrantVisualsBob.java runs it offline.
 */
public final class VibrantVisualsBob {
    private VibrantVisualsBob() {
    }

    /**
     * {@code level} (column-major) = P * B with P a perspective whose last row is (0, 0, -1, 0) and whose first two rows may carry an
     * off-centre term in their third column (the temporal jitter), B rigid. Writes P to {@code projection} and B to {@code bob}; false (both
     * untouched) when the matrix is not of that shape (the nausea warp scales it): the caller then keeps the bob in the projection.
     */
    public static boolean split(final float[] level, final float[] projection, final Matrix4f bob) {
        // rows of M: row r = (m[r], m[4 + r], m[8 + r], m[12 + r]); row 3 of P * B is -(row 2 of B)
        float[] r2 = {-level[3], -level[7], -level[11], -level[15]};
        if (Math.abs(len(r2) - 1.0F) > 1.0e-3F) {
            return false;
        }
        float[] r0 = row(level, 0, r2), r1 = row(level, 1, r2);
        float sx = len(r0), sy = len(r1);
        if (!(sx > 0.0F) || !(sy > 0.0F)) {
            return false;
        }
        for (int i = 0; i < 4; i++) {
            r0[i] /= sx;
            r1[i] /= sy;
        }
        if (Math.abs(r0[0] * r1[0] + r0[1] * r1[1] + r0[2] * r1[2]) > 1.0e-3F) {
            return false;
        }
        Matrix4f b = new Matrix4f(r0[0], r1[0], r2[0], 0.0F, r0[1], r1[1], r2[1], 0.0F, r0[2], r1[2], r2[2], 0.0F, r0[3], r1[3], r2[3], 1.0F);
        Matrix4f p = new Matrix4f().set(level).mul(new Matrix4f(b).invertAffine());
        if (!p.isFinite()) {
            return false;
        }
        p.get(projection);
        bob.set(b);
        return true;
    }

    /** Row r of the matrix without its part along the unit row {@code r2} (the off-centre term of P). */
    private static float[] row(final float[] m, final int r, final float[] r2) {
        float[] v = {m[r], m[4 + r], m[8 + r], m[12 + r]};
        float k = v[0] * r2[0] + v[1] * r2[1] + v[2] * r2[2];
        for (int i = 0; i < 4; i++) {
            v[i] -= k * r2[i];
        }
        return v;
    }

    private static float len(final float[] v) {
        return (float)Math.sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    }
}
