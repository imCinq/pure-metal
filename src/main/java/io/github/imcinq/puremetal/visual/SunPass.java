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
    /** Bytes of the native parameter block: two matrices, eleven vec4, the light dominance table and the leaf masks. */
    public static final int PARAM_BYTES = 64 + 64 + 16 * 12 + 1024 + 1024;

    /** Switches in {@link #flags}. */
    public static final int FLAG_TRACE = 1;
    public static final int FLAG_CONTACT = 2;
    public static final int FLAG_RELIGHT = 4;
    /** Debug only ({@link ShadersIsolate}): leaf pixels take their face from the depth normal again (no exact leaf face, no world locked leaf trace origin). */
    public static final int FLAG_NO_LEAF_FACE = 8;

    /** Nearby leaf geometry can be displaced from its voxel face planes. */
    public static final int FLAG_WAVING = 16;

    /** Debug views: 0 none, 1 shadow visibility, 2 normals, 3 relight factor, 4 ambient occlusion (white = unoccluded). */
    public static final int DEBUG_NONE = 0;
    public static final int DEBUG_SHADOW = 1;
    public static final int DEBUG_NORMALS = 2;
    public static final int DEBUG_RELIGHT = 3;
    public static final int DEBUG_AO = 4;

    /** Ambient occlusion modes ({@link #aoMode}, sent in res.w): off, Medium (quarter resolution grid), High (half resolution grid). */
    public static final int AO_OFF = 0;
    public static final int AO_MEDIUM = 1;
    public static final int AO_HIGH = 2;

    /** Effective angular diameter of the sun used for penumbra widths, as a tangent (about 1.9 degrees; the real sun is 0.53, packs inflate it to read as soft). */
    public static final float PENUMBRA_TAN = 0.033F;
    /** How much the contact shadows darken (1 = fully). */
    public static final float CONTACT_STRENGTH = 0.5F;
    /** Visibility floor of a leaf texture alone (the part of the sun a leaf canopy never removes, scatter and gaps in the layers). */
    public static final float LEAF_FLOOR = 0.15F;
    /** Side and down ambient relative to the up ambient (vanilla face shade 0.6..0.8 and 0.5 with a bluer sky above). */
    public static final float SIDE_RATIO = 0.85F;
    public static final float DOWN_RATIO = 0.60F;
    /** The relight lifts the sky ambient under a canopy by (old light luma) to the power of minus this. */
    public static final float CANOPY_LIFT = 0.4F;
    /** Largest penumbra radius in full resolution pixels (about 12 shadow texels at half resolution). */
    public static final float MAX_RADIUS_FULL_PX = 24.0F;

    public final float[] viewProjection = new float[16];
    public final float[] inverseViewProjection = new float[16];
    /** Direction to the light (unit, elevation clamped) and the direct light color (see {@link SunModel}). */
    public final float[] lightDir = new float[3];
    public final float[] lightColor = new float[3];
    public float dayness;
    public float shadowFloor;
    /** Sky ambient facing up (color times level) and the strength of the warm ground bounce, both before the dayness blend. */
    public final float[] ambient = new float[3];
    public float bounce;
    // Vanilla lightmap inputs (LightmapRenderState): only the CPU table below is built from them, the shader never evaluates the lightmap.
    public final float[] ambientColor = new float[3];
    public float skyFactor = 1.0F;
    public final float[] skyLightColor = new float[3];
    public float blockFactor = 1.0F;
    public final float[] blockLightTint = new float[3];
    public float brightness;
    public final float[] nightVisionColor = new float[3];
    public float nightVisionFactor;
    public float darknessScale;
    public float bossDarkening;
    /** Pixels per world unit at distance 1 at the full render size (half the height times the projection's focal scale). */
    public float pixelsPerUnit;
    /** Shadow resolution divisor (2 half, 4 quarter), filter taps (12..32) and filter passes (1 or 2). */
    public int divisor = 4;
    /** MetalFX Temporal: this frame's clip-space jitter of the level (0 without it); solid faces trace from the unjittered pixel centre so shadow edges hold still. */
    public float jitterClipX;
    public float jitterClipY;
    public float rain;
    public float rainSeconds;
    public int taps = 12;
    public int passes = 1;
    /** Vanilla fog: environmental start and end, render distance start and end (blocks), and the fog color alpha. */
    public final float[] fog = new float[4];
    /** Vanilla fog color (rgb): the relight corrects the surface part of the world color only and keeps the fog part. */
    public final float[] fogColor = new float[3];
    public float fogAlpha = 1.0F;
    public int flags = FLAG_TRACE | FLAG_CONTACT | FLAG_RELIGHT;
    /** Phase 5 ambient occlusion: {@link #AO_OFF}, {@link #AO_MEDIUM} or {@link #AO_HIGH}; the native side runs it on the shadow texel grid ({@link #divisor}). */
    public int aoMode = AO_OFF;
    public int debugMode;
    /** Heightmap window minimum block x and z (the volume window's minimum minus 128), whether the heightmap holds anything yet, and the volume y above which nothing exists. */
    public int heightMinX;
    public int heightMinZ;
    public boolean heightValid = true;
    public int heightTop = 384;
    /** Volume y above which no heightmap column rises (the heightmap is wider than the volume, so its cut is separate from heightTop). */
    public int heightmapTop = 384;
    public int width;
    public int height;
    /** Leaf texture masks (see {@link LeafMasks}): 32 slots of 8 words; slot 0 the generic leaf. */
    public final int[] masks = new int[256];

    private final int[] lut = new int[256];
    private final float[] lutKey = new float[18];
    private boolean lutValid;

    private static float finiteOr0(final float v) {
        return Float.isFinite(v) ? v : 0.0F;
    }

    /**
     * Fills {@code out} (at least {@link #PARAM_BYTES} bytes, absolute index 0, little endian) and returns true; false (nothing written) when a value is not finite or
     * the size is not positive. {@code lightDir} must be a unit vector.
     */
    public boolean fill(final ByteBuffer out) {
        if (this.width <= 0 || this.height <= 0 || !finite(this.viewProjection) || !finite(this.inverseViewProjection) || !finite(this.lightDir)
            || !finite(this.lightColor) || !finite(this.ambient)) {
            return false;
        }
        int div = this.divisor == 2 ? 2 : 4;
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
        o = vec4(out, o, this.ambient[0], this.ambient[1], this.ambient[2], this.bounce);
        o = vec4(out, o, SIDE_RATIO, DOWN_RATIO, LEAF_FLOOR, CONTACT_STRENGTH);
        o = vec4(out, o, PENUMBRA_TAN, this.pixelsPerUnit / div, MAX_RADIUS_FULL_PX / div, this.taps);
        o = vec4(out, o, this.fog[0], this.fog[1], this.fog[2], this.fog[3]);
        o = vec4(out, o, this.flags, this.fogAlpha, this.passes, this.debugMode);
        out.putInt(o, this.heightMinX);
        out.putInt(o + 4, this.heightValid ? 1 : 0);
        out.putInt(o + 8, this.heightMinZ);
        out.putInt(o + 12, this.heightTop);
        o += 16;
        out.putInt(o, this.width);
        out.putInt(o + 4, this.height);
        out.putInt(o + 8, (this.width + div - 1) / div);
        out.putInt(o + 12, (this.height + div - 1) / div);
        o += 16;
        o = vec4(out, o, this.fogColor[0], this.fogColor[1], this.fogColor[2], CANOPY_LIFT);
        o = vec4(out, o, div, 1.0F, Math.max(this.heightTop, this.heightmapTop), this.aoMode == AO_HIGH || this.aoMode == AO_MEDIUM ? this.aoMode : AO_OFF);
        o = vec4(out, o, finiteOr0(this.jitterClipX), finiteOr0(this.jitterClipY), this.rain, this.rainSeconds);
        buildLut();
        for (int i = 0; i < 256; i++) {
            out.putInt(o + i * 4, this.lut[i]);
        }
        o += 1024;
        for (int i = 0; i < 256; i++) {
            out.putInt(o + i * 4, this.masks[i]);
        }
        return true;
    }

    /** The light table the relight indexes with sky * 16 + block (see {@link #buildLut}). */
    public int[] lut() {
        buildLut();
        return this.lut;
    }

    private static float lmBright(final float l) {
        return l / (4.0F - 3.0F * l);
    }

    private static float[] notGamma(final float[] c) {
        float m = Math.max(Math.max(c[0], c[1]), c[2]);
        float mi = 1.0F - m;
        float ms = 1.0F - mi * mi * mi * mi;
        if (m <= 1.0e-5F) {
            return c;
        }
        return new float[] {c[0] * ms / m, c[1] * ms / m, c[2] * ms / m};
    }

    /**
     * The block light dominance and the old light luma of every (sky, block) pair, from the vanilla lightmap inputs, in vanilla's own order: ambient (or night vision
     * when stronger) plus sky plus block light, boss darkening tint, darkness subtraction, a per channel clamp to 0..1, then the gamma mix by Brightness. Entry:
     * dominance 0..255 in bits 0..7 (the share of the block light before the finish), old light luma times 100 in bits 8..15. Rebuilt only when an input changed.
     * The Brightness option only shapes the old luma, so the relight itself does not depend on it.
     */
    private void buildLut() {
        float[] key = this.lutKey;
        float[] now = {this.ambientColor[0], this.ambientColor[1], this.ambientColor[2], this.skyLightColor[0], this.skyLightColor[1], this.skyLightColor[2],
            this.blockLightTint[0], this.blockLightTint[1], this.blockLightTint[2], this.brightness, this.skyFactor, this.blockFactor,
            this.nightVisionColor[0] * this.nightVisionFactor, this.nightVisionColor[1] * this.nightVisionFactor, this.nightVisionColor[2] * this.nightVisionFactor,
            this.darknessScale, this.bossDarkening, 0.0F};
        if (this.lutValid && java.util.Arrays.equals(key, now)) {
            return;
        }
        System.arraycopy(now, 0, key, 0, now.length);
        this.lutValid = true;
        float bright = Math.max(0.0F, Math.min(1.0F, this.brightness));
        float[] boss = new float[3];
        boss[1] = 1.0F + (0.6F - 1.0F) * this.bossDarkening;
        boss[2] = boss[1];
        boss[0] = 1.0F + (0.7F - 1.0F) * this.bossDarkening;
        for (int sky = 0; sky < 16; sky++) {
            for (int blk = 0; blk < 16; blk++) {
                float sl = sky / 15.0F;
                float bl = blk / 15.0F;
                float pm = (2.0F * bl - 1.0F) * (2.0F * bl - 1.0F);
                float[] pre = new float[3];
                float[] bk = new float[3];
                for (int k = 0; k < 3; k++) {
                    float tint = this.blockLightTint[k];
                    bk[k] = (tint + (1.0F - tint) * 0.9F * pm) * lmBright(bl) * this.blockFactor;
                    pre[k] = Math.max(this.ambientColor[k], now[12 + k]) + this.skyLightColor[k] * lmBright(sl) * this.skyFactor + bk[k];
                }
                float[] fin = new float[3];
                for (int k = 0; k < 3; k++) {
                    fin[k] = Math.max(0.0F, Math.min(1.0F, pre[k] * boss[k] - this.darknessScale));
                }
                float[] ng = notGamma(fin);
                float lumPre = 0.299F * pre[0] + 0.587F * pre[1] + 0.114F * pre[2];
                float lumBlk = 0.299F * bk[0] + 0.587F * bk[1] + 0.114F * bk[2];
                float lumOld = 0.0F;
                float[] w = {0.299F, 0.587F, 0.114F};
                for (int k = 0; k < 3; k++) {
                    lumOld += w[k] * (fin[k] + (ng[k] - fin[k]) * bright);
                }
                float wB = lumPre > 1.0e-3F ? Math.min(1.0F, lumBlk / lumPre) : 0.0F;
                int wi = (int)(wB * 255.0F + 0.5F);
                int li = (int)(Math.min(lumOld, 2.55F) * 100.0F + 0.5F);
                this.lut[sky * 16 + blk] = wi | (li << 8);
            }
        }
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
