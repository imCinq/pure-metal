package io.github.imcinq.puremetal.visual;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Debug aid for isolating the Shaders effects in game (for example the far foliage flicker; phase 6: grading off, the bare sky): F3 + K cycles the modes below live. Only when the game runs with
 * -Dpuremetal.shadersDebug set (any value; the key mixin is not even applied otherwise), so normal players never see it. Mode 0 leaves every setting as it is.
 */
public final class ShadersIsolate {
    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    /** The key is active (the mixin plugin applies the key mixin under the same test). */
    public static final boolean ENABLED = System.getProperty("puremetal.shadersDebug") != null;
    private static final String[] NAMES = {
        "normal", "AO off", "sun shadows off", "AO and sun shadows off", "leaf face fixes off (exact face, far foliage)", "view sun visibility", "view AO",
        "view relight face normal", "grading off", "view sky (under relight, water, clouds)", "clouds off", "cloud shadows off",
        "view cloud transmittance", "water off", "view water normals", "view water reflection", "haze off", "shafts off", "bloom off", "view bloom",
        "view water body only", "view water tint", "view water absorption", "view water light", "water body: clear sky light"
    };
    private static final int MODE_GRADING_OFF = 8;
    private static final int MODE_VIEW_SKY = 9;
    private static final int MODE_CLOUDS_OFF = 10;
    private static final int MODE_CLOUD_SHADOWS_OFF = 11;
    private static final int MODE_VIEW_CLOUD_T = 12;
    private static final int MODE_WATER_OFF = 13;
    private static final int MODE_WATER_NORMALS = 14;
    private static final int MODE_WATER_REFLECTION = 15;
    private static final int MODE_HAZE_OFF = 16;
    private static final int MODE_SHAFTS_OFF = 17;
    private static final int MODE_BLOOM_OFF = 18;
    private static final int MODE_VIEW_BLOOM = 19;
    private static final int MODE_WATER_BODY = 20;
    private static volatile int mode = ENABLED ? initialMode() : 0;
    /** -Dpuremetal.shadersDebug=ssr: the key only cycles the water SSR step count (48, 64, the old 96) for a look check. */
    private static final boolean SSR_STEPS = "ssr".equals(System.getProperty("puremetal.shadersDebug"));

    private static int initialMode() {
        int requested = Integer.getInteger("puremetal.shadersIsolateMode", 0);
        return requested >= 0 && requested < NAMES.length ? requested : 0;
    }

    private static String ssrStepsName() {
        int p = WaterModel.ssrProbe;
        return p == 5 ? "64 steps" : p == 6 ? "96 steps (old)" : "48 steps (normal)";
    }

    private ShadersIsolate() {
    }

    /** Advances to the next mode (render thread or input thread: one int) and logs it. Returns the text for the chat feedback. */
    public static String cycle() {
        if (SSR_STEPS) {
            int probe = WaterModel.ssrProbe == 0 ? 5 : WaterModel.ssrProbe == 5 ? 6 : 0;
            WaterModel.ssrProbe = probe;
            String text = "SHADERS-ISOLATE water SSR " + ssrStepsName();
            LOGGER.info(text);
            return text;
        }
        int next = (mode + 1) % NAMES.length;
        mode = next;
        String text = "SHADERS-ISOLATE mode " + next + ": " + NAMES[next];
        LOGGER.info(text);
        return text;
    }

    /** The F3 screen suffix, or null in mode 0 or when the key is off. */
    public static String debugText() {
        if (SSR_STEPS) return "water SSR " + ssrStepsName();
        int m = mode;
        return !ENABLED || m == 0 ? null : "isolate " + m + ": " + NAMES[m];
    }

    /** A debug view of the sun pass (modes 5 to 7) is shown: the sun pass must run even when neither the sun nor the moon gives light (sundown). */
    static boolean viewActive() {
        int m = mode;
        return ENABLED && m >= 5 && m <= 7;
    }

    /** Phase 6 A/B: the P2b resolve runs without the grading (mode 8). */
    static boolean gradingOff() {
        return ENABLED && mode == MODE_GRADING_OFF;
    }

    /** Phase 6: the analytic sky on every pixel of the light pass (mode 9); the relight, water, clouds and other later passes still draw over it. */
    static boolean viewSky() {
        return ENABLED && mode == MODE_VIEW_SKY;
    }

    /** Phase 7 A/B: the volumetric clouds off (mode 10; the vanilla clouds come back). */
    static boolean cloudsOff() {
        return ENABLED && mode == MODE_CLOUDS_OFF;
    }

    /** Phase 7 A/B: the clouds without their shadows in the relight (mode 11). */
    static boolean cloudShadowsOff() {
        return ENABLED && mode == MODE_CLOUD_SHADOWS_OFF;
    }

    /** Phase 7: the cloud transmittance over the world (mode 12; white = clear sky). */
    static boolean viewCloudTransmittance() {
        return ENABLED && mode == MODE_VIEW_CLOUD_T;
    }

    /** Phase 8 A/B: the water shading off (mode 13; vanilla water, no terrain variant). */
    static boolean waterOff() {
        return ENABLED && mode == MODE_WATER_OFF;
    }

    /** Phase 8 water debug view of this mode: 0 none, 2 the wave normal (mode 14), 3 the reflection alone (mode 15); see WaterModel.DEBUG_*. */
    static int waterView() {
        int m = mode;
        if (!ENABLED) {
            return 0;
        }
        // 20 the body alone (view 4), 21 the biome tint (6), 22 the seabed share through the water (7), 23 the light on the body (8), 24 body with the clear sky (A/B, 9)
        return m == MODE_WATER_NORMALS ? 2 : m == MODE_WATER_REFLECTION ? 3 : m >= MODE_WATER_BODY ? new int[] {4, 6, 7, 8, 9}[m - MODE_WATER_BODY] : 0;
    }

    /** Phase 9 A/B: the haze and dimension looks off (mode 16). */
    static boolean hazeOff() {
        return ENABLED && mode == MODE_HAZE_OFF;
    }

    /** Phase 9 A/B: the light shafts off (mode 17). */
    static boolean shaftsOff() {
        return ENABLED && mode == MODE_SHAFTS_OFF;
    }

    /** Phase 9 A/B: the bloom off (mode 18). */
    static boolean bloomOff() {
        return ENABLED && mode == MODE_BLOOM_OFF;
    }

    /** Phase 9: the bloom texture alone over the world (mode 19). */
    static boolean viewBloom() {
        return ENABLED && mode == MODE_VIEW_BLOOM;
    }

    /** Applies the active mode to the sun pass parameters, after the game's own settings were filled. */
    static void apply(final SunPass p) {
        if (!ENABLED) {
            return;
        }
        switch (mode) {
            case 1 -> p.aoMode = SunPass.AO_OFF;
            case 2 -> p.flags = SunPass.FLAG_RELIGHT;
            case 3 -> {
                p.aoMode = SunPass.AO_OFF;
                p.flags = SunPass.FLAG_RELIGHT;
            }
            case 4 -> p.flags |= SunPass.FLAG_NO_LEAF_FACE;
            case 5 -> p.debugMode = SunPass.DEBUG_SHADOW;
            case 6 -> p.debugMode = SunPass.DEBUG_AO;
            case 7 -> p.debugMode = SunPass.DEBUG_NORMALS;
            default -> {
            }
        }
    }
}
