package io.github.imcinq.showcase;

import com.mojang.blaze3d.platform.InputConstants;
import java.io.IOException;
import java.io.Writer;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.LocalDateTime;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import net.minecraft.client.Minecraft;
import net.minecraft.client.player.LocalPlayer;
import net.minecraft.network.chat.Component;
import net.minecraft.world.phys.Vec3;

/**
 * A smooth spectator camera path for side by side renderer comparisons, and a per frame time log.
 *
 * Keys (in a world, no screen open): F6 add a keyframe at the current view, F7 remove the last one, F8 preview the path once,
 * Shift+F8 (or F9) record: warm-up passes (chunks load and build), a hold looking straight up (the sync cut), then the recorded pass with a
 * per frame log in showcase/. The path is a centripetal Catmull-Rom spline through the keyframes at constant speed, timed by
 * the wall clock, so every renderer shows the same camera at the same time whatever its frame rate.
 */
public final class Showcase {
    /** Seconds of the recorded pass. The clip uses 0.5 to 20.5 (the first half second hides history warm-up after the cut). */
    static final double DURATION = Double.parseDouble(System.getProperty("showcase.seconds", "20.5"));
    static final int WARM_PASSES = Integer.getInteger("showcase.warmPasses", 2);
    static final double HOLD = 2.0;
    static final String TIME = System.getProperty("showcase.time", "1500");
    static final String LABEL = System.getProperty("showcase.label", "run").replaceAll("[^A-Za-z0-9_-]", "");

    private enum Mode { IDLE, PREVIEW, WARM, HOLD, RECORD }

    private static final List<double[]> keys = new ArrayList<>();
    private static Spline spline;
    private static Mode mode = Mode.IDLE;
    private static long modeStart;
    private static int warmLeft;
    private static boolean hudWasHidden;
    private static final boolean[] down = new boolean[4];
    private static long[] frameNs = new long[0];
    private static double[] frameT = new double[0];
    private static int frames;
    private static double poseT = Double.NaN;
    private static boolean poseUp;

    private Showcase() {}

    public static void frame(final Minecraft mc) {
        long now = System.nanoTime();
        LocalPlayer player = mc.player;
        if (player == null || mc.level == null) {
            mode = Mode.IDLE;
            return;
        }
        if (mc.gui.screen() == null) keys(mc, player, now);
        poseT = Double.NaN;
        poseUp = false;
        double t = (now - modeStart) / 1e9;
        switch (mode) {
            case IDLE -> { return; }
            case PREVIEW -> {
                if (t > spline.duration) { finish(mc, "Preview done."); return; }
                poseT = t;
            }
            case WARM -> {
                if (t > spline.duration) {
                    if (--warmLeft > 0) { modeStart = now; t = 0; }
                    else { enter(Mode.HOLD, now); command(mc, "time set " + TIME); poseUp = true; poseT = 0; break; }
                }
                poseT = t;
            }
            case HOLD -> {
                if (t >= HOLD) { enter(Mode.RECORD, now); t = 0; frames = 0; poseT = 0; record(now, 0); break; }
                poseUp = true;
                poseT = 0;
            }
            case RECORD -> {
                if (t > spline.duration) { write(mc); finish(mc, "Recorded " + frames + " frames."); return; }
                poseT = t;
                record(now, t);
            }
        }
        pose();
    }

    /** Puts the player (and its previous position, so the frame interpolation lands exactly there) on the path. */
    public static void pose() {
        if (Double.isNaN(poseT) || spline == null) return;
        LocalPlayer p = Minecraft.getInstance().player;
        if (p == null) return;
        double[] s = spline.at(poseT);
        float yaw = (float) s[3], pitch = poseUp ? -90.0f : (float) s[4];
        p.setDeltaMovement(Vec3.ZERO);
        p.setPos(s[0], s[1], s[2]);
        p.xo = p.xOld = s[0];
        p.yo = p.yOld = s[1];
        p.zo = p.zOld = s[2];
        p.setYRot(yaw);
        p.setXRot(pitch);
        p.yRotO = yaw;
        p.xRotO = pitch;
        p.setYHeadRot(yaw);
    }

