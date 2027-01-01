package io.github.imcinq.puremetal.visual;

import io.github.imcinq.puremetal.backend.MetalShaders;
import io.github.imcinq.puremetal.scale.ScaleConfig;
import java.util.Arrays;
import java.util.EnumMap;
import java.util.Map;
import java.util.Locale;
import java.util.Properties;
import java.util.function.Consumer;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * The Shaders preset: how much extra depth the world gets on top of the vanilla look (Off costs nothing). Settings only here;
 * renderers read {@link #preset()} or the convenience flags and watch {@link #generation()} to reset any history on a change.
 * Persisted as {@code shaders=off|low|medium|high} and the toggles {@code shadersShadows|shadersClouds|shadersWater|shadersGlow=on|off} in
 * config/puremetal.properties, forced with
 * -Dpuremetal.shaders=off|low|medium|high (then the option is shown but greyed out). Changes apply live.
 */
public final class Shaders {
    public enum Preset {
        OFF, LOW, MEDIUM, HIGH, ULTRA
    }

    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    private static final String PROPERTY = "puremetal.shaders";
    private static final boolean FORCED = System.getProperty(PROPERTY) != null;

    /** The toggles under the preset. Each is on or off; Off and Low ignore them, and REFLECTIVE needs High or Ultra. */
    public enum Toggle {
        SHADOWS("shadersShadows"), CLOUDS("shadersClouds"), WATER("shadersWater"), GLOW("shadersGlow"), REFLECTIVE("shadersReflective");

        final String key;

        Toggle(final String key) {
            this.key = key;
        }
    }

    public static final int MIN_WAVE_STRENGTH = 0;
    public static final int MAX_WAVE_STRENGTH = 200;
    public static final int DEFAULT_WAVE_STRENGTH = 100;
    public static final int WAVE_STRENGTH_STEP = 1;

    /** Why a toggle is greyed out: the preset is Off or Low (HIGH: below High), a -Dpuremetal.shaders* flag forces it off, or water needs the Metal renderer. */
    public enum Blocked {
        NONE, PRESET, HIGH, DEBUG, METAL
    }

    private static volatile Preset preset = readPreset();
    private static volatile int toggleBits = bitsFrom(ScaleConfig.readProperties(), preset);
    private static volatile int waveStrength = waveStrengthFrom(ScaleConfig.readProperties());
    public static final int DEFAULT_COLORED_LIGHT = 60;
    private static final String COLOR_KEY = "shadersColoredLight";
    private static volatile int coloredLight = readColoredLight(ScaleConfig.readProperties());
    private static volatile long generation;

    static int readColoredLight(Properties props) {
        if (props == null) return DEFAULT_COLORED_LIGHT;
        try {
            return Math.clamp(Integer.parseInt(props.getProperty(COLOR_KEY, "").trim()), 0, 100);
        } catch (NumberFormatException ignored) {
            return DEFAULT_COLORED_LIGHT;
        }
    }

    public static int coloredLightPercent() {
        return coloredLight;
    }

    public static boolean coloredLightEnabled(Preset value, boolean shadows) {
        return shadows && !SHADOWS_FORCED_OFF && (value == Preset.HIGH || value == Preset.ULTRA);
    }

    public static int coloredLightStrength() {
        return coloredLightEnabled(preset, shadows()) ? coloredLight : 0;
    }

    public static void setColoredLightPercent(int percent) {
        int value = Math.clamp(percent, 0, 100);
        if (ScaleConfig.benchLocked() || coloredLight == value) return;
        synchronized (Shaders.class) {
            coloredLight = value;
            generation++;
        }
        writer.accept(p -> p.setProperty(COLOR_KEY, Integer.toString(value)));
    }

    /** Aurora nights: always on for High and Ultra (no option; the analytic sky runs on every preset but Off). */
    public static boolean auroraEnabled(Preset value) {
        return value == Preset.HIGH || value == Preset.ULTRA;
    }

    public static boolean auroraActive() {
        return sky() && auroraEnabled(preset);
    }

    public static synchronized void stageColoredLight(int value) {
        stagedColor = value;
    }

    /** The runtime water gate (ShaderPasses): MetalUpscaler.active(). A seam so the offline test can stub it. */
    static java.util.function.BooleanSupplier metalActive = () -> io.github.imcinq.puremetal.backend.MetalUpscaler.active();

    /** Where settings are written. Tests replace it so they never touch the real settings file. */
    static Consumer<Consumer<Properties>> writer = ScaleConfig::writeProperties;

    private Shaders() {
    }

    /** What a preset sets one toggle to: Off and Low all off; Medium all on except Glow and Reflective Materials; High and Ultra all on. */
    public static boolean presetDefault(final Preset value, final Toggle toggle) {
        return atLeastMedium(value) && !(value == Preset.MEDIUM && (toggle == Toggle.GLOW || toggle == Toggle.REFLECTIVE));
    }

    /** Medium, High and Ultra: the presets where the effects run. Off and Low: none of them. */
    static boolean atLeastMedium(final Preset value) {
        return value == Preset.MEDIUM || value == Preset.HIGH || value == Preset.ULTRA;
    }

    private static int bit(final Toggle toggle) {
        return 1 << toggle.ordinal();
    }

    private static int defaultBits(final Preset value) {
        int bits = 0;
        for (Toggle toggle : Toggle.values()) {
            if (presetDefault(value, toggle)) {
                bits |= bit(toggle);
            }
        }
        return bits;
    }

    /** The toggle bits saved in {@code p} for {@code value}; a missing or bad toggle key takes the preset default. */
    static int bitsFrom(final Properties p, final Preset value) {
        int bits = defaultBits(value);
        if (p == null) {
            return bits;
        }
        for (Toggle toggle : Toggle.values()) {
            String saved = p.getProperty(toggle.key);
            if (saved == null) {
                continue;
            }
            String v = saved.trim().toLowerCase(Locale.ROOT);
            if (v.equals("on")) {
                bits |= bit(toggle);
            } else if (v.equals("off")) {
                bits &= ~bit(toggle);
            }
        }
        return bits;
    }

    /** True if the toggle is on in {@code bits}, as built by {@link #bitsFrom}. */
    static boolean onIn(final int bits, final Toggle toggle) {
        return (bits & bit(toggle)) != 0;
    }

    private static final String LEGACY_WAVE_KEY = "shadersWaving";
    static final String WAVE_STRENGTH_KEY = "shadersWindStrength";

    static int clampWaveStrength(final int percent) {
        return Math.min(Math.max(percent, MIN_WAVE_STRENGTH), MAX_WAVE_STRENGTH);
    }

    static int waveStrengthFrom(final Properties p) {
        if (p == null) return DEFAULT_WAVE_STRENGTH;
        // The old toggle could disable wind while retaining a nonzero slider value. Only a player's own choice counts: up to 1.1.2 the Shaders
        // preset Off also saved the toggle as off, and that must not leave wind at 0% once a higher preset is picked.
        boolean presetOff = "off".equalsIgnoreCase(p.getProperty("shaders", "off").trim());
        if (!presetOff && "off".equalsIgnoreCase(p.getProperty(LEGACY_WAVE_KEY, "").trim())) return 0;
        String saved = p.getProperty(WAVE_STRENGTH_KEY);
        if (saved != null) {
            try {
                return clampWaveStrength(Integer.parseInt(saved.trim()));
            } catch (NumberFormatException ignored) {
            }
        }
        return DEFAULT_WAVE_STRENGTH;
    }

    static void storeWaveStrength(final Properties p, final int percent) {
        p.remove(LEGACY_WAVE_KEY);
        p.setProperty(WAVE_STRENGTH_KEY, Integer.toString(percent));
    }

    /** Writes the preset and the toggles into {@code p}, the way the settings file keeps them. */
    static void store(final Properties p, final Preset value, final int bits) {
        // Settle the legacy wind toggle against the old preset before it changes, or a saved Off preset's toggle would zero wind on the next load.
        if (p.getProperty(LEGACY_WAVE_KEY) != null) storeWaveStrength(p, waveStrengthFrom(p));
        p.setProperty("shaders", value.name().toLowerCase(Locale.ROOT));
        storeToggles(p, bits);
    }

    /** Writes only the toggle keys. A dev flag may force the preset, so a toggle change must not rewrite the saved preset. */
    static void storeToggles(final Properties p, final int bits) {
        for (Toggle toggle : Toggle.values()) {
            p.setProperty(toggle.key, onIn(bits, toggle) ? "on" : "off");
        }
    }

    /** Sodium Apply: the preset and toggle edits of one Apply, saved together by {@link #commitStaged()} after every setter has run. */
    private static Preset stagedPreset;
    private static final Boolean[] STAGED_TOGGLES = new Boolean[Toggle.values().length];
    private static Integer stagedWaveStrength, stagedColor;

    /** Sodium's preset setter: staged until {@link #commitStaged()}. */
    public static void stagePreset(final Preset value) {
        synchronized (Shaders.class) {
            stagedPreset = value;
        }
    }

    /** Sodium's toggle setter: staged until {@link #commitStaged()}. */
    public static void stageToggle(final Toggle toggle, final boolean on) {
        synchronized (Shaders.class) {
            STAGED_TOGGLES[toggle.ordinal()] = on;
        }
    }

    /** Sodium's Wind Strength setter: staged until {@link #commitStaged()}. */
    public static void stageWaveStrength(final int percent) {
        synchronized (Shaders.class) {
            stagedWaveStrength = percent;
        }
    }

    /**
     * Sodium calls this once per Apply, after all option setters (its storage handler's afterSave). The preset reset runs first, then the
     * explicit toggle edits, so one Apply saves exactly what the player chose, whatever order the setters ran in.
     */
    public static void commitStaged() {
        final Preset preset;
        final Boolean[] toggles;
        final Integer strength, color;
        synchronized (Shaders.class) {
            color = stagedColor;
            stagedColor = null;
            strength = stagedWaveStrength;
            stagedWaveStrength = null;
            preset = stagedPreset;
            stagedPreset = null;
            toggles = STAGED_TOGGLES.clone();
            Arrays.fill(STAGED_TOGGLES, null);
        }
        if (preset != null) {
            setPreset(preset);
        }
        for (Toggle toggle : Toggle.values()) {
            Boolean on = toggles[toggle.ordinal()];
            if (on != null) {
                setToggle(toggle, on);
            }
        }
        if (color != null) setColoredLightPercent(color);
        if (strength != null) {
            setWaveStrengthPercent(strength);
        }
    }

    private static Preset readPreset() {
        String property = System.getProperty(PROPERTY);
        if (property != null) {
            return parse(property, PROPERTY);
        }
        Properties p = ScaleConfig.readProperties();
        return p == null ? Preset.OFF : parse(p.getProperty("shaders", "off"), "shaders");
    }

    static Preset parse(final String value, final String source) {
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

    /** Choosing a different preset also sets the toggles to that preset's defaults. Choosing the same preset changes nothing. */
    public static void setPreset(final Preset value) {
        if (value == null || FORCED || ScaleConfig.benchLocked()) {
            return;
        }
        final int bits;
        synchronized (Shaders.class) {
            if (value == preset) {
                return;
            }
            preset = value;
            toggleBits = defaultBits(value);
            generation++;
            bits = toggleBits;
        }
        writer.accept(p -> store(p, value, bits));
        MetalShaders.prewarm();
    }

    /** Replaces the preset and toggle bits for the isolated cost benchmark without saving any value. */
    public static synchronized void setBenchPreset(final Preset value, final boolean allMediumToggles, final Toggle disabled) {
        int bits = allMediumToggles ? (1 << Toggle.values().length) - 1 : defaultBits(value);
        if (disabled != null) bits &= ~bit(disabled);
        preset = value;
        toggleBits = bits;
        generation++;
    }

    /** The toggle values a preset sets, for the toggles it does not block (a blocked toggle keeps its value). Used by the Sodium page. */
    public static Map<Toggle, Boolean> presetPlan(final Preset value) {
        Map<Toggle, Boolean> plan = new EnumMap<>(Toggle.class);
        for (Toggle toggle : Toggle.values()) {
            if (blocked(toggle, value) == Blocked.NONE) {
                plan.put(toggle, presetDefault(value, toggle));
            }
        }
        return plan;
    }

    /** The shader quality tier: 0 for Off and Low, 1 Medium, 2 High, 3 Ultra. */
    public static int quality() {
        return switch (preset) {
            case OFF, LOW -> 0;
            case MEDIUM -> 1;
            case HIGH -> 2;
            case ULTRA -> 3;
        };
    }

    public static boolean forced() {
        return FORCED;
    }

    /** The saved state of one toggle. Only read by the effects while the preset is Medium or High. */
    public static boolean isOn(final Toggle toggle) {
        return (toggleBits & bit(toggle)) != 0;
    }

    /** Turns one toggle on or off, saves it and bumps {@link #generation()}. */
    public static void setToggle(final Toggle toggle, final boolean on) {
        if (ScaleConfig.benchLocked()) {
            return;
        }
        final int bits;
        synchronized (Shaders.class) {
            int next = on ? toggleBits | bit(toggle) : toggleBits & ~bit(toggle);
            if (next == toggleBits) {
                return;
            }
            toggleBits = next;
            generation++;
            bits = next;
        }
        writer.accept(p -> storeToggles(p, bits));
    }

    /** Saved wind strength percentage (0..200; 100 = default sway). */
    public static int waveStrengthPercent() {
        return waveStrength;
    }

    /** Wind strength multiplier applied to WaveWind (0..2.0; 1.0 = default). */
    public static float waveStrengthScale() {
        return preset == Preset.OFF || WAVE_FORCED_OFF ? 0.0F : waveStrength * 0.01F;
    }

    /** Sets Wind Strength percentage, saves it and bumps {@link #generation()}. */
    public static void setWaveStrengthPercent(final int percent) {
        if (ScaleConfig.benchLocked()) {
            return;
        }
        int clamped = clampWaveStrength(percent);
        synchronized (Shaders.class) {
            if (clamped == waveStrength) {
                return;
            }
            waveStrength = clamped;
            generation++;
        }
        writer.accept(p -> storeWaveStrength(p, clamped));
    }

    private static final boolean WAVE_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersWaving"));

    /** Why Wind Strength is greyed out with {@code value} as the preset: Shaders Off, a -Dpuremetal.shadersWaving=false flag, or no Metal renderer. */
    public static Blocked waveBlocked(final Preset value) {
        if (value == Preset.OFF) {
            return Blocked.PRESET;
        }
        if (WAVE_FORCED_OFF) {
            return Blocked.DEBUG;
        }
        return metalActive.getAsBoolean() ? Blocked.NONE : Blocked.METAL;
    }

    /** {@link #waveBlocked(Preset)} for the live preset. */
    public static Blocked waveBlocked() {
        return waveBlocked(preset);
    }

    /** Why the toggle is greyed out with {@code value} as the preset, or NONE. */
    public static Blocked blocked(final Toggle toggle, final Preset value) {
        if (value == Preset.OFF || value == Preset.LOW) {
            return Blocked.PRESET;
        }
        if (toggle == Toggle.REFLECTIVE && value == Preset.MEDIUM) {
            return Blocked.HIGH;
        }
        boolean forcedOff = switch (toggle) {
            case SHADOWS -> SHADOWS_FORCED_OFF && AO_FORCED_OFF;
            case CLOUDS -> CLOUDS_FORCED_OFF;
            case WATER -> WATER_FORCED_OFF;
            case REFLECTIVE -> REFLECTIVE_FORCED_OFF;
            case GLOW -> BLOOM_FORCED_OFF && HAZE_FORCED_OFF && SHAFTS_FORCED_OFF;
        };
        if (forcedOff) {
            return Blocked.DEBUG;
        }
        if ((toggle == Toggle.WATER || toggle == Toggle.REFLECTIVE) && !metalActive.getAsBoolean()) {
            return Blocked.METAL;
        }
        return Blocked.NONE;
    }

    /** {@link #blocked(Toggle, Preset)} for the live preset. */
    public static Blocked blocked(final Toggle toggle) {
        return blocked(toggle, preset);
    }

    /** Increments on every change so renderers can reset their history. */
    public static long generation() {
        return generation;
    }

    /** Corner shadows (ambient occlusion). Low always; Medium and High follow the Shader Shadows toggle. */
    public static boolean ao() {
        Preset p = preset;
        return p == Preset.LOW || (p != Preset.OFF && isOn(Toggle.SHADOWS));
    }

    private static final boolean HAZE_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersHaze"));
    private static final boolean SHAFTS_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersShafts"));
    private static final boolean BLOOM_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersBloom"));

    /**
     * Phase 9 bloom (P2a): Medium and High, unless -Dpuremetal.shadersBloom=false or the F3+K "bloom off" mode (A/B). Off and Low: false (nothing is allocated).
     */
    public static boolean bloom() {
        Preset p = preset;
        return !BLOOM_FORCED_OFF && atLeastMedium(p) && isOn(Toggle.GLOW) && !ShadersIsolate.bloomOff();
    }

    /**
     * Phase 9 haze and the dimension looks (aerial haze, Nether and End, underwater fog; P2a): Medium and High, unless -Dpuremetal.shadersHaze=false or the
     * F3+K "haze off" mode. Off and Low: false.
     */
    public static boolean haze() {
        Preset p = preset;
        return !HAZE_FORCED_OFF && atLeastMedium(p) && isOn(Toggle.GLOW) && !ShadersIsolate.hazeOff();
    }

    private static final boolean SHADOWS_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersShadows"));

    /**
     * Voxel sun shadows, contact shadows and the relight (phase 4): Medium and High, unless -Dpuremetal.shadersShadows=false. Off and Low: false, so every
     * caller is one volatile read.
     */
    public static boolean shadows() {
        Preset p = preset;
        return !SHADOWS_FORCED_OFF && atLeastMedium(p) && isOn(Toggle.SHADOWS);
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
        return !CLOUDS_FORCED_OFF && atLeastMedium(preset) && isOn(Toggle.CLOUDS) && !ShadersIsolate.cloudsOff();
    }

    /** Phase 7 cloud shadows in the relight: with {@link #clouds()}, unless the F3+K "cloud shadows off" mode. */
    public static boolean cloudShadows() {
        return clouds() && isOn(Toggle.SHADOWS) && !ShadersIsolate.cloudShadowsOff();
    }

    private static final boolean WATER_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersWater"));

    /**
     * Phase 8 water (T + P1.5): Medium (waves, absorption, sky and cloud reflection, glint) and High (adds SSR), unless -Dpuremetal.shadersWater=false or the
     * F3+K "water off" mode (A/B). Off and Low: false (vanilla water, nothing is allocated, no terrain variant is used).
     */
    public static boolean water() {
        return !WATER_FORCED_OFF && atLeastMedium(preset) && isOn(Toggle.WATER) && !ShadersIsolate.waterOff();
    }

    /** Phase 8 screen space reflections on the water: High only. */
    public static boolean waterSsr() {
        return water() && (preset == Preset.HIGH || preset == Preset.ULTRA);
    }

    private static final boolean RIPPLES_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersRipples"));

    /** Ripples and wakes of swimming players, mobs and boats: High, finer on Ultra, unless -Dpuremetal.shadersRipples=false. */
    public static boolean waterRipples() {
        return !RIPPLES_FORCED_OFF && waterSsr();
    }

    private static final boolean REFLECTIVE_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersReflective"));

    /** Reflective Materials (metal and gem blocks mirror their surroundings): High and Ultra, unless -Dpuremetal.shadersReflective=false. */
    public static boolean reflections() {
        Preset p = preset;
        return !REFLECTIVE_FORCED_OFF && (p == Preset.HIGH || p == Preset.ULTRA) && isOn(Toggle.REFLECTIVE);
    }

    /** Phase 9 light shafts (P2a, overworld sun): Medium and High, unless -Dpuremetal.shadersShafts=false or the F3+K "shafts off" mode. */
    public static boolean shafts() {
        Preset p = preset;
        return !SHAFTS_FORCED_OFF && atLeastMedium(p) && isOn(Toggle.GLOW) && !ShadersIsolate.shaftsOff();
    }

    public static String label(final Preset value) {
        return switch (value) {
            case OFF -> "Off";
            case LOW -> "Low";
            case MEDIUM -> "Medium";
            case HIGH -> "High";
            case ULTRA -> "Ultra";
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
