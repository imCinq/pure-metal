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
 * Also holds Allow Tearing (off by default and experimental, stored as allowTearing): with VSync off, each frame is shown
 * as soon as it is ready instead of at the next refresh, which may tear.
 * -Dpuremetal.allowTearing=true|false decides that for the whole session instead.
 */
public final class FramePacing {
    private static final long REFRESH_RECHECK_NS = 1_000_000_000L;
    /** Vanilla treats Max FPS 260 and above as unlimited. */
    private static final int UNLIMITED_FPS = 260;
    /** Skip scheduled future pacing below 20 FPS (e.g., 10 FPS iconified/AFK) so wake-up stays instant. */
    private static final int MIN_PACED_CAP_FPS = 20;
    /** -Dpuremetal.allowTearing: 1 (true) or 0 (false) for the whole session, -1 when it is not set or is anything else. */
    private static final int FORCED_TEARING = readForcedTearing();

    private static volatile boolean enabled = readEnabled();
    /** Up to 1.4.2 this was High Refresh Boost, for displays of 200 Hz and up only; whoever had it on keeps it. */
    private static volatile boolean tearing = saved(hasSaved("allowTearing") ? "allowTearing" : "highRefreshBoost");

    private static long refreshNs;
    private static long pacingIntervalNs;
    private static long expectedIntervalNs;
    private static long refreshCheckedNs;
    private static long sentRefreshNs = -1L;
    private static long sentPacingIntervalNs = -1L;
    private static long sentExpectedIntervalNs = -1L;
    private static int sentPacing = -1;
    private static int sentTearing;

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

    private static boolean hasSaved(final String key) {
        Properties p = ScaleConfig.readProperties();
        return p != null && p.getProperty(key) != null;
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

    public static boolean tearingEnabled() {
        return tearing;
    }

    public static void setTearingEnabled(final boolean value) {
        if (value == tearing) {
            return;
        }
        tearing = value;
        ScaleConfig.writeProperties(p -> p.setProperty("allowTearing", Boolean.toString(value)));
    }

    /** True while -Dpuremetal.allowTearing is set: it decides instead of the setting, so the toggle does nothing. */
    public static boolean tearingForced() {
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

    /**
     * What the native surface does with VSync off: 1 never waits for the refresh, 0 always does.
     */
    public static int allowTearing() {
        return FORCED_TEARING >= 0 ? FORCED_TEARING : tearing ? 1 : 0;
    }

    /**
     * Returns the target frame-time ratio (cap / refresh), {@code 1.0} when unlimited or at/above refresh, or
     * {@code 0.0} when {@code refreshNs} is unknown.
     */
    private static double capToRefreshRatio(final long refreshNs, final int fpsLimit) {
        if (refreshNs <= 0L) {
            return 0.0;
        }
        if (fpsLimit <= 0 || fpsLimit >= UNLIMITED_FPS) {
            return 1.0;
        }
        long capNs = Math.round(1.0e9 / fpsLimit);
        return capNs <= refreshNs ? 1.0 : (double) capNs / refreshNs;
    }

    /** Target spacing for scheduled presents: an integer multiple of {@code refreshNs} for clean divisors {@code >= 20} FPS. */
    static long pacingIntervalNs(final long refreshNs, final int fpsLimit) {
        double ratio = capToRefreshRatio(refreshNs, fpsLimit);
        if (ratio <= 0.0) {
            return 0L;
        }
        if (ratio <= 1.0 || fpsLimit < MIN_PACED_CAP_FPS) {
            return refreshNs;
        }
        long k = Math.max(1L, Math.round(ratio));
        boolean divisor = Math.abs(ratio - k) <= Math.min(0.025, 0.005 * k);
        return divisor ? Math.multiplyExact(k, refreshNs) : refreshNs;
    }

    /**
     * Expected display spacing under {@code fpsLimit}, used as the baseline before counting a dropped refresh as a hitch.
     * Kept separate from {@link #pacingIntervalNs(long, int)} scheduling tolerance so fast-side near-divisors (such as
     * 60 FPS on 120.5 Hz) do not flag normal periodic {@code ceil(ratio) * refreshNs} cap cadence gaps as hitches.
     */
    static long expectedIntervalNs(final long refreshNs, final int fpsLimit) {
        double ratio = capToRefreshRatio(refreshNs, fpsLimit);
        if (ratio <= 0.0) {
            return 0L;
        }
        if (ratio <= 1.0) {
            return refreshNs;
        }
        return Math.multiplyExact(Math.max(1L, (long) Math.ceil(ratio - 1.0e-5)), refreshNs);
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
        int allowTearing = allowTearing();
        if (pacing == sentPacing && refreshNs == sentRefreshNs
            && pacingIntervalNs == sentPacingIntervalNs && expectedIntervalNs == sentExpectedIntervalNs
            && allowTearing == sentTearing) {
            return false;
        }
        sentPacing = pacing;
        sentRefreshNs = refreshNs;
        sentPacingIntervalNs = pacingIntervalNs;
        sentExpectedIntervalNs = expectedIntervalNs;
        sentTearing = allowTearing;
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
