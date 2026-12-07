import io.github.imcinq.puremetal.visual.vibrantvisuals.VibrantVisualsShadow;

/**
 * Offline test of VibrantVisualsShadow: the stepped light space is orthonormal and points at the sun (east at 0, overhead at 0.25); a receiver's light-space
 * point (lib/shadow.glsl shadowSpace, origin vvShadowOrigin = org + window - camera) lies on the ray pm_vv_shadow traces for that xy, at the depth the trace
 * returns; the origin keeps the texels on the world; the plan of each frame; and the scroll (pm_vv_shadow's reuse of the old map after a cell change).
 * Usage: java -cp build/classes/java/main tools/TestVibrantVisualsShadow.java
 */
public final class TestVibrantVisualsShadow {
    static int failed;

    static void check(String name, boolean ok) {
        if (!ok) failed++;
        System.out.println((ok ? "PASS " : "FAIL ") + name);
    }

    static double dot(float[] p, int a, int b) {
        return (double)p[a] * p[b] + (double)p[a + 1] * p[b + 1] + (double)p[a + 2] * p[b + 2];
    }

    static int[] window(double[] cam) {
        return new int[] {(int)Math.floor(cam[0] / 16.0) * 16 - 128, -64, (int)Math.floor(cam[2] / 16.0) * 16 - 128, 0, 0, 0, 0, 0, 0, 0, 0};
    }

    /** The plan of each frame: a whole trace first, nothing while nothing changes, a held angle while a job runs, a scroll on a cell change. */
    static void schedule() {
        VibrantVisualsShadow.Schedule s = new VibrantVisualsShadow.Schedule();
        double[] cam = {100.5, 70.0, -40.5};
        int[] window = {-28, -64, -168, 0, 0, 0, 0, 0, 0, 0, 0};
        float[] boxes = new float[VibrantVisualsShadow.MAX_BOXES * VibrantVisualsShadow.BOX_FLOATS];
        float a0 = 0.1F, a1 = 0.1F + 2.0F / 1440.0F;
        s.plan(a0, cam, window, 0, NONE, 0, 10, boxes, 0);
        check("first plan traces the front whole", s.full && !s.scroll && s.sliceY0 < 0 && s.heldAngle == a0);
        s.executed();
        s.plan(a0, cam, window, 0, NONE, 0, 11, boxes, 0);
        check("no change: no pass", !s.full && !s.scroll && s.sliceY0 < 0 && s.patchCount == 0);
        s.executed();
        boolean held = true;
        int rows = 0;
        for (int f = 0; f < VibrantVisualsShadow.SLICES; f++) {
            s.plan(a1, cam, window, 0, NONE, 0, 12 + f, boxes, 0);
            rows += s.sliceY1 - s.sliceY0;
            if (f < VibrantVisualsShadow.SLICES - 1) held &= s.heldAngle == a0 && !s.swapAfterSlice;
            s.executed();
        }
        check("a new light step is traced in slices with the old angle held, then swapped", held && s.swapAfterSlice && s.heldAngle == a1 && rows == VibrantVisualsShadow.RESOLUTION);
        s.plan(a1, cam, window, 0, NONE, 0, 30, boxes, 0);
        check("after the swap: no pass", !s.full && !s.scroll && s.sliceY0 < 0);
        s.executed();
        double[] moved = {cam[0] + 2.0, cam[1], cam[2]};
        s.plan(a1, moved, window, 0, NONE, 0, 31, boxes, 0);
        check("a cell change scrolls the front at once", s.scroll && !s.full && s.scrollParams[27] == 1.0F && s.scrollParams[28] == 50.0F && s.scrollParams[16] == 51.0F);
        s.plan(a1, moved, window, 0, NONE, 0, 32, boxes, 0);
        check("a plan that never ran is forgotten: the front is traced anew", s.full);
        s.executed();
        // one player box around a point: its rect holds the point's texel
        float[] q = {120.0F, 140.0F, 130.0F};
        boxes[0] = q[0]; boxes[1] = q[1]; boxes[2] = q[2]; boxes[3] = 0.25F; boxes[4] = 1.0F; boxes[7] = 0.5F; boxes[9] = 1.0F; boxes[11] = 0.25F;
        s.plan(a1, moved, window, 0, NONE, 0, 33, boxes, 1);
        float[] p = s.display;
        double x = q[0] - p[12], y = q[1] - p[13], z = q[2] - p[14];
        double tx = ((p[0] * x + p[1] * y + p[2] * z) / p[20] * 0.5 + 0.5) * p[22], ty = ((p[4] * x + p[5] * y + p[6] * z) / p[20] * 0.5 + 0.5) * p[22];
        int[] r = s.patchRects;
        check("a player's rect holds its texels", s.patchCount == 1 && tx >= r[0] && tx < r[0] + r[2] && ty >= r[1] && ty < r[1] + r[3] && r[2] < 80 && r[3] < 80);
        s.executed();
        s.plan(a1, moved, window, 0, NONE, 0, 34, boxes, 0);
        check("the last frame's rect is patched once more (its shadow goes)", s.patchCount == 1);
    }

