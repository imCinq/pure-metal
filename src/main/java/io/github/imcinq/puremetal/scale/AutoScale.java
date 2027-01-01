package io.github.imcinq.puremetal.scale;

import com.mojang.blaze3d.platform.Window;
import io.github.imcinq.puremetal.backend.MetalUpscaler;
import io.github.imcinq.puremetal.bench.Bench;
import io.github.imcinq.puremetal.perf.BatterySaver;
import net.minecraft.client.Minecraft;
import net.minecraft.client.Options;
import net.minecraft.client.gui.screens.Screen;

/**
 * Auto Render Scale: steps the render scale between a few fixed values so the GPU keeps up with the FPS target (Max FPS, or the
 * display's refresh rate when unlimited). Every two seconds it compares the average GPU time per frame with the frame budget:
 * over budget steps down at once (past steps that cannot be enough), enough headroom steps up one step, at least three seconds
 * after the last change. It never limits FPS, and
 * when the CPU is the bottleneck the GPU time stays low, so it simply never steps down. A lower scale is not always faster (fixed
 * costs such as vertex work and the upscale itself do not shrink): when a step down and the one after it do not cut the GPU time by
 * MIN_GAIN while still over budget, it steps back up and does not step down again for a while, longer after each repeat. Each change also
 * teaches it how much of the GPU time follows the pixel count, which decides when stepping up fits. Render thread only.
 */
public final class AutoScale {
    private static final int[] STEPS = {100, 85, 70, 60};
    private static final long WINDOW_NS = 2_000_000_000L;
    /** Least time between a change and a step up; a step down only needs a full window measured since the change. */
    private static final long UP_COOLDOWN_NS = 3_000_000_000L;
    private static final long REFRESH_RECHECK_NS = 1_000_000_000L;
    /** Stepping up must leave this share of the budget unused, so it does not step straight back down. */
    private static final double HEADROOM = 0.9;
    /** A step down must cut the GPU time per frame by at least this share (while still over budget), or it is undone. */
    private static final double MIN_GAIN = 0.05;
    private static final long BLOCK_MIN_NS = 30_000_000_000L;
    private static final long BLOCK_MAX_NS = 300_000_000_000L;
    /** Wait before the next step up after one that went over budget right away; doubles up to BLOCK_MAX_NS. */
    private static final long UP_BLOCK_MIN_NS = 30_000_000_000L;
    /**
     * While FPS sits at the target the GPU lowers its clock, so the same work can measure about twice as long (M5 at a 30 FPS cap:
     * 14 to 25 ms at one step). This long after a step change, a step up is tried if it would fit at CLOCK_SLACK of the measured time;
     * much sooner after the target changed, when the old step says little about the new one.
     */
    private static final long TRIAL_NS = 30_000_000_000L;
    private static final long TARGET_TRIAL_NS = 4_000_000_000L;
    private static final double CLOCK_SLACK = 0.5;
    /** Highest believable fixedCost (half the GPU time at 100% not following the pixels): one noisy measurement cannot exceed it. */
    private static final double MAX_FIXED_COST = 1.0;
    /** Vanilla treats this Max FPS and above as unlimited. */
    private static final int UNLIMITED = 260;
    /** The bench sets its own scale, and -Dpuremetal.profile's stage timing splits command buffers outside the GPU counters. */
    static final boolean BLOCKED = Bench.SECONDS > 0 || Boolean.getBoolean("puremetal.profile");
    /**
     * Frames ignored at the start of a window: GPU work submitted before it (or while Auto was off) can still complete and be read
     * during them. Each submit waits until at most four (-Dpuremetal.submitsInFlight) are in flight, so five frames drain it.
     */
    private static final int SETTLE_FRAMES = 5;
    /** Also ignored after a step change: the first frames at a new size can be slow and say nothing about the step itself. */
    private static final long CHANGE_SETTLE_NS = 1_000_000_000L;

