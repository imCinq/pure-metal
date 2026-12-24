package io.github.imcinq.puremetal.backend;

import io.github.imcinq.puremetal.visual.voxel.VoxelMath;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import org.jspecify.annotations.Nullable;
import org.lwjgl.system.MemoryUtil;

/**
 * Native resources and the upload path of the Shaders voxel volume (phase 3). Render thread only, never touched with Shaders Off or Low.
 *
 * <p>Four private textures: the reflective materials (R8Uint 256 x 256 x 96, 2 bits per block), the volume (R8Uint 256 x 256 x 432 including 48 slices of packed pane arms, texel (x, z, y)), the coarse grid (R8Uint 32 x 32 x 48) and the heightmap (R16Uint
 * 512 x 512, 2D). Uploads are batched copies from a staging ring of shared buffers into them on the frame's blit encoder, ahead of the world passes
 * that read them (the native copy path takes care of the Metal 4 barriers and residency exactly like the other texture uploads). One staging slot
 * is open per frame; a slot may be reused once the GPU has finished the submit that last recorded copies from it ({@code MetalNative.completed}).
 * A separate zero buffer is the source of every "explicitly zeroed" upload (never staged).
 *
 * <p>Copies of one target that overlap in one batch have no defined order, so {@link #copy} flushes the target's pending batch first when the new
 * copy touches a key (a column or a section id supplied by the caller) already used in it; the second native call is ordered after the first.
 */
public final class MetalVoxels {
    public static final int TARGET_VOLUME = 0;
    public static final int TARGET_COARSE = 1;
    public static final int TARGET_HEIGHT = 2;
    public static final int TARGET_MATERIAL = 3;
    private static final int TARGETS = 4;
    public static final int VOLUME_X = 256;
    public static final int VOLUME_Z = 256;
    public static final int VOLUME_Y = 384;
    private static final int STORAGE_Y = VOLUME_Y + VOLUME_Y / 8;
    public static final int COARSE_X = 32;
    public static final int COARSE_Z = 32;
    public static final int COARSE_Y = 48;
    public static final int HEIGHT_XZ = 512;
    /** Layers of the material volume (R8Uint 256 x 256, texel (x, z, y / 4)): 2 bits per block, see ReflectiveBlocks. */
    public static final int MATERIAL_Y = VOLUME_Y / 4;
    /** Bytes of one staging slot and the number of slots (8 MB of shared memory in all). */
    public static final int SLOT_BYTES = 2 * 1024 * 1024;
    public static final int SLOTS = 4;
    public static final int ZERO_BYTES = 128 * 1024;
    private static final int COPY_BYTES = 48;
    private static final int MAX_PENDING = 512;
    private static final int ALIGN = 256;
    /** Bytes of the debug parameter block (PMVoxDebugParams in puremetal.m). */
    public static final int DEBUG_PARAM_BYTES = 64 + 48 + 16 + 16 + 16 + 16 + 32 + 64 * 3 * 6;

    private static long device;
    private static long volume;
    private static long coarse;
    private static long height;
    private static long material;
    private static long colored;
    private static int colorSize, colorX, colorY, colorZ;
    private static boolean colorReady;
    private static long zeroBuffer;
    private static final long[] staging = new long[SLOTS];
    private static final ByteBuffer[] stagingView = new ByteBuffer[SLOTS];
    private static final long[] slotTag = new long[SLOTS];
    private static int open = -1;
    private static int used;
    // Pending copies per target and source kind (0 staging, 1 zero buffer).
    private static final long[][] pending = new long[TARGETS][2];
    private static final int[][] pendingCount = new int[TARGETS][2];
    private static final long[][] touched = new long[TARGETS][];
    private static long debugParams;
    private static long sunParams;
    private static long copiesIssued;
    private static long bytesStaged;
    private static long batches;

    private MetalVoxels() {
    }

    /** True when the Metal backend is up (the volume can be created). */
    public static boolean supported() {
        return MetalDevice.current != null;
    }

    public static boolean active() {
        return volume != 0L;
    }

