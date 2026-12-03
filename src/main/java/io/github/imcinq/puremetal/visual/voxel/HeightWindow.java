package io.github.imcinq.puremetal.visual.voxel;

import java.util.Arrays;

/**
 * Bookkeeping of the 512 x 512 heightmap window (32 x 32 chunks around the camera chunk), the same toroidal scheme as {@link VoxelWindow} without
 * revisions: a column's values are read from the loaded chunk on the render thread at upload time, so there is no job to go stale. A slot is
 * either valid (its owner's values were uploaded, or it is known zero), dirty (values wanted) or stale (zero upload wanted).
 */
public final class HeightWindow {
    public final int[] ownerX = new int[VoxelMath.HEIGHT_SLOTS];
    public final int[] ownerZ = new int[VoxelMath.HEIGHT_SLOTS];
    /** The slot's owner chunk is loaded and its values must be (re)uploaded. */
    public final boolean[] dirty = new boolean[VoxelMath.HEIGHT_SLOTS];
    /** The texture holds something that is not the owner's values: zero it. */
    public final boolean[] zeroPending = new boolean[VoxelMath.HEIGHT_SLOTS];
    /** The texture holds nonzero data of some owner (zero uploads are skipped for slots that are already zero). */
    public final boolean[] dataNonZero = new boolean[VoxelMath.HEIGHT_SLOTS];
    private boolean initialized;
    private int centerX;
    private int centerZ;

    public HeightWindow() {
        this.reset(true);
    }

    public void reset(final boolean textureIsZero) {
        this.initialized = false;
        Arrays.fill(this.ownerX, Integer.MIN_VALUE);
        Arrays.fill(this.ownerZ, Integer.MIN_VALUE);
        Arrays.fill(this.dirty, false);
        Arrays.fill(this.zeroPending, !textureIsZero);
        Arrays.fill(this.dataNonZero, !textureIsZero);
    }

    public int moveTo(final int cx, final int cz, final VoxelWindow.ChunkProbe probe) {
        if (this.initialized && cx == this.centerX && cz == this.centerZ) {
            return 0;
        }
        this.initialized = true;
        this.centerX = cx;
        this.centerZ = cz;
        int changed = 0;
        for (int sz = 0; sz < VoxelMath.HEIGHT_CHUNKS; sz++) {
            for (int sx = 0; sx < VoxelMath.HEIGHT_CHUNKS; sx++) {
                int slot = (sz << 5) | sx;
                int wx = VoxelMath.chunkOfHeightCoord(sx, cx);
                int wz = VoxelMath.chunkOfHeightCoord(sz, cz);
                if (this.ownerX[slot] == wx && this.ownerZ[slot] == wz) {
                    continue;
                }
                changed++;
                this.ownerX[slot] = wx;
                this.ownerZ[slot] = wz;
                this.dirty[slot] = probe.loaded(wx, wz);
                // The old owner's values are wrong for the new one: always zero them (a deferred value upload must never leave them visible);
                // the value upload, when it comes, overwrites the zeros in order.
                this.zeroPending[slot] = this.dataNonZero[slot];
            }
        }
        return changed;
    }

    /** The slot of a window chunk or -1. */
    public int slotOf(final int cx, final int cz) {
        if (!this.initialized || !VoxelMath.inHeightWindow(cx, this.centerX) || !VoxelMath.inHeightWindow(cz, this.centerZ)) {
            return -1;
        }
        int slot = VoxelMath.heightSlot(cx, cz);
        return this.ownerX[slot] == cx && this.ownerZ[slot] == cz ? slot : -1;
    }

    public void chunkLoaded(final int cx, final int cz) {
        int slot = this.slotOf(cx, cz);
        if (slot >= 0) {
            this.dirty[slot] = true; // a pending zero (a previous owner's data) stays pending until the values replace it
        }
    }

    public void chunkUnloaded(final int cx, final int cz) {
        int slot = this.slotOf(cx, cz);
        if (slot >= 0) {
            this.dirty[slot] = false;
            this.zeroPending[slot] = this.dataNonZero[slot];
        }
    }

    /** A block of the chunk changed (its top may have moved). */
    public void columnChanged(final int cx, final int cz) {
        int slot = this.slotOf(cx, cz);
        if (slot >= 0) {
            this.dirty[slot] = true;
        }
    }

    /** Values were uploaded for the slot ({@code anyNonZero}: some value is nonzero). */
    public void filled(final int slot, final boolean anyNonZero) {
        this.dirty[slot] = false;
        this.zeroPending[slot] = false;
        this.dataNonZero[slot] = anyNonZero;
    }

    public void zeroed(final int slot) {
        this.zeroPending[slot] = false;
        this.dataNonZero[slot] = false;
    }

    public int centerX() {
        return this.centerX;
    }

    public int centerZ() {
        return this.centerZ;
    }
}
