package io.github.imcinq.puremetal.visual;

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
 * Persisted as {@code shaders=off|low|medium|high}, the Shader Style {@code shadersStyle=pure_metal|vibrant_visuals} and the toggles
 * {@code shadersShadows|shadersClouds|shadersWater|shadersGlow=on|off} in config/puremetal.properties, forced with
 * -Dpuremetal.shaders=off|low|medium|high (then the option is shown but greyed out). Changes apply live.
 */
public final class Shaders {
    public enum Preset {
        OFF, LOW, MEDIUM, HIGH, ULTRA
    }

    /** Shader Style: Pure Metal's own shaders at the preset's level, or Vibrant Visuals (whatever the preset; the menus hide the preset then). */
    public enum Style {
        PURE_METAL,
        /** Vibrant Visuals (docs/VIBRANT_VISUALS.md): Pure Metal's own effects are off at every preset, Vibrant Visuals draws the world. */
        VIBRANT_VISUALS
    }

    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    private static final String PROPERTY = "puremetal.shaders";
    private static final boolean FORCED = System.getProperty(PROPERTY) != null;

    /** The four toggles under the preset. Each is on or off; Off and Low ignore them. */
    public enum Toggle {
        SHADOWS("shadersShadows"), CLOUDS("shadersClouds"), WATER("shadersWater"), GLOW("shadersGlow");

        final String key;

        Toggle(final String key) {
            this.key = key;
        }
    }

    /**
     * Waving Leaves (Shaders 1.0.0): Off, Leaves (leaf blocks sway) or Leaves + Plants (also grass, flowers, crops, saplings, ferns and tall plants, tops
     * only). One well tuned strength, no strength option. Persisted as {@code shadersWaving=off|leaves|plants}. Needs Shaders Low or higher.
     */
    public enum Wave {
        OFF, LEAVES, PLANTS
    }

    /** Why a toggle is greyed out: the preset is Off or Low, the Shader Style is Vibrant Visuals, a -Dpuremetal.shaders* flag forces it off, or water needs the Metal renderer. */
    public enum Blocked {
        NONE, PRESET, STYLE, DEBUG, METAL
    }

    private static volatile Preset preset = readPreset();
    private static volatile int toggleBits = bitsFrom(ScaleConfig.readProperties(), preset);
    private static volatile Wave wave = waveFrom(ScaleConfig.readProperties(), preset);
    private static volatile Style style = styleFrom(ScaleConfig.readProperties());
    private static volatile long generation;

    /** The runtime water gate (ShaderPasses): MetalUpscaler.active(). A seam so the offline test can stub it. */
    static java.util.function.BooleanSupplier metalActive = () -> io.github.imcinq.puremetal.backend.MetalUpscaler.active();

    /** Where settings are written. Tests replace it so they never touch the real settings file. */
    static Consumer<Consumer<Properties>> writer = ScaleConfig::writeProperties;

    private Shaders() {
    }

