package io.github.imcinq.puremetal.visual;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Debug aid for isolating the sun pass effects in game (for example the far foliage flicker): F3 + K cycles the modes below live. Only when the game runs with
 * -Dpuremetal.shadersDebug set (any value; the key mixin is not even applied otherwise), so normal players never see it. Mode 0 leaves every setting as it is.
 */
public final class ShadersIsolate {
    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    /** The key is active (the mixin plugin applies the key mixin under the same test). */
    public static final boolean ENABLED = System.getProperty("puremetal.shadersDebug") != null;
    private static final String[] NAMES = {
        "normal", "AO off", "sun shadows off", "AO and sun shadows off", "leaf face fixes off (exact face, far foliage)", "view sun visibility", "view AO",
        "view relight face normal"
    };
    private static volatile int mode;

    private ShadersIsolate() {
    }

    /** Advances to the next mode (render thread or input thread: one int) and logs it. Returns the text for the chat feedback. */
    public static String cycle() {
        int next = (mode + 1) % NAMES.length;
        mode = next;
        String text = "SHADERS-ISOLATE mode " + next + ": " + NAMES[next];
        LOGGER.info(text);
        return text;
    }

    /** The F3 screen suffix, or null in mode 0 or when the key is off. */
    public static String debugText() {
        int m = mode;
        return !ENABLED || m == 0 ? null : "isolate " + m + ": " + NAMES[m];
    }

    /** A debug view (modes 5 to 7) is shown: the sun pass must run even when neither the sun nor the moon gives light (sundown). */
    static boolean viewActive() {
        return ENABLED && mode >= 5;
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
