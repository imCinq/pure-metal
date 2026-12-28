package io.github.imcinq.puremetal.visual.voxel;

import java.util.Arrays;

/**
 * The bookkeeping of the voxel volume's toroidal window (Shaders phase 3): which chunk owns each of the 256 column slots, what the texture holds
 * there, which work is wanted and which finished jobs are still valid. Pure Java (no Minecraft, no Metal) so the rules are testable offline.
 * Render thread only; jobs cross to the worker as plain values and come back checked here by {@link #acceptColumn} and {@link #acceptSection}.
 *
 * <p>Slot data states: ZERO (the texture holds zeros for this slot: never written or explicitly zeroed), FILLED (it holds a snapshot of the owner
 * chunk), STALE (it holds something that is no longer the owner's data: a zero upload is wanted at once so stale blocks never shadow anything).
 * Every event that can make an in-flight job wrong bumps the slot's revision ({@code rev}: owner change, chunk load, chunk unload, reset), and every
 * block edit bumps the revision of its section ({@code secRev}); a result is accepted only when both still equal the values the job was taken with.
 */
public final class VoxelWindow {
    public static final byte ZERO = 0;
    public static final byte FILLED = 1;
    public static final byte STALE = 2;

    public final int[] ownerX = new int[VoxelMath.SLOTS];
    public final int[] ownerZ = new int[VoxelMath.SLOTS];
    public final byte[] state = new byte[VoxelMath.SLOTS];
    public final int[] rev = new int[VoxelMath.SLOTS];
    public final int[] secRev = new int[VoxelMath.SLOTS * VoxelMath.SECTIONS];
    /** The client has a chunk for the owner of this slot (its blocks can be snapshotted). */
    public final boolean[] loaded = new boolean[VoxelMath.SLOTS];
    /** A full column snapshot is wanted (not yet taken). */
    public final boolean[] needFull = new boolean[VoxelMath.SLOTS];
    /** A full column job is in flight (taken, result not yet accepted or rejected). */
    public final boolean[] fullInFlight = new boolean[VoxelMath.SLOTS];
    private final boolean[] retrying = new boolean[VoxelMath.SLOTS];
    /** Bit s: section s was edited and a section snapshot is wanted. */
    public final int[] dirtySections = new int[VoxelMath.SLOTS];
    /** The texture slot must be zeroed (state STALE). */
    public final boolean[] zeroPending = new boolean[VoxelMath.SLOTS];

    private boolean initialized;
    private int centerX;
    private int centerZ;
    private int epoch;
    private int filled;

    public VoxelWindow() {
        this.reset(true);
    }

    public int epoch() {
        return this.epoch;
    }

    public int centerX() {
        return this.centerX;
    }

    public int centerZ() {
        return this.centerZ;
    }

    public boolean hasCenter() {
        return this.initialized;
    }

    /** Number of slots whose texture holds a filled snapshot of their owner. */
    public int filledCount() {
        return this.filled;
    }

    /**
     * Forgets everything (level change, dimension change, feature toggled): the epoch changes so every job in flight is stale, and every slot is
     * wanted zeroed unless {@code textureIsZero} (a texture that was just created and zero filled).
     */
    public void reset(final boolean textureIsZero) {
        this.epoch++;
        this.initialized = false;
        this.filled = 0;
        Arrays.fill(this.loaded, false);
        Arrays.fill(this.needFull, false);
        Arrays.fill(this.fullInFlight, false);
        Arrays.fill(this.retrying, false);
        Arrays.fill(this.dirtySections, 0);
        Arrays.fill(this.ownerX, Integer.MIN_VALUE);
        Arrays.fill(this.ownerZ, Integer.MIN_VALUE);
        for (int i = 0; i < VoxelMath.SLOTS; i++) {
            this.rev[i]++;
            this.state[i] = textureIsZero ? ZERO : STALE;
            this.zeroPending[i] = !textureIsZero;
        }
    }

    /** Callback to ask whether the client currently has the chunk. */
    public interface ChunkProbe {
        boolean loaded(int cx, int cz);
    }