    private static void keys(final Minecraft mc, final LocalPlayer p, final long now) {
        int[] codes = {InputConstants.KEY_F6, InputConstants.KEY_F7, InputConstants.KEY_F8, InputConstants.KEY_F9};
        for (int i = 0; i < codes.length; i++) {
            boolean d = InputConstants.isKeyDown(codes[i]);
            boolean pressed = d && !down[i];
            down[i] = d;
            if (!pressed) continue;
            if (mode != Mode.IDLE) { finish(mc, "Stopped."); return; }
            switch (i) {
                case 0 -> {
                    keys.add(new double[] {p.getX(), p.getY(), p.getZ(), p.getYRot(), p.getXRot()});
                    rebuild();
                    say(mc, String.format(Locale.ROOT, "Keyframe %d. Path %.0f blocks, %.1f blocks/s over %.1f s.", keys.size(),
                        spline == null ? 0.0 : spline.length, spline == null ? 0.0 : spline.length / DURATION, DURATION));
                    save(mc);
                }
                case 1 -> {
                    if (!keys.isEmpty()) keys.removeLast();
                    rebuild();
                    say(mc, "Removed. " + keys.size() + " keyframes.");
                    save(mc);
                }
                case 2, 3 -> {
                    // Shift+F8 records (F9 is taken by the macOS Metal HUD shortcut on some setups)
                    if (i == 2 && (InputConstants.isKeyDown(InputConstants.KEY_LSHIFT) || InputConstants.isKeyDown(InputConstants.KEY_RSHIFT))) i = 3;
                    if (keys.isEmpty()) load(mc);
                    if (spline == null) { say(mc, "Need at least 2 keyframes (F6)."); return; }
                    hudWasHidden = mc.gui.hud.isHidden();
                    if (!hudWasHidden) mc.gui.hud.toggle();
                    command(mc, "gamemode spectator");
                    if (i == 2) { enter(Mode.PREVIEW, now); return; }
                    command(mc, "weather clear");
                    command(mc, "kill @e[type=!player]");
                    command(mc, "time set " + TIME);
                    warmLeft = Math.max(WARM_PASSES, 1);
                    enter(Mode.WARM, now);
                }
                default -> { }
            }
            return;
        }
    }

    private static void enter(final Mode next, final long now) {
        mode = next;
        modeStart = now;
    }

    private static void finish(final Minecraft mc, final String text) {
        mode = Mode.IDLE;
        if (!hudWasHidden && mc.gui.hud.isHidden()) mc.gui.hud.toggle();
        say(mc, text);
    }

    private static void record(final long now, final double t) {
        if (frames == frameNs.length) {
            int n = Math.max(4096, frames * 2);
            frameNs = java.util.Arrays.copyOf(frameNs, n);
            frameT = java.util.Arrays.copyOf(frameT, n);
        }
        frameNs[frames] = now;
        frameT[frames] = t;
        frames++;
    }

    private static Path dir(final Minecraft mc) {
        return mc.gameDirectory.toPath().resolve("showcase");
    }

    /** The frame log: one row per frame of the recorded pass, the frame start in ns since the cut and the path time. */
    private static void write(final Minecraft mc) {
        String stamp = LocalDateTime.now().format(DateTimeFormatter.ofPattern("yyyyMMdd-HHmmss"));
        Path file = dir(mc).resolve(LABEL + "-" + stamp + ".csv");
        try {
            Files.createDirectories(file.getParent());
            try (Writer w = Files.newBufferedWriter(file, StandardCharsets.UTF_8)) {
                w.write("frame,ns,path_s\n");
                for (int i = 0; i < frames; i++) {
                    w.write(i + "," + (frameNs[i] - frameNs[0]) + "," + String.format(Locale.ROOT, "%.6f", frameT[i]) + "\n");
                }
            }
            say(mc, "Frame log: showcase/" + file.getFileName());
        } catch (IOException e) {
            say(mc, "Could not write the frame log: " + e.getMessage());
        }
    }

    private static void save(final Minecraft mc) {
        StringBuilder b = new StringBuilder();
        for (double[] k : keys) b.append(String.format(Locale.ROOT, "%.4f %.4f %.4f %.4f %.4f%n", k[0], k[1], k[2], k[3], k[4]));
        try {
            Files.createDirectories(dir(mc));
            Files.writeString(dir(mc).resolve("path.txt"), b.toString(), StandardCharsets.UTF_8);
        } catch (IOException e) {
            say(mc, "Could not save the path: " + e.getMessage());
        }
    }

    private static void load(final Minecraft mc) {
        Path file = dir(mc).resolve("path.txt");
        if (!Files.exists(file)) return;
        try {
            for (String line : Files.readAllLines(file, StandardCharsets.UTF_8)) {
                String[] f = line.trim().split("\\s+");
                if (f.length != 5) continue;
                double[] k = new double[5];
                for (int j = 0; j < 5; j++) k[j] = Double.parseDouble(f[j]);
                keys.add(k);
            }
            rebuild();
            say(mc, "Loaded " + keys.size() + " keyframes from showcase/path.txt.");
        } catch (IOException | NumberFormatException e) {
            say(mc, "Could not read showcase/path.txt: " + e.getMessage());
        }
    }

    private static void rebuild() {
        spline = keys.size() >= 2 ? new Spline(keys, DURATION) : null;
    }

    private static void command(final Minecraft mc, final String command) {
        if (mc.player != null) mc.player.connection.sendCommand(command);
    }

    private static void say(final Minecraft mc, final String text) {
        if (mc.player != null) mc.player.sendSystemMessage(Component.literal("[Showcase] " + text));
    }