    /** Bytes of GPU and shared memory this feature holds while active (textures + staging + zero buffer). */
    public static long memoryBytes() {
        return active() ? 256L * 256 * (STORAGE_Y + MATERIAL_Y) + 32 * 32 * 48 + 512L * 512 * 2 + (long)SLOTS * SLOT_BYTES + ZERO_BYTES : 0L;
    }

    /**
     * Creates the textures, the ring and the zero buffer and fills every texture with zeros (queued on the frame's encoder: the first read of
     * any of them is ordered after it). False (nothing kept) on failure.
     */
    public static boolean create() {
        MetalDevice dev = MetalDevice.current;
        if (dev == null || active()) {
            return active();
        }
        device = dev.handle();
        try {
            volume = MetalNative.texture3dCreate(device, 0, VOLUME_X, VOLUME_Z, STORAGE_Y);
            coarse = MetalNative.texture3dCreate(device, 0, COARSE_X, COARSE_Z, COARSE_Y);
            height = MetalNative.texture3dCreate(device, 1, HEIGHT_XZ, HEIGHT_XZ, 0);
            material = MetalNative.texture3dCreate(device, 0, VOLUME_X, VOLUME_Z, MATERIAL_Y);
            zeroBuffer = MetalNative.bufferCreate(device, ZERO_BYTES);
            for (int i = 0; i < SLOTS; i++) {
                staging[i] = MetalNative.bufferCreate(device, SLOT_BYTES);
                stagingView[i] = staging[i] == 0L ? null : MemoryUtil.memByteBuffer(MetalNative.bufferContents(staging[i]), SLOT_BYTES).order(ByteOrder.LITTLE_ENDIAN);
            }
            if (volume == 0L || coarse == 0L || height == 0L || material == 0L || zeroBuffer == 0L || stagingView[SLOTS - 1] == null) {
                release();
                return false;
            }
            for (int i = 0; i < SLOTS; i++) {
                if (stagingView[i] == null) {
                    release();
                    return false;
                }
            }
            MemoryUtil.memSet(MetalNative.bufferContents(zeroBuffer), 0, ZERO_BYTES);
            for (int t = 0; t < TARGETS; t++) {
                for (int s = 0; s < 2; s++) {
                    pending[t][s] = MemoryUtil.nmemAlloc((long)MAX_PENDING * COPY_BYTES);
                    pendingCount[t][s] = 0;
                }
            }
            touched[TARGET_VOLUME] = new long[(2 * 256 * 24 + 63) / 64];
            touched[TARGET_COARSE] = new long[(256 * 24 + 63) / 64];
            touched[TARGET_MATERIAL] = new long[(256 * 24 + 63) / 64];
            touched[TARGET_HEIGHT] = new long[(1024 + 63) / 64];
            debugParams = MemoryUtil.nmemAlloc(DEBUG_PARAM_BYTES);
            sunParams = MemoryUtil.nmemAlloc(io.github.imcinq.puremetal.visual.SunPass.PARAM_BYTES);
            java.util.Arrays.fill(slotTag, 0L);
            open = -1;
            used = 0;
            return true;
        } catch (RuntimeException | Error error) {
            release();
            throw error;
        }
    }

    /** Frees everything; the GPU may still read the textures this frame (native release is deferred past in-flight frames). Safe to call twice. */
    public static void release() {
        // Pending copies target textures that are about to be freed: drop them instead of encoding them.
        for (int t = 0; t < TARGETS; t++) {
            for (int s = 0; s < 2; s++) {
                pendingCount[t][s] = 0;
            }
        }
        long[] handles = {volume, coarse, height, material, zeroBuffer, colored};
        colored = 0L;
        colorReady = false;
        volume = coarse = height = material = zeroBuffer = 0L;
        for (long h : handles) {
            if (h != 0L) {
                MetalNative.release(h);
            }
        }
        for (int i = 0; i < SLOTS; i++) {
            if (staging[i] != 0L) {
                MetalNative.release(staging[i]);
            }
            staging[i] = 0L;
            stagingView[i] = null;
        }
        for (int t = 0; t < TARGETS; t++) {
            for (int s = 0; s < 2; s++) {
                if (pending[t][s] != 0L) {
                    MemoryUtil.nmemFree(pending[t][s]);
                }
                pending[t][s] = 0L;
                pendingCount[t][s] = 0;
            }
            touched[t] = null;
        }
        if (debugParams != 0L) {
            MemoryUtil.nmemFree(debugParams);
            debugParams = 0L;
        }
        if (sunParams != 0L) {
            MemoryUtil.nmemFree(sunParams);
            sunParams = 0L;
        }
        open = -1;
        used = 0;
        device = 0L;
    }

