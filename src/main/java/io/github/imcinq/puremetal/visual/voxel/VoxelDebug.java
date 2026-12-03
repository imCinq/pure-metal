package io.github.imcinq.puremetal.visual.voxel;

import java.nio.ByteBuffer;
import io.github.imcinq.puremetal.visual.EffectiveCamera;

/**
 * Builds the parameter block of the voxel debug view (PMVoxDebugParams in puremetal.m; the layout is shared and checked by a native static assert
 * and a Java test). Pure: plain arrays in, bytes out.
 *
 * <p>Camera convention. {@code viewProjection} is {@link EffectiveCamera#viewProjection}: the matrix the level uploads (bobbing, hurt tilt, nausea and
 * jitter included) times the view rotation. Its framebuffer mapping is row/height = (clip.y / clip.w + 1) / 2 from the top: the Metal backend flips the
 * vertex y of every translated shader, which cancels Metal's own flip, so the pixel to NDC mapping needs no flip of its own.
 */
public final class VoxelDebug {
    public static final int PARAM_BYTES = 64 + 48 + 16 + 16 + 16 + 16 + 32 + VoxelShapes.COUNT * VoxelShapes.MAX_BOXES * 6;
    public static final int MODE_VOXELS = 1;
    public static final int MODE_DIFF = 2;
    public static final int MAX_DISTANCE = 256;

    private VoxelDebug() {
    }

    /**
     * Fills {@code out} (at least {@link #PARAM_BYTES} bytes, absolute index 0) and returns true; false (nothing written) when the effective
     * view-projection ({@link EffectiveCamera#viewProjection}) is not invertible or not finite. {@code window}: [0] window min block x, [1] volume min y, [2] window min block z, [3..10] the filled column mask.
     */
    public static boolean fill(
        final ByteBuffer out, final float[] viewProjection, final double camX, final double camY, final double camZ,
        final int width, final int height, final int mode, final int[] window, final byte[] boxes
    ) {
        float[] inv = new float[16];
        if (!EffectiveCamera.inverse(viewProjection, inv)) {
            return false;
        }
        for (int i = 0; i < 16; i++) {
            out.putFloat(i * 4, inv[i]);
        }
        // Bytes 64..111 (the old view rotation columns) are reserved: the rotation is part of the effective view-projection.
        for (int i = 64; i < 112; i += 4) {
            out.putInt(i, 0);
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