    private static int step;
    /** Set after a step down: the next evaluation compares its GPU time with beforeMs. */
    private static boolean checking;
    private static double beforeMs;
    private static boolean beforeCapped;
    /** The step down being checked already went one further because the first one did not help. */
    private static boolean wentFurther;
    private static long trialFromNs;
    /** The step that step down left, to return to when it did not help. */
    private static int beforeStep;
    /** Until blockUntilNs the lowest step allowed is maxStep (a step below it did not help); blockNs is the next block's length. */
    private static int maxStep = STEPS.length - 1;
    private static long blockUntilNs;
    private static long blockNs = BLOCK_MIN_NS;
    /** -Dpuremetal.autoScaleLog=true: logs every window's measurement and decision, and frames slower than SLOW_FRAME_NS. */
    private static final boolean LOG = Boolean.getBoolean("puremetal.autoScaleLog");
    private static final org.slf4j.Logger LOGGER = org.slf4j.LoggerFactory.getLogger("Pure Metal");
    private static final long SLOW_FRAME_NS = 50_000_000L;
    /** fixedCost before anything was measured: a third of the GPU time at 100%. A wrong step up is undone and waits longer. */
    private static final double DEFAULT_FIXED_COST = 0.5;
    /** GPU time follows fixedCost + the share of the screen's pixels drawn; negative until a step has been measured. */
    private static double fixedCost = -1.0;
    private static long lastFrameNs;
    /** Set after a step up: the next evaluation compares its GPU time with beforeMs. */
    private static boolean checkingUp;
    /** Until upBlockUntilNs no step up goes to upBlockStep or a larger image; the steps below it stay open. */
    private static long upBlockUntilNs;
    private static int upBlockStep;
    private static long upBlockNs = UP_BLOCK_MIN_NS;
    private static boolean active;
    private static int settle;
    private static long gpuNs;
    private static int frames;
    private static long windowStartNs;
    private static long lastChangeNs = System.nanoTime() - UP_COOLDOWN_NS;
    private static int target;
    private static ScaleConfig.Upscaler upscaler;
    private static float outputScale;
    private static int width;
    private static int height;
    private static int refreshHz;
    private static long refreshCheckedNs;

    private AutoScale() {
    }

    /** Auto Render Scale was turned on or off: start again from 100%. */
    static void restart() {
        step = 0;
        resetMemory();
        resetLearned();
        active = false;
        lastChangeNs = System.nanoTime() - UP_COOLDOWN_NS;
    }

    /** Forgets what stepping down did: the conditions it was measured under changed. */
    private static void resetMemory() {
        checking = false;
        checkingUp = false;
        maxStep = STEPS.length - 1;
        blockUntilNs = 0L;
        blockNs = BLOCK_MIN_NS;
    }

    /** Forgets what steps cost: the upscaler or the sizes changed. */
    private static void resetLearned() {
        fixedCost = -1.0;
        resetUpBlock();
    }

    /** The target changed too: failed steps up were judged against the old one. What steps cost stays true. */
    private static void resetUpBlock() {
        upBlockUntilNs = 0L;
        upBlockNs = UP_BLOCK_MIN_NS;
    }

    /** The command encoder should read the GPU time this frame. */
    public static boolean sampling() {
        return active;
    }

    /** GPU nanoseconds (frame and early-upload command buffers, summed span by span) that completed since the last read. */
    public static void addGpuNs(final long ns) {
        if (active) {
            gpuNs += ns;
        }
    }

