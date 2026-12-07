package io.github.imcinq.puremetal.visual.vibrantvisuals;

/**
 * The light space of Vibrant Visuals' shadow map, which Pure Metal traces from its voxel volume (pm_vv_shadow in vibrantvisuals.inc.m) and the receivers
 * read (vibrantvisuals/shaders/lib/shadow.glsl). The light turns in the east-west plane of the sky: its direction at shadow angle a is (cos 2 pi a,
 * sin 2 pi a, 0) (east at 0, overhead at 0.25), stepped to {@link #TURN_STEPS} positions a day so a map holds for a while. Rows: r0 the world z axis,
 * r1 = r2 x r0, r2 towards the light. The origin is the corner of the camera's {@link #INTERVAL} block cell, moved within the light plane onto the
 * texel grid, so every texel stays on the same place in the world while the origin moves. The map holds the light-space z (along r2, from the origin)
 * of the first solid voxel each texel's ray meets, or -1e30. Pure (JOML free), so tools/TestVibrantVisualsShadow.java can check it offline.
 */
public final class VibrantVisualsShadow {
    /** Half size of the map (blocks), the cell the origin follows (blocks), light positions per day. */
    static final float DISTANCE = 96.0F, INTERVAL = 2.0F, TURN_STEPS = 1440.0F;
    public static final int RESOLUTION = 4096;
    /** Light-space z the rays start at (they start lower when the volume's top is below it). */
    static final float START = 400.0F;
    /** Floats of the parameter block (VVShadowP: the light space, then the map to reuse, then the box count the native side sets). */
    public static final int FLOATS = 36;
    /** Rows a whole trace is spread over: a 4096 map costs about 12 ms GPU at once, a slice an eighth of it. */
    public static final int SLICES = 8;
    /** Player boxes (VVBox, {@link #BOX_FLOATS} floats each; {@link #BOXES_PER_PLAYER} per player) and patch rects per frame. */
    public static final int MAX_BOXES = 48, BOX_FLOATS = 12, BOXES_PER_PLAYER = 6, MAX_RECTS = 16;
    /** Rects one patch may hold (pm_vv_shadow's limit), changed volume boxes one plan takes (more: the map is traced anew). */
    public static final int PATCH_RECTS = 64, MAX_DIRTY = 128;
    /** Texels the changed boxes of one frame may cover before they are left to a whole trace in slices instead: one slice. */
    static final long DIRTY_BUDGET = (long)RESOLUTION * RESOLUTION / SLICES;

    private VibrantVisualsShadow() {
    }

    /**
     * Fills {@code out} (VVShadowP, {@link #FLOATS} floats) for this frame. {@code shadowAngle}: 0 to 0.5, the sun's angle by day and the moon's by night
     * (0 east, 0.25 overhead); {@code cam}: the camera position; {@code window}: the voxel window (VoxelFeed.debugWindow: [0] min block x, [1] volume
     * min y, [2] min block z); {@code top}: the volume y above which no block was seen (VoxelFeed.topY, 0 when unknown: the rays then start at the
     * volume's top). {@code cell} receives the camera's cell.
     */
    public static void fill(final float shadowAngle, final double[] cam, final int[] window, final int top, final float[] out, final int[] cell) {
        double phi = step(shadowAngle) / (double)TURN_STEPS * 2.0 * Math.PI;
        float c = (float)Math.cos(phi), s = (float)Math.sin(phi);
        float[][] rows = {{0.0F, 0.0F, 1.0F}, {s, -c, 0.0F}, {c, s, 0.0F}};
        for (int r = 0; r < 3; r++) {
            System.arraycopy(rows[r], 0, out, r * 4, 3);
        }
        out[3] = top > 0 ? Math.min(top + 2, 384) : 384.0F;
        out[7] = out[11] = out[15] = 0.0F;
        double texel = 2.0 * DISTANCE / RESOLUTION;
        double[] corner = new double[3];
        for (int i = 0; i < 3; i++) {
            cell[i] = (int)Math.floor(cam[i] / INTERVAL);
            corner[i] = cell[i] * (double)INTERVAL;
        }
        // the corner's light-space x and y moved down onto whole texels (z is free: the depth is relative to the origin)
        double lx = rows[0][0] * corner[0] + rows[0][1] * corner[1] + rows[0][2] * corner[2];
        double ly = rows[1][0] * corner[0] + rows[1][1] * corner[1] + rows[1][2] * corner[2];
        double dx = Math.floor(lx / texel) * texel - lx, dy = Math.floor(ly / texel) * texel - ly;
        for (int i = 0; i < 3; i++) {
            out[12 + i] = (float)(corner[i] + rows[0][i] * dx + rows[1][i] * dy - window[i]);
            out[16 + i] = cell[i];
        }
        out[19] = INTERVAL;
        out[20] = DISTANCE;
        out[21] = (float)texel;
        out[22] = RESOLUTION;
        out[23] = START;
        java.util.Arrays.fill(out, 24, out.length, 0.0F); // no map to reuse, no boxes
    }

