package io.github.imcinq.puremetal.visual;

import java.nio.ByteBuffer;

/** Reflective Materials: this frame's inputs and the parameter block of the pass (PMReflParams in puremetal.m). No Minecraft dependencies. */
public final class ReflectionModel {
    /** vp (16), then size, sunDir, sunCol, cfg, fog and fogCol (4 floats each). */
    public static final int PARAM_BYTES = 160;
    /** Blocks beyond this distance do not reflect (the shader fades them out before it; the voxel window reaches at least 112). */
    public static final double RANGE = 110.0;
    /** Length of a reflected ray in blocks. */
    private static final float RAY = 96.0F;
    /** Brightness of the sun's (or moon's) mirror image relative to its light color. */
    static final float GLINT = 2.5F;
    /** Radius of a 16 block section. */
    private static final double SECTION_RADIUS = 13.9;
    /** -Dpuremetal.shadersDebug=materials: the reflective blocks by level (green polished, yellow satin, red gem); =reflections: the reflection alone. */
    private static final int DEBUG = switch (String.valueOf(System.getProperty("puremetal.shadersDebug"))) {
        case "materials" -> 1;
        case "reflections" -> 2;
        default -> 0;
    };

    final float[] viewProjection = new float[16];
    final float[] lightDir = new float[3];
    final float[] lightColor = new float[3];
    float glint;
    final float[] fog = new float[4];
    final float[] fogColor = new float[4];

    void fill(final ByteBuffer out, final int width, final int height, final float projectionY, final boolean sky) {
        for (int i = 0; i < 16; i++) {
            out.putFloat(i * 4, viewProjection[i]);
        }
        vec4(out, 64, width, height, 1.0F / width, 1.0F / height);
        vec4(out, 80, lightDir[0], lightDir[1], lightDir[2], glint);
        vec4(out, 96, lightColor[0], lightColor[1], lightColor[2], 0.0F);
        vec4(out, 112, sky ? 1.0F : 0.0F, DEBUG, RAY, 2.0F / (height * Math.max(Math.abs(projectionY), 1.0e-6F)));
        vec4(out, 128, fog[0], fog[1], fog[2], fog[3]);
        vec4(out, 144, fogColor[0], fogColor[1], fogColor[2], fogColor[3]);
    }

    private static void vec4(final ByteBuffer out, final int at, final float x, final float y, final float z, final float w) {
        out.putFloat(at, x);
        out.putFloat(at + 4, y);
        out.putFloat(at + 8, z);
        out.putFloat(at + 12, w);
    }

    /** Conservative: a section centered at the camera relative point is within {@link #RANGE} and touches the frustum of {@code vp} (column-major). */
    public static boolean sectionVisible(final float[] vp, final double x, final double y, final double z) {
        double reach = RANGE + SECTION_RADIUS;
        if (x * x + y * y + z * z > reach * reach) {
            return false;
        }
        // Left, right, bottom, top (row 3 plus or minus row 0 or 1) and the camera plane (row 3).
        for (int i = 0; i < 5; i++) {
            int row = i >> 1;
            double sign = i == 4 ? 0.0 : (i & 1) == 0 ? 1.0 : -1.0;
            double a = vp[3] + sign * vp[row], b = vp[7] + sign * vp[4 + row], c = vp[11] + sign * vp[8 + row], d = vp[15] + sign * vp[12 + row];
            if (a * x + b * y + c * z + d < -SECTION_RADIUS * Math.sqrt(a * a + b * b + c * c)) {
                return false;
            }
        }
        return true;
    }
}
