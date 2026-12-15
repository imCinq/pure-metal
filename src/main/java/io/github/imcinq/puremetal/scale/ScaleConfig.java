package io.github.imcinq.puremetal.scale;

import io.github.imcinq.puremetal.ModPlatform;
import io.github.imcinq.puremetal.Redact;
import com.mojang.blaze3d.platform.Window;
import java.io.IOException;
import java.io.Reader;
import java.io.Writer;
import java.nio.file.AtomicMoveNotSupportedException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.util.Locale;
import java.util.Properties;
import java.util.function.Consumer;
import net.minecraft.client.Minecraft;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/** Render-scale settings, stored in config/puremetal.properties. */
public final class ScaleConfig {
    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    private static final Path FILE = ModPlatform.get().configDir().resolve("puremetal.properties");
    public static final int MIN_SCALE = 50;
    public static final int MAX_SCALE = 100;

    /** METALFX is MetalFX Spatial (the name predates the temporal scaler and stays so saved settings keep working). */
    public enum Upscaler {
        METALFX,
        BILINEAR,
        TEMPORAL
    }

    /** MetalFX Temporal output on a large 1x display: half the screen (fast, softer) or the full screen (sharp, costs more). */
    public enum OutputSize {
        HALF,
        FULL
    }

    public enum ColorSpace {
        SRGB,
        DISPLAY_P3
    }

    private static ColorSpace colorSpace = ColorSpace.SRGB;

    public static ColorSpace colorSpace() {
        return colorSpace;
    }

    public static void setColorSpace(final ColorSpace value) {
        if (value != colorSpace) {
            colorSpace = value;
            writeProperties(p -> p.setProperty("colorSpace", value.name()));
        }
    }

    public enum Sharpening {
        OFF(0.0F),
        LOW(0.35F),
        HIGH(1.0F);

        public final float amount;

        Sharpening(final float amount) {
            this.amount = amount;
        }
    }

    private static int scale = MAX_SCALE;
    /** Session-only scale (benchmarks); never saved. 0 = none. */
    private static int transientScale;
    /** Auto Render Scale (saved as renderScaleAuto): {@link AutoScale} picks the scale, the saved one waits underneath. */
    private static boolean autoScale;
    /** The step Auto Render Scale picked; session-only. */
    private static int autoStep = MAX_SCALE;
    private static Upscaler upscaler = Upscaler.BILINEAR;
    private static Sharpening sharpening = Sharpening.LOW;
    /**
     * Config-only (temporalOutputScale in puremetal.properties, a number from 0.5 to 1 or "auto"): MetalFX Temporal writes
     * this fraction of the screen size and a plain bilinear pass stretches it up, which costs much less on high-resolution
     * displays (the scaler's cost follows its output pixels). Render Scale then applies to that output size, so the world is
     * drawn at scale x this fraction. 0 = auto: the logical-point size on a HiDPI display, on a 1x display
     * above {@link #LARGE_1X_PIXELS} the player's Output Size (half by default), full size otherwise.
     */
    private static float temporalOutputScale;
    /** Player choice (temporalOutputSize in puremetal.properties), only used on a 1x display above {@link #LARGE_1X_PIXELS}. */
    private static OutputSize outputSize = OutputSize.HALF;

    /** What runs and the Temporal output fraction, fixed per frame by {@link #refreshEffective} so every use in a frame agrees. */
    private static Upscaler effective;
    private static float outputScaleNow;

    static {
        load();
        effective = upscaler;
    }

    private ScaleConfig() {
    }

    public static int scale() {
        // While the bench or the profiler blocks Auto Render Scale, the saved scale applies so measurements match the player's setting.
        return transientScale != 0 ? transientScale : autoActive() ? autoStep : scale;
    }

    /** The scale the player chose (what the slider shows), whatever Auto Render Scale or a benchmark uses right now. */
    public static int savedScale() {
        return scale;
    }

    public static boolean autoScale() {
        return autoScale;
    }

    /** Auto is on and actually drives the scale (the bench and profiler keep the saved one). */
    public static boolean autoActive() {
        return autoScale && !AutoScale.BLOCKED;
    }

    /** Keeps the temporal scaler warm across 100% steps while Auto Render Scale (or a multi-scale bench) drives the scale. */
    static boolean keepTemporalWarm() {
        return effectiveUpscaler() == Upscaler.TEMPORAL && (autoActive() || transientScale != 0);
    }