    // ---- staging ring ----------------------------------------------------------------------------------------------------

    /**
     * Opens a staging slot for this frame when none is open. False when every slot still waits for the GPU (no staged upload is possible this
     * frame; zero uploads, which need no staging, still are).
     */
    public static boolean beginFrame() {
        if (!active()) {
            return false;
        }
        if (open >= 0) {
            return true;
        }
        long completed = MetalNative.completed(device);
        for (int i = 0; i < SLOTS; i++) {
            if (slotTag[i] <= completed) {
                open = i;
                used = 0;
                return true;
            }
        }
        return false;
    }

    /** Bytes still free in the open slot (aligned allocation granularity), 0 when none is open. */
    public static int stagingFree() {
        return open < 0 ? 0 : Math.max(0, SLOT_BYTES - used);
    }

    /** True when {@code count} payloads of {@code len} bytes each, staged one after another (each start aligned), fit in the open slot. */
    public static boolean stagingFits(final int len, final int count) {
        if (open < 0 || len <= 0 || count <= 0) {
            return false;
        }
        return VoxelMath.stagingFits(used, SLOT_BYTES, ALIGN, len, count);
    }

    /** Gives back the staged bytes from {@code offset} on (the offset returned by the last stage calls; nothing referenced them yet). */
    public static void unstage(final int offset) {
        if (open >= 0 && offset >= 0 && offset <= used) {
            used = offset;
        }
    }

    /** Copies {@code len} bytes into the open slot and returns their offset there, or -1 when they do not fit. */
    public static int stage(final byte[] src, final int srcOffset, final int len) {
        if (open < 0 || len <= 0 || used + len > SLOT_BYTES) {
            return -1;
        }
        int offset = used;
        stagingView[open].put(offset, src, srcOffset, len);
        used = (offset + len + ALIGN - 1) & -ALIGN;
        bytesStaged += len;
        return offset;
    }

    /** Ends this frame's use of the slot: flushes every pending batch and tags the slot with the submit being recorded. */
    public static void endFrame() {
        flushAll();
        if (open >= 0) {
            slotTag[open] = used > 0 ? MetalBuffer.recordingSubmit : 0L;
            open = -1;
            used = 0;
        }
    }

    // ---- copies ----------------------------------------------------------------------------------------------------------

    public static void disableColoredLight() {
        colorReady = false;
    }

    public static boolean hasColoredLight() {
        return colorReady && io.github.imcinq.puremetal.visual.Shaders.coloredLightStrength() > 0;
    }

    /** One tightly packed XY slice per group of n rows. Use the existing frame-owned staging ring. */
    public static boolean uploadColoredLight(byte[] rgba, int n, int x, int y, int z) {
        if (colored == 0L || colorSize != n) {
            if (colored != 0L) MetalNative.release(colored);
            colored = MetalNative.texture3dCreate(device, 3, n, n * n, 0);
            colorSize = n;
        }
        if (colored == 0L) return false;
        int offset = stage(rgba, 0, n*n*n*4);
        if (offset < 0) return false;
        try (var stack = org.lwjgl.system.MemoryStack.stackPush()) {
            long record = stack.nmalloc(8, COPY_BYTES);
            writeCopy(record, offset, n*4, n*n*n*4, 0, 0, 0, n, n*n, 1);
            if (MetalNative.copyBufferToTexture3dBatch(device, staging[open], record, 1, colored) != 1) return false;
        }
        colorX = x;
        colorY = y;
        colorZ = z;
        colorReady = true;
        return true;
    }

    private static long texture(final int target) {
        return target == TARGET_VOLUME ? volume : target == TARGET_COARSE ? coarse : target == TARGET_MATERIAL ? material : height;
    }