    /** Once per frame, after the upscaler that runs this frame is known. */
    static void frame(final boolean hasLevel) {
        Minecraft mc = Minecraft.getInstance();
        Screen screen = mc.gui.screen();
        if (BLOCKED || !ScaleConfig.autoScale() || !hasLevel || !MetalUpscaler.active() || screen != null && screen.isPauseScreen()) {
            active = false; // paused: the current step stays
            return;
        }
        long now = System.nanoTime();
        Window window = mc.getWindow();
        int fps = targetFps(mc, now);
        // Battery Saver never changes the scale, but Auto should not chase a rate the cap will never show. A cap change changes
        // fps, which goes through the same reset below.
        int cap = BatterySaver.activeCap();
        if (cap > 0) {
            fps = Math.min(fps, cap);
        }
        ScaleConfig.Upscaler kind = ScaleConfig.effectiveUpscaler();
        float output = ScaleConfig.temporalOutputScale();
        if (LOG) {
            if (active && now - lastFrameNs > SLOW_FRAME_NS) {
                LOGGER.info("Pure Metal: auto scale: slow frame {} ms, {} ms after the last step change", (now - lastFrameNs) / 1_000_000L, (now - lastChangeNs) / 1_000_000L);
            }
            lastFrameNs = now;
        }
        boolean changed = kind != upscaler || output != outputScale || window.getWidth() != width || window.getHeight() != height;
        if (!active || changed || fps != target) {
            active = true;
            if (changed) {
                resetLearned();
            } else if (fps != target) {
                resetUpBlock();
                trialFromNs = now + TARGET_TRIAL_NS;
            }
            target = fps;
            upscaler = kind;
            outputScale = output;
            width = window.getWidth();
            height = window.getHeight();
            resetMemory();
            startWindow(now);
            return;
        }
        if (settle > 0 || now - lastChangeNs < CHANGE_SETTLE_NS) {
            settle = Math.max(settle - 1, 0);
            gpuNs = 0L;
            windowStartNs = now;
            return;
        }
        frames++;
        if (now - windowStartNs < WINDOW_NS) {
            return;
        }
        if (gpuNs > 0L) {
            // Command buffer spans overlap while the GPU is saturated, so their sum can exceed the time that passed. The GPU
            // cannot be busier than the window was long: when the sum reaches it, the frame time itself is the GPU's cost.
            double gpuMs = Math.min(gpuNs, now - windowStartNs) / 1.0e6 / frames;
            double budgetMs = 1000.0 / target;
            int next = step;
            boolean blocked = blockUntilNs != 0L && now - blockUntilNs < 0L;
            boolean capped = gpuMs <= budgetMs && frames * 1.0e9 / (now - windowStartNs) < target * 1.03;
            boolean noGain = checking && gpuMs > budgetMs && gpuMs > beforeMs * (1.0 - MIN_GAIN) && step > 0;
            if (checking && !noGain) {
                blockNs = BLOCK_MIN_NS;
                if (!capped && !beforeCapped) {
                    learn(beforeMs, pixels(beforeStep), gpuMs, pixels(step));
                }
            } else if (checkingUp) {
                if (!capped && !beforeCapped) {
                    learn(gpuMs, pixels(step), beforeMs, pixels(beforeStep));
                }
                if (gpuMs > budgetMs) {
                    if (step != upBlockStep) {
                        upBlockNs = UP_BLOCK_MIN_NS; // the wait grew for another step
                    }
                    upBlockStep = step;
                    upBlockUntilNs = now + upBlockNs;
                    upBlockNs = Math.min(upBlockNs * 2L, BLOCK_MAX_NS);
                } else if (step <= upBlockStep) {
                    upBlockNs = UP_BLOCK_MIN_NS;
                }
            }
            checking = false;
            checkingUp = false;
            if (noGain && !wentFurther && step < (blocked ? maxStep : STEPS.length - 1)) {
                // One step may save too little to show, or be measured in a bad moment: judge the next one against the same time first.
                next = step + 1;
                checking = true;
                wentFurther = true;
            } else if (noGain) {
                // The smaller image did not make the frame meaningfully faster: go back and keep off this step for a while.
                next = beforeStep;
                maxStep = next;
                blockUntilNs = now + blockNs;
                blockNs = Math.min(blockNs * 2L, BLOCK_MAX_NS);
            } else if (gpuMs > budgetMs) {
                next = stepDown(gpuMs, budgetMs, blocked ? maxStep : STEPS.length - 1);
                if (next != step) {
                    checking = true;
                    wentFurther = false;
                    beforeMs = gpuMs;
                    beforeCapped = capped;
                    beforeStep = step;
                }
            } else if (step > 0 && now - lastChangeNs >= UP_COOLDOWN_NS && (upBlockUntilNs == 0L || step - 1 > upBlockStep || now - upBlockUntilNs >= 0L)) {
                int up = step - 1;
                double fixed = fixedCost < 0.0 ? DEFAULT_FIXED_COST : fixedCost;
                double upMs = gpuMs * (fixed + pixels(up)) / (fixed + pixels(step));
                boolean trial = capped && now - trialFromNs >= 0L && upMs * CLOCK_SLACK < HEADROOM * budgetMs;
                if (upMs < HEADROOM * budgetMs || trial) {
                    next = up;
                    checkingUp = true;
                    beforeMs = gpuMs;
                    beforeCapped = capped;
                    beforeStep = step;
                }
            }
            if (LOG) {
                LOGGER.info("Pure Metal: auto scale: target {} FPS, {} FPS, GPU {} ms, step {}% -> {}%, fixed cost {}, capped {}, step up blocked {}", target,
                    Math.round(frames * 1.0e9 / (now - windowStartNs)), Math.round(gpuMs * 100.0) / 100.0, STEPS[step], STEPS[next],
                    Math.round(fixedCost * 100.0) / 100.0, capped, upBlockUntilNs != 0L && now - upBlockUntilNs < 0L);
            }
            if (next != step) {
                step = next;
                lastChangeNs = now;
                trialFromNs = now + TRIAL_NS;
                ScaleConfig.setAutoStep(STEPS[step]);
            }
        }
        startWindow(now);
    }