    /** True in the player benchmark jar: the settings it forces cannot be changed or saved during the run, so options.txt-style persistence of forced values is impossible. */
    public static boolean benchLocked() {
        return Boolean.getBoolean("puremetal.userBench");
    }

    public static void setAutoScale(final boolean value) {
        if (benchLocked()) {
            return;
        }
        if (value == autoScale) {
            return;
        }
        int before = scale();
        autoScale = value;
        autoStep = MAX_SCALE;
        AutoScale.restart();
        if (scale() != before) {
            RenderScale.markDirty();
        }
        writeProperties(p -> p.setProperty("renderScaleAuto", Boolean.toString(value)));
    }

    /** Auto Render Scale's pick; never saved. */
    static void setAutoStep(final int percent) {
        int before = scale();
        autoStep = Math.clamp(percent, MIN_SCALE, MAX_SCALE);
        if (scale() != before) {
            RenderScale.markDirty();
        }
    }

    /** The fraction of the screen size MetalFX Temporal writes (1 = full). */
    public static float temporalOutputScale() {
        return outputScaleNow > 0.0F ? outputScaleNow : computeOutputScale();
    }

    private static float backingDensity() {
        Window window = Minecraft.getInstance().getWindow();
        return window.getScreenWidth() > 0 ? (float)window.getWidth() / window.getScreenWidth() : 1.0F;
    }

    /** True when the current display is HiDPI / Retina (backing scale >= 1.5x). */
    public static boolean isRetinaDisplay() {
        return backingDensity() >= 1.5F;
    }

    private static float computeOutputScale() {
        if (temporalOutputScale > 0.0F) {
            return temporalOutputScale;
        }
        float density = backingDensity();
        if (density >= 1.5F) {
            return Math.max(1.0F / density, 0.5F);
        }
        // A large 1x display (a 4K monitor without HiDPI): full-size Temporal output can cost more than 50% Render Scale saves
        // (M5 at 2940x1846, Shaders off: Temporal 50% full output 5.07 ms vs native 3.42 ms vs half output 2.11 ms; Shaders Ultra:
        // 8.73 vs 15.28 vs 4.03 ms). So the player picks: Half (default) or Full.
        return large1xDisplay() && outputSize == OutputSize.HALF ? 0.5F : 1.0F;
    }

    private static boolean large1xDisplay() {
        Window window = Minecraft.getInstance().getWindow();
        return (long)window.getWidth() * window.getHeight() > LARGE_1X_PIXELS;
    }

    /** True when the MetalFX Output Size option applies: a 1x display above {@link #LARGE_1X_PIXELS} and no hand-set temporalOutputScale. */
    public static boolean outputSizeChoiceAvailable() {
        return temporalOutputScale <= 0.0F && backingDensity() < 1.5F && large1xDisplay();
    }

    /**
     * For pages built once per session (Sodium): also true when the window is small but its 1x monitor is large, so a game
     * started windowed on a 4K monitor still lists the option after going fullscreen.
     */
    public static boolean outputSizeChoiceOnMonitor() {
        if (outputSizeChoiceAvailable()) {
            return true;
        }
        if (temporalOutputScale > 0.0F || backingDensity() >= 1.5F) {
            return false;
        }
        com.mojang.blaze3d.platform.Monitor monitor = Minecraft.getInstance().getWindow().findBestMonitor();
        if (monitor == null) {
            return false;
        }
        com.mojang.blaze3d.platform.VideoMode mode = monitor.currentMode();
        return (long)mode.getWidth() * mode.getHeight() > LARGE_1X_PIXELS;
    }

    public static OutputSize outputSize() {
        return outputSize;
    }

    public static void setOutputSize(final OutputSize value) {
        if (benchLocked() || value == outputSize) {
            return;
        }
        outputSize = value;
        refreshEffective();
        RenderScale.resetNativeAaFallback();
        RenderScale.markDirty();
        writeProperties(p -> p.setProperty("temporalOutputSize", value.name()));
    }

    /** Above this many pixels a 1x display gets half-size Temporal output (3840x2160 is 8.3 M, 2560x1440 3.7 M, 3440x1440 4.95 M). */
    private static final long LARGE_1X_PIXELS = 5_000_000L;

    /** True when 1:1 MetalFX Temporal at 100% outputs at full screen resolution (non-Retina up to LARGE_1X_PIXELS or with Output Size Full, or temporalOutputScale=1). */
    public static boolean nativeAaEligible() {
        return !benchLocked() && temporalOutputScale() >= 0.999F;
    }