    static final int[] NONE = new int[VibrantVisualsShadow.MAX_DIRTY * 6];

    /** A texel of a world point under the plan's display parameters. */
    static double[] texel(float[] p, int[] window, double wx, double wy, double wz) {
        double x = wx - window[0] - p[12], y = wy - window[1] - p[13], z = wz - window[2] - p[14];
        return new double[] {((p[0] * x + p[1] * y + p[2] * z) / p[20] * 0.5 + 0.5) * p[22], ((p[4] * x + p[5] * y + p[6] * z) / p[20] * 0.5 + 0.5) * p[22]};
    }

    static boolean inRects(int[] r, int from, int to, double[] t) {
        for (int i = from; i < to; i++) {
            if (t[0] >= r[i * 4] && t[0] < r[i * 4] + r[i * 4 + 2] && t[1] >= r[i * 4 + 1] && t[1] < r[i * 4 + 1] + r[i * 4 + 3]) return true;
        }
        return false;
    }

    /**
     * Changed volume boxes: one section is patched into the front at once (its rect holds the texels of its points, no job), the filled columns alone start
     * nothing, too many boxes or too large ones start a job, and a box that comes while a job runs is patched into the job's map at its swap.
     */
    static void dirty() {
        VibrantVisualsShadow.Schedule s = new VibrantVisualsShadow.Schedule();
        double[] cam = {100.5, 70.0, -40.5};
        int[] window = {-28, -64, -168, 0, 0, 0, 0, 0, 0, 0, 0};
        float[] boxes = new float[VibrantVisualsShadow.MAX_BOXES * VibrantVisualsShadow.BOX_FLOATS];
        float a0 = 0.1F, a1 = 0.1F + 2.0F / 1440.0F;
        s.plan(a0, cam, window, 200, NONE, 0, 10, boxes, 0);
        s.executed();
        // the section at world x 96..112, y 64..80, z -48..-32: texture x, y = world x, z modulo 256, z = volume y (world y + 64)
        int[] d = new int[VibrantVisualsShadow.MAX_DIRTY * 6];
        d[0] = 96 & 255; d[1] = -48 & 255; d[2] = 64 + 64; d[3] = 16; d[4] = 16; d[5] = 16;
        int[] masked = window.clone();
        masked[5] = 0x10;
        s.plan(a0, cam, masked, 200, d, 1, 11, boxes, 0);
        boolean holds = true;
        java.util.Random rnd = new java.util.Random(3);
        for (int k = 0; k < 50; k++) {
            holds &= inRects(s.patchRects, 0, s.patchCount, texel(s.display, window, 96 + rnd.nextDouble() * 16, 64 + rnd.nextDouble() * 16, -48 + rnd.nextDouble() * 16));
        }
        check("a changed section is patched into the front, without a job (filled columns alone start none)", s.sliceY0 < 0 && !s.full && s.patchCount == 1 && holds
            && (long)s.patchRects[2] * s.patchRects[3] < 1_000_000L);
        s.executed();
        s.plan(a0, cam, window, 200, NONE, -1, 12, boxes, 0);
        check("too many boxes: a job", s.sliceY0 == 0);
        s.executed();
        for (int f = 1; f < VibrantVisualsShadow.SLICES; f++) { s.plan(a0, cam, window, 200, NONE, 0, 12 + f, boxes, 0); s.executed(); }
        int[] big = new int[VibrantVisualsShadow.MAX_DIRTY * 6];
        for (int i = 0; i < 16; i++) {
            big[i * 6] = (i * 16) & 255; big[i * 6 + 1] = 0; big[i * 6 + 2] = 0; big[i * 6 + 3] = 16; big[i * 6 + 4] = 16; big[i * 6 + 5] = 384;
        }
        s.plan(a0, cam, window, 384, big, 16, 30, boxes, 0);
        boolean noPatch = s.patchCount == 0 && s.sliceY0 < 0;
        s.executed();
        s.plan(a0, cam, window, 384, NONE, 0, 31, boxes, 0);
        check("boxes over the budget start a job instead of a patch", noPatch && s.sliceY0 == 0);
        s.executed();
        for (int f = 1; f < VibrantVisualsShadow.SLICES; f++) { s.plan(a0, cam, window, 384, NONE, 0, 31 + f, boxes, 0); s.executed(); }
        s.plan(a1, cam, window, 200, NONE, 0, 40, boxes, 0);
        s.executed();
        s.plan(a1, cam, window, 200, d, 1, 41, boxes, 0);
        boolean frontPatched = s.patchCount == 1 && s.heldAngle == a0;
        s.executed();
        int swapPatch = -1;
        for (int f = 2; f < VibrantVisualsShadow.SLICES; f++) {
            s.plan(a1, cam, window, 200, NONE, 0, 40 + f, boxes, 0);
            if (s.swapAfterSlice) swapPatch = s.patchCount;
            s.executed();
        }
        s.plan(a1, cam, window, 200, NONE, 0, 60, boxes, 0);
        check("a box during a job: patched into the front, and into the job's map at the swap; then nothing", frontPatched && swapPatch == 1 && s.sliceY0 < 0
            && s.patchCount == 0);
    }