    /** The stepped rotation of a shadow angle (fill's phi): maps of two angles with the same step are the same. */
    static int step(final float shadowAngle) {
        return (int)Math.floor(shadowAngle * TURN_STEPS + 0.5F);
    }

    /**
     * The texel rects of the map with parameters {@code p} that the player boxes may cover: one per player (its {@link #BOXES_PER_PLAYER} boxes), x, y, width,
     * height. The rasterisation is covered by a margin of two texels.
     */
    static int rects(final float[] p, final float[] boxes, final int boxCount, final int[] out, final int offset) {
        int n = 0;
        for (int first = 0; first < boxCount && offset + n < MAX_RECTS; first += BOXES_PER_PLAYER) {
            float minX = Float.MAX_VALUE, minY = Float.MAX_VALUE, maxX = -Float.MAX_VALUE, maxY = -Float.MAX_VALUE;
            for (int b = first; b < Math.min(first + BOXES_PER_PLAYER, boxCount); b++) {
                int o = b * BOX_FLOATS;
                float ux = boxes[o + 4], uy = boxes[o + 5], uz = boxes[o + 6], vx = boxes[o + 8], vy = boxes[o + 9], vz = boxes[o + 10];
                float wx = uy * vz - uz * vy, wy = uz * vx - ux * vz, wz = ux * vy - uy * vx;
                for (int c = 0; c < 8; c++) {
                    float a = (c & 1) == 0 ? -boxes[o + 3] : boxes[o + 3], bb = (c & 2) == 0 ? -boxes[o + 7] : boxes[o + 7], cc = (c & 4) == 0 ? -boxes[o + 11] : boxes[o + 11];
                    float x = boxes[o] + a * ux + bb * vx + cc * wx - p[12], y = boxes[o + 1] + a * uy + bb * vy + cc * wy - p[13], z = boxes[o + 2] + a * uz + bb * vz + cc * wz - p[14];
                    float tx = ((p[0] * x + p[1] * y + p[2] * z) / p[20] * 0.5F + 0.5F) * p[22];
                    float ty = ((p[4] * x + p[5] * y + p[6] * z) / p[20] * 0.5F + 0.5F) * p[22];
                    minX = Math.min(minX, tx);
                    maxX = Math.max(maxX, tx);
                    minY = Math.min(minY, ty);
                    maxY = Math.max(maxY, ty);
                }
            }
            int x0 = Math.max(0, (int)Math.floor(minX) - 2), y0 = Math.max(0, (int)Math.floor(minY) - 2);
            int x1 = Math.min(RESOLUTION, (int)Math.ceil(maxX) + 3), y1 = Math.min(RESOLUTION, (int)Math.ceil(maxY) + 3);
            if (x1 > x0 && y1 > y0) {
                int o = (offset + n++) * 4;
                out[o] = x0;
                out[o + 1] = y0;
                out[o + 2] = x1 - x0;
                out[o + 3] = y1 - y0;
            }
        }
        return n;
    }