    /** What a preset sets one toggle to: Off and Low all off; Medium all on except Glow; High and Ultra all on. */
    public static boolean presetDefault(final Preset value, final Toggle toggle) {
        return atLeastMedium(value) && !(value == Preset.MEDIUM && toggle == Toggle.GLOW);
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

    /** What a preset sets Waving Leaves to: Leaves + Plants from Low upward, Off with Shaders Off (where the option is greyed out). */
    public static Wave waveDefault(final Preset value) {
        return value == Preset.OFF ? Wave.OFF : Wave.PLANTS;
    }

    /** The Waving Leaves value saved in {@code p} for {@code value}; a missing or bad key takes the preset default. */
    static Wave waveFrom(final Properties p, final Preset value) {
        Wave result = waveDefault(value);
        String saved = p == null ? null : p.getProperty(WAVE_KEY);
        if (saved != null) {
            String v = saved.trim().toLowerCase(Locale.ROOT);
            for (Wave candidate : Wave.values()) {
                if (candidate.name().toLowerCase(Locale.ROOT).equals(v)) {
                    result = candidate;
                }
            }
        }
        return result;
    }

    static final String WAVE_KEY = "shadersWaving";

    static void storeWave(final Properties p, final Wave value) {
        p.setProperty(WAVE_KEY, value.name().toLowerCase(Locale.ROOT));
    }

    /** Writes the preset and the four toggles into {@code p}, the way the settings file keeps them. */
    static void store(final Properties p, final Preset value, final int bits) {
        p.setProperty("shaders", value.name().toLowerCase(Locale.ROOT));
        storeToggles(p, bits);
    }

    /** Writes only the toggle keys. A dev flag may force the preset, so a toggle change must not rewrite the saved preset. */
    static void storeToggles(final Properties p, final int bits) {
        for (Toggle toggle : Toggle.values()) {
            p.setProperty(toggle.key, onIn(bits, toggle) ? "on" : "off");
        }
    }

    private static void persist(final Preset value, final int bits, final Wave waving) {
        writer.accept(p -> {
            store(p, value, bits);
            storeWave(p, waving);
        });
    }

    static final String STYLE_KEY = "shadersStyle";

    /** The Shader Style saved in {@code p}; a missing or bad key is Pure Metal. */
    static Style styleFrom(final Properties p) {
        String saved = p == null ? null : p.getProperty(STYLE_KEY);
        return saved != null && saved.trim().equalsIgnoreCase("vibrant_visuals") ? Style.VIBRANT_VISUALS : Style.PURE_METAL;
    }

    /** Sodium Apply: the preset and toggle edits of one Apply, saved together by {@link #commitStaged()} after every setter has run. */
    private static Preset stagedPreset;
    private static Style stagedStyle;
    private static final Boolean[] STAGED_TOGGLES = new Boolean[Toggle.values().length];
    private static Wave stagedWave;

    /** Sodium's preset setter: staged until {@link #commitStaged()}. */
    public static void stagePreset(final Preset value) {
        synchronized (Shaders.class) {
            stagedPreset = value;
        }
    }

    /** Sodium's Shader Style setter: staged until {@link #commitStaged()}. */
    public static void stageStyle(final Style value) {
        synchronized (Shaders.class) {
            stagedStyle = value;
        }
    }

    /** Sodium's toggle setter: staged until {@link #commitStaged()}. */
    public static void stageToggle(final Toggle toggle, final boolean on) {
        synchronized (Shaders.class) {
            STAGED_TOGGLES[toggle.ordinal()] = on;
        }
    }

    /** Sodium's Waving Leaves setter: staged until {@link #commitStaged()}. */
    public static void stageWave(final Wave value) {
        synchronized (Shaders.class) {
            stagedWave = value;
        }
    }

    /**
     * Sodium calls this once per Apply, after all option setters (its storage handler's afterSave). The preset reset runs first, then the
     * explicit toggle edits, so one Apply saves exactly what the player chose, whatever order the setters ran in.
     */
    public static void commitStaged() {
        final Preset preset;
        final Style style;
        final Boolean[] toggles;
        final Wave waving;
        synchronized (Shaders.class) {
            style = stagedStyle;
            stagedStyle = null;
            waving = stagedWave;
            stagedWave = null;
            preset = stagedPreset;
            stagedPreset = null;
            toggles = STAGED_TOGGLES.clone();
            Arrays.fill(STAGED_TOGGLES, null);
        }
        if (preset != null) {
            setPreset(preset);
        }
        if (style != null) {
            setStyle(style);
        }
        for (Toggle toggle : Toggle.values()) {
            Boolean on = toggles[toggle.ordinal()];
            if (on != null) {
                setToggle(toggle, on);
            }
        }
        if (waving != null) {
            setWave(waving);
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

    public static Style style() {
        return style;
    }

    /** Sets the Shader Style, saves it and bumps {@link #generation()}. The preset and the toggles keep their values. */
    public static void setStyle(final Style value) {
        if (value == null || ScaleConfig.benchLocked()) {
            return;
        }
        synchronized (Shaders.class) {
            if (value == style) {
                return;
            }
            style = value;
            generation++;
        }
        writer.accept(p -> p.setProperty(STYLE_KEY, value.name().toLowerCase(Locale.ROOT)));
    }

    /** The preset Pure Metal's own effects run at: Off while Vibrant Visuals draws the world. */
    private static Preset effects() {
        return style == Style.VIBRANT_VISUALS ? Preset.OFF : preset;
    }

    /** Choosing a different preset also sets the four toggles to that preset's defaults. Choosing the same preset changes nothing. */
    public static void setPreset(final Preset value) {
        if (value == null || FORCED || ScaleConfig.benchLocked()) {
            return;
        }
        final int bits;
        final Wave waving;
        synchronized (Shaders.class) {
            if (value == preset) {
                return;
            }
            preset = value;
            toggleBits = defaultBits(value);
            wave = waveDefault(value);
            generation++;
            bits = toggleBits;
            waving = wave;
        }
        persist(value, bits, waving);
    }

    /** Replaces the preset and toggle bits for the isolated cost benchmark without saving any value. */
    public static synchronized void setBenchPreset(final Preset value, final boolean allMediumToggles, final Toggle disabled) {
        int bits = allMediumToggles ? (1 << Toggle.values().length) - 1 : defaultBits(value);
        if (disabled != null) bits &= ~bit(disabled);
        preset = value;
        toggleBits = bits;
        wave = waveDefault(value);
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
        return switch (effects()) {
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

    /** The saved Waving Leaves value (what the option shows). The effect reads {@link #waveMode()}. */
    public static Wave wave() {
        return wave;
    }

    /** Sets Waving Leaves, saves it and bumps {@link #generation()}. Ignored while Shaders is Off (the option is greyed out there). */
    public static void setWave(final Wave value) {
        if (value == null || ScaleConfig.benchLocked()) {
            return;
        }
        synchronized (Shaders.class) {
            if (value == wave) {
                return;
            }
            wave = value;
            generation++;
        }
        writer.accept(p -> storeWave(p, value));
    }

    private static final boolean WAVE_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersWaving"));

    /** Why Waving Leaves is greyed out with {@code value} as the preset: Shaders Off, a -Dpuremetal.shadersWaving=false flag, or no Metal renderer. */
    public static Blocked waveBlocked(final Preset value) {
        if (value == Preset.OFF) {
            return Blocked.PRESET;
        }
        if (WAVE_FORCED_OFF) {
            return Blocked.DEBUG;
        }
        return metalActive.getAsBoolean() ? Blocked.NONE : Blocked.METAL;
    }

    /** {@link #waveBlocked(Preset)}, or STYLE while the Shader Style is Vibrant Visuals. */
    public static Blocked waveBlocked(final Style style, final Preset value) {
        return style == Style.VIBRANT_VISUALS ? Blocked.STYLE : waveBlocked(value);
    }

    /** {@link #waveBlocked(Style, Preset)} for the live style and preset. */
    public static Blocked waveBlocked() {
        return waveBlocked(style, preset);
    }

    /**
     * The Waving Leaves mode the terrain draws with: Off with Shaders Off (no variant is ever asked for, nothing runs), with the debug flag, or when the player
     * chose Off. Two volatile reads.
     */
    public static Wave waveMode() {
        return effects() == Preset.OFF || WAVE_FORCED_OFF ? Wave.OFF : wave;
    }

    /** The label of one Waving Leaves value (Sodium page and vanilla screen). */
    public static String waveLabel(final Wave value) {
        return switch (value) {
            case OFF -> "Off";
            case LEAVES -> "Leaves";
            case PLANTS -> "Leaves + Plants";
        };
    }

    /** Why the toggle is greyed out with {@code value} as the preset, or NONE. */
    public static Blocked blocked(final Toggle toggle, final Preset value) {
        if (value == Preset.OFF || value == Preset.LOW) {
            return Blocked.PRESET;
        }
        boolean forcedOff = switch (toggle) {
            case SHADOWS -> SHADOWS_FORCED_OFF && AO_FORCED_OFF;
            case CLOUDS -> CLOUDS_FORCED_OFF;
            case WATER -> WATER_FORCED_OFF;
            case GLOW -> BLOOM_FORCED_OFF && HAZE_FORCED_OFF && SHAFTS_FORCED_OFF;
        };
        if (forcedOff) {
            return Blocked.DEBUG;
        }
        if (toggle == Toggle.WATER && !metalActive.getAsBoolean()) {
            return Blocked.METAL;
        }
        return Blocked.NONE;
    }

    /** {@link #blocked(Toggle, Preset)}, or STYLE while the Shader Style is Vibrant Visuals. */
    public static Blocked blocked(final Toggle toggle, final Style style, final Preset value) {
        return style == Style.VIBRANT_VISUALS ? Blocked.STYLE : blocked(toggle, value);
    }

    /** {@link #blocked(Toggle, Style, Preset)} for the live style and preset. */
    public static Blocked blocked(final Toggle toggle) {
        return blocked(toggle, style, preset);
    }

    /** The Vibrant Visuals shader runs instead of Pure Metal's own effects (Shader Style Vibrant Visuals). One volatile read. */
    public static boolean vibrantVisuals() {
        return style == Style.VIBRANT_VISUALS;
    }

    /** Increments on every change so renderers can reset their history. */
    public static long generation() {
        return generation;
    }

    /** Corner shadows (ambient occlusion). Low always; Medium and High follow the Shader Shadows toggle. */
    public static boolean ao() {
        Preset p = effects();
        return p == Preset.LOW || (p != Preset.OFF && isOn(Toggle.SHADOWS));
    }

    private static final boolean HAZE_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersHaze"));
    private static final boolean SHAFTS_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersShafts"));
    private static final boolean BLOOM_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersBloom"));

    /**
     * Phase 9 bloom (P2a): Medium and High, unless -Dpuremetal.shadersBloom=false or the F3+K "bloom off" mode (A/B). Off and Low: false (nothing is allocated).
     */
    public static boolean bloom() {
        Preset p = effects();
        return !BLOOM_FORCED_OFF && atLeastMedium(p) && isOn(Toggle.GLOW) && !ShadersIsolate.bloomOff();
    }

    /**
     * Phase 9 haze and the dimension looks (aerial haze, Nether and End, underwater fog; P2a): Medium and High, unless -Dpuremetal.shadersHaze=false or the
     * F3+K "haze off" mode. Off and Low: false.
     */
    public static boolean haze() {
        Preset p = effects();
        return !HAZE_FORCED_OFF && atLeastMedium(p) && isOn(Toggle.GLOW) && !ShadersIsolate.hazeOff();
    }

    private static final boolean SHADOWS_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersShadows"));

    /**
     * Voxel sun shadows, contact shadows and the relight (phase 4): Medium and High, unless -Dpuremetal.shadersShadows=false. Off and Low: false, so every
     * caller is one volatile read.
     */
    public static boolean shadows() {
        Preset p = effects();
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
        return !SKY_FORCED_OFF && effects() != Preset.OFF;
    }

    /**
     * The phase 6 grading of the P2b resolve (white balance, saturation, shade tint, tone curve): Low, Medium and High, unless -Dpuremetal.shadersGrading=false or the
     * F3+K "grading off" mode (A/B). Off: false (and the resolve does not run at all).
     */
    public static boolean grading() {
        return !GRADING_FORCED_OFF && effects() != Preset.OFF && !ShadersIsolate.gradingOff();
    }

    private static final boolean CLOUDS_FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersClouds"));

    /**
     * Phase 7 volumetric clouds (P1, after the sun pass): Medium and High, unless -Dpuremetal.shadersClouds=false or the F3+K "clouds off" mode (A/B). Off and Low:
     * false (the vanilla clouds stay, nothing is allocated).
     */
    public static boolean clouds() {
        return !CLOUDS_FORCED_OFF && atLeastMedium(effects()) && isOn(Toggle.CLOUDS) && !ShadersIsolate.cloudsOff();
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
        return !WATER_FORCED_OFF && atLeastMedium(effects()) && isOn(Toggle.WATER) && !ShadersIsolate.waterOff();
    }

    /** Phase 8 screen space reflections on the water: High only. */
    public static boolean waterSsr() {
        return water() && (preset == Preset.HIGH || preset == Preset.ULTRA);
    }

    /** Phase 9 light shafts (P2a, overworld sun): Medium and High, unless -Dpuremetal.shadersShafts=false or the F3+K "shafts off" mode. */
    public static boolean shafts() {
        Preset p = effects();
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
        String shaders = "Shaders: " + (style == Style.VIBRANT_VISUALS ? "Vibrant Visuals" : label(preset));
        String line = voxels == null ? shaders : shaders + " | " + voxels;
        String isolate = ShadersIsolate.debugText();
        return isolate == null ? line : line + " | " + isolate;
    }
}