    /**
     * Centers the window on chunk (cx, cz). Slots whose owner changes are marked stale and zeroed first, and wanted filled when the chunk is
     * already loaded. Returns the number of slots that changed owner (a teleport changes most of them).
     */
    public int moveTo(final int cx, final int cz, final ChunkProbe probe) {
        if (this.initialized && cx == this.centerX && cz == this.centerZ) {
            return 0;
        }
        this.initialized = true;
        this.centerX = cx;
        this.centerZ = cz;
        int changed = 0;
        for (int sz = 0; sz < VoxelMath.WINDOW_CHUNKS; sz++) {
            for (int sx = 0; sx < VoxelMath.WINDOW_CHUNKS; sx++) {
                int slot = (sz << 4) | sx;
                int wx = VoxelMath.chunkOfSlotCoord(sx, cx);
                int wz = VoxelMath.chunkOfSlotCoord(sz, cz);
                if (this.ownerX[slot] == wx && this.ownerZ[slot] == wz) {
                    continue;
                }
                changed++;
                this.ownerChanged(slot, wx, wz, probe.loaded(wx, wz));
            }
        }
        return changed;
    }

    private void ownerChanged(final int slot, final int wx, final int wz, final boolean isLoaded) {
        this.ownerX[slot] = wx;
        this.ownerZ[slot] = wz;
        this.rev[slot]++;
        this.invalidate(slot);
        this.loaded[slot] = isLoaded;
        this.needFull[slot] = isLoaded;
        this.retrying[slot] = false;
        this.fullInFlight[slot] = false;
        this.dirtySections[slot] = 0;
    }

    /** The texture slot now holds nothing valid: zero it unless it is already zero. */
    private void invalidate(final int slot) {
        if (this.state[slot] == FILLED) {
            this.filled--;
        }
        if (this.state[slot] != ZERO) {
            this.state[slot] = STALE;
            this.zeroPending[slot] = true;
        }
    }

    /** The client received (or re-received) the chunk. Ignored outside the window. */
    public void chunkLoaded(final int cx, final int cz) {
        int slot = this.slotOf(cx, cz);
        if (slot < 0) {
            return;
        }
        this.rev[slot]++;
        this.loaded[slot] = true;
        this.retrying[slot] = false;
        this.needFull[slot] = true;
        this.fullInFlight[slot] = false;
        this.dirtySections[slot] = 0;
        // The old content stays until the new snapshot replaces it (a re-sent chunk is almost the same data); it is not stale, only outdated.
    }

    /** The client dropped the chunk: the slot is zeroed and flagged unknown. */
    public void chunkUnloaded(final int cx, final int cz) {
        int slot = this.slotOf(cx, cz);
        if (slot < 0) {
            return;
        }
        this.rev[slot]++;
        this.loaded[slot] = false;
        this.needFull[slot] = false;
        this.fullInFlight[slot] = false;
        this.dirtySections[slot] = 0;
        this.invalidate(slot);
    }

    /** A block of section {@code sectionIndex} (0..23, volume relative) of chunk (cx, cz) changed. */
    public void blockChanged(final int cx, final int cz, final int sectionIndex) {
        int slot = this.slotOf(cx, cz);
        if (slot < 0 || sectionIndex < 0 || sectionIndex >= VoxelMath.SECTIONS || !this.loaded[slot]) {
            return;
        }
        this.secRev[slot * VoxelMath.SECTIONS + sectionIndex]++;
        if (this.retrying[slot] && !this.fullInFlight[slot]) {
            this.needFull[slot] = true;
        }
        if (!this.needFull[slot]) {
            // A pending full snapshot will include the change; otherwise (filled or a full job in flight, which is older) the section is redone.
            this.dirtySections[slot] |= 1 << sectionIndex;
        }
    }

