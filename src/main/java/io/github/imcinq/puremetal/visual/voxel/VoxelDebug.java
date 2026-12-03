package io.github.imcinq.puremetal.visual.voxel;

import java.nio.ByteBuffer;
import org.joml.Matrix4f;

/**
 * Builds the parameter block of the voxel debug view (PMVoxDebugParams in puremetal.m; the layout is shared and checked by a native static assert
 * and a Java test). Pure: plain arrays in, bytes out.
 *
 * <p>Camera convention. {@code projection} is the matrix the level draws with (JOML column-major, jitter included), whose framebuffer mapping is
 * row/height = (clip.y / clip.w + 1) / 2 from the top: the Metal backend flips the vertex y of every translated shader, which cancels Metal's own
 * flip, so the pixel to NDC mapping needs no flip of its own. {@code viewRotation} is vanilla's view rotation (world offset from the camera to view
 * space); a view space direction goes back to the world through its transpose.
 */
public final class VoxelDebug {
    public static final int PARAM_BYTES = 64 + 48 + 16 + 16 + 16 + 16 + 32 + VoxelShapes.COUNT * VoxelShapes.MAX_BOXES * 6;
    public static final int MODE_VOXELS = 1;
    public static final int MODE_DIFF = 2;
    public static final int MAX_DISTANCE = 256;

    private VoxelDebug() {
    }

    /**
     * Fills {@code out} (at least {@link #PARAM_BYTES} bytes, absolute index 0) and returns true; false (nothing written) when the projection is not
     * invertible or not finite. {@code window}: [0] window min block x, [1] volume min y, [2] window min block z, [3..10] the filled column mask.
     */
    public static boolean fill(
        final ByteBuffer out, final float[] projection, final float[] viewRotation, final double camX, final double camY, final double camZ,
        final int width, final int height, final int mode, final int[] window, final byte[] boxes
    ) {
        Matrix4f inverse = new Matrix4f().set(projection).invert();
        float[] inv = new float[16];
        inverse.get(inv);
        for (float f : inv) {
            if (!Float.isFinite(f)) {
                return false;
            }
        }
        for (int i = 0; i < 16; i++) {
            out.putFloat(i * 4, inv[i]);
        }
        // rot column i = row i of the view rotation (m0i, m1i, m2i); viewRotation[c * 4 + r] is element (row r, column c).
        for (int i = 0; i < 3; i++) {
            out.putFloat(64 + i * 16, viewRotation[i]);
            out.putFloat(64 + i * 16 + 4, viewRotation[4 + i]);
            out.putFloat(64 + i * 16 + 8, viewRotation[8 + i]);
            out.putFloat(64 + i * 16 + 12, 0.0F);
        }
        double fx = Math.floor(camX), fy = Math.floor(camY), fz = Math.floor(camZ);
        out.putFloat(112, (float)(camX - fx));
        out.putFloat(116, (float)(camY - fy));
        out.putFloat(120, (float)(camZ - fz));
        out.putFloat(124, 0.0F);
        out.putInt(128, (int)fx);
        out.putInt(132, (int)fy);
        out.putInt(136, (int)fz);
        out.putInt(140, 0);
        out.putInt(144, window[0]);
        out.putInt(148, window[1]);
        out.putInt(152, window[2]);
        out.putInt(156, 0);
        out.putInt(160, width);
        out.putInt(164, height);
        out.putInt(168, mode);
        out.putInt(172, MAX_DISTANCE);
        for (int i = 0; i < 8; i++) {
            out.putInt(176 + i * 4, window[3 + i]);
        }
        for (int i = 0; i < boxes.length; i++) {
            out.put(208 + i, boxes[i]);
        }
        return true;
    }
}
