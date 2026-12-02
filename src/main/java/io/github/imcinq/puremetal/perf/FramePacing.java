package io.github.imcinq.puremetal.perf;

import com.mojang.blaze3d.platform.FramerateLimitTracker;
import com.mojang.blaze3d.platform.Monitor;
import com.mojang.blaze3d.platform.VideoMode;
import com.mojang.blaze3d.platform.Window;
import io.github.imcinq.puremetal.scale.ScaleConfig;
import java.util.Properties;
import net.minecraft.client.Minecraft;

/**
 * Optional smooth frame pacing: with VSync on, each frame is scheduled one pacing interval (the display refresh, or an
 * integer multiple of it when capped at a clean divisor) after the previous shown frame, instead of going out the moment
 * it is ready, so frames reach the screen at an even rhythm. Non-divisor caps keep panel-refresh pacing so FPS is not
 * rounded down to the next divisor, and late frames are never delayed. Also tracks the expected display interval under
 * the active FPS cap so present stats only count genuine refresh slips as hitches.
 *
 * Off by default; toggled in Pure Metal's settings (stored as smoothFramePacing in config/puremetal.properties),
 * or forced at startup with -Dpuremetal.smoothFramePacing=true|false.
 *
 * Also holds High Refresh Boost (off by default and experimental, stored as highRefreshBoost): with VSync off on a display
 * of 200 Hz or more, each frame is shown as soon as it is ready instead of at the next refresh, which may tear.
 * -Dpuremetal.allowTearing=true|false decides that for the whole session instead, on any display.
 */
public final class FramePacing {
    private static final long REFRESH_RECHECK_NS = 1_000_000_000L;
    /** High Refresh Boost acts on displays of 200 Hz and up; surface_display_sync in the native code has the same limit. */
    private static final long BOOST_REFRESH_NS = 5_000_000L;
    /** Vanilla treats Max FPS 260 and above as unlimited. */
    private static final int UNLIMITED_FPS = 260;
    /** Skip scheduled future pacing below 20 FPS (e.g., 10 FPS iconified/AFK) so wake-up stays instant. */
    private static final int MIN_PACED_CAP_FPS = 20;
    /** -Dpuremetal.allowTearing: 1 (true) or 0 (false) for the whole session, -1 when it is not set or is anything else. */
    private static final int FORCED_TEARING = readForcedTearing();

    private static volatile boolean enabled = readEnabled();
    private static volatile boolean boost = saved("highRefreshBoost");

    private static long refreshNs;
    private static long pacingIntervalNs;
    private static long expectedIntervalNs;
    private static long refreshCheckedNs;
    private static long sentRefreshNs = -1L;
    private static long sentPacingIntervalNs = -1L;
    private static long sentExpectedIntervalNs = -1L;
    private static int sentPacing = -1;
    private static int sentBoost;

    private FramePacing() {
    }

    private static int readForcedTearing() {
        String property = System.getProperty("puremetal.allowTearing");
        if (property == null) {
            return -1;
        }
        String value = property.trim();
        return value.equalsIgnoreCase("true") ? 1 : value.equalsIgnoreCase("false") ? 0 : -1;
    }

    private static boolean readEnabled() {
        String property = System.getProperty("puremetal.smoothFramePacing");
        if (property != null) {
            return Boolean.parseBoolean(property.trim());
        }
        return saved("smoothFramePacing");
    }

    /** A missing key means off. */
    private static boolean saved(final String key) {
        Properties p = ScaleConfig.readProperties();
        return p != null && Boolean.parseBoolean(p.getProperty(key, "false").trim());
    }

    public static boolean enabled() {
        return enabled;
    }

    public static void setEnabled(final boolean value) {
        if (value == enabled) {
            return;
        }
        enabled = value;
        ScaleConfig.writeProperties(p -> p.setProperty("smoothFramePacing", Boolean.toString(value)));
    }

    public static boolean boostEnabled() {
        return boost;
    }

    public static void setBoostEnabled(final boolean value) {
        if (value == boost) {
            return;
        }
        boost = value;
        ScaleConfig.writeProperties(p -> p.setProperty("highRefreshBoost", Boolean.toString(value)));
    }

    /** True while -Dpuremetal.allowTearing is set: it decides instead of High Refresh Boost, so the toggle does nothing. */
    public static boolean boostForced() {
        return FORCED_TEARING >= 0;
    }

    /**
     * Render thread: the refresh rate the window really runs at, 0 when unknown. The exclusive fullscreen mode when one is set
     * (it can be slower than the desktop mode), else the display's current mode. getActiveVideoMode() alone is not enough:
     * SDL keeps the fullscreen mode after the window goes back to windowed. Shared with Auto Render Scale.
     */
    public static float activeRefreshHz(final Window window) {
        VideoMode mode;
        if (window.isExclusiveFullscreen()) {
            mode = window.getActiveVideoMode();
        } else {
            Monitor monitor = window.findBestMonitor();
            mode = monitor == null ? null : monitor.currentMode();
        }
        return mode == null ? 0.0F : mode.getRefreshRate();
    }

