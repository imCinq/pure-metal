package io.github.imcinq.puremetal.bench;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import org.slf4j.Logger;

/**
 * Opt-in GPU time per logical render pass (-Dpuremetal.passTiming=true, Metal 3 and Metal 4). The native side gives every logical
 * pass its own encoder with timestamp samples and reports per "label WxH[+d]" totals; this class sums them over the measured frames
 * and prints the BENCH-PASS lines. Splitting disables encoder merging, so the totals are larger than an unsplit frame's.
 */
public final class PassTiming {
    public static final boolean ENABLED = Boolean.getBoolean("puremetal.passTiming");
    private static final int TOP = 25;
    /** Logical passes that could not be timed because a command buffer held more than the native limit. */
    public static long droppedPasses;
    /** Passes where only one of the vertex and fragment stage pairs gave a usable timestamp. */
    public static long partialPasses;
    /** Per key: count, vertex ns, fragment ns, span ns. */
    private static final Map<String, long[]> KEYS = new HashMap<>();

    private PassTiming() {}

    public static void clear() {
        KEYS.clear();
        droppedPasses = partialPasses = 0;
        if (ENABLED) io.github.imcinq.puremetal.backend.EncodeProfile.resetPassTiming();
    }

    /** Adds native lines "name\tcount\tvertexNs\tfragmentNs\tspanNs". */
    public static void add(final String text) {
        for (String line : text.split("\n")) {
            String[] f = line.split("\t");
            if (f.length != 5) continue;
            try {
                long[] sum = KEYS.computeIfAbsent(f[0], k -> new long[4]);
                for (int i = 0; i < 4; i++) sum[i] += Long.parseLong(f[i + 1]);
            } catch (NumberFormatException ignored) {
                // a damaged line is skipped
            }
        }
    }

    private static long liveLastNs;

    /** True when the live (gameplay) log is due: passTiming on, no benchmark running, and at least a second since the last one. Called once per submit. */
    public static boolean liveDue() {
        if (!ENABLED || Bench.SECONDS > 0 || ShaderCostBench.ENABLED) return false;
        long now = System.nanoTime();
        if (liveLastNs == 0L) {
            liveLastNs = now;
            return false;
        }
        if (now - liveLastNs < 1_000_000_000L) return false;
        liveLastNs = now;
        return true;
    }

    /**
     * Logs one second of shader render passes as GPU ms per execution and executions in the window, plus their attributed total.
     * The sky includes the light pass, and the sun trace includes the AO downsample when enabled.
     */
    public static void logLive(final Logger log, final String text) {
        StringBuilder sb = new StringBuilder();
        double sum = 0.0;
        long frames = 0;
        for (String line : text.split("\n")) {
            String[] f = line.split("\t");
            if (f.length != 5 || !shaderLabel(f[0])) continue;
            try {
                long count = Long.parseLong(f[1]);
                double ms = Long.parseLong(f[4]) / 1e6 / Math.max(1L, count);
                sum += ms * count;
                // Pyramid and blur labels can run several times in one frame.
                if (!f[0].equals("Pure Metal water ssr") && !f[0].equals("Pure Metal bloom downsample")
                    && !f[0].equals("Pure Metal bloom upsample") && !f[0].equals("Pure Metal shafts blur")) {
                    frames = Math.max(frames, count);
                }
                sb.append(" [").append(f[0].substring("Pure Metal ".length())).append(": ").append(fmt(ms)).append(" ms x").append(count).append("]");
            } catch (NumberFormatException ignored) {
                // a damaged line is skipped
            }
        }
        if (sb.length() > 0) {
            log.info("PASS-TIMING sun GPU, attributed time per pass (overlap with the previous pass counts in the previous one) (last second, {} frames):{} total per frame {} ms", frames, sb, fmt(sum / Math.max(1L, frames)));
        }
    }

    private static boolean shaderLabel(final String label) {
        return label.startsWith("Pure Metal sun") || label.startsWith("Pure Metal ao") || label.startsWith("Pure Metal cloud")
            || label.startsWith("Pure Metal water") || label.startsWith("Pure Metal shaders ") || label.startsWith("Pure Metal bloom")
            || label.startsWith("Pure Metal shafts") || label.equals("Pure Metal sky") || label.equals("Pure Metal grading")
            || label.equals("Pure Metal haze") || label.equals("Pure Metal voxel debug");
    }