    /**
     * The scroll, as pm_vv_shadow runs it: a texel of the new map, looked up in the old one (old origin in the new volume coordinates, scrollParams 24..27),
     * lands on an old texel centre whose ray is the same line, and the old depth moved to the new origin (od + r2 . (oldOrg - org)) is the depth the new
     * trace would give.
     */
    static void reuse() {
        java.util.Random rnd = new java.util.Random(11);
        VibrantVisualsShadow.Schedule s = new VibrantVisualsShadow.Schedule();
        float[] boxes = new float[VibrantVisualsShadow.MAX_BOXES * VibrantVisualsShadow.BOX_FLOATS];
        double worstFrac = 0.0, worstLine = 0.0, worstDepth = 0.0;
        int found = 0, tried = 0, scrolls = 0;
        for (int i = 0; i < 400; i++) {
            float angle = rnd.nextFloat() * 0.5F;
            double[] cam = {(rnd.nextDouble() - 0.5) * 20000.0, 64.0 + rnd.nextDouble() * 100.0, (rnd.nextDouble() - 0.5) * 20000.0};
            s.reset();
            s.plan(angle, cam, window(cam), 0, NONE, 0, 10, boxes, 0);
            s.executed();
            double[] cam2 = {cam[0] + (rnd.nextInt(5) - 2) * 2.0 + rnd.nextDouble(), cam[1] + (rnd.nextInt(3) - 1) * 2.0, cam[2] + (rnd.nextInt(5) - 2) * 2.0};
            s.plan(angle, cam2, window(cam2), 0, NONE, 0, 11, boxes, 0);
            s.executed();
            if (!s.scroll) continue;
            scrolls++;
            float[] p = s.scrollParams;
            for (int k = 0; k < 20; k++) {
                int px = rnd.nextInt(4096), py = rnd.nextInt(4096);
                double lx = ((px + 0.5) / p[22] * 2.0 - 1.0) * p[20], ly = ((py + 0.5) / p[22] * 2.0 - 1.0) * p[20];
                double[] o = new double[3];
                for (int c = 0; c < 3; c++) o[c] = p[12 + c] + p[c] * lx + p[4 + c] * ly + p[8 + c] * p[23];
                double[] rel = {o[0] - p[24], o[1] - p[25], o[2] - p[26]};
                double qx = ((p[0] * rel[0] + p[1] * rel[1] + p[2] * rel[2]) / p[20] * 0.5 + 0.5) * p[22];
                double qy = ((p[4] * rel[0] + p[5] * rel[1] + p[6] * rel[2]) / p[20] * 0.5 + 0.5) * p[22];
                tried++;
                if (qx < 0 || qy < 0 || qx >= 4096 || qy >= 4096) continue;
                found++;
                worstFrac = Math.max(worstFrac, Math.max(Math.abs(qx - Math.floor(qx) - 0.5), Math.abs(qy - Math.floor(qy) - 0.5)));
                // the old texel's ray, in the new volume coordinates
                double olx = ((Math.floor(qx) + 0.5) / p[22] * 2.0 - 1.0) * p[20], oly = ((Math.floor(qy) + 0.5) / p[22] * 2.0 - 1.0) * p[20];
                double[] o1 = new double[3];
                for (int c = 0; c < 3; c++) o1[c] = p[24 + c] + p[c] * olx + p[4 + c] * oly + p[8 + c] * p[23];
                double[] dd = {o[0] - o1[0], o[1] - o1[1], o[2] - o1[2]};
                worstLine = Math.max(worstLine, Math.hypot(p[0] * dd[0] + p[1] * dd[1] + p[2] * dd[2], p[4] * dd[0] + p[5] * dd[1] + p[6] * dd[2]));
                // a caster down the old ray: the old map holds START - t1; moved as the kernel moves it, against START - t2 of the new ray
                double t1 = 50.0 + rnd.nextDouble() * 600.0;
                double[] h = {o1[0] - p[8] * t1, o1[1] - p[9] * t1, o1[2] - p[10] * t1};
                double moved = (p[23] - t1) + (p[8] * (p[24] - p[12]) + p[9] * (p[25] - p[13]) + p[10] * (p[26] - p[14]));
                double t2 = p[8] * (o[0] - h[0]) + p[9] * (o[1] - h[1]) + p[10] * (o[2] - h[2]);
                worstDepth = Math.max(worstDepth, Math.abs(moved - (p[23] - t2)));
            }
        }
        check("scroll: " + scrolls + " cell changes scrolled, with the old origin set (w 1)", scrolls > 300 && s.scrollParams[27] == 1.0F);
        check("scroll: reused texels sit on old texel centres (worst " + worstFrac + " texel, " + found + "/" + tried + " inside)", found > tried / 2 && worstFrac < 0.05);
        check("scroll: the reused texel's ray is the same line (worst " + worstLine + " blocks)", worstLine < 0.005);
        check("scroll: the moved depth is the traced depth (worst " + worstDepth + " blocks)", worstDepth < 0.01);
    }