    /**
     * The texel rect (x, y, width, height into {@code out} at {@code o}) a world box ({@code b} at {@code bo}: x0, y0, z0, x1, y1, z1) covers in the map with
     * parameters {@code p} for the voxel window {@code window}, cut at the rays' start height p[3] and with {@link #rects}' margin; false when it covers nothing.
     */
    static boolean boxRect(final float[] p, final int[] window, final int[] b, final int bo, final int[] out, final int o) {
        float minX = Float.MAX_VALUE, minY = Float.MAX_VALUE, maxX = -Float.MAX_VALUE, maxY = -Float.MAX_VALUE;
        float y0 = b[bo + 1] - window[1], y1 = Math.min(b[bo + 4] - window[1], p[3]);
        if (y1 <= y0) {
            return false;
        }
        for (int c = 0; c < 8; c++) {
            float x = ((c & 1) == 0 ? b[bo] : b[bo + 3]) - window[0] - p[12], y = ((c & 2) == 0 ? y0 : y1) - p[13];
            float z = ((c & 4) == 0 ? b[bo + 2] : b[bo + 5]) - window[2] - p[14];
            float tx = ((p[0] * x + p[1] * y + p[2] * z) / p[20] * 0.5F + 0.5F) * p[22];
            float ty = ((p[4] * x + p[5] * y + p[6] * z) / p[20] * 0.5F + 0.5F) * p[22];
            minX = Math.min(minX, tx);
            maxX = Math.max(maxX, tx);
            minY = Math.min(minY, ty);
            maxY = Math.max(maxY, ty);
        }
        int x0 = Math.max(0, (int)Math.floor(minX) - 2), r0 = Math.max(0, (int)Math.floor(minY) - 2);
        int x1 = Math.min(RESOLUTION, (int)Math.ceil(maxX) + 3), r1 = Math.min(RESOLUTION, (int)Math.ceil(maxY) + 3);
        if (x1 <= x0 || r1 <= r0) {
            return false;
        }
        out[o] = x0;
        out[o + 1] = r0;
        out[o + 2] = x1 - x0;
        out[o + 3] = r1 - r0;
        return true;
    }

    /**
     * Plans each frame's passes over two maps, the front (shadowtex0) and the back, so the 4096 map never costs a whole trace in one frame:
     * <ul>
     * <li>a change of the light step or the voxel window is traced into the back over {@link #SLICES} frames (a job);
     *     meanwhile the front and its shadow angle are held (the receivers' light space follows {@link #heldAngle}), then the maps swap;</li>
     * <li>a change of the camera's shadow cell moves the origin by whole texels (fill keeps the texels on the world): the back is made from the front
     *     at once (each texel reused at its offset, the strip that comes into view traced) and the maps swap; a job of the old cell ends;</li>
     * <li>every frame the front is patched over the rects of the player boxes, this frame's and last frame's (so the old shadow goes);</li>
     * <li>and over the rects of the volume boxes copied since the last plan (MetalVoxels.drainDirty: block changes, chunks coming and going), so they no longer
     *     cost a whole trace each. Those a running job's earlier slices missed are patched into its map at the swap. Too many boxes, or more than
     *     {@link #DIRTY_BUDGET} texels of them, are left to a job (after the running one).</li>
     * </ul>
     * Pure; MetalVibrantVisuals.shadowPass runs the plan ({@link #executed} or {@link #reset} afterwards).
     */
    public static final class Schedule {
        /** Trace the front whole (display parameters, no boxes). */
        public boolean full;
        /** Before the scroll: patch the front's last box rects without boxes ({@link #clean} parameters). */
        public int cleanCount;
        /** Make the back from the front ({@link #scrollParams}) and swap. */
        public boolean scroll;
        /** Trace rows sliceY0 to sliceY1 of the back ({@link #jobParams}; sliceY0 -1: none), then swap when swapAfterSlice. */
        public int sliceY0 = -1, sliceY1;
        public boolean swapAfterSlice;
        /** Patch the front over these rects with the boxes (display parameters). */
        public int patchCount;
        public final float[] display = new float[FLOATS], clean = new float[FLOATS], scrollParams = new float[FLOATS], jobParams = new float[FLOATS];
        public final int[] cleanRects = new int[MAX_RECTS * 4], patchRects = new int[PATCH_RECTS * 4];
        /** The shadow angle of the front this frame: the receivers' light space and the key light must use it. */
        public float heldAngle;
        private boolean pending, frontValid, jobActive;
        private float frontAngle, jobAngle;
        private final int[] cell = new int[3], frontCell = new int[3], jobCell = new int[3], scratch = new int[3];
        private int[] frontRest = new int[0], jobRest = new int[0];
        private int jobSlice, prevCount;
        private final int[] prevRects = new int[MAX_RECTS * 4];
        private final float[] last = new float[FLOATS];
        private final double[] lastOrg = new double[3], frontOrg = new double[3];
        /** Changed volume boxes (world x0, y0, z0, x1, y1, z1): this plan's, and those since the running job's first slice. */
        private final int[] curDirty = new int[MAX_DIRTY * 6], jobDirty = new int[MAX_DIRTY * 6], dirtyRects = new int[MAX_DIRTY * 2 * 4];
        private int jobDirtyCount;
        /** The front (or the running job's map) misses volume changes that only a whole trace brings in. */
        private boolean frontStale, jobStale;

