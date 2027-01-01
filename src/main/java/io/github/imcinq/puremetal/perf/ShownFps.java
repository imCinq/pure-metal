package io.github.imcinq.puremetal.perf;

import org.jspecify.annotations.Nullable;

/** Frames rendered and frames that reached the screen, both over the same second, for the F3 screen. */
public final class ShownFps {
    private static final long WINDOW_NS = 1_000_000_000L;
    private static volatile @Nullable String line;

    private long start;
    private long shownAtStart;
    private int frames;

    /** Counts one rendered frame. True when the shown total is needed: on the first frame and then once a second. */
    public boolean frame(final long now) {
        this.frames++;
        return this.start == 0L || now - this.start >= WINDOW_NS;
    }

    public void sample(final long now, final long shownTotal) {
        if (this.start != 0L) {
            line = format(this.frames, shownTotal - this.shownAtStart, now - this.start);
        }
        this.start = now;
        this.shownAtStart = shownTotal;
        this.frames = 0;
    }

    static String format(final long rendered, final long shown, final long ns) {
        return "FPS: " + Math.round(rendered * 1e9 / ns) + " rendered | " + Math.round(shown * 1e9 / ns) + " shown";
    }

    /** Null until the first second has been measured. */
    public static @Nullable String debugLine() {
        return line;
    }
}