    public static void main(String[] args) {
        float[] p = new float[VibrantVisualsShadow.FLOATS];
        int[] cell = new int[3];
        boolean ortho = true, towards = true, onGrid = true;
        double worst = 0.0;
        java.util.Random rnd = new java.util.Random(7);
        double texel = 2.0 * 96.0 / VibrantVisualsShadow.RESOLUTION;
        for (int i = 0; i < 2000; i++) {
            float angle = rnd.nextFloat() * 0.5F;
            double[] cam = {(rnd.nextDouble() - 0.5) * 60000.0, rnd.nextDouble() * 300.0 - 60.0, (rnd.nextDouble() - 0.5) * 60000.0};
            int[] window = window(cam);
            VibrantVisualsShadow.fill(angle, cam, window, 0, p, cell);
            for (int a = 0; a < 3; a++) {
                for (int b = 0; b < 3; b++) {
                    ortho &= Math.abs(dot(p, a * 4, b * 4) - (a == b ? 1.0 : 0.0)) < 1.0e-5;
                }
            }
            double phi = angle * 2.0 * Math.PI;
            towards &= p[8] * Math.cos(phi) + p[9] * Math.sin(phi) > Math.cos(Math.PI / 1440.0) - 1.0e-6 && p[10] == 0.0F;
            // the origin (world) sits on whole texels across the light: lx, ly of the world origin multiples of the texel
            double[] org = {p[12] + (double)window[0], p[13] + (double)window[1], p[14] + (double)window[2]};
            for (int r = 0; r < 2; r++) {
                double l = (p[r * 4] * org[0] + p[r * 4 + 1] * org[1] + p[r * 4 + 2] * org[2]) / p[21];
                onGrid &= Math.abs(l - Math.rint(l)) < 0.02;
            }
            // a receiver at player position q: ls = R (q - vvShadowOrigin), vvShadowOrigin = org + window - camera
            double[] q = {(rnd.nextDouble() - 0.5) * 180.0, (rnd.nextDouble() - 0.5) * 100.0, (rnd.nextDouble() - 0.5) * 180.0};
            double[] ls = new double[3];
            for (int r = 0; r < 3; r++) {
                for (int k = 0; k < 3; k++) {
                    ls[r] += p[r * 4 + k] * (q[k] - (org[k] - cam[k]));
                }
            }
            // pm_vv_shadow: o = org + r0 ls.x + r1 ls.y + r2 START, the receiver at t = START - ls.z along -r2 (the depth it returns for a hit there)
            double t = p[23] - ls[2];
            for (int k = 0; k < 3; k++) {
                double o = p[12 + k] + p[k] * ls[0] + p[4 + k] * ls[1] + p[8 + k] * p[23];
                worst = Math.max(worst, Math.abs(o - p[8 + k] * t - (cam[k] + q[k] - window[k])));
            }
        }
        check("rotation rows orthonormal", ortho);
        check("row 2 points at the light (within half a turn step, in the east-west plane)", towards);
        check("the origin sits on the texel grid (texel " + texel + ")", onGrid && Math.abs(p[21] - texel) < 1e-7);
        check("receiver point lies on the traced ray (worst " + worst + " blocks)", worst < 0.01);
        float[] r = new float[VibrantVisualsShadow.FLOATS];
        VibrantVisualsShadow.fill(0.25F, new double[] {0.5, 70.0, 0.5}, new int[] {-128, -64, -128}, 0, r, cell);
        check("the light is overhead at 0.25", r[9] > 0.9999F);
        VibrantVisualsShadow.fill(0.0F, new double[] {0.5, 70.0, 0.5}, new int[] {-128, -64, -128}, 0, r, cell);
        check("the light is in the east (+X) at 0", r[8] > 0.9999F);
        VibrantVisualsShadow.fill(0.1F, new double[] {-3.5, 70.0, -0.5}, new int[] {-128, -64, -128}, 0, r, cell);
        check("the shadow cell rounds down (" + cell[0] + ", " + cell[1] + ", " + cell[2] + ")", cell[0] == -2 && cell[1] == 35 && cell[2] == -1);
        VibrantVisualsShadow.fill(0.1F, new double[] {0.5, 70.0, 0.5}, new int[] {-128, -64, -128}, 250, r, cell);
        check("rays start above the highest block seen (top + 2), else at 384", r[3] == 252.0F && p[3] == 384.0F);
        // a world point keeps its texel position when the camera moves to another cell
        double[] w = {1234.3, 80.7, -987.6};
        double[] frac = new double[4];
        for (int m = 0; m < 2; m++) {
            double[] cam = {w[0] + m * 9.0, 75.0, w[2] - m * 5.0};
            int[] win = window(cam);
            VibrantVisualsShadow.fill(0.13F, cam, win, 0, r, cell);
            double x = w[0] - win[0] - r[12], y = w[1] - win[1] - r[13], z = w[2] - win[2] - r[14];
            double tx = ((r[0] * x + r[1] * y + r[2] * z) / r[20] * 0.5 + 0.5) * r[22], ty = ((r[4] * x + r[5] * y + r[6] * z) / r[20] * 0.5 + 0.5) * r[22];
            frac[m * 2] = tx - Math.floor(tx);
            frac[m * 2 + 1] = ty - Math.floor(ty);
        }
        check("texels stay on the world across cells", Math.abs(frac[0] - frac[2]) < 0.01 && Math.abs(frac[1] - frac[3]) < 0.01);
        schedule();
        dirty();
        reuse();
        System.out.println(failed == 0 ? "ALL PASS" : failed + " FAILED");
        System.exit(failed == 0 ? 0 : 1);
    }
}