        /** Forgets both maps: the next plan traces the front whole. */
        public void reset() {
            this.pending = this.frontValid = this.jobActive = this.frontStale = this.jobStale = false;
            this.prevCount = 0;
        }

        /** The plan ran. */
        public void executed() {
            this.pending = false;
        }

        /** True between a plan and its run. */
        public boolean pending() {
            return this.pending;
        }

        /**
         * This frame's plan. {@code angle}: the shadow angle now; {@code cam}, {@code window}, {@code top} as for {@link #fill};
         * {@code dirty}: {@code dirtyCount} volume boxes copied since the last plan (MetalVoxels.drainDirty, -1: too many); {@code boxes}: {@code boxCount} player
         * boxes in volume coordinates.
         */
        public void plan(final float angle, final double[] cam, final int[] window, final int top, final int[] dirty,
            final int dirtyCount, final int frameCounter, final float[] boxes, final int boxCount) {
            if (this.pending) {
                this.reset(); // the last plan never ran: what the maps hold is unknown
            }
            this.pending = true;
            this.full = this.scroll = this.swapAfterSlice = false;
            this.cleanCount = this.patchCount = 0;
            this.sliceY0 = -1;
            // the window's origin (not its filled columns: they come and go with copies); the top bound only rises with copied sections, which are patched
            int[] rest = {window[0], window[1], window[2], Math.min(frameCounter, 4)};
            int dirtyN = dirtyCount > MAX_DIRTY ? -1 : dirtyCount;
            for (int i = 0; i < dirtyN; i++) {
                // texture x and y are the world x and z modulo 256 (x, z, y order, as MetalVoxels.copy takes them); z the volume y
                int o = i * 6;
                int x0 = window[0] + ((dirty[o] - window[0]) & 255), z0 = window[2] + ((dirty[o + 1] - window[2]) & 255), y0 = window[1] + dirty[o + 2];
                this.curDirty[o] = x0;
                this.curDirty[o + 1] = y0;
                this.curDirty[o + 2] = z0;
                this.curDirty[o + 3] = x0 + dirty[o + 3];
                this.curDirty[o + 4] = y0 + dirty[o + 5];
                this.curDirty[o + 5] = z0 + dirty[o + 4];
            }
            fill(angle, cam, window, top, this.jobParams, this.cell);
            if (!this.frontValid) {
                this.frontValid = this.full = true;
                this.frontStale = this.jobStale = false;
                this.frontAngle = angle;
                this.frontRest = rest;
                this.jobActive = false;
                this.prevCount = 0;
                System.arraycopy(this.cell, 0, this.frontCell, 0, 3);
            } else if (!java.util.Arrays.equals(this.cell, this.frontCell)) {
                // the front's last rects, cleaned in last frame's light space, then reused into the back
                System.arraycopy(this.last, 0, this.clean, 0, FLOATS);
                for (int i = 0; i < 3; i++) {
                    this.clean[12 + i] = (float)(this.lastOrg[i] - window[i]);
                }
                this.cleanCount = this.prevCount;
                System.arraycopy(this.prevRects, 0, this.cleanRects, 0, this.prevCount * 4);
                fill(this.frontAngle, cam, window, top, this.scrollParams, this.scratch);
                for (int i = 0; i < 3; i++) {
                    this.scrollParams[24 + i] = (float)(this.frontOrg[i] - window[i]);
                    this.scrollParams[28 + i] = this.frontCell[i];
                }
                this.scrollParams[27] = 1.0F;
                this.scroll = true;
                System.arraycopy(this.cell, 0, this.frontCell, 0, 3);
                this.prevCount = 0;
                if (this.jobActive && !java.util.Arrays.equals(this.jobCell, this.cell)) {
                    this.jobActive = false;
                    this.frontStale = true; // whatever the job was for is still to come
                }
            }
            boolean jobRunning = this.jobActive;
            if (dirtyN < 0) {
                if (jobRunning) {
                    this.jobStale = true;
                } else {
                    this.frontStale = true;
                }
                dirtyN = 0;
            }
            if (jobRunning) {
                // the job's earlier slices were traced without these boxes: patched into its map at the swap
                if (this.jobDirtyCount + dirtyN > MAX_DIRTY) {
                    this.jobStale = true;
                } else {
                    System.arraycopy(this.curDirty, 0, this.jobDirty, this.jobDirtyCount * 6, dirtyN * 6);
                    this.jobDirtyCount += dirtyN;
                }
            }
            if (!this.jobActive && (step(this.frontAngle) != step(angle) || !java.util.Arrays.equals(this.frontRest, rest) || this.frontStale)) {
                this.frontStale = this.jobStale = false;
                this.jobDirtyCount = 0;
                this.jobActive = true;
                this.jobAngle = angle;
                this.jobRest = rest;
                this.jobSlice = 0;
                System.arraycopy(this.cell, 0, this.jobCell, 0, 3);
            }
            float held = this.frontAngle;
            if (this.jobActive) {
                fill(this.jobAngle, cam, window, top, this.jobParams, this.scratch);
                this.sliceY0 = this.jobSlice * RESOLUTION / SLICES;
                this.sliceY1 = (this.jobSlice + 1) * RESOLUTION / SLICES;
                if (++this.jobSlice == SLICES) {
                    this.swapAfterSlice = true;
                    this.jobActive = false;
                    this.frontAngle = held = this.jobAngle;
                    this.frontRest = this.jobRest;
                    this.prevCount = 0;
                    this.frontStale = this.jobStale;
                    this.jobStale = false;
                }
            }
            this.heldAngle = held;
            fill(held, cam, window, top, this.display, this.scratch);
            if (this.full || this.scroll || this.swapAfterSlice) {
                for (int i = 0; i < 3; i++) {
                    this.frontOrg[i] = (double)this.display[12 + i] + window[i];
                }
            }
            // last frame's rects (the old boxes' shadow goes), then this frame's
            System.arraycopy(this.prevRects, 0, this.patchRects, 0, this.prevCount * 4);
            int cur = rects(this.display, boxes, boxCount, this.prevRects, 0);
            System.arraycopy(this.prevRects, 0, this.patchRects, this.prevCount * 4, cur * 4);
            this.patchCount = this.prevCount + cur;
            this.prevCount = cur;
            if (!this.full) {
                // this plan's changed boxes, and at a swap those the job's earlier slices missed, into the front (no need after a whole trace)
                int n = 0;
                long area = 0L;
                for (int i = 0; i < dirtyN; i++) {
                    if (boxRect(this.display, window, this.curDirty, i * 6, this.dirtyRects, n * 4)) {
                        area += (long)this.dirtyRects[n * 4 + 2] * this.dirtyRects[n * 4 + 3];
                        n++;
                    }
                }
                if (this.swapAfterSlice) {
                    for (int i = 0; i < this.jobDirtyCount; i++) {
                        if (boxRect(this.display, window, this.jobDirty, i * 6, this.dirtyRects, n * 4)) {
                            area += (long)this.dirtyRects[n * 4 + 2] * this.dirtyRects[n * 4 + 3];
                            n++;
                        }
                    }
                    this.jobDirtyCount = 0;
                }
                if (n > PATCH_RECTS - this.patchCount) {
                    // more rects than the patch holds: their bounding rect
                    int x0 = RESOLUTION, y0 = RESOLUTION, x1 = 0, y1 = 0;
                    for (int i = 0; i < n; i++) {
                        x0 = Math.min(x0, this.dirtyRects[i * 4]);
                        y0 = Math.min(y0, this.dirtyRects[i * 4 + 1]);
                        x1 = Math.max(x1, this.dirtyRects[i * 4] + this.dirtyRects[i * 4 + 2]);
                        y1 = Math.max(y1, this.dirtyRects[i * 4 + 1] + this.dirtyRects[i * 4 + 3]);
                    }
                    this.dirtyRects[0] = x0;
                    this.dirtyRects[1] = y0;
                    this.dirtyRects[2] = x1 - x0;
                    this.dirtyRects[3] = y1 - y0;
                    area = (long)(x1 - x0) * (y1 - y0);
                    n = 1;
                }
                if (area > DIRTY_BUDGET) {
                    // too much for one frame: a job traces it in slices. A running job's map gets these boxes at its swap (jobDirty, or a job after it),
                    // a job begun in this plan traces them anyway
                    if (!this.jobActive) {
                        this.frontStale = true;
                    }
                } else {
                    System.arraycopy(this.dirtyRects, 0, this.patchRects, this.patchCount * 4, n * 4);
                    this.patchCount += n;
                }
            }
            System.arraycopy(this.display, 0, this.last, 0, FLOATS);
            for (int i = 0; i < 3; i++) {
                this.lastOrg[i] = (double)this.display[12 + i] + window[i];
            }
        }
    }
}