    /** True when 100% Render Scale should run MetalFX Temporal at 1:1 for anti-aliasing. */
    public static boolean nativeAaActive() {
        return scale() >= MAX_SCALE && effectiveUpscaler() == Upscaler.TEMPORAL && nativeAaEligible() && TemporalUpscaler.nativeAaSupported();
    }

    /** The world's size as a fraction of the screen's at this render scale, given what actually runs. */
    public static float worldFraction(final int percent) {
        return percent / 100.0F * (effectiveUpscaler() == Upscaler.TEMPORAL ? temporalOutputScale() : 1.0F);
    }

    public static Upscaler upscaler() {
        return upscaler;
    }

    /** What actually runs: Temporal falls back to Bilinear while it is unavailable (shader pack active, unsupported Mac). */
    public static Upscaler effectiveUpscaler() {
        return effective;
    }

    /** Re-evaluates what runs (shader pack toggles, MetalFX turning itself off, the display's density). True if it changed. */
    static boolean refreshEffective() {
        Upscaler now = upscaler == Upscaler.TEMPORAL && TemporalUpscaler.unavailableReason() != null ? Upscaler.BILINEAR : upscaler;
        float output = computeOutputScale();
        boolean changed = now != effective || output != outputScaleNow;
        effective = now;
        outputScaleNow = output;
        return changed;
    }

    public static Sharpening sharpening() {
        return sharpening;
    }

    public static void setScale(final int value) {
        if (benchLocked()) {
            return;
        }
        int clamped = Math.clamp(value, MIN_SCALE, MAX_SCALE);
        // Compare what is drawn, not only the saved value: clearing a benchmark's scale can change it on its own.
        int before = scale();
        transientScale = 0;
        boolean changed = clamped != scale;
        scale = clamped;
        if (scale() != before) {
            RenderScale.markDirty();
        }
        if (changed) {
            save();
        }
    }

    /** Changes the scale for this session only (benchmarks), without saving it. */
    public static void setScaleTransient(final int value) {
        int before = scale();
        int clamped = Math.clamp(value, MIN_SCALE, MAX_SCALE);
        transientScale = clamped;
        if (clamped != before) {
            RenderScale.markDirty();
        }
    }

    public static void setUpscaler(final Upscaler value) {
        if (benchLocked()) {
            return;
        }
        if (value != upscaler) {
            upscaler = value;
            refreshEffective();
            RenderScale.resetNativeAaFallback();
            RenderScale.markDirty();
            save();
        }
    }

    private static void load() {
        try {
            loadFile();
        } finally {
            if (Boolean.getBoolean("puremetal.userBench")) {
                // Player benchmark jar: Native scale with Auto Render Scale off, in memory only (no setter runs, so nothing is saved).
                scale = MAX_SCALE;
                autoScale = false;
            }
        }
    }

    private static void loadFile() {
        Properties p = readProperties();
        if (p == null) {
            return;
        }
        // Each key stands alone: a bad value falls back to its own default and leaves the others as written.
        int newScale = MAX_SCALE;
        String value = p.getProperty("renderScale");
        if (value != null) {
            try {
                newScale = Math.clamp(Integer.parseInt(value.trim()), MIN_SCALE, MAX_SCALE);
            } catch (NumberFormatException e) {
                LOGGER.warn("Pure Metal: invalid renderScale '{}' in {}, using {}", value, FILE.getFileName(), newScale);
            }
        }
        Upscaler newUpscaler = parseEnum(p, "upscaler", Upscaler.class, Upscaler.BILINEAR);
        Sharpening newSharpening = parseEnum(p, "sharpening", Sharpening.class, Sharpening.LOW);
        OutputSize newOutputSize = parseEnum(p, "temporalOutputSize", OutputSize.class, OutputSize.HALF);
        float newOutputScale = 0.0F;
        value = p.getProperty("temporalOutputScale");
        if (value != null && !value.isBlank() && !value.trim().equalsIgnoreCase("auto")) {
            try {
                float parsed = Float.parseFloat(value.trim());
                if (!Float.isFinite(parsed)) {
                    throw new NumberFormatException(value);
                }
                newOutputScale = parsed == 0.0F ? 0.0F : Math.clamp(parsed, 0.5F, 1.0F);
            } catch (NumberFormatException e) {
                LOGGER.warn("Pure Metal: invalid temporalOutputScale '{}' in {}, using auto", value, FILE.getFileName());
            }
        }
        scale = newScale;
        autoScale = Boolean.parseBoolean(p.getProperty("renderScaleAuto", "false").trim());
        upscaler = newUpscaler;
        sharpening = newSharpening;
        temporalOutputScale = newOutputScale;
        outputSize = newOutputSize;
        colorSpace = parseEnum(p, "colorSpace", ColorSpace.class, ColorSpace.SRGB);
    }

