package io.github.imcinq.puremetal.visual;

import io.github.imcinq.puremetal.scale.ScaleConfig;
import java.util.Locale;
import java.util.Properties;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * The Shaders preset: how much extra depth the world gets on top of the vanilla look (Off costs nothing). Settings only here;
 * renderers read {@link #preset()} or the convenience flags and watch {@link #generation()} to reset any history on a change.
 * Persisted as {@code shaders=off|low|medium|high} in config/puremetal.properties, forced with
 * -Dpuremetal.shaders=off|low|medium|high (then the option is shown but greyed out). Changes apply live.
 */
public final class Shaders {
    public enum Preset {
        OFF, LOW, MEDIUM, HIGH
    }

    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    private static final String PROPERTY = "puremetal.shaders";
    private static final boolean FORCED = System.getProperty(PROPERTY) != null;

    private static volatile Preset preset = readPreset();
    private static volatile long generation;

    private Shaders() {
    }

    private static Preset readPreset() {
        String property = System.getProperty(PROPERTY);
        if (property != null) {
            return parse(property, PROPERTY);
        }
        Properties p = ScaleConfig.readProperties();
        return p == null ? Preset.OFF : parse(p.getProperty("shaders", "off"), "shaders");
    }

    private static Preset parse(final String value, final String source) {
        String v = value.trim().toLowerCase(Locale.ROOT);
        for (Preset candidate : Preset.values()) {
            if (candidate.name().toLowerCase(Locale.ROOT).equals(v)) {
                return candidate;
            }
        }
        LOGGER.warn("Pure Metal: invalid {} '{}', using off", source, value);
        return Preset.OFF;
    }

    public static Preset preset() {
        return preset;
    }

    public static void setPreset(final Preset value) {
        if (value == null || FORCED || ScaleConfig.benchLocked()) {
            return;
        }
        synchronized (Shaders.class) {
            if (value == preset) {
                return;
            }
            preset = value;
            generation++;
        }
        ScaleConfig.writeProperties(p -> p.setProperty("shaders", value.name().toLowerCase(Locale.ROOT)));
    }

    public static boolean forced() {
        return FORCED;
    }

    /** Increments on every change so renderers can reset their history. */
    public static long generation() {
        return generation;
    }

    /** Corner shadows (ambient occlusion). */
    public static boolean ao() {
        return preset != Preset.OFF;
    }

    private static final boolean HAZE_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersHaze"));
    private static final boolean SHAFTS_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersShafts"));
    private static final boolean BLOOM_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersBloom"));

    /**
     * Phase 9 bloom (P2a): Medium and High, unless -Dpuremetal.shadersBloom=false or the F3+K "bloom off" mode (A/B). Off and Low: false (nothing is allocated).
     */
    public static boolean bloom() {
        Preset p = preset;
        return !BLOOM_FORCED_OFF && (p == Preset.MEDIUM || p == Preset.HIGH) && !ShadersIsolate.bloomOff();
    }

    /**
     * Phase 9 haze and the dimension looks (aerial haze, Nether and End, underwater fog; P2a): Medium and High, unless -Dpuremetal.shadersHaze=false or the
     * F3+K "haze off" mode. Off and Low: false.
     */
    public static boolean haze() {
        Preset p = preset;
        return !HAZE_FORCED_OFF && (p == Preset.MEDIUM || p == Preset.HIGH) && !ShadersIsolate.hazeOff();
    }

    private static final boolean SHADOWS_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersShadows"));

    /**
     * Voxel sun shadows, contact shadows and the relight (phase 4): Medium and High, unless -Dpuremetal.shadersShadows=false. Off and Low: false, so every
     * caller is one volatile read.
     */
    public static boolean shadows() {
        Preset p = preset;
        return !SHADOWS_FORCED_OFF && (p == Preset.MEDIUM || p == Preset.HIGH);
    }

    private static final boolean AO_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersAo"));

    /**
     * Ground truth ambient occlusion (phase 5), computed inside the sun pass and applied by its relight to the ambient term: Medium and High while {@link #shadows()} is
     * on, unless -Dpuremetal.shadersAo=false (A/B). Off and Low: false, so every caller is one volatile read.
     */
    public static boolean gtao() {
        return !AO_FORCED_OFF && shadows();
    }

    private static final boolean SKY_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersSky"));
    private static final boolean GRADING_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersGrading"));

    /** The analytic sky of phase 6 (P1, folded into the light pass): Low, Medium and High, unless -Dpuremetal.shadersSky=false (A/B). Off: false. */
    public static boolean sky() {
        return !SKY_FORCED_OFF && preset != Preset.OFF;
    }

    /**
     * The phase 6 grading of the P2b resolve (white balance, saturation, shade tint, tone curve): Low, Medium and High, unless -Dpuremetal.shadersGrading=false or the
     * F3+K "grading off" mode (A/B). Off: false (and the resolve does not run at all).
     */
    public static boolean grading() {
        return !GRADING_FORCED_OFF && preset != Preset.OFF && !ShadersIsolate.gradingOff();
    }

    private static final boolean CLOUDS_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersClouds"));

    /**
     * Phase 7 volumetric clouds (P1, after the sun pass): Medium and High, unless -Dpuremetal.shadersClouds=false or the F3+K "clouds off" mode (A/B). Off and Low:
     * false (the vanilla clouds stay, nothing is allocated).
     */
    public static boolean clouds() {
        return !CLOUDS_FORCED_OFF && (preset == Preset.MEDIUM || preset == Preset.HIGH) && !ShadersIsolate.cloudsOff();
    }

    /** Phase 7 cloud shadows in the relight: with {@link #clouds()}, unless the F3+K "cloud shadows off" mode. */
    public static boolean cloudShadows() {
        return clouds() && !ShadersIsolate.cloudShadowsOff();
    }

    private static final boolean WATER_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersWater"));

    /**
     * Phase 8 water (T + P1.5): Medium (waves, absorption, sky and cloud reflection, glint) and High (adds SSR), unless -Dpuremetal.shadersWater=false or the
     * F3+K "water off" mode (A/B). Off and Low: false (vanilla water, nothing is allocated, no terrain variant is used).
     */
    public static boolean water() {
        return !WATER_FORCED_OFF && (preset == Preset.MEDIUM || preset == Preset.HIGH) && !ShadersIsolate.waterOff();
    }

    /** Phase 8 screen space reflections on the water: High only. */
    public static boolean waterSsr() {
        return water() && preset == Preset.HIGH;
    }

    /** Phase 9 light shafts (P2a, overworld sun): Medium and High, unless -Dpuremetal.shadersShafts=false or the F3+K "shafts off" mode. */
    public static boolean shafts() {
        Preset p = preset;
        return !SHAFTS_FORCED_OFF && (p == Preset.MEDIUM || p == Preset.HIGH) && !ShadersIsolate.shaftsOff();
    }

    public static String label(final Preset value) {
        return switch (value) {
            case OFF -> "Off";
            case LOW -> "Low";
            case MEDIUM -> "Medium";
            case HIGH -> "High";
        };
    }

    /** The F3 line. */
    public static String debugLine() {
        String voxels = io.github.imcinq.puremetal.visual.voxel.VoxelFeed.debugText();
        String line = voxels == null ? "Shaders: " + label(preset) : "Shaders: " + label(preset) + " | " + voxels;
        String isolate = ShadersIsolate.debugText();
        return isolate == null ? line : line + " | " + isolate;
    }
}