    /** Centripetal Catmull-Rom through the keyframes, sampled by arc length so the camera moves at one constant speed. */
    static final class Spline {
        final double length, duration;
        private final double[][] k;
        private final double[] knotLen; // arc length at each table sample
        private final double[] knotU;
        private static final int SAMPLES = 4096;

        Spline(final List<double[]> keys, final double duration) {
            int n = keys.size();
            k = new double[n + 2][];
            for (int i = 0; i < n; i++) k[i + 1] = keys.get(i).clone();
            // unwrap yaw so the shortest turn is taken
            for (int i = 2; i <= n; i++) {
                double d = k[i][3] - k[i - 1][3];
                k[i][3] -= Math.rint(d / 360.0) * 360.0;
            }
            k[0] = mirror(k[1], k[2]);
            k[n + 1] = mirror(k[n], k[n - 1]);
            this.duration = duration;
            knotLen = new double[SAMPLES + 1];
            knotU = new double[SAMPLES + 1];
            double segs = n - 1, total = 0.0;
            double[] prev = raw(0.0);
            for (int i = 1; i <= SAMPLES; i++) {
                double u = segs * i / SAMPLES;
                double[] p = raw(u);
                total += Math.sqrt(sq(p[0] - prev[0]) + sq(p[1] - prev[1]) + sq(p[2] - prev[2]));
                knotLen[i] = total;
                knotU[i] = u;
                prev = p;
            }
            length = total;
        }

        private static double[] mirror(final double[] a, final double[] b) {
            double[] m = new double[5];
            for (int j = 0; j < 5; j++) m[j] = 2.0 * a[j] - b[j];
            return m;
        }

        private static double sq(final double v) {
            return v * v;
        }

        /** x, y, z, yaw, pitch at time t (seconds, clamped to the path). */
        double[] at(final double t) {
            double target = Math.max(0.0, Math.min(1.0, t / duration)) * length;
            int lo = 0, hi = SAMPLES;
            while (hi - lo > 1) {
                int mid = (lo + hi) >>> 1;
                if (knotLen[mid] < target) lo = mid; else hi = mid;
            }
            double span = knotLen[hi] - knotLen[lo];
            double f = span > 0.0 ? (target - knotLen[lo]) / span : 0.0;
            return raw(knotU[lo] + (knotU[hi] - knotU[lo]) * f);
        }

        /** The spline at parameter u in [0, keys - 1]: centripetal for the position, uniform for the angles. */
        private double[] raw(final double u) {
            int segs = k.length - 3;
            int i = Math.min((int) Math.floor(u), segs - 1);
            double s = u - i;
            double[] p0 = k[i], p1 = k[i + 1], p2 = k[i + 2], p3 = k[i + 3];
            double[] out = new double[5];
            double t0 = 0.0;
            double t1 = t0 + Math.pow(dist(p0, p1), 0.5);
            double t2 = t1 + Math.pow(dist(p1, p2), 0.5);
            double t3 = t2 + Math.pow(dist(p2, p3), 0.5);
            if (t1 - t0 < 1e-6) t1 = t0 + 1e-6;
            if (t2 - t1 < 1e-6) t2 = t1 + 1e-6;
            if (t3 - t2 < 1e-6) t3 = t2 + 1e-6;
            double t = t1 + (t2 - t1) * s;
            for (int j = 0; j < 3; j++) {
                double a1 = (t1 - t) / (t1 - t0) * p0[j] + (t - t0) / (t1 - t0) * p1[j];
                double a2 = (t2 - t) / (t2 - t1) * p1[j] + (t - t1) / (t2 - t1) * p2[j];
                double a3 = (t3 - t) / (t3 - t2) * p2[j] + (t - t2) / (t3 - t2) * p3[j];
                double b1 = (t2 - t) / (t2 - t0) * a1 + (t - t0) / (t2 - t0) * a2;
                double b2 = (t3 - t) / (t3 - t1) * a2 + (t - t1) / (t3 - t1) * a3;
                out[j] = (t2 - t) / (t2 - t1) * b1 + (t - t1) / (t2 - t1) * b2;
            }
            double s2 = s * s, s3 = s2 * s;
            for (int j = 3; j < 5; j++) {
                out[j] = 0.5 * (2.0 * p1[j] + (-p0[j] + p2[j]) * s + (2.0 * p0[j] - 5.0 * p1[j] + 4.0 * p2[j] - p3[j]) * s2
                    + (-p0[j] + 3.0 * p1[j] - 3.0 * p2[j] + p3[j]) * s3);
            }
            out[4] = Math.max(-89.9, Math.min(89.9, out[4]));
            return out;
        }

        private static double dist(final double[] a, final double[] b) {
            return Math.sqrt(sq(a[0] - b[0]) + sq(a[1] - b[1]) + sq(a[2] - b[2]));
        }
    }
}