    /** The slot of a window chunk, or -1 when the chunk is outside the window or the slot belongs to another chunk. */
    public int slotOf(final int cx, final int cz) {
        if (!this.initialized || !VoxelMath.inWindow(cx, this.centerX) || !VoxelMath.inWindow(cz, this.centerZ)) {
            return -1;
        }
        int slot = VoxelMath.slot(cx, cz);
        return this.ownerX[slot] == cx && this.ownerZ[slot] == cz ? slot : -1;
    }

    // ---- work and results -----------------------------------------------------------------------------------------------------

    /** Takes the full column snapshot wanted at {@code slot}: returns its revision (to put into the job). */
    public int takeFull(final int slot) {
        this.needFull[slot] = false;
        this.fullInFlight[slot] = true;
        // Edits made before this snapshot are in it.
        this.dirtySections[slot] = 0;
        return this.rev[slot];
    }

    /** Keep edits pending during a retry so a failed retry can see that the chunk changed. */
    int dispatchableSections(final int slot) {
        return !this.retrying[slot] && (this.fullInFlight[slot] || this.state[slot] == FILLED) ? this.dirtySections[slot] : 0;
    }

    /** Takes the dirty section bits of {@code slot}; the job carries {@link #sectionRevision} per section. */
    public int takeSections(final int slot) {
        int mask = this.dirtySections[slot];
        this.dirtySections[slot] = 0;
        return mask;
    }

    public int sectionRevision(final int slot, final int sectionIndex) {
        return this.secRev[slot * VoxelMath.SECTIONS + sectionIndex];
    }

    private boolean current(int slot, int jobEpoch, int jobRev, int cx, int cz) {
        return jobEpoch == this.epoch && this.ownerX[slot] == cx && this.ownerZ[slot] == cz && this.rev[slot] == jobRev;
    }

    /** Supersede queued results with one fresh column. A persistent failure waits for an edit or reload. */
    public void snapshotFailed(int slot, int jobEpoch, int jobRev, int cx, int cz) {
        if (!this.current(slot, jobEpoch, jobRev, cx, cz) || !this.loaded[slot]) {
            return;
        }
        this.rev[slot]++;
        this.fullInFlight[slot] = false;
        this.needFull[slot] = !this.retrying[slot] || this.dirtySections[slot] != 0;
        this.retrying[slot] = true;
        this.dirtySections[slot] = 0;
    }

    /** True when the full column result taken with {@code jobRev} at {@code jobEpoch} for chunk (cx, cz) may still be uploaded. Marks the slot filled. */
    public boolean acceptColumn(final int slot, final int jobEpoch, final int jobRev, final int cx, final int cz) {
        if (!this.current(slot, jobEpoch, jobRev, cx, cz)) {
            return false;
        }
        this.retrying[slot] = false;
        this.fullInFlight[slot] = false;
        if (this.state[slot] != FILLED) {
            this.filled++;
        }
        this.state[slot] = FILLED;
        // The column upload overwrites everything: a pending zero is implied.
        this.zeroPending[slot] = false;
        return true;
    }

    /** True when the section result may still be uploaded (the slot was filled, nothing structural changed, no later edit of that section). */
    public boolean acceptSection(final int slot, final int jobEpoch, final int jobRev, final int cx, final int cz, final int sectionIndex, final int jobSecRev) {
        return this.current(slot, jobEpoch, jobRev, cx, cz)
            && this.state[slot] == FILLED && !this.zeroPending[slot] && this.secRev[slot * VoxelMath.SECTIONS + sectionIndex] == jobSecRev;
    }

    /** A zero upload for {@code slot} was issued: the slot is unknown again (and not stale). */
    public void zeroed(final int slot) {
        this.zeroPending[slot] = false;
        if (this.state[slot] == STALE) {
            this.state[slot] = ZERO;
        }
    }

    /** Bit (cz & 15) * 16 + (cx & 15) set for each FILLED slot: the debug march's known-columns mask (8 ints). */
    public void filledMask(final int[] out) {
        Arrays.fill(out, 0, 8, 0);
        for (int slot = 0; slot < VoxelMath.SLOTS; slot++) {
            if (this.state[slot] == FILLED) {
                out[slot >> 5] |= 1 << (slot & 31);
            }
        }
    }
}