    /** Prints the summary and one BENCH-PASS line per pass (top 25 by span, the rest as "other"). */
    public static void report(final Logger log, final int frames, final long gpuNs, final long gpuFrames, final long blitNs) {
        if (!ENABLED || frames <= 0) return;
        if (KEYS.isEmpty()) {
            log.info("BENCH-PASS no per-pass samples (unsupported here or no timed passes)");
            return;
        }
        boolean metal4 = io.github.imcinq.puremetal.backend.EncodeProfile.metal4Active();
        List<Map.Entry<String, long[]>> rows = new ArrayList<>(KEYS.entrySet());
        rows.sort((a, b) -> Long.compare(b.getValue()[3], a.getValue()[3]));
        long vertex = 0, fragment = 0, span = 0, count = 0;
        for (long[] v : KEYS.values()) {
            count += v[0];
            vertex += v[1];
            fragment += v[2];
            span += v[3];
        }
        if (metal4) {
            log.info("BENCH-PASS-SUMMARY mode=split api=metal4 splitGpuMsPerFrame={} passSpanSumMs/f={} vertexSpanSumMs/f={} fragTailSumMs/f={} blitMs/f={} timedPasses/f={} droppedPasses/f={} partialPasses/f={} keys={} (Metal 4 split mode: every logical pass is its own encoder; vertexSpan is start..vertex-end and fragTail is vertex-end..fragment-end)",
                gpuFrames == 0 ? "n/a" : fmt(gpuNs / 1e6 / frames), fmt(span / 1e6 / frames), fmt(vertex / 1e6 / frames),
                fmt(fragment / 1e6 / frames), fmt(blitNs / 1e6 / frames), fmt((double)count / frames),
                fmt((double)droppedPasses / frames), fmt((double)partialPasses / frames), KEYS.size());
        } else {
            log.info("BENCH-PASS-SUMMARY mode=split splitGpuMsPerFrame={} passSpanSumMs/f={} vertexSumMs/f={} fragmentSumMs/f={} blitMs/f={} timedPasses/f={} droppedPasses/f={} partialPasses/f={} keys={} (split mode: every logical pass is its own encoder, so totals are inflated against unsplit gpuMsPerFrame)",
                gpuFrames == 0 ? "n/a" : fmt(gpuNs / 1e6 / frames), fmt(span / 1e6 / frames), fmt(vertex / 1e6 / frames),
                fmt(fragment / 1e6 / frames), fmt(blitNs / 1e6 / frames), fmt((double)count / frames),
                fmt((double)droppedPasses / frames), fmt((double)partialPasses / frames), KEYS.size());
        }
        long[] other = new long[4];
        int otherKeys = 0;
        for (int i = 0; i < rows.size(); i++) {
            long[] v = rows.get(i).getValue();
            if (i >= TOP) {
                for (int k = 0; k < 4; k++) other[k] += v[k];
                otherKeys++;
                continue;
            }
            line(log, rows.get(i).getKey(), v, frames, span, metal4);
        }
        if (otherKeys > 0) line(log, "other (" + otherKeys + " more)", other, frames, span, metal4);
    }

    private static void line(final Logger log, final String label, final long[] v, final int frames, final long spanTotal, final boolean metal4) {
        if (metal4) {
            log.info("BENCH-PASS label=\"{}\" count/f={} vertexSpanMs/f={} fragTailMs/f={} totalMs/f={} percent={}",
                label, fmt((double)v[0] / frames), fmt(v[1] / 1e6 / frames), fmt(v[2] / 1e6 / frames), fmt(v[3] / 1e6 / frames),
                spanTotal == 0 ? "n/a" : fmt(100.0 * v[3] / spanTotal));
        } else {
            log.info("BENCH-PASS label=\"{}\" count/f={} vertexMs/f={} fragmentMs/f={} totalMs/f={} percent={}",
                label, fmt((double)v[0] / frames), fmt(v[1] / 1e6 / frames), fmt(v[2] / 1e6 / frames), fmt(v[3] / 1e6 / frames),
                spanTotal == 0 ? "n/a" : fmt(100.0 * v[3] / spanTotal));
        }
    }

    private static String fmt(final double v) {
        return String.format(Locale.ROOT, "%.2f", v);
    }
}