    private static <E extends Enum<E>> E parseEnum(final Properties p, final String key, final Class<E> type, final E fallback) {
        String value = p.getProperty(key);
        if (value == null) {
            return fallback;
        }
        try {
            return Enum.valueOf(type, value.trim().toUpperCase(Locale.ROOT));
        } catch (IllegalArgumentException e) {
            LOGGER.warn("Pure Metal: invalid {} '{}' in {}, using {}", key, value, FILE.getFileName(), fallback);
            return fallback;
        }
    }

    /** The settings file, or null if it is missing or unreadable. Shared with the terrain LOD settings. */
    public static Properties readProperties() {
        if (!Files.isRegularFile(FILE)) {
            return null;
        }
        Properties p = new Properties();
        try (Reader in = Files.newBufferedReader(FILE)) {
            p.load(in);
            return p;
        } catch (IOException | IllegalArgumentException e) {
            LOGGER.warn("Pure Metal: could not read {}: {}", FILE.getFileName(), Redact.error(e));
            return null;
        }
    }

    /** Rewrites the settings file, keeping keys owned by other settings. */
    public static synchronized void writeProperties(final Consumer<Properties> update) {
        Properties p = readProperties();
        if (p == null) {
            if (Files.exists(FILE) && !unparseable()) {
                LOGGER.warn("Pure Metal: not saving {} because it could not be read right now", FILE.getFileName());
                return;
            }
            if (Files.exists(FILE)) {
                // Unreadable (for example a broken unicode escape): keep it beside the new file instead of refusing every save, which
                // made changes look applied but revert at the next launch. Settings it held are already at their defaults in memory.
                Path broken = FILE.resolveSibling(FILE.getFileName() + ".broken-" + System.currentTimeMillis()); // never replaces an older backup
                try {
                    Files.move(FILE, broken, StandardCopyOption.REPLACE_EXISTING);
                    LOGGER.warn("Pure Metal: {} could not be read; moved it to {} and saving fresh settings", FILE.getFileName(), broken.getFileName());
                } catch (IOException e) {
                    LOGGER.warn("Pure Metal: not saving {} because the existing file could not be read or moved: {}", FILE.getFileName(), Redact.error(e));
                    return;
                }
            }
            p = new Properties();
        }
        update.accept(p);
        Path tmp = null;
        try {
            Path parent = FILE.toAbsolutePath().getParent();
            if (parent != null) {
                Files.createDirectories(parent);
            }
            tmp = Files.createTempFile(parent, "puremetal", ".tmp");
            try (Writer out = Files.newBufferedWriter(tmp)) {
                p.store(out, "Pure Metal settings");
            }
            try {
                Files.move(tmp, FILE, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE);
            } catch (AtomicMoveNotSupportedException e) {
                Files.move(tmp, FILE, StandardCopyOption.REPLACE_EXISTING);
            }
        } catch (IOException e) {
            LOGGER.warn("Pure Metal: could not save {}: {}", FILE.getFileName(), Redact.error(e));
            if (tmp != null) {
                try {
                    Files.deleteIfExists(tmp);
                } catch (IOException ignored) {
                }
            }
        }
    }

    /** True only when the file's text cannot be parsed; a passing I/O error must not reset the settings. */
    private static boolean unparseable() {
        try (Reader in = Files.newBufferedReader(FILE)) {
            new Properties().load(in);
            return false;
        } catch (IllegalArgumentException | java.nio.charset.CharacterCodingException e) {
            return true; // broken escape, or bytes that are not UTF-8
        } catch (IOException e) {
            return false;
        }
    }

    private static void save() {
        writeProperties(p -> {
            p.setProperty("renderScale", Integer.toString(scale));
            p.setProperty("upscaler", upscaler.name());
            p.setProperty("sharpening", sharpening.name());
        });
    }
}