    /**
     * Queues a copy into {@code target}. {@code zero}: the source is the zero buffer (offset 0 unless given), else the open staging slot at
     * {@code srcOffset}. {@code keyLo..keyHi} (exclusive) is the id range this copy occupies in its target (volume, coarse and materials: slot * 24 + section;
     * heightmap: slot); a key used earlier in the open batch flushes the target first so the copies are ordered.
     */
    public static void copy(
        final int target, final boolean zero, final long srcOffset, final int bytesPerRow, final int bytesPerImage,
        final int x, final int y, final int z, final int w, final int h, final int d, final int keyLo, final int keyHi
    ) {
        if (!zero && srcOffset < 0L) {
            refused++; // an unstaged payload: never reaches Metal
            return;
        }
        long[] bits = touched[target];
        boolean conflict = false;
        for (int k = keyLo; k < keyHi && !conflict; k++) {
            conflict = (bits[k >> 6] & (1L << (k & 63))) != 0L;
        }
        int src = zero ? 1 : 0;
        if (conflict || pendingCount[target][src] >= MAX_PENDING) {
            flushTarget(target);
        }
        for (int k = keyLo; k < keyHi; k++) {
            bits[k >> 6] |= 1L << (k & 63);
        }
        long record = pending[target][src] + (long)pendingCount[target][src]++ * COPY_BYTES;
        writeCopy(record, srcOffset, bytesPerRow, bytesPerImage, x, y, z, w, h, d);
    }

    private static void writeCopy(long record, long srcOffset, int bytesPerRow, int bytesPerImage,
                                  int x, int y, int z, int w, int h, int d) {
        MemoryUtil.memPutLong(record, srcOffset);
        MemoryUtil.memPutInt(record + 8, bytesPerRow);
        MemoryUtil.memPutInt(record + 12, bytesPerImage);
        MemoryUtil.memPutInt(record + 16, x);
        MemoryUtil.memPutInt(record + 20, y);
        MemoryUtil.memPutInt(record + 24, z);
        MemoryUtil.memPutInt(record + 28, w);
        MemoryUtil.memPutInt(record + 32, h);
        MemoryUtil.memPutInt(record + 36, d);
        MemoryUtil.memPutInt(record + 40, 0);
        MemoryUtil.memPutInt(record + 44, 0);
        copiesIssued++;
    }

    private static void flushTarget(final int target) {
        for (int src = 0; src < 2; src++) {
            int count = pendingCount[target][src];
            if (count == 0) {
                continue;
            }
            pendingCount[target][src] = 0;
            long buffer = src == 1 ? zeroBuffer : (open >= 0 ? staging[open] : 0L);
            if (buffer == 0L) {
                continue;
            }
            int done = MetalNative.copyBufferToTexture3dBatch(device, buffer, pending[target][src], count, texture(target));
            if (done != count) {
                refused++;
            }
            batches++;
        }
        java.util.Arrays.fill(touched[target], 0L);
    }

    private static long refused;

    private static void flushAll() {
        if (!active()) {
            return;
        }
        for (int t = 0; t < TARGETS; t++) {
            if (touched[t] != null) {
                flushTarget(t);
            }
        }
    }

    /** Copies refused by the native validation since creation (must stay 0). */
    public static long refusedBatches() {
        return refused;
    }

    public static long copiesIssued() {
        return copiesIssued;
    }

    public static long batchesIssued() {
        return batches;
    }

    // ---- debug view ----------------------------------------------------------------------------------------------------------