    /**
     * The next step down, past every step that would miss the budget even if all GPU time shrank with the pixel count. Real
     * frames save less than that, so this never goes lower than single steps would have.
     */
    private static int stepDown(final double gpuMs, final double budgetMs, final int lowest) {
        int next = Math.min(step + 1, lowest);
        while (next < lowest) {
            if (gpuMs * pixels(next) / pixels(step) <= budgetMs) {
                break;
            }
            next++;
        }
        return next;
    }

    private static void startWindow(final long now) {
        gpuNs = 0L;
        frames = 0;
        windowStartNs = now;
        settle = SETTLE_FRAMES;
    }

    /** Solves fixedCost from the GPU time at two sizes, and averages it with what was known. */
    private static void learn(final double largeMs, final double largePixels, final double smallMs, final double smallPixels) {
        double saved = largeMs - smallMs;
        double fixed = saved <= 0.0 ? MAX_FIXED_COST
            : Math.clamp((smallMs * largePixels - largeMs * smallPixels) / saved, 0.0, MAX_FIXED_COST);
        fixedCost = fixedCost < 0.0 ? fixed : (fixedCost + fixed) * 0.5;
    }

    /** The share of the screen's pixels the world draws; at 100% nothing is scaled, whatever the Temporal output size. */
    private static double pixels(final int index) {
        double side = index == 0 ? 1.0 : ScaleConfig.worldFraction(STEPS[index]);
        return side * side;
    }

    /** Max FPS; when unlimited, the refresh rate; with VSync, at most the refresh rate. */
    private static int targetFps(final Minecraft mc, final long now) {
        if (refreshHz == 0 || now - refreshCheckedNs > REFRESH_RECHECK_NS) {
            refreshCheckedNs = now;
            float hz = io.github.imcinq.puremetal.perf.FramePacing.activeRefreshHz(mc.getWindow());
            refreshHz = hz > 0.0F ? Math.round(hz) : -1;
        }
        Options options = mc.options;
        int limit = options.framerateLimit().get();
        if (refreshHz <= 0) {
            return limit >= UNLIMITED ? 60 : limit;
        }
        if (limit >= UNLIMITED) {
            return refreshHz;
        }
        return options.enableVsync().get() ? Math.min(limit, refreshHz) : limit;
    }
}
