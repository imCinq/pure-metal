package io.github.imcinq.puremetal.visual;

import java.nio.ByteBuffer;

/**
 * The per-frame inputs of the sun pass (phase 4) and the byte layout of its native parameter block (PMSunParams in puremetal.m; the layout is shared and checked by a
 * native static assert and a Java test). Pure: plain fields and arrays, no Minecraft types. The caller ({@link ShaderPasses}) fills the fields from the frame.
 *
 * <p>Everything position related is camera relative in world axes (east +X, up +Y, south +Z): the effective camera rule of {@link EffectiveCamera} applies, the pass
 * reconstructs positions with the inverse of {@link #viewProjection} only.
 */
public final class SunPass {
    /** Bytes of the native parameter block. */
    public static final int PARAM_BYTES = 64 + 64 + 16 * 9 + 16 + 16 + 16;

    /** Switches in {@link #flags}. */
    public static final int FLAG_TRACE = 1;
    public static final int FLAG_CONTACT = 2;
    public static final int FLAG_RELIGHT = 4;

    /** Debug views: 0 none, 1 shadow visibility, 2 normals, 3 relight factor. */
    public static final int DEBUG_NONE = 0;
    public static final int DEBUG_SHADOW = 1;
    public static final int DEBUG_NORMALS = 2;
    public static final int DEBUG_RELIGHT = 3;

    /** Effective angular diameter of the sun used for penumbra widths, as a tangent (about 1.2 degrees; the real sun is 0.53, packs inflate it to read as soft). */
    public static final float PENUMBRA_TAN = 0.021F;
    /** How much the contact shadows darken (1 = fully). */
    public static final float CONTACT_STRENGTH = 0.85F;

    public final float[] viewProjection = new float[16];
    public final float[] inverseViewProjection = new float[16];
    /** Direction to the light (unit, elevation clamped) and the direct light color (see {@link SunModel}). */
    public final float[] lightDir = new float[3];
    public final float[] lightColor = new float[3];
    public float dayness;
    public float shadowFloor;
    // Vanilla lightmap inputs (LightmapRenderState): the relight evaluates the very same function with the pixel's sky and block light.
    public final float[] ambientColor = new float[3];
    public float skyFactor;
    public final float[] skyLightColor = new float[3];
    public float blockFactor;
    public final float[] blockLightTint = new float[3];
    public float brightness;
    public final float[] nightVisionColor = new float[3];
    public float nightVisionFactor;
    public float darknessScale;
    public float bossDarkening;
    /** Pixels per world unit at distance 1 at the full render size (half the height times the projection's focal scale). */
    public float pixelsPerUnit;
    /** Vanilla fog: environmental start and end, render distance start and end (blocks), and the fog color alpha. */
    public final float[] fog = new float[4];
    /** Vanilla fog color (rgb): the relight corrects the surface part of the world color only and keeps the fog part. */
    public final float[] fogColor = new float[3];
    public float fogAlpha = 1.0F;
    public int flags = FLAG_TRACE | FLAG_CONTACT | FLAG_RELIGHT;
    public int debugMode;
    /** Heightmap window minimum block x and z (the volume window's minimum minus 128), and whether the heightmap holds anything yet. */
    public int heightMinX;
    public int heightMinZ;
    public boolean heightValid = true;
    public int width;
    public int height;

    /**
     * Fills {@code out} (at least {@link #PARAM_BYTES} bytes, absolute index 0, little endian) and returns true; false (nothing written) when a value is not finite or
     * the size is not positive. {@code lightDir} must be a unit vector.
     */
    public boolean fill(final ByteBuffer out) {
        if (this.width <= 0 || this.height <= 0 || !finite(this.viewProjection) || !finite(this.inverseViewProjection) || !finite(this.lightDir)
            || !finite(this.lightColor)) {
            return false;
        }
        int o = 0;
        for (int i = 0; i < 16; i++) {
            out.putFloat(o + i * 4, this.viewProjection[i]);
        }
        o += 64;
        for (int i = 0; i < 16; i++) {
            out.putFloat(o + i * 4, this.inverseViewProjection[i]);
        }
        o += 64;
        o = vec4(out, o, this.lightDir[0], this.lightDir[1], this.lightDir[2], this.dayness);
        o = vec4(out, o, this.lightColor[0], this.lightColor[1], this.lightColor[2], this.shadowFloor);
        o = vec4(out, o, this.ambientColor[0], this.ambientColor[1], this.ambientColor[2], this.skyFactor);
        o = vec4(out, o, this.skyLightColor[0], this.skyLightColor[1], this.skyLightColor[2], this.blockFactor);
        o = vec4(out, o, this.blockLightTint[0], this.blockLightTint[1], this.blockLightTint[2], this.brightness);
        o = vec4(out, o, this.nightVisionColor[0], this.nightVisionColor[1], this.nightVisionColor[2], this.nightVisionFactor);
        o = vec4(out, o, this.darknessScale, this.bossDarkening, PENUMBRA_TAN, this.pixelsPerUnit);
        o = vec4(out, o, this.fog[0], this.fog[1], this.fog[2], this.fog[3]);
        o = vec4(out, o, this.flags, this.fogAlpha, CONTACT_STRENGTH, this.debugMode);
        out.putInt(o, this.heightMinX);
        out.putInt(o + 4, this.heightValid ? 1 : 0);
        out.putInt(o + 8, this.heightMinZ);
        out.putInt(o + 12, 0);
        o += 16;
        out.putInt(o, this.width);
        out.putInt(o + 4, this.height);
        out.putInt(o + 8, (this.width + 1) / 2);
        out.putInt(o + 12, (this.height + 1) / 2);
        o += 16;
        vec4(out, o, this.fogColor[0], this.fogColor[1], this.fogColor[2], 0.0F);
        return true;
    }

    private static int vec4(final ByteBuffer out, final int offset, final float x, final float y, final float z, final float w) {
        out.putFloat(offset, sane(x));
        out.putFloat(offset + 4, sane(y));
        out.putFloat(offset + 8, sane(z));
        out.putFloat(offset + 12, sane(w));
        return offset + 16;
    }

    /** Non-finite values never reach the GPU. */
    private static float sane(final float v) {
        return Float.isFinite(v) ? v : 0.0F;
    }

    private static boolean finite(final float[] values) {
        for (float v : values) {
            if (!Float.isFinite(v)) {
                return false;
            }
        }
        return true;
    }
}