    /** The refresh rate last looked up by update(), rounded; 0 when unknown. */
    public static int refreshHz() {
        return refreshNs > 0L ? (int)Math.round(1.0e9 / refreshNs) : 0;
    }

    /** True when the window's display is fast enough for High Refresh Boost to act. Render thread. */
    public static boolean boostDisplay() {
        return refreshNs > 0L && refreshNs <= BOOST_REFRESH_NS;
    }

    /**
     * What the native surface does with VSync off: 1 never waits for the refresh, 0 always does, -1 (High Refresh Boost)
     * stops waiting on displays of 200 Hz and up.
     */
    public static int allowTearing() {
        return FORCED_TEARING >= 0 ? FORCED_TEARING : boost ? -1 : 0;
    }

    /**
     * Returns either the interval at which smooth frame pacing should schedule presents ({@code paceMode == true}) or the
     * maximum normal display gap before counting a hitch ({@code paceMode == false}), in nanoseconds.
     */
    private static long multipleForCap(final long refreshNs, final int fpsLimit, final boolean paceMode) {
        if (refreshNs <= 0L) {
            return 0L;
        }
        if (fpsLimit <= 0 || fpsLimit >= UNLIMITED_FPS) {
            return refreshNs;
        }
        long capNs = Math.round(1.0e9 / fpsLimit);
        if (capNs <= refreshNs) {
            return refreshNs;
        }
        double ratio = (double) capNs / refreshNs;
        long k = Math.max(1L, Math.round(ratio));
        boolean divisor = Math.abs(ratio - k) <= Math.min(0.025, 0.005 * k);
        if (divisor) {
            return paceMode && fpsLimit < MIN_PACED_CAP_FPS ? refreshNs : Math.multiplyExact(k, refreshNs);
        }
        if (paceMode) {
            return refreshNs;
        }
        return Math.multiplyExact(Math.max(1L, (long) Math.ceil(ratio - 1.0e-6)), refreshNs);
    }

    /** Target spacing for scheduled presents: an integer multiple of {@code refreshNs} for clean divisors {@code >= 20} FPS. */
    static long pacingIntervalNs(final long refreshNs, final int fpsLimit) {
        return multipleForCap(refreshNs, fpsLimit, true);
    }

    /** Expected display spacing under {@code fpsLimit}, used as the baseline before counting a dropped refresh as a hitch. */
    static long expectedIntervalNs(final long refreshNs, final int fpsLimit) {
        return multipleForCap(refreshNs, fpsLimit, false);
    }

    /**
     * Render thread, once per frame: the refresh interval of the window's display (looked up once a second), the pacing and
     * expected intervals under the active FPS limit (including Battery Saver and Faster World Generation), whether presents
     * are paced right now, and allowTearing(). Returns true when any of them changed, so the caller passes them to the
     * native surface.
     */
    public static boolean update(final boolean vsync) {
        long now = System.nanoTime();
        Minecraft mc = Minecraft.getInstance();
        if (refreshCheckedNs == 0L || now - refreshCheckedNs > REFRESH_RECHECK_NS) {
            refreshCheckedNs = now;
            float hz = activeRefreshHz(mc.getWindow());
            refreshNs = hz > 1.0F ? Math.round(1.0e9 / hz) : 0L;
        }
        FramerateLimitTracker tracker = mc.getFramerateLimitTracker();
        int limit = tracker == null ? UNLIMITED_FPS : tracker.getFramerateLimit();
        pacingIntervalNs = pacingIntervalNs(refreshNs, limit);
        expectedIntervalNs = expectedIntervalNs(refreshNs, limit);
        int pacing = enabled && vsync && refreshNs > 0L ? 1 : 0;
        int tearing = allowTearing();
        if (pacing == sentPacing && refreshNs == sentRefreshNs
            && pacingIntervalNs == sentPacingIntervalNs && expectedIntervalNs == sentExpectedIntervalNs
            && tearing == sentBoost) {
            return false;
        }
        sentPacing = pacing;
        sentRefreshNs = refreshNs;
        sentPacingIntervalNs = pacingIntervalNs;
        sentExpectedIntervalNs = expectedIntervalNs;
        sentBoost = tearing;
        return true;
    }

    public static long refreshNs() {
        return refreshNs;
    }

    public static long pacingIntervalNs() {
        return pacingIntervalNs;
    }

    public static long expectedIntervalNs() {
        return expectedIntervalNs;
    }

    public static int pacing() {
        return sentPacing;
    }
}
