package io.github.imcinq.puremetal.visual.voxel;

import io.github.imcinq.puremetal.backend.MetalNative;
import io.github.imcinq.puremetal.backend.MetalVoxels;
import io.github.imcinq.puremetal.visual.Shaders;
import java.lang.invoke.MethodHandles;
import java.lang.invoke.VarHandle;
import java.lang.reflect.Field;
import java.nio.ByteOrder;
import java.util.ArrayDeque;
import java.util.Arrays;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.atomic.AtomicInteger;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.core.BlockPos;
import net.minecraft.util.SimpleBitStorage;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.level.ChunkPos;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.HashMapPalette;
import net.minecraft.world.level.chunk.LevelChunk;
import net.minecraft.world.level.chunk.LevelChunkSection;
import net.minecraft.world.level.chunk.LinearPalette;
import net.minecraft.world.level.chunk.Palette;
import net.minecraft.world.level.chunk.PalettedContainer;
import net.minecraft.world.level.levelgen.Heightmap;
import org.jspecify.annotations.Nullable;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * The feed of the voxel volume (Shaders phase 3, Medium and High only): keeps {@link MetalVoxels}' 3D block map, coarse grid and heightmap in step
 * with the client's loaded chunks.
 *
 * <p>Threads. The client thread is the render thread (Minecraft runs the game loop and the frame on one thread), so every hook and {@link #frame}
 * run on it. Only the classification of block states into shape ids runs elsewhere, on one daemon worker ("Pure Metal voxels", utility QoS):
 * <ul>
 * <li>It never touches the level, a chunk or a section. Its inputs are {@link PalettedContainer#copy()} snapshots taken on the client thread (a
 * deep copy: palette and bit storage are cloned, nothing is shared with the live section) and BlockState, Block and VoxelShape objects, which are
 * immutable once the registries are frozen and are read concurrently by vanilla's own chunk-meshing worker threads (the classifier asks the same
 * level independent question: the collision shape in an EmptyBlockGetter).</li>
 * <li>The worker owns its shape cache, optional palette scratch, and the job it is working on between the queue hand off
 * and the result hand off. The two queues are {@link LinkedBlockingQueue} and {@link ConcurrentLinkedQueue}: their hand offs are the happens-before
 * edges; results come back in submission order.</li>
 * <li>Staleness is decided on the render thread only ({@link VoxelWindow#acceptColumn}, {@link VoxelWindow#acceptSection}); the worker only skips
 * jobs of an older epoch (an atomic read) to save work.</li>
 * </ul>
 * With Shaders Off or Low (or -Dpuremetal.shadersVoxels=false) nothing is allocated, no thread exists and {@link #frame} returns after one volatile read.
 */
public final class VoxelFeed {
    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    private static final boolean FORCED_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.shadersVoxels"));
    /** CPU budget of {@link #frame} in a normal frame, and during the burst after a teleport, dimension change or first start. */
    private static final long BUDGET_NS = 300_000L;
    private static final long BURST_BUDGET_NS = 1_500_000L;
    private static final int BURST_FRAMES = 150;
    private static final int MAX_IN_FLIGHT = 24;
    private static final int MAX_SECTIONS_PER_JOB = 4;
    private static final long SNAPSHOT_BUDGET_NS = 200_000L;

    /** True while the volume exists; read by the hooks of every chunk and block change, so it is the cheapest possible test. */
    private static volatile boolean active;
    private static volatile boolean reconcileRequested;
    private static @Nullable State state;
    private static int failedGeneration = -1;
    private static boolean loggedStart;

    private VoxelFeed() {
    }

    /** True for the presets that build the volume (Medium, High) unless -Dpuremetal.shadersVoxels=false. */
    public static boolean wanted() {
        return wantedFor(Shaders.preset(), FORCED_OFF) && (Shaders.shadows() || Shaders.reflections());
    }

    static boolean wantedFor(final Shaders.Preset preset, final boolean forcedOff) {
        return !forcedOff && (preset == Shaders.Preset.MEDIUM || preset == Shaders.Preset.HIGH || preset == Shaders.Preset.ULTRA);
    }

    public static boolean running() {
        return active;
    }

    // ---- hooks (client thread) ------------------------------------------------------------------------------------------------

    /** A client chunk was created or replaced from packet data. */
    public static void onChunkLoaded(final LevelChunk chunk) {
        if (!active) {
            return;
        }
        State s = state;
        if (s == null || chunk.getLevel() != s.level) {
            return;
        }
        ChunkPos pos = chunk.getPos();
        s.window.chunkLoaded(pos.x(), pos.z());
        if (s.colored != null) s.colored.invalidate(pos.x(), pos.z());
        s.heights.chunkLoaded(pos.x(), pos.z());
    }

    /** The client dropped the chunk (left the view distance). */
    public static void onChunkDropped(final ChunkPos pos) {
        if (!active) {
            return;
        }
        State s = state;
        if (s == null) {
            return;
        }
        s.window.chunkUnloaded(pos.x(), pos.z());
        if (s.colored != null) s.colored.invalidate(pos.x(), pos.z());
        s.heights.chunkUnloaded(pos.x(), pos.z());
    }

    /** The client view distance changed: ClientChunkCache.updateViewRadius discards chunks without calling drop, so reconcile on the next frame. */
    public static void onViewRadiusChanged() {
        if (active) {
            reconcileRequested = true;
        }
    }

    /** A block of a client chunk changed state (place, break, any update that went through LevelChunk.setBlockState). */
    public static void onBlockChanged(final LevelChunk chunk, final BlockPos pos) {
        if (!active) {
            return;
        }
        State s = state;
        if (s == null || chunk.getLevel() != s.level) {
            return;
        }
        int cx = pos.getX() >> 4;
        int cz = pos.getZ() >> 4;
        int sec = VoxelMath.sectionIndex(pos.getY() >> 4, s.volumeMinY);
        if (sec >= 0) {
            s.window.blockChanged(cx, cz, sec);
        }
        s.heights.columnChanged(cx, cz);
        if (s.colored != null) s.colored.blockChanged(pos.getX(), pos.getY(), pos.getZ());
    }

    // ---- per frame (render thread, outside any pass) ----------------------------------------------------------------------------

    /** Called once per frame at the head of GameRenderer.render, before any world pass is recorded. */
    public static void frame(final @Nullable Minecraft mc) {
        if (!active && !wanted()) {
            return; // Off and Low: one volatile read and a static check, nothing else
        }
        if (!wanted() || mc == null || mc.level == null || !MetalVoxels.supported()) {
            if (state != null) {
                shutdown();
            }
            return;
        }
        if (failedGeneration == (int)Shaders.generation()) {
            return;
        }
        try {
            run(mc, mc.level);
        } catch (RuntimeException | Error error) {
            LOGGER.error("Pure Metal: the voxel volume failed and is turned off until the Shaders setting changes", error);
            failedGeneration = (int)Shaders.generation();
            shutdown();
        }
    }

    private static void run(final Minecraft mc, final ClientLevel level) {
        Entity camera = mc.getCameraEntity();
        if (camera == null) {
            return;
        }
        long t0 = System.nanoTime();
        State s = state;
        if (s == null) {
            s = start(level);
            if (s == null) {
                failedGeneration = (int)Shaders.generation();
                return;
            }
        } else if (s.level != level) {
            s.resetLevel(level);
        }
        int cx = (int)Math.floor(camera.getX()) >> 4;
        int cz = (int)Math.floor(camera.getZ()) >> 4;
        int vmin = VoxelMath.volumeMinY(level.getMinY(), level.getHeight(), (int)Math.floor(camera.getY()));
        boolean glass = Shaders.preset() == Shaders.Preset.ULTRA;
        if (vmin != s.volumeMinY || glass != s.glass) {
            s.glass = glass;
            TOP.set(0);
            HEIGHT_TOP.set(0);
            s.volumeMinY = vmin;
            s.resetContent();
        }
        s.centerBlockX = (int)Math.floor(camera.getX());
        s.centerBlockY = (int)Math.floor(camera.getY());
        s.centerBlockZ = (int)Math.floor(camera.getZ());
        VoxelWindow.ChunkProbe probe = (x, z) -> level.getChunkSource().getChunkNow(x, z) != null;
        int moved = s.window.moveTo(cx, cz, probe);
        s.heights.moveTo(cx, cz, probe);
        // Refresh loaded columns nearest first within the usual upload budget. Clear weather ignores
        // the rain bit, so drying out needs no uploads and ordinary dry chunk loads skip biome queries.
        boolean raining = Shaders.quality() >= 2 && level.getRainLevel(1.0F) > 0.0F;
        if (raining && !s.raining) {
            for (int i = 0; i < VoxelMath.HEIGHT_SLOTS; i++) {
                if (s.heights.dataNonZero[i] && !s.heights.zeroPending[i]) {
                    s.heights.dirty[i] = true;
                }
            }
        }
        s.raining = raining;
        if (moved > 0) {
            s.sortOrder(cx, cz);
            if (moved >= 32) {
                s.burst = BURST_FRAMES; // teleport, dimension change, first start
            }
        }
        if (reconcileRequested || ++s.frames % RECONCILE_FRAMES == 0) {
            reconcileRequested = false;
            s.reconcile(level);
        }
        boolean burst = s.burst > 0;
        if (burst) {
            s.burst--;
        }
        long budget = burst ? BURST_BUDGET_NS : BUDGET_NS;
        long deadline = t0 + budget;
        s.lastUploadNs = 0L;
        boolean staging = MetalVoxels.beginFrame();
        try {
            if (Shaders.coloredLightStrength() == 0) {
                s.colored = null;
                MetalVoxels.disableColoredLight();
            } else if (staging) {
                if (s.colored == null) s.colored = new ColoredLight();
                s.colored.update(level, s.centerBlockX, s.centerBlockY, s.centerBlockZ, Shaders.quality() == 3, t0);
            }
            s.uploadZeros(burst);
            if (staging) {
                s.uploadResults(deadline);
                s.uploadHeights(level, deadline);
            }
            s.dispatch(level, deadline);
        } finally {
            MetalVoxels.endFrame();
        }
        long used = System.nanoTime() - t0;
        s.lastFrameNs = used;
        s.tick(t0);
    }

    private static @Nullable State start(final ClientLevel level) {
        if (!MetalVoxels.create()) {
            LOGGER.warn("Pure Metal: the voxel volume could not be allocated (the Shaders sun shadows stay off)");
            return null;
        }
        State s = new State(level);
        state = s;
        active = true;
        s.burst = BURST_FRAMES;
        if (!loggedStart) {
            loggedStart = true;
            LOGGER.info("Pure Metal: voxel volume active (256 x 384 x 256 blocks, {} MB)", MetalVoxels.memoryBytes() >> 20);
        }
        return s;
    }

    /** Frees the volume, the worker and every pooled buffer (Shaders turned down, level left, a failure). Safe to call when nothing runs. */
    public static void shutdown() {
        active = false;
        State s = state;
        state = null;
        if (s != null) {
            s.stopWorker();
        }
        MetalVoxels.release();
    }

    // ---- debug view and stats ----------------------------------------------------------------------------------------------

    /** True when the debug march can run this frame (the volume exists and its window is centered). */
    public static boolean debugReady() {
        State s = state;
        return s != null && s.window.hasCenter() && MetalVoxels.active();
    }

    /** True when the volume holds any reflective block (the frame then needs the light data; cheap, once per frame). */
    public static boolean hasReflective() {
        State s = state;
        return s != null && !s.reflective.isEmpty();
    }

    /**
     * True when a section with a reflective block is in view and near enough to reflect ({@link io.github.imcinq.puremetal.visual.ReflectionModel#RANGE}).
     * {@code vp}: the effective camera-relative view-projection.
     */
    public static boolean reflectiveVisible(final float[] vp, final double camX, final double camY, final double camZ) {
        State s = state;
        if (s == null) {
            return false;
        }
        for (int bit = s.reflective.nextSetBit(0); bit >= 0; bit = s.reflective.nextSetBit(bit + 1)) {
            int slot = bit / 24;
            double x = (s.window.ownerX[slot] << 4) + 8 - camX;
            double y = s.volumeMinY + (bit % 24) * 16 + 8 - camY;
            double z = (s.window.ownerZ[slot] << 4) + 8 - camZ;
            if (io.github.imcinq.puremetal.visual.ReflectionModel.sectionVisible(vp, x, y, z)) {
                return true;
            }
        }
        return false;
    }

    /** Window origin and filled-column mask for the debug view: out[0] = window min block x, [1] = volume min y, [2] = window min block z, [3..10] = mask. */
    public static boolean debugWindow(final int[] out) {
        State s = state;
        if (s == null || !s.window.hasCenter()) {
            return false;
        }
        out[0] = VoxelMath.windowMin(s.window.centerX()) << 4;
        out[1] = s.volumeMinY;
        out[2] = VoxelMath.windowMin(s.window.centerZ()) << 4;
        int[] mask = new int[8];
        s.window.filledMask(mask);
        System.arraycopy(mask, 0, out, 3, 8);
        return true;
    }

    /** The voxel part of the F3 Shaders line, or null when Shaders is below Medium (or the feature is forced off). */
    public static @Nullable String debugText() {
        if (!wanted()) {
            return null;
        }
        State s = state;
        if (s == null) {
            return "voxels: starting";
        }
        return String.format("voxels: %d/%d cols, %d up/s, backlog %d, %.2f ms", s.window.filledCount(), VoxelMath.SLOTS, s.uploadsPerSecond, s.backlog(),
            s.lastUploadNs / 1.0e6);
    }

    // ---- state ---------------------------------------------------------------------------------------------------------------

    /** One unit of worker input and output. Pooled: the arrays are reused. */
    private static final class Job {
        boolean full;
        boolean panes;
        int epoch;
        int slot;
        int rev;
        int cx;
        int cz;
        int volumeMinY;
        int sectionMask;
        int sectionCount;
        /** Highest section with any block in this job (-1 none), set by the worker, published only when the job is accepted in the live epoch. */
        int top = -1;
        final int[] secRev = new int[VoxelMath.SECTIONS];
        @SuppressWarnings("unchecked")
        final PalettedContainer<BlockState>[] containers = new PalettedContainer[VoxelMath.SECTIONS];
        /** Column or section shape bytes, coarse bytes, then one packed south arm bit per block. */
        byte[] out;
        /** Reflective material levels, 2 bits per block, MATERIAL_BYTES per volume section; only the sections in materialMask are valid. Allocated on first use. */
        byte @Nullable [] materials;
        int materialMask;
        boolean failed;
        boolean skipped;

        void clear() {
            Arrays.fill(this.containers, null);
            this.sectionMask = 0;
            this.sectionCount = 0;
            this.top = -1;
            this.panes = false;
            this.materialMask = 0;
            this.failed = false;
            this.skipped = false;
        }
    }

    private static final int RECONCILE_FRAMES = 30;
    private static final int FULL_BASE = VoxelMath.COLUMN_BYTES + VoxelMath.COLUMN_COARSE_BYTES;
    private static final int SECTION_BASE = VoxelMath.SECTION_BYTES + VoxelMath.SECTION_COARSE_BYTES;
    private static final int ARM_BYTES = VoxelMath.SECTION_BYTES / 8;
    private static final int FULL_OUT = FULL_BASE + ARM_BYTES * VoxelMath.SECTIONS;
    private static final int SECTION_OUT = SECTION_BASE + ARM_BYTES;

    /** One section of the material volume: 16 x 16 texels, 4 layers, each texel 4 blocks high (2 bits per block). */
    static final int MATERIAL_BYTES = 16 * 16 * 4;

    /** The two bits of one block in a section's material bytes. */
    static void putMaterial(final byte[] out, final int base, final int x, final int y, final int z, final int level) {
        out[base + (y >> 2) * 256 + z * 16 + x] |= (byte)(level << ((y & 3) * 2));
    }

    private static void uploadArms(int at, int slot, int first, int count) {
        // Separate overlap keys keep the two disjoint copies in the same batch.
        int key = (VoxelMath.SLOTS + slot) * VoxelMath.SECTIONS + first;
        MetalVoxels.copy(MetalVoxels.TARGET_VOLUME, false, at, 16, 256, (slot & 15) * 16, (slot >> 4) * 16,
            VoxelMath.HEIGHT_Y + first * 2, 16, 16, count * 2, key, key + count);
    }


    private static final class State {
        final VoxelWindow window = new VoxelWindow();
        final HeightWindow heights = new HeightWindow();
        ClientLevel level;
        int volumeMinY = Integer.MIN_VALUE;
        int centerBlockX;
        int centerBlockY;
        int centerBlockZ;
        int burst;
        int frames;
        final int[] order = new int[VoxelMath.SLOTS];
        final int[] heightOrder = new int[VoxelMath.HEIGHT_SLOTS];
        final AtomicInteger liveEpoch = new AtomicInteger();
        final LinkedBlockingQueue<Job> in = new LinkedBlockingQueue<>();
        final ConcurrentLinkedQueue<Job> out = new ConcurrentLinkedQueue<>();
        final ArrayDeque<Job> finished = new ArrayDeque<>();
        final ArrayDeque<Job> jobPool = new ArrayDeque<>();
        final ArrayDeque<byte[]> fullPool = new ArrayDeque<>();
        final ArrayDeque<byte[]> sectionPool = new ArrayDeque<>();
        final Thread worker;
        volatile boolean stop;
        volatile int cacheGeneration;
        volatile boolean glass;
        int inFlight;
        /** Bit slot * 24 + section: the material volume holds a reflective block there. */
        final java.util.BitSet reflective = new java.util.BitSet(VoxelMath.SLOTS * VoxelMath.SECTIONS);
        final byte[] heightScratch = new byte[512];
        final BlockPos.MutableBlockPos rainPos = new BlockPos.MutableBlockPos();
        boolean raining;
        @Nullable ColoredLight colored;
        long lastFrameNs;
        long lastUploadNs;
        long secondStart;
        int uploadsThisSecond;
        int uploadsPerSecond;
        long emaNsPerItem = 20_000L;

        State(final ClientLevel level) {
            this.level = level;
            // The textures are undefined until written: every slot starts stale, so the first frames zero them (explicit, never assumed).
            this.window.reset(false);
            this.heights.reset(false);
            this.liveEpoch.set(this.window.epoch());
            TOP.set(0);
            HEIGHT_TOP.set(0);
            this.worker = new Thread(this::workerLoop, "Pure Metal voxels");
            this.worker.setDaemon(true);
            this.worker.setPriority(Thread.MIN_PRIORITY);
            this.worker.start();
        }

        void stopWorker() {
            this.stop = true;
            this.worker.interrupt();
            this.in.clear();
            this.out.clear();
            this.finished.clear();
            this.jobPool.clear();
            this.fullPool.clear();
            this.sectionPool.clear();
        }

        /** A different level object (dimension change, rejoin): everything in the texture is stale and every job in flight is void. */
        void resetLevel(final ClientLevel next) {
            this.level = next;
            this.resetContent();
            this.volumeMinY = Integer.MIN_VALUE;
            this.burst = BURST_FRAMES;
        }

        void resetContent() {
            this.colored = null;
            MetalVoxels.disableColoredLight();
            this.window.reset(false);
            this.heights.reset(false);
            this.liveEpoch.set(this.window.epoch());
            TOP.set(0);
            HEIGHT_TOP.set(0);
            this.cacheGeneration++;
            this.recycleFinished();
            this.burst = BURST_FRAMES;
        }

        private void recycleFinished() {
            for (Job j; (j = this.finished.pollFirst()) != null; ) {
                this.recycle(j);
            }
        }

        void sortOrder(final int cx, final int cz) {
            long[] keys = new long[VoxelMath.SLOTS];
            for (int slot = 0; slot < VoxelMath.SLOTS; slot++) {
                int wx = VoxelMath.chunkOfSlotCoord(slot & 15, cx);
                int wz = VoxelMath.chunkOfSlotCoord(slot >> 4, cz);
                keys[slot] = ((long)VoxelMath.distanceSquared(wx, wz, cx, cz) << 16) | slot;
            }
            Arrays.sort(keys);
            for (int i = 0; i < keys.length; i++) {
                this.order[i] = (int)(keys[i] & 0xFFFF);
            }
            long[] hk = new long[VoxelMath.HEIGHT_SLOTS];
            for (int slot = 0; slot < VoxelMath.HEIGHT_SLOTS; slot++) {
                int wx = VoxelMath.chunkOfHeightCoord(slot & 31, cx);
                int wz = VoxelMath.chunkOfHeightCoord(slot >> 5, cz);
                hk[slot] = ((long)VoxelMath.distanceSquared(wx, wz, cx, cz) << 16) | slot;
            }
            Arrays.sort(hk);
            for (int i = 0; i < hk.length; i++) {
                this.heightOrder[i] = (int)(hk[i] & 0xFFFF);
            }
        }

        /**
         * Drops every slot whose chunk the client no longer has (updateViewRadius and updateViewCenter discard chunks without drop). 256 + 1024
         * getChunkNow lookups, run every {@link #RECONCILE_FRAMES} frames and on a view radius change.
         */
        void reconcile(final ClientLevel lvl) {
            var source = lvl.getChunkSource();
            for (int slot = 0; slot < VoxelMath.SLOTS; slot++) {
                if (this.window.loaded[slot] && source.getChunkNow(this.window.ownerX[slot], this.window.ownerZ[slot]) == null) {
                    this.window.chunkUnloaded(this.window.ownerX[slot], this.window.ownerZ[slot]);
                }
            }
            for (int slot = 0; slot < VoxelMath.HEIGHT_SLOTS; slot++) {
                int hx = this.heights.ownerX[slot];
                int hz = this.heights.ownerZ[slot];
                if (this.heights.dataNonZero[slot] && !this.heights.zeroPending[slot] && hx != Integer.MIN_VALUE && source.getChunkNow(hx, hz) == null) {
                    this.heights.chunkUnloaded(hx, hz);
                }
            }
        }

        int backlog() {
            int n = this.inFlight + this.finished.size();
            for (int slot = 0; slot < VoxelMath.SLOTS; slot++) {
                if (this.window.needFull[slot]) {
                    n++;
                }
            }
            return n;
        }

        void tick(final long now) {
            if (now - this.secondStart >= 1_000_000_000L) {
                this.secondStart = now;
                this.uploadsPerSecond = this.uploadsThisSecond;
                this.uploadsThisSecond = 0;
            }
        }

        // ---- zeroing ----------------------------------------------------------------------------------------------------

        void uploadZeros(final boolean burst) {
            long start = System.nanoTime();
            int limit = burst ? 512 : 64;
            int count = 0;
            for (int i = 0; i < VoxelMath.SLOTS && count < limit; i++) {
                int slot = this.order[i];
                if (!this.window.zeroPending[slot]) {
                    continue;
                }
                int sx = slot & 15;
                int sz = slot >> 4;
                MetalVoxels.copy(MetalVoxels.TARGET_VOLUME, true, 0L, 16, 256, sx * 16, sz * 16, 0, 16, 16, VoxelMath.HEIGHT_Y, slot * 24, slot * 24 + 24);
                MetalVoxels.copy(MetalVoxels.TARGET_COARSE, true, 0L, 2, 4, sx * 2, sz * 2, 0, 2, 2, VoxelMath.COARSE_Y, slot * 24, slot * 24 + 24);
                MetalVoxels.copy(MetalVoxels.TARGET_MATERIAL, true, 0L, 16, 256, sx * 16, sz * 16, 0, 16, 16, MetalVoxels.MATERIAL_Y, slot * 24, slot * 24 + 24);
                this.reflective.clear(slot * 24, slot * 24 + 24);
                this.window.zeroed(slot);
                count++;
            }
            int hcount = 0;
            for (int i = 0; i < VoxelMath.HEIGHT_SLOTS; i++) { // uncapped: tiny copies, and stale heights must never stay visible
                int slot = this.heightOrder[i];
                if (!this.heights.zeroPending[slot]) {
                    continue;
                }
                MetalVoxels.copy(MetalVoxels.TARGET_HEIGHT, true, 0L, 32, 512, (slot & 31) * 16, (slot >> 5) * 16, 0, 16, 16, 1, slot, slot + 1);
                this.heights.zeroed(slot);
                hcount++;
            }
            if (count + hcount > 0) {
                this.uploadsThisSecond += count + hcount;
                this.lastUploadNs += System.nanoTime() - start;
            }
        }

        // ---- worker results -> uploads --------------------------------------------------------------------------------------

        /** Uploads a section's reflective blocks, or zeros it when it lost its last one. Sections that never had any cost nothing. */
        private void uploadMaterial(final Job j, final int section, final int stagedAt) {
            int key = j.slot * 24 + section;
            boolean has = (j.materialMask & (1 << section)) != 0;
            if (!has && !this.reflective.get(key)) {
                return;
            }
            MetalVoxels.copy(MetalVoxels.TARGET_MATERIAL, !has, has ? stagedAt + section * MATERIAL_BYTES : 0L, 16, 256,
                (j.slot & 15) * 16, (j.slot >> 4) * 16, section * 4, 16, 16, 4, key, key + 1);
            this.reflective.set(key, has);
        }

        private final int[] sectionOffsets = new int[VoxelMath.SECTIONS];

        void uploadResults(final long deadline) {
            for (Job j; (j = this.out.poll()) != null; ) {
                this.finished.add(j);
                this.inFlight--;
            }
            int processed = 0;
            while (!this.finished.isEmpty()) {
                long now = System.nanoTime();
                if (processed > 0 && now + this.emaNsPerItem > deadline) {
                    return; // over budget: the rest waits for the next frame (at least one job is always processed)
                }
                Job j = this.finished.peekFirst();
                if (!this.upload(j)) {
                    return; // staging full this frame: keep the job and retry next frame (order is preserved)
                }
                this.finished.pollFirst();
                this.recycle(j);
                processed++;
                long took = System.nanoTime() - now;
                this.lastUploadNs += took;
                this.emaNsPerItem = (this.emaNsPerItem * 7 + took) >> 3;
            }
        }

        /** False when the job could not be staged (try again later); true when it was uploaded or rejected. */
        private boolean upload(final Job j) {
            if (j.failed) {
                this.window.snapshotFailed(j.slot, j.epoch, j.rev, j.cx, j.cz);
                return true;
            }
            if (j.skipped) {
                return true;
            }
            int sx = j.slot & 15;
            int sz = j.slot >> 4;
            // The materials are staged first, so that a refusal below only has to give back one offset.
            int materialAt = -1;
            if (j.materialMask != 0) {
                materialAt = MetalVoxels.stage(j.materials, 0, MATERIAL_BYTES * VoxelMath.SECTIONS);
                if (materialAt < 0) {
                    return false;
                }
            }
            if (j.full) {
                int length = j.panes ? FULL_OUT : FULL_BASE;
                int at = MetalVoxels.stagingFits(length, 1) ? MetalVoxels.stage(j.out, 0, length) : -1;
                if (at < 0) {
                    MetalVoxels.unstage(materialAt);
                    return false; // never upload an invalid offset: the job stays queued
                }
                if (!this.window.acceptColumn(j.slot, j.epoch, j.rev, j.cx, j.cz)) {
                    MetalVoxels.unstage(materialAt >= 0 ? materialAt : at);
                    return true;
                }
                if (j.top >= 0) {
                    noteTop(j.top);
                }
                MetalVoxels.copy(MetalVoxels.TARGET_VOLUME, false, at, 16, 256, sx * 16, sz * 16, 0, 16, 16, VoxelMath.HEIGHT_Y, j.slot * 24, j.slot * 24 + 24);
                MetalVoxels.copy(MetalVoxels.TARGET_COARSE, false, at + VoxelMath.COLUMN_BYTES, 2, 4, sx * 2, sz * 2, 0, 2, 2, VoxelMath.COARSE_Y, j.slot * 24, j.slot * 24 + 24);
                if (j.panes) uploadArms(at + FULL_BASE, j.slot, 0, VoxelMath.SECTIONS);
                for (int s = 0; s < VoxelMath.SECTIONS; s++) {
                    this.uploadMaterial(j, s, materialAt);
                }
                this.uploadsThisSecond++;
                return true;
            }
            // Stage every accepted section first (all or nothing), then issue the copies.
            int length = j.panes ? SECTION_OUT : SECTION_BASE;
            if (!MetalVoxels.stagingFits(length, j.sectionCount)) {
                MetalVoxels.unstage(materialAt);
                return false;
            }
            int[] offsets = this.sectionOffsets;
            int first = -1;
            int accTop = -1;
            int offset = 0;
            for (int s = 0; s < VoxelMath.SECTIONS; s++) {
                offsets[s] = -1;
                if ((j.sectionMask & (1 << s)) == 0) {
                    continue;
                }
                int base = offset;
                offset += SECTION_OUT;
                if (!this.window.acceptSection(j.slot, j.epoch, j.rev, j.cx, j.cz, s, j.secRev[s])) {
                    continue;
                }
                int at = MetalVoxels.stage(j.out, base, length);
                if (at < 0) {
                    MetalVoxels.unstage(materialAt >= 0 ? materialAt : first);
                    return false;
                }
                if (first < 0) {
                    first = at;
                }
                offsets[s] = at;
                accTop = s;
            }
            if (first >= 0 && j.top >= 0) {
                noteTop(Math.min(j.top, accTop)); // only sections that were accepted raise the bound
            }
            for (int s = 0; s < VoxelMath.SECTIONS; s++) {
                int at = offsets[s];
                if (at < 0) {
                    continue;
                }
                MetalVoxels.copy(MetalVoxels.TARGET_VOLUME, false, at, 16, 256, sx * 16, sz * 16, s * 16, 16, 16, 16, j.slot * 24 + s, j.slot * 24 + s + 1);
                MetalVoxels.copy(MetalVoxels.TARGET_COARSE, false, at + VoxelMath.SECTION_BYTES, 2, 4, sx * 2, sz * 2, s * 2, 2, 2, 2, j.slot * 24 + s, j.slot * 24 + s + 1);
                if (j.panes) uploadArms(at + SECTION_BASE, j.slot, s, 1);
                this.uploadMaterial(j, s, materialAt);
                this.uploadsThisSecond++;
            }
            return true;
        }

        // ---- heightmap ------------------------------------------------------------------------------------------------------

        void uploadHeights(final ClientLevel lvl, final long deadline) {
            int done = 0;
            for (int i = 0; i < VoxelMath.HEIGHT_SLOTS; i++) {
                int slot = this.heightOrder[i];
                if (!this.heights.dirty[slot]) {
                    continue;
                }
                if (done > 0 && System.nanoTime() > deadline) {
                    return;
                }
                int cx = this.heights.ownerX[slot];
                int cz = this.heights.ownerZ[slot];
                LevelChunk chunk = lvl.getChunkSource().getChunkNow(cx, cz);
                if (chunk == null) {
                    this.heights.chunkUnloaded(cx, cz); // not dirty any more, and zero whatever the slot still shows
                    continue;
                }
                boolean any = false;
                int slotTop = 0;
                byte[] b = this.heightScratch;
                for (int z = 0; z < 16; z++) {
                    for (int x = 0; x < 16; x++) {
                        // getHeight is the highest OCCUPIED block (first available - 1). Stored: the first free layer + 1, so 0 stays the unknown sentinel and an
                        // empty loaded column reads 1; the shader subtracts 1 and gets the top face of the highest block.
                        int h = chunk.getHeight(Heightmap.Types.MOTION_BLOCKING_NO_LEAVES, x, z) + 2 - this.volumeMinY;
                        int v = Math.max(1, Math.min(0x7fff, h));
                        slotTop = Math.max(slotTop, v);
                        // R16 bit 15 marks a rain-exposed top. The shadow height ignores leaves, but
                        // precipitation stops at the canopy. Sample the biome at the actual surface.
                        if (this.raining && h > 1 && chunk.getHeight(Heightmap.Types.MOTION_BLOCKING, x, z) == h + this.volumeMinY - 2) {
                            this.rainPos.set((cx << 4) + x, h + this.volumeMinY - 1, (cz << 4) + z);
                            if (lvl.getBiome(this.rainPos).value().getPrecipitationAt(this.rainPos, lvl.getSeaLevel()) == Biome.Precipitation.RAIN) {
                                v |= 0x8000;
                            }
                        }
                        any = true;
                        int o = (z * 16 + x) * 2;
                        b[o] = (byte)v;
                        b[o + 1] = (byte)(v >> 8);
                    }
                }
                int at = MetalVoxels.stage(b, 0, 512);
                if (at < 0) {
                    return;
                }
                MetalVoxels.copy(MetalVoxels.TARGET_HEIGHT, false, at, 32, 512, (slot & 31) * 16, (slot >> 5) * 16, 0, 16, 16, 1, slot, slot + 1);
                HEIGHT_TOP.accumulateAndGet(slotTop, Math::max); // published only once the copy is issued
                this.heights.filled(slot, any);
                this.uploadsThisSecond++;
                done++;
            }
        }

        // ---- snapshots (client thread) -> worker --------------------------------------------------------------------------

        void dispatch(final ClientLevel lvl, final long deadline) {
            long snapDeadline = Math.min(deadline, System.nanoTime() + SNAPSHOT_BUDGET_NS);
            if (this.burst > 0) {
                snapDeadline = deadline;
            }
            for (int i = 0; i < VoxelMath.SLOTS && this.inFlight < MAX_IN_FLIGHT; i++) {
                int slot = this.order[i];
                if (!this.window.loaded[slot]) {
                    continue;
                }
                boolean full = this.window.needFull[slot];
                int dirty = this.window.dispatchableSections(slot);
                if (!full && dirty == 0) {
                    continue;
                }
                if (this.inFlight > 0 && System.nanoTime() > snapDeadline) {
                    return;
                }
                int cx = this.window.ownerX[slot];
                int cz = this.window.ownerZ[slot];
                LevelChunk chunk = lvl.getChunkSource().getChunkNow(cx, cz);
                if (chunk == null) {
                    this.window.chunkUnloaded(cx, cz);
                    continue;
                }
                if (!full && Integer.bitCount(dirty) > MAX_SECTIONS_PER_JOB) {
                    full = true;
                    this.window.needFull[slot] = true;
                }
                this.snapshot(chunk, slot, cx, cz, full);
            }
        }

        private void snapshot(final LevelChunk chunk, final int slot, final int cx, final int cz, final boolean full) {
            Job j = this.jobPool.pollFirst();
            if (j == null) {
                j = new Job();
            }
            j.clear();
            j.full = full;
            j.epoch = this.window.epoch();
            j.slot = slot;
            j.cx = cx;
            j.cz = cz;
            j.volumeMinY = this.volumeMinY;
            LevelChunkSection[] sections = chunk.getSections();
            int minSection = chunk.getMinSectionY();
            int firstSection = this.volumeMinY >> 4;
            int mask;
            if (full) {
                j.rev = this.window.takeFull(slot);
                mask = (1 << VoxelMath.SECTIONS) - 1;
                j.out = this.fullPool.pollFirst();
                if (j.out == null) {
                    j.out = new byte[FULL_OUT];
                }
            } else {
                j.rev = this.window.rev[slot];
                mask = this.window.takeSections(slot);
                j.out = this.sectionPool.pollFirst();
                if (j.out == null) {
                    j.out = new byte[SECTION_OUT * MAX_SECTIONS_PER_JOB];
                }
                for (int s = 0; s < VoxelMath.SECTIONS; s++) {
                    if ((mask & (1 << s)) != 0) {
                        j.secRev[s] = this.window.sectionRevision(slot, s);
                    }
                }
            }
            j.sectionMask = mask;
            for (int s = 0; s < VoxelMath.SECTIONS; s++) {
                if ((mask & (1 << s)) == 0) {
                    continue;
                }
                j.sectionCount++;
                int index = firstSection + s - minSection;
                if (index >= 0 && index < sections.length) {
                    LevelChunkSection section = sections[index];
                    if (!section.hasOnlyAir()) {
                        j.containers[s] = section.getStates().copy();
                    }
                }
            }
            this.inFlight++;
            this.in.add(j);
        }

        void recycle(final Job j) {
            j.clear();
            byte[] out = j.out;
            j.out = null;
            if (out != null) {
                ArrayDeque<byte[]> pool = out.length == FULL_OUT ? this.fullPool : this.sectionPool;
                if (pool.size() < 6) {
                    pool.add(out);
                }
            }
            if (this.jobPool.size() < 48) {
                this.jobPool.add(j);
            }
        }

        // ---- worker --------------------------------------------------------------------------------------------------------

        private void workerLoop() {
            try {
                MetalNative.setThreadQos(1); // utility: never competes with the render thread for a performance core
            } catch (RuntimeException | Error ignored) {
                // QoS is a nicety
            }
            // On by default; -Dpuremetal.fastVoxelJobs=false keeps the per-block classifier.
            Bulk bulk = !"false".equals(System.getProperty("puremetal.fastVoxelJobs")) ? Bulk.open() : null;
            boolean profile = Boolean.getBoolean("puremetal.profileVoxelJobs");
            int columns = 0, decoded = 0;
            long elapsed = 0;
            int generation = this.cacheGeneration;
            VoxelShapes shapes = new VoxelShapes(this.glass);
            while (!this.stop) {
                Job j;
                try {
                    j = this.in.take();
                } catch (InterruptedException e) {
                    return;
                }
                if (this.cacheGeneration != generation) {
                    generation = this.cacheGeneration;
                    shapes = new VoxelShapes(this.glass);
                }
                try {
                    if (j.epoch != this.liveEpoch.get()) {
                        j.skipped = true;
                    } else {
                        boolean ultra = this.glass;
                        boolean time = profile && ultra && j.full;
                        long start = time ? System.nanoTime() : 0L;
                        int before = time && bulk != null ? bulk.decoded : 0;
                        build(j, shapes, ultra ? bulk : null);
                        if (time) {
                            elapsed += System.nanoTime() - start;
                            if (bulk != null) decoded += bulk.decoded - before;
                            if (++columns == 64) {
                                LOGGER.info("Pure Metal: Ultra voxel worker, 64 full columns in {} us, {} bulk sections",
                                    elapsed / 1000L, decoded);
                                columns = 0;
                                elapsed = 0;
                                decoded = 0;
                            }
                        }
                    }
                } catch (RuntimeException | Error error) {
                    j.failed = true;
                    LOGGER.warn("Pure Metal: a voxel snapshot could not be classified: {}", error.toString());
                }
                Arrays.fill(j.containers, null); // drop the snapshots right away
                this.out.add(j);
            }
        }
    }

    /** Top of the highest non-empty section seen since the window's vertical origin last changed, in volume units (a multiple of 16; 0 when nothing yet). */
    private static final java.util.concurrent.atomic.AtomicInteger TOP = new java.util.concurrent.atomic.AtomicInteger();

    private static void noteTop(final int section) {
        TOP.accumulateAndGet((section + 1) * 16, Math::max);
    }

    /** Highest heightmap value seen (first free layer + 1, volume units), tracked apart from the voxel top because the heightmap is 512 wide and the volume 256. */
    private static final java.util.concurrent.atomic.AtomicInteger HEIGHT_TOP = new java.util.concurrent.atomic.AtomicInteger();

    /** Volume y above which no heightmap column rises; 0 when unknown. */
    public static int heightTopY() {
        return HEIGHT_TOP.get();
    }

    /** Volume y above which no block has been seen (shadow rays starting above it are lit and rays stop there); 0 when unknown. */
    public static int topY() {
        return TOP.get();
    }

    /** Classifies the job's containers into its output array (worker thread). */
    private static void build(final Job j, final VoxelShapes shapes, final @Nullable Bulk bulk) {
        if (j.full) {
            for (int s = 0; s < VoxelMath.SECTIONS; s++) {
                section(j, shapes, bulk, s, s * VoxelMath.SECTION_BYTES, VoxelMath.COLUMN_BYTES + s * VoxelMath.SECTION_COARSE_BYTES,
                    FULL_BASE + s * ARM_BYTES);
            }
            return;
        }
        int offset = 0;
        for (int s = 0; s < VoxelMath.SECTIONS; s++) {
            if ((j.sectionMask & (1 << s)) == 0) {
                continue;
            }
            section(j, shapes, bulk, s, offset, offset + VoxelMath.SECTION_BYTES, offset + SECTION_BASE);
            offset += SECTION_OUT;
        }
    }

    private static void section(Job job, VoxelShapes shapes, @Nullable Bulk bulk, int s, int offset, int coarse, int arms) {
        PalettedContainer<BlockState> src = job.containers[s];
        byte[] out = job.out;
        if (bulk != null) {
            if (src == null || src.bitsPerEntry() == 0) {
                boolean occupied = classify(src, shapes, out, offset, job, arms, s);
                if (occupied) job.top = s;
                // Same coarse encoding as the default path (shadow cell tops store per-cell heights).
                VoxelMath.coarseOfSection(out, offset, out, coarse);
                return;
            }
            if (bulk.decode(src, shapes, out, offset)) {
                VoxelMath.coarseOfSection(out, offset, out, coarse);
                for (int i = 0; i < VoxelMath.SECTION_COARSE_BYTES; i++) {
                    if (out[coarse + i] != 0) { job.top = s; break; }
                }
                return;
            }
        }
        if (classify(src, shapes, out, offset, job, arms, s)) job.top = s;
        VoxelMath.coarseOfSection(out, offset, out, coarse);
    }

    /** Opt-in Ultra worker path. Only copied 26.4 vanilla local palettes; unknown layouts keep the normal classifier. */
    private static final class Bulk {
        private static final VarHandle ROW = MethodHandles.byteArrayViewVarHandle(long[].class, ByteOrder.nativeOrder());
        private final Field data;
        private final Field storage;
        private final Field palette;
        private final int[] indices = new int[VoxelMath.SECTION_BYTES];
        private final byte[] ids = new byte[256];
        private boolean disabled;
        private int decoded;

        private Bulk() throws ReflectiveOperationException {
            data = PalettedContainer.class.getDeclaredField("data");
            storage = data.getType().getDeclaredField("storage");
            palette = data.getType().getDeclaredField("palette");
            if (!data.trySetAccessible() || !storage.trySetAccessible() || !palette.trySetAccessible()) {
                throw new IllegalAccessException("palette storage is not open");
            }
        }

        static @Nullable Bulk open() {
            try {
                return new Bulk();
            } catch (ReflectiveOperationException | RuntimeException | LinkageError e) {
                LOGGER.warn("Pure Metal: fast voxel jobs unavailable; using standard classification ({})", e.toString());
                return null;
            }
        }

        boolean decode(PalettedContainer<BlockState> src, VoxelShapes shapes, byte[] out, int offset) {
            if (disabled || src.getClass() != PalettedContainer.class) return false;
            try {
                Object snapshot = data.get(src);
                Object bits = storage.get(snapshot);
                Object map = palette.get(snapshot);
                if (bits.getClass() != SimpleBitStorage.class
                    || (map.getClass() != LinearPalette.class && map.getClass() != HashMapPalette.class)) return false;
                SimpleBitStorage cells = (SimpleBitStorage)bits;
                Palette<?> entries = (Palette<?>)map;
                int count = entries.getSize();
                if (cells.getSize() != indices.length || cells.getBits() < 4 || cells.getBits() > 8
                    || count < 1 || count > (1 << cells.getBits())) return false;

                // Map each entry once, including different states sharing a shape. Any pane takes
                // the standard path so its south-arm bits and pooled buffer semantics stay identical,
                // and so does a reflective block, whose level goes into the material volume.
                boolean uniform = true;
                for (int i = 0; i < count; i++) {
                    int id = shapes.packedOf((BlockState)entries.valueFor(i));
                    if (id >= 112) return false;
                    ids[i] = (byte)id;
                    uniform &= ids[i] == ids[0];
                }
                if (uniform) {
                    Arrays.fill(out, offset, offset + indices.length, ids[0]);
                } else {
                    // Vanilla block palettes index x, then z, then y, exactly the upload order.
                    cells.unpack(indices);
                    for (int i = 0; i < indices.length; i++) {
                        int index = indices[i];
                        if (index >= count) return false;
                        out[offset + i] = ids[index];
                    }
                }
                decoded++;
                return true;
            } catch (IllegalAccessException | RuntimeException | LinkageError e) {
                disabled = true;
                LOGGER.warn("Pure Metal: falling back to standard voxel classification ({})", e.toString());
                return false;
            }
        }
    }

    /** Marks the section as holding materials and returns the offset of its cleared bytes. */
    private static int materialSection(final Job job, final int section) {
        if (job.materials == null) {
            job.materials = new byte[MATERIAL_BYTES * VoxelMath.SECTIONS];
        }
        int base = section * MATERIAL_BYTES;
        Arrays.fill(job.materials, base, base + MATERIAL_BYTES, (byte)0);
        job.materialMask |= 1 << section;
        return base;
    }

    /** One section into 4096 shape ids (y * 256 + z * 16 + x); a null container is all air. */
    static boolean classify(final @Nullable PalettedContainer<BlockState> container, final VoxelShapes shapes, final byte[] out, final int offset) {
        return classify(container, shapes, out, offset, null, 0, 0);
    }

    private static boolean classify(final @Nullable PalettedContainer<BlockState> container, final VoxelShapes shapes,
                                    final byte[] out, final int offset, final @Nullable Job job, final int arms, final int section) {
        if (container == null) {
            Arrays.fill(out, offset, offset + VoxelMath.SECTION_BYTES, (byte)0);
            return false;
        }
        if (container.bitsPerEntry() == 0) {
            int both = shapes.packedOf(container.get(0, 0, 0));
            int packed = both & VoxelShapes.ID_MASK;
            int level = both >> VoxelShapes.MATERIAL_SHIFT;
            if (job != null && level != 0) {
                int base = materialSection(job, section);
                Arrays.fill(job.materials, base, base + MATERIAL_BYTES, (byte)(level * 0x55));
            }
            byte id = (byte)packed;
            if (job != null && packed >= 112) {
                job.panes = true;
                Arrays.fill(out, arms, arms + ARM_BYTES, (byte)(packed > 255 ? -1 : 0));
            }
            Arrays.fill(out, offset, offset + VoxelMath.SECTION_BYTES, id);
            return id != 0;
        }
        boolean any = false;
        BlockState last = null;
        int lastId = 0;
        int level = 0;
        int materials = -1;
        boolean hasPane = false;
        int i = offset;
        for (int y = 0; y < 16; y++) {
            for (int z = 0; z < 16; z++) {
                for (int x = 0; x < 16; x++) {
                    BlockState s = container.get(x, y, z);
                    if (s != last) {
                        last = s;
                        int both = shapes.packedOf(s);
                        lastId = both & VoxelShapes.ID_MASK;
                        level = both >> VoxelShapes.MATERIAL_SHIFT;
                    }
                    any |= lastId != 0;
                    if (lastId >= 112 && job != null) {
                        if (!hasPane) {
                            Arrays.fill(out, arms, arms + ARM_BYTES, (byte)0);
                            hasPane = job.panes = true;
                        }
                        if (lastId > 255) out[arms + (y >> 3) * 256 + z * 16 + x] |= (byte)(1 << (y & 7));
                    }
                    if (level != 0 && job != null) {
                        if (materials < 0) materials = materialSection(job, section);
                        putMaterial(job.materials, materials, x, y, z, level);
                    }
                    out[i++] = (byte)lastId;
                }
            }
        }
        return any;
    }
}