    /** A little endian view of the debug parameter block (DEBUG_PARAM_BYTES bytes), valid until {@link #release}; null when inactive. */
    public static @Nullable ByteBuffer debugParams() {
        return debugParams == 0L ? null : MemoryUtil.memByteBuffer(debugParams, DEBUG_PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
    }

    /** Runs the voxel debug pass between the halves of a split world pass (a segment callback) or standalone: 1 = encoded. */
    static boolean debugPass(final long deviceHandle, final long colorView, final long depthView) {
        return active() && debugParams != 0L
            && MetalNative.shadersVoxelDebug(deviceHandle, colorView, depthView, volume, coarse, debugParams, DEBUG_PARAM_BYTES) != 0;
    }

    /** A little endian view of the sun parameter block (SunPass.PARAM_BYTES bytes), valid until {@link #release}; null when inactive. */
    public static @Nullable ByteBuffer sunParams() {
        return sunParams == 0L ? null : MemoryUtil.memByteBuffer(sunParams, io.github.imcinq.puremetal.visual.SunPass.PARAM_BYTES).order(ByteOrder.LITTLE_ENDIAN);
    }

    /**
     * Runs the sun pass (phase 4) right after the light pass, in the same gap: the voxel block ({@link #debugParams()}) and the sun block ({@link #sunParams()}) must
     * be filled for this frame. 1 = encoded.
     */
    static boolean sunPass(final long deviceHandle, final long colorView, final long depthView) {
        return active() && debugParams != 0L && sunParams != 0L
            && MetalNative.shadersSunPass(deviceHandle, colorView, depthView, volume, coarse, height, debugParams, DEBUG_PARAM_BYTES, sunParams,
                io.github.imcinq.puremetal.visual.SunPass.PARAM_BYTES, colorReady ? colored : 0L, colorX, colorY, colorZ,
                colorReady ? io.github.imcinq.puremetal.visual.Shaders.coloredLightStrength() : 0) != 0;
    }

    // Reflective Materials: staged by ShaderPasses for this frame's P1 step, consumed by it (the voxel block is debugParams()).
    private static long reflectParams, reflectSky;
    private static int reflectSkyBytes;

    /** Stages the reflection pass for this frame's P1 step, or clears it ({@code params} null). {@code sky} null: no sky block this frame. */
    public static void stageReflect(final @Nullable ByteBuffer params, final @Nullable ByteBuffer sky, final int skyBytes) {
        reflectParams = params == null ? 0L : MemoryUtil.memAddress(params);
        reflectSky = sky == null ? 0L : MemoryUtil.memAddress(sky);
        reflectSkyBytes = skyBytes;
    }

    /** Will {@link #reflectPass} draw this frame? */
    static boolean reflectWaiting() {
        return reflectParams != 0L;
    }

    /** Runs the staged reflection pass right after the sun pass, in the same gap (the light pass must have run). True when it was encoded. */
    static boolean reflectPass(final long deviceHandle, final long colorView, final long depthView) {
        long params = reflectParams;
        reflectParams = 0L;
        return params != 0L && active() && debugParams != 0L
            && MetalNative.shadersReflect(deviceHandle, colorView, depthView, volume, coarse, material, debugParams, DEBUG_PARAM_BYTES, params,
                io.github.imcinq.puremetal.visual.ReflectionModel.PARAM_BYTES, reflectSky, reflectSkyBytes) != 0;
    }

    /** Hands the roof map (null: none) to the underwater sun shafts. False when it has to be sent again. See pm_shaders_underwater. */
    public static boolean stageUnderwater(final java.nio.@Nullable ByteBuffer roof, final boolean changed, final int camX, final int camZ, final float fracX,
                                          final float fracZ, final float surfaceY) {
        MetalDevice dev = MetalDevice.current;
        return dev != null && MetalNative.shadersUnderwater(dev.handle(), roof == null ? 0L : org.lwjgl.system.MemoryUtil.memAddress(roof, 0), changed ? 1 : 0,
            camX, camZ, fracX, fracZ, surfaceY) != 0;
    }

    /** Frees the reflection snapshot (Reflective Materials turned off). */
    public static void releaseReflect() {
        reflectParams = 0L;
        MetalDevice dev = MetalDevice.current;
        if (dev != null) {
            MetalNative.shadersReflectRelease(dev.handle());
        }
    }

    /** Standalone debug pass for the OIT path (no render pass open): the color is loaded and stored. */
    public static boolean standaloneDebugPass(final GpuTextureView color, final GpuTextureView depth) {
        if (!active() || !(color instanceof MetalTextureView c) || !(depth instanceof MetalTextureView d) || c.isClosed() || d.isClosed()) {
            return false;
        }
        c.metalTexture().beforeWrite(false);
        return debugPass(device, c.handle(), d.handle());
    }
}
