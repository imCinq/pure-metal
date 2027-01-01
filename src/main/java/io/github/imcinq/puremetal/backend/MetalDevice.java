package io.github.imcinq.puremetal.backend;

import io.github.imcinq.puremetal.Redact;
import io.github.imcinq.puremetal.perf.TerrainRangeBounds;
import com.mojang.logging.LogUtils;
import com.mojang.renderpearl.api.GpuFormat;
import com.mojang.renderpearl.api.buffers.GpuBuffer;
import com.mojang.renderpearl.api.commands.GpuQueryPool;
import com.mojang.renderpearl.api.device.DeviceFeatures;
import com.mojang.renderpearl.api.device.DeviceInfo;
import com.mojang.renderpearl.api.device.DeviceLimits;
import com.mojang.renderpearl.api.device.DeviceType;
import com.mojang.renderpearl.api.device.GpuDebugOptions;
import com.mojang.renderpearl.api.device.HintsAndWorkarounds;
import com.mojang.renderpearl.api.textures.AddressMode;
import com.mojang.renderpearl.api.textures.FilterMode;
import com.mojang.renderpearl.api.textures.GpuSampler;
import com.mojang.renderpearl.api.textures.GpuTexture;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import com.mojang.renderpearl.backend.api.BackendRenderPipeline;
import com.mojang.renderpearl.backend.api.GpuDeviceBackend;
import com.mojang.renderpearl.backend.api.GpuSurfaceBackend;
import io.github.imcinq.puremetal.bench.Bench;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HexFormat;
import java.util.List;
import java.util.Map;
import java.util.OptionalDouble;
import java.util.Set;
import java.util.function.BooleanSupplier;
import java.util.function.Supplier;
import org.jspecify.annotations.Nullable;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import org.slf4j.Logger;

final class MetalDevice implements GpuDeviceBackend {
    /**
     * Strict IEEE shader math (GLSL semantics) for every shader. -Dpuremetal.safeMath=false compiles everything with relaxed
     * math instead, which is too risky for post effects, sky, fog and GUI; the stock terrain fragment shaders get relaxed math
     * selectively, see {@link FastTerrainMath} (-Dpuremetal.fastTerrainMath=on|off, default on).
     */
    private static final boolean SAFE_MATH = !"false".equals(System.getProperty("puremetal.safeMath"));
    private static final boolean PROFILE_SHADER_NAMES = Boolean.getBoolean("puremetal.profileShaderNames");
    private static final Logger LOGGER = LogUtils.getLogger();
    private final long handle;
    private final boolean debugLabels;
    private final DeviceInfo deviceInfo;
    private final MetalCommandEncoder commandEncoder;
    private final Object compilationLock = new Object();
    private int activeCompilations;
    private volatile boolean shuttingDown;
    private final MetalResourceCache<SamplerKey> samplers = new MetalResourceCache<>();
    private record ShaderKey(String sourceHash, String entryPoint, boolean safeMath, int constantId, int constantValue) {}
    /** Stencil state fields baked into MTLDepthStencilState (referenceValue is dynamic via setStencilReferenceValue). */
    private record StencilKey(
        int frontFail, int frontDepthFail, int frontPass, int frontCompare,
        int backFail, int backDepthFail, int backPass, int backCompare,
        int readMask, int writeMask
    ) {}
    private record DepthKey(int enabled, int compare, int write, @Nullable StencilKey stencil) {}
    private final MetalResourceCache<ShaderKey> functions = new MetalResourceCache<>();
    private final MetalResourceCache<DepthKey> depthStates = new MetalResourceCache<>();
    /** A closed native buffer, reusable once the submit that last referenced it (tag) has completed. */
    private static final class PooledBuffer {
        final long handle;
        final long paddedSize;
        final long tag;
        final long parkedAtNs;
        PooledBuffer prev;
        PooledBuffer next;

        PooledBuffer(final long handle, final long paddedSize, final long tag, final long parkedAtNs) {
            this.handle = handle;
            this.paddedSize = paddedSize;
            this.tag = tag;
            this.parkedAtNs = parkedAtNs;
        }
    }
    private static final long POOL_CAP_BYTES = 512L << 20;
    private static final long POOL_MAX_BUFFER_BYTES = 64L << 20;
    private static final long POOL_IDLE_NS = 15_000_000_000L;
    private static final long POOL_SWEEP_INTERVAL_NS = 2_000_000_000L;
    /** Guarded by itself. Keyed by padded size; FIFO per size and linked globally from oldest to newest for eviction. */
    private final Map<Long, ArrayDeque<PooledBuffer>> bufferPool = new HashMap<>();
    private @Nullable PooledBuffer poolOldest;
    private @Nullable PooledBuffer poolNewest;
    private volatile long lastPoolSweepNs = System.nanoTime();
    private long bufferPoolBytes;
    private boolean bufferPoolClosed;
    /** The running Metal device, or null when Minecraft uses another backend. */
    static volatile @Nullable MetalDevice current;
    private volatile String gpuName = "";
    private volatile boolean metal4Encoding;
    /** The Metal API option changed: {@link #applyMetalApi} switches after the next submit. */
    private volatile boolean metalApiPending;

    /** Selects the terrain RGSS early-out shader variant (bit-identical either way); off only for the A/B tool. */
    volatile boolean rgssEarlyOut = true;
    /** fastTerrainMath A/B only: stock terrain pipelines draw with their relaxed (vertex and fragment) variant; the shipped default compiles relaxed math in directly. */
    volatile boolean fastTerrainMath;
    /** Diagnostic fastMath A/B: bit per {@link MathGroups.Group} whose pipelines draw with the relaxed (vertex and fragment) variant. */
    volatile int fastMathMask;

    boolean fastVariantOn(final boolean terrain, final int mathGroup) {
        return terrain && this.fastTerrainMath || (this.fastMathMask >> mathGroup & 1) != 0;
    }
    /** Present the main target straight from its texture (it rotates to a spare) instead of through a staging copy. */
    volatile boolean directPresent = !"false".equals(System.getProperty("puremetal.directPresent"));
    /** Set once direct presenting proved unsafe or slow in this session; it stays off (the A/B switch can't revive it). */
    volatile boolean directPresentDisabled;
    private long fallbackWindowStart;
    private int fallbackCount;

    /** A non-clear write had to copy the target into a spare because a present still read it; repeated hits turn direct present off. */
    void directPresentFallback() {
        long now = System.nanoTime();
        if (now - this.fallbackWindowStart > 10_000_000_000L) {
            this.fallbackWindowStart = now;
            this.fallbackCount = 0;
        }
        this.fallbackCount++;
        io.github.imcinq.puremetal.bench.Bench.directFallbacks++;
        if (this.fallbackCount >= 5) {
            this.disableDirectPresent("repeated write-while-presenting fallbacks");
        }
    }

    void disableDirectPresent(final String reason) {
        if (!this.directPresentDisabled) {
            this.directPresentDisabled = true;
            org.slf4j.LoggerFactory.getLogger(MetalDevice.class).info("Pure Metal: direct present disabled for this session ({}), using the staging copy", reason);
        }
    }

    /** The window's native surface, 0 until created; lets textures ask whether a present still reads them. */
    volatile long presentSurface;
    /** The window's surface while open; the device closes it before destroying itself, since the native surface borrows the device. */
    volatile MetalSurface liveSurface;

    MetalDevice(final long handle, final GpuDebugOptions debugOptions) {
        this.handle = handle;
        io.github.imcinq.puremetal.bench.Bench.registerAB("directPresent", on -> this.directPresent = on);
        Bench.registerAB("terrainList", on -> io.github.imcinq.puremetal.perf.TerrainDrawList.active = on);
        if (io.github.imcinq.puremetal.perf.HiddenTerrain.ENABLED) {
            Bench.registerAB("hiddenTerrain", on -> io.github.imcinq.puremetal.perf.HiddenTerrain.active = on);
        }
        if (TerrainRangeBounds.TEST) {
            Bench.registerAB("terrainTrim", TerrainRangeBounds::setBenchmarkActive);
        }
        if ("terrainGaps".equals(System.getProperty("puremetal.benchAB"))) {
            int candidate = Integer.getInteger("puremetal.benchTerrainGapQuads", 48);
            io.github.imcinq.puremetal.bench.Bench.registerAB("terrainGaps",
                on -> io.github.imcinq.puremetal.perf.TerrainFaceCulling.Buckets.setBenchmarkGapLimit(on, candidate));
        }
        io.github.imcinq.puremetal.bench.Bench.registerAB("rgssEarlyOut", on -> this.rgssEarlyOut = on);
        io.github.imcinq.puremetal.bench.Bench.registerAB(FastTerrainMath.SWITCH, on -> this.fastTerrainMath = on);
        io.github.imcinq.puremetal.bench.Bench.registerAB(MathGroups.PREFIX + "All", on -> {
            if (on) {
                MathGroups.logTable();
            }
            this.fastMathMask = on ? MathGroups.ALL_MASK : 0;
        });
        for (MathGroups.Group group : MathGroups.Group.values()) {
            io.github.imcinq.puremetal.bench.Bench.registerAB(group.switchName, on -> {
                if (on) {
                    MathGroups.logTable();
                }
                this.fastMathMask = on ? group.bit() : 0;
            });
        }
        io.github.imcinq.puremetal.bench.Bench.registerAB("depthClearFold", on -> MetalNative.setOption(handle, 0, on ? 1 : 0));
        if (!Boolean.parseBoolean(System.getProperty("puremetal.presentHold", "true"))) {
            MetalNative.setOption(handle, 21, 0); // VSync off: present a finished frame at once instead of waiting for a newer one
        }
        if (Boolean.getBoolean("puremetal.m4FullBarriers")) {
            MetalNative.setOption(handle, 1, 1); // Metal 4 only: every encoder waits for the whole queue (A/B against tracked barriers)
        }
        if (Boolean.getBoolean("puremetal.m4FrameFence")) {
            MetalNative.setOption(handle, 2, 1); // Metal 4 only: the frame's first encoder waits for the whole queue (A/B against cross-frame history)
        }
        if (!Boolean.parseBoolean(System.getProperty("puremetal.m4EventCompletion", "true"))) {
            MetalNative.setOption(handle, 3, 0); // Metal 4 only: learn about completion from the commit feedback alone (A/B against the event timeline)
        }
        if (!Boolean.parseBoolean(System.getProperty("puremetal.m4EarlyUploads", "true"))) {
            MetalNative.setOption(handle, 4, 0); // Metal 4 only: early copies go into the frame's command buffer instead of their own (A/B against the separate upload buffer)
        }
        this.debugLabels = DebugLabels.enabled(debugOptions);
        String name;
        try (MemoryStack stack = MemoryStack.stackPush()) {
            ByteBuffer out = stack.calloc(256);
            MetalNative.deviceName(handle, MemoryUtil.memAddress(out), out.capacity());
            name = MemoryUtil.memUTF8(MemoryUtil.memAddress(out));
        }
        this.gpuName = name;
        long maxBuffer = MetalNative.deviceMaxBufferLength(handle);
        this.deviceInfo = new DeviceInfo(
            name,
            "Apple",
            "Pure Metal",
            true,
            "Metal",
            1.0F,
            new DeviceLimits(16, 256, 16384, maxBuffer, Integer.MAX_VALUE, 8, Integer.MAX_VALUE),
            // dxgiSurface, wireframe, shaderDrawParameters, multiDrawDirectInterleaved, multiDrawDirectSeparate,
            // multiDrawIndirect, drawIndirect, nonZeroFirstInstance, persistentMapping
            new DeviceFeatures(false, true, true, true, true, true, true, true, true),
            Set.of(),
            // writeToBufferIsSlow, anisotropyHasKnownIssues, isExplicitDepthRequired, multiDrawIndirectHasKnownIssues
            new HintsAndWorkarounds(false, false, true, false),
            DeviceType.INTEGRATED
        );
        this.commandEncoder = new MetalCommandEncoder(this);
        LOGGER.info("Pure Metal: running on {} (max buffer {} MB, working set {} MB)", name, maxBuffer >> 20,
            MetalNative.deviceWorkingSet(handle) >> 20);
        current = this;
        this.configureMetal4();
        if (io.github.imcinq.puremetal.bench.PassTiming.ENABLED) {
            int timing = MetalNative.passTimingEnable(handle);
            LOGGER.info("Pure Metal: per-pass GPU timing {}", timing > 0 ? "enabled (every render pass is its own encoder)"
                : "unsupported (no GPU timestamp counters)");
        }
        if (io.github.imcinq.puremetal.bench.SubmissionProfile.ENABLED) {
            LOGGER.info("Pure Metal: GPU stage diagnostics {}", MetalNative.profileEnable(handle) != 0 ? "enabled" : "unsupported");
        }
        if (StaticModels.ENABLED && !this.metal4Encoding) StaticModels.init(handle);
        if (io.github.imcinq.puremetal.perf.TerrainProbeScope.ENABLED) {
            try (var source=MetalDevice.class.getResourceAsStream("/assets/puremetal/shaders/terrain_probe.metal");
                 MemoryStack stack=MemoryStack.stackPush()) {
                if(source==null) throw new java.io.IOException("Missing terrain probe shader");
                int enabled=MetalNative.probeEnable(handle,MemoryUtil.memAddress(stack.UTF8(new String(source.readAllBytes(),java.nio.charset.StandardCharsets.UTF_8))));
                LOGGER.info("Pure Metal: no-cull terrain depth probe {}",enabled!=0?"enabled":"unsupported");
            } catch(java.io.IOException error) {LOGGER.warn("Pure Metal: terrain probe unavailable: {}",Redact.error(error));}
        }
    }

    /**
     * Applies the Metal 4 compile setting and logs which compile path and which command encoding path are active and why.
     * The encoding path is chosen when the device is created and changed by {@link #applyMetalApi}.
     */
    private void configureMetal4() {
        boolean want = Metal4Config.effective();
        boolean on;
        String reason;
        boolean encoding;
        String encodingReason;
        if (Boolean.getBoolean("puremetal.m4PreciseBarriers")) {
            MetalNative.setOption(this.handle, 5, 1); // Metal 4 only: barriers name only the stages that touch the resource (A/B against vertex+fragment everywhere)
        }
        if (Boolean.getBoolean("puremetal.m4TrackedUploads")) {
            MetalNative.setOption(this.handle, 6, 1); // Metal 4 only: the early-upload encoder waits only for the copies' own resources (A/B against its queue-wide barrier)
        }
        if (!Boolean.parseBoolean(System.getProperty("puremetal.m4Pipelines", "true"))) {
            MetalNative.setOption(this.handle, 7, 0); // Metal 4 only: build libraries and pipelines on the Metal 3 device while keeping Metal 4 command encoding (A/B against MTL4Compiler output)
        }
        int tileSize = Integer.getInteger("puremetal.m4TileSize", 0);
        if (tileSize != 0) {
            MetalNative.setOption(this.handle, 8, tileSize); // Metal 4 only: tile width and height of the render pass descriptors (0, the default, lets Metal choose; invalid sizes are ignored and logged once)
        }
        int barrierLog = Integer.getInteger("puremetal.m4BarrierLog", 0);
        if (barrierLog > 0) {
            MetalNative.setOption(this.handle, 9, barrierLog); // Metal 4 only: dump every barrier and fence of N frames after the skip below, one NSLog line each (diagnostics; 0, the default, logs nothing)
            MetalNative.setOption(this.handle, 10, Integer.getInteger("puremetal.m4BarrierLogSkip", 600)); // Metal 4 only: first frame the dump covers, so the window can start at the bench position (default 600 skips startup and the window's first frames)
        }
        try (MemoryStack stack = MemoryStack.stackPush()) {
            ByteBuffer out = stack.calloc(256);
            on = MetalNative.metal4Enable(this.handle, want ? 1 : 0, MemoryUtil.memAddress(out), out.capacity()) != 0;
            reason = MemoryUtil.memUTF8(MemoryUtil.memAddress(out));
            encoding = MetalNative.metal4Encoding(this.handle, MemoryUtil.memAddress(out), out.capacity()) != 0;
            encodingReason = MemoryUtil.memUTF8(MemoryUtil.memAddress(out));
        }
        this.metal4Encoding = encoding;
        boolean passFences = m4Switch("m4PassFences", 11);
        boolean singleCopy = m4Switch("m4SingleCopy", 12);
        boolean retireCompleted = m4Switch("m4RetireCompleted", 13);
        boolean discardStores = m4Switch("m4DiscardStores", 20);
        boolean uploadFences = m4Switch("m4UploadFences", 14);
        boolean reflectedStages = m4Switch("m4ReflectedStages", 15);
        boolean attachmentFences = m4Switch("m4AttachmentFences", 16);
        boolean vertexTextureMask = m4Switch("m4VertexTextureMask", 17);
        boolean dedupPassWaits = m4Switch("m4DedupPassWaits", 18);
        String source = Metal4Config.override() != null ? "-Dpuremetal.metal4" : "Video Settings";
        String encodingText = encoding ? "Metal 4 (set by " + source + ")"
            : !encodingReason.isEmpty() ? "Metal 3 (Metal 4 unavailable: " + encodingReason + ")"
            : "Metal 3";
        if (want != encoding && encodingReason.isEmpty()) {
            encodingText += " until the game is restarted";
        }
        LOGGER.info("Pure Metal: shader compiler: {}; command encoding: {}", on ? "Metal 4 (set by " + source + ")"
            : want ? "Metal 3 (Metal 4 unavailable: " + reason + ")"
            : "Metal 3 (Metal 4 is off; turn it on in Video Settings or with -Dpuremetal.metal4=true)", encodingText);
        LOGGER.info("Pure Metal: Metal 4 options {}",
            "fullBarriers=" + Boolean.getBoolean("puremetal.m4FullBarriers")
                + " frameFence=" + Boolean.getBoolean("puremetal.m4FrameFence")
                + " eventCompletion=" + Boolean.parseBoolean(System.getProperty("puremetal.m4EventCompletion", "true"))
                + " earlyUploads=" + Boolean.parseBoolean(System.getProperty("puremetal.m4EarlyUploads", "true"))
                + (encoding ? " passFences=" + passFences + " singleCopy=" + singleCopy + " retireCompleted=" + retireCompleted
                    + " discardStores=" + discardStores + " uploadFences=" + uploadFences + " reflectedStages=" + reflectedStages
                    + " attachmentFences=" + attachmentFences
                    + " vertexTextureMask=" + vertexTextureMask
                    + " dedupPassWaits=" + dedupPassWaits : "")
                + " preciseBarriers=" + Boolean.getBoolean("puremetal.m4PreciseBarriers")
                + " trackedUploads=" + Boolean.getBoolean("puremetal.m4TrackedUploads")
                + " pipelines=" + Boolean.parseBoolean(System.getProperty("puremetal.m4Pipelines", "true"))
                + " tileSize=" + Integer.getInteger("puremetal.m4TileSize", 0)
                + " barrierLog=" + Integer.getInteger("puremetal.m4BarrierLog", 0)
                + " barrierLogSkip=" + Integer.getInteger("puremetal.m4BarrierLogSkip", 600));
        MetalShaders.prewarm(this.handle);
    }

    /** The Metal API option changed. Diagnostics that are set up for one of the two at startup keep it until the game is restarted. */
    void metalApiChanged() {
        if (io.github.imcinq.puremetal.bench.PassTiming.ENABLED || io.github.imcinq.puremetal.bench.SubmissionProfile.ENABLED
            || StaticModels.ENABLED || io.github.imcinq.puremetal.perf.TerrainProbeScope.ENABLED) {
            this.configureMetal4();
            return;
        }
        this.metalApiPending = true;
    }

    /**
     * Switches a running game to the chosen Metal API. Called right after a submit, when nothing is being recorded; the world, its
     * textures and its pipelines stay as they are. When it fails, the game goes on with the one it has.
     */
    void applyMetalApi() {
        if (!this.metalApiPending) {
            return;
        }
        boolean want = Metal4Config.effective();
        if (want != this.metal4Encoding) {
            long start = System.nanoTime();
            try (MemoryStack stack = MemoryStack.stackPush()) {
                ByteBuffer out = stack.calloc(256);
                int result = MetalNative.metal4Switch(this.handle, this.presentSurface, want ? 1 : 0, MemoryUtil.memAddress(out), out.capacity());
                if (result < 0) {
                    return;
                }
                String name = want ? "Metal 4" : "Metal 3";
                if (result == 0) {
                    LOGGER.warn("Pure Metal: could not switch to {}: {}", name, MemoryUtil.memUTF8(MemoryUtil.memAddress(out)));
                    Metal4Config.switchFailed(this.metal4Encoding);
                } else {
                    LOGGER.info("Pure Metal: switched to {} in {} ms", name, (System.nanoTime() - start) / 1_000_000L);
                }
            }
        }
        this.metalApiPending = false;
        this.configureMetal4();
    }

    long handle() {
        return this.handle;
    }

    String gpuName() {
        return this.gpuName;
    }

    /** Starts a new per-pass timing measurement: clears the native totals and discards command buffers still in flight. */
    static void resetPassTiming() {
        MetalDevice device = current;
        if (device != null) MetalNative.passTimingReset(device.handle);
    }

    /** Whether the device in use runs the Metal 4 command model (the bench labels its pass-timing line by it). */
    static boolean metal4Active() {
        MetalDevice device = current;
        return device != null && device.metal4Encoding;
    }

    /** True while commands are encoded through Metal 4. */
    boolean metal4Encoding() {
        return this.metal4Encoding;
    }

    boolean debugLabels() {
        return this.debugLabels;
    }

    void label(final long object, final @Nullable String label) {
        if (this.debugLabels && label != null && !label.isEmpty() && object != 0L) {
            try (MemoryStack stack = MemoryStack.stackPush()) {
                MetalNative.setLabel(object, MemoryUtil.memAddress(stack.UTF8Safe(label.length() > 1000 ? label.substring(0, 1000) : label)));
            }
        }
    }

    /** Compiles one MSL entry point. The MSL source can be large, so it goes through the heap, not the stack. */
    long compileFunction(final MetalShaderTranslator.Result msl, final String label) {
        return this.compileFunction(msl, label, -1, 0, false);
    }

    /** Same, specializing one bool function constant (constantId >= 0). */
    long compileFunction(final MetalShaderTranslator.Result msl, final String label, final int constantId, final int constantValue) {
        return this.compileFunction(msl, label, constantId, constantValue, false);
    }

    /** Same; relaxed compiles this one function with relaxed math (vertex and fragment shaders of proven stock terrain only). */
    long compileFunction(final MetalShaderTranslator.Result msl, final String label, final int constantId, final int constantValue, final boolean relaxed) {
        if (Debug.DUMP_SHADERS) {
            Debug.dumpShader(label, msl.source());
        }
        String hash;
        try {
            hash = HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(msl.source().getBytes(StandardCharsets.UTF_8)));
        } catch (NoSuchAlgorithmException e) {
            throw new IllegalStateException("SHA-256 is unavailable", e);
        }
        ShaderKey key = new ShaderKey(hash, msl.entryPoint(), SAFE_MATH && !relaxed, constantId, constantValue);
        MetalShaderTranslator.Result shader = PROFILE_SHADER_NAMES ? namedShader(msl, key, label) : msl;
        return this.functions.acquire(key,
            () -> this.compileFunctionUncached(shader, label, constantId, constantValue, key.safeMath()));
    }

    // Instruments can discard pipeline labels. Name the translated entry by cache key, logging all
    // aliases before acquisition so a shared function is never attributed only to its first pipeline.
    private static MetalShaderTranslator.Result namedShader(MetalShaderTranslator.Result msl, ShaderKey key, String label) {
        String name = "pm_" + key.sourceHash().substring(0, 16) + (key.safeMath() ? "_safe" : "_relaxed")
            + (key.constantId() < 0 ? "" : "_c" + key.constantId() + "_" + key.constantValue()) + "_" + key.entryPoint();
        LOGGER.info("PM-SHADER {} {}", name, label);
        return new MetalShaderTranslator.Result("#define " + key.entryPoint() + " " + name + "\n" + msl.source(), name);
    }

    void releaseFunction(final long function) {
        this.functions.release(function);
    }

    long acquireDepthState(final int enabled, final int compare, final int write) {
        return this.acquireDepthState(enabled, compare, write, null);
    }

    long acquireDepthState(final int enabled, final int compare, final int write,
                           final io.github.imcinq.puremetal.ModPlatform.@Nullable StencilState stencil) {
        StencilKey stencilKey = stencil == null ? null : new StencilKey(
            stencil.frontFail(), stencil.frontDepthFail(), stencil.frontPass(), stencil.frontCompare(),
            stencil.backFail(), stencil.backDepthFail(), stencil.backPass(), stencil.backCompare(),
            stencil.readMask(), stencil.writeMask()
        );
        return this.depthStates.acquire(new DepthKey(enabled, compare, write, stencilKey), () -> stencil == null
            ? MetalNative.depthStateCreate(this.handle, enabled, compare, write)
            : MetalNative.depthStencilStateCreate(
                this.handle, enabled, compare, write,
                stencil.frontFail(), stencil.frontDepthFail(), stencil.frontPass(), stencil.frontCompare(),
                stencil.backFail(), stencil.backDepthFail(), stencil.backPass(), stencil.backCompare(),
                stencil.readMask(), stencil.writeMask()
            ));
    }

    void releaseDepthState(final long state) {
        this.depthStates.release(state);
    }

    private long compileFunctionUncached(final MetalShaderTranslator.Result msl, final String label, final int constantId, final int constantValue, final boolean safeMath) {
        ByteBuffer source = MemoryUtil.memUTF8(msl.source());
        try (MemoryStack stack = MemoryStack.stackPush()) {
            ByteBuffer err = stack.calloc(2048);
            long library = MetalNative.libraryCreate(this.handle, MemoryUtil.memAddress(source), MemoryUtil.memAddress(err), err.capacity(), safeMath ? 1 : 0);
            if (library == 0L) {
                throw new IllegalStateException("Metal rejected the translated shader " + label + ": " + MemoryUtil.memUTF8(MemoryUtil.memAddress(err)));
            }
            try {
                long entry = MemoryUtil.memAddress(stack.UTF8(msl.entryPoint()));
                long function = constantId >= 0 ? MetalNative.libraryFunctionBool(library, entry, constantId, constantValue) : MetalNative.libraryFunction(library, entry);
                if (function == 0L) {
                    throw new IllegalStateException("Entry point " + msl.entryPoint() + " missing in " + label);
                }
                return function;
            } finally {
                MetalNative.release(library);
            }
        } finally {
            MemoryUtil.memFree(source);
        }
    }

    @Override
    public GpuSurfaceBackend createSurface(final long windowHandle, final BooleanSupplier isIconified, final boolean dxgi) {
        return new MetalSurface(this, windowHandle);
    }

    @Override
    public MetalCommandEncoder createCommandEncoder() {
        return this.commandEncoder;
    }

    @Override
    public GpuSampler createSampler(
        final AddressMode addressModeU,
        final AddressMode addressModeV,
        final FilterMode minFilter,
        final FilterMode magFilter,
        final int maxAnisotropy,
        final OptionalDouble maxLod
    ) {
        return new MetalSampler(this, addressModeU, addressModeV, minFilter, magFilter, maxAnisotropy, maxLod);
    }

    private record SamplerKey(int addressU, int addressV, int minFilter, int magFilter, int mipFilter, int anisotropy, float maxLod, float lodBias) {}

    long acquireSamplerState(final int addressU, final int addressV, final int minFilter, final int magFilter,
                             final int mipFilter, final int anisotropy, final float maxLod, final float lodBias) {
        int clampedAnisotropy = Math.clamp(anisotropy, 1, 16);
        SamplerKey key = new SamplerKey(addressU, addressV, minFilter, magFilter, mipFilter, clampedAnisotropy, maxLod, lodBias);
        return this.samplers.acquire(key, () -> MetalNative.samplerCreate(
            this.handle, addressU, addressV, minFilter, magFilter, mipFilter, clampedAnisotropy, maxLod, lodBias));
    }

    void releaseSamplerState(final long sampler) {
        this.samplers.release(sampler);
    }

    @Override
    public GpuTexture createTexture(
        final @Nullable String label,
        final @GpuTexture.Usage int usage,
        final GpuFormat format,
        final int width,
        final int height,
        final int depthOrLayers,
        final int mipLevels
    ) {
        return new MetalTexture(this, usage, label != null ? label : "", format, width, height, depthOrLayers, mipLevels);
    }

    @Override
    public GpuTextureView createTextureView(final GpuTexture texture, final int baseMipLevel, final int mipLevels) {
        return new MetalTextureView((MetalTexture)texture, baseMipLevel, mipLevels);
    }

    private void linkNewestLocked(final PooledBuffer node) {
        node.prev = this.poolNewest;
        node.next = null;
        if (this.poolNewest != null) {
            this.poolNewest.next = node;
        } else {
            this.poolOldest = node;
        }
        this.poolNewest = node;
    }

    private void unlinkPooledLocked(final PooledBuffer node) {
        PooledBuffer prev = node.prev;
        PooledBuffer next = node.next;
        if (prev != null) {
            prev.next = next;
        } else {
            this.poolOldest = next;
        }
        if (next != null) {
            next.prev = prev;
        } else {
            this.poolNewest = prev;
        }
        node.prev = null;
        node.next = null;
    }

    private void removePooledLocked(final PooledBuffer node) {
        ArrayDeque<PooledBuffer> deque = this.bufferPool.get(node.paddedSize);
        if (deque != null) {
            if (deque.peekFirst() == node) {
                deque.pollFirst();
            } else {
                deque.remove(node);
            }
            if (deque.isEmpty()) {
                this.bufferPool.remove(node.paddedSize);
            }
        }
        this.unlinkPooledLocked(node);
        this.bufferPoolBytes -= node.paddedSize;
        Debug.pooledBytes.addAndGet(-node.paddedSize);
    }

    private @Nullable ArrayList<Long> evictExpiredLocked(final long now, final long knownCompleted) {
        if (this.poolOldest == null || now - this.poolOldest.parkedAtNs < POOL_IDLE_NS) {
            return null;
        }
        long completed = knownCompleted >= 0L ? knownCompleted : MetalNative.completed(this.handle);
        ArrayList<Long> evicted = null;
        PooledBuffer node = this.poolOldest;
        while (node != null && now - node.parkedAtNs >= POOL_IDLE_NS) {
            // poolOldest..poolNewest is ordered by non-decreasing submit tag (captured under bufferPool), so stop at the first in-flight entry.
            if (node.tag > completed) break;
            PooledBuffer next = node.next;
            this.removePooledLocked(node);
            if (evicted == null) evicted = new ArrayList<>();
            evicted.add(node.handle);
            node = next;
        }
        return evicted;
    }

    /** Called on frame submits: expires long-idle pooled buffers even when no new buffers are being closed. */
    void sweepBufferPool() {
        long now = System.nanoTime();
        if (now - this.lastPoolSweepNs < POOL_SWEEP_INTERVAL_NS) {
            return;
        }
        ArrayList<Long> evicted = null;
        synchronized (this.bufferPool) {
            if (this.bufferPoolClosed || now - this.lastPoolSweepNs < POOL_SWEEP_INTERVAL_NS) {
                return;
            }
            this.lastPoolSweepNs = now;
            evicted = this.evictExpiredLocked(now, -1L);
        }
        if (evicted != null) {
            for (long old : evicted) {
                MetalNative.release(old);
            }
        }
    }

    /**
     * Returns a zeroed MTLBuffer of exactly {@code paddedSize} bytes: a pooled one the GPU has finished with, else a new one.
     * Pooling avoids repeated buffer allocation and page-fault overhead for common sizes.
     */
    long acquireBuffer(final long paddedSize) {
        long reused = 0L;
        synchronized (this.bufferPool) {
            ArrayDeque<PooledBuffer> deque = this.bufferPool.get(paddedSize);
            // Each deque is ordered by non-decreasing submit tag (captured under bufferPool), so the head is always the earliest-completing entry.
            if (deque != null && !deque.isEmpty() && deque.peekFirst().tag <= MetalNative.completed(this.handle)) {
                PooledBuffer hit = deque.pollFirst();
                if (deque.isEmpty()) this.bufferPool.remove(paddedSize);
                this.unlinkPooledLocked(hit);
                this.bufferPoolBytes -= paddedSize;
                Debug.pooledBytes.addAndGet(-paddedSize);
                reused = hit.handle;
            }
        }
        if (reused == 0L) {
            Debug.poolMisses.incrementAndGet();
            return MetalNative.bufferCreate(this.handle, paddedSize);
        }
        Debug.poolHits.incrementAndGet();
        // Fresh buffers are zeroed (enableShadow assumes it), so a reused one is cleared too. The GPU is done with it.
        MemoryUtil.memSet(MetalNative.bufferContents(reused), 0, paddedSize);
        return reused;
    }

    /**
     * Takes back a closed buffer. Periodically expires long-idle completed buffers and evicts the oldest completed ones
     * if needed to stay within {@link #POOL_CAP_BYTES}, releasing the incoming buffer only if it is too large, the pool
     * is closed, or in-flight buffers fill the cap.
     */
    void recycleBuffer(final long handle, final long paddedSize) {
        if (paddedSize > POOL_MAX_BUFFER_BYTES) {
            MetalNative.release(handle);
            return;
        }
        ArrayList<Long> evicted = null;
        boolean parked = false;
        synchronized (this.bufferPool) {
            if (!this.bufferPoolClosed) {
                // Capture tag and timestamp under the pool lock so each size deque stays ordered by non-decreasing submit tag.
                long tag = MetalBuffer.recordingSubmit;
                long now = System.nanoTime();
                long completed = -1L;
                if (this.poolOldest != null && now - this.lastPoolSweepNs >= POOL_SWEEP_INTERVAL_NS) {
                    this.lastPoolSweepNs = now;
                    if (now - this.poolOldest.parkedAtNs >= POOL_IDLE_NS) {
                        completed = MetalNative.completed(this.handle);
                        evicted = this.evictExpiredLocked(now, completed);
                    }
                }
                if (this.bufferPoolBytes + paddedSize > POOL_CAP_BYTES && this.poolOldest != null) {
                    if (completed < 0L) completed = MetalNative.completed(this.handle);
                    long need = this.bufferPoolBytes + paddedSize - POOL_CAP_BYTES;
                    long reclaimable = 0L;
                    for (PooledBuffer node = this.poolOldest; node != null && node.tag <= completed && reclaimable < need; node = node.next) {
                        reclaimable += node.paddedSize;
                    }
                    if (reclaimable >= need) {
                        PooledBuffer node = this.poolOldest;
                        while (node != null && node.tag <= completed && this.bufferPoolBytes + paddedSize > POOL_CAP_BYTES) {
                            PooledBuffer next = node.next;
                            this.removePooledLocked(node);
                            if (evicted == null) evicted = new ArrayList<>();
                            evicted.add(node.handle);
                            node = next;
                        }
                    }
                }
                if (this.bufferPoolBytes + paddedSize <= POOL_CAP_BYTES) {
                    PooledBuffer node = new PooledBuffer(handle, paddedSize, tag, now);
                    this.bufferPool.computeIfAbsent(paddedSize, k -> new ArrayDeque<>()).addLast(node);
                    this.linkNewestLocked(node);
                    this.bufferPoolBytes += paddedSize;
                    Debug.pooledBytes.addAndGet(paddedSize);
                    parked = true;
                }
            }
        }
        if (!parked) {
            MetalNative.release(handle);
        }
        if (evicted != null) {
            for (long old : evicted) {
                MetalNative.release(old);
            }
        }
    }

    /** Releases every parked buffer and refuses new ones. Call only after the GPU has drained. */
    private void closeBufferPool() {
        ArrayList<Long> all = new ArrayList<>();
        synchronized (this.bufferPool) {
            this.bufferPoolClosed = true;
            for (PooledBuffer node = this.poolOldest; node != null; node = node.next) {
                all.add(node.handle);
            }
            this.poolOldest = null;
            this.poolNewest = null;
            this.bufferPool.clear();
            this.bufferPoolBytes = 0L;
            Debug.pooledBytes.set(0L);
        }
        for (long handle : all) MetalNative.release(handle);
    }

    /** Releases parked buffers the GPU has finished with, so leaving a world does not keep its memory in the pool. */
    void trimBufferPool() {
        ArrayList<Long> released = new ArrayList<>();
        synchronized (this.bufferPool) {
            if (this.bufferPoolClosed) return;
            long completed = MetalNative.completed(this.handle);
            PooledBuffer node = this.poolOldest;
            while (node != null && node.tag <= completed) {
                PooledBuffer next = node.next;
                this.removePooledLocked(node);
                released.add(node.handle);
                node = next;
            }
        }
        for (long handle : released) MetalNative.release(handle);
    }

    @Override
    public GpuBuffer createBuffer(final @Nullable Supplier<String> label, final @GpuBuffer.Usage int usage, final long size) {
        long t0 = Bench.SPIKE_LOG ? System.nanoTime() : 0L;
        MetalBuffer buffer = new MetalBuffer(this, usage, size, this.debugLabels && label != null ? label.get() : null);
        if (Bench.SPIKE_LOG && size >= 8L << 20) {
            long t1 = System.nanoTime();
            LOGGER.info("BENCH-BIGBUF t={}ms label={} sizeMB={} allocMs={} thread={}", t1 / 1_000_000L, label != null ? label.get() : "?",
                size >> 20, String.format(java.util.Locale.ROOT, "%.2f", (t1 - t0) / 1e6), Thread.currentThread().getName());
        }
        if (Bench.SECONDS > 0 && label != null) buffer.benchLabel = label.get();
        buffer.enableShadow();
        return buffer;
    }

    @Override
    public GpuBuffer createBuffer(final @Nullable Supplier<String> label, final @GpuBuffer.Usage int usage, final ByteBuffer data) {
        MetalBuffer buffer = new MetalBuffer(this, usage, data.remaining(), this.debugLabels && label != null ? label.get() : null);
        if (Bench.SECONDS > 0 && label != null) buffer.benchLabel = label.get();
        // A brand-new buffer isn't referenced by any GPU work yet, so a direct copy is safe and ordered.
        buffer.enableShadow();
        MemoryUtil.memCopy(MemoryUtil.memAddress(data), buffer.contents(), data.remaining());
        buffer.shadowWrite(0L, MemoryUtil.memAddress(data), data.remaining());
        return buffer;
    }

    @Override
    public List<String> getLastDebugMessages() {
        return List.of();
    }

    @Override
    public boolean isDebuggingEnabled() {
        return this.debugLabels;
    }

    /** Registers a background compilation so the device waits for it on close; false (nothing registered) if the device is already closing. */
    boolean enterCompilation() {
        synchronized (this.compilationLock) {
            if (this.shuttingDown) return false;
            this.activeCompilations++;
            return true;
        }
    }

    void exitCompilation() {
        synchronized (this.compilationLock) {
            this.activeCompilations--;
            this.compilationLock.notifyAll();
        }
    }

    @Override
    public BackendRenderPipeline.Pending compilePipeline(final com.mojang.renderpearl.api.pipeline.CompiledRenderPipeline.CreateInfo createInfo) {
        synchronized (this.compilationLock) {
            if (this.shuttingDown) throw new IllegalStateException("Metal device is closing");
            this.activeCompilations++;
        }
        try {
            MetalPipeline pipeline = MetalPipeline.compile(this, createInfo);
            return () -> pipeline;
        } finally {
            synchronized (this.compilationLock) {
                this.activeCompilations--;
                this.compilationLock.notifyAll();
            }
        }
    }

    boolean isShuttingDown() {
        return this.shuttingDown;
    }

    @Override
    public GpuQueryPool createTimestampQueryPool(final int size) {
        return new MetalQueryPool(this, size);
    }

    @Override
    public long getTimestampCalibrationOffset() {
        if (this.shuttingDown) {
            return 0L;
        }
        long before = System.nanoTime();
        long gpuNs = MetalNative.sampleGpuTimestampNs(this.handle);
        long after = System.nanoTime();
        if (gpuNs <= 0L) {
            return 0L;
        }
        long cpuNs = before + ((after - before) >>> 1);
        return cpuNs - gpuNs;
    }

    @Override
    public DeviceInfo getDeviceInfo() {
        return this.deviceInfo;
    }

    private static final long SHUTDOWN_COMPILE_WAIT_NS = 5_000_000_000L;
    private volatile boolean surfaceNotDrained;

    void markSurfaceNotDrained() {
        this.surfaceNotDrained = true;
    }

    @Override
    public void close() {
        boolean interrupted = false;
        boolean compilationsDrained = true;
        long deadline = System.nanoTime() + SHUTDOWN_COMPILE_WAIT_NS;
        synchronized (this.compilationLock) {
            if (this.shuttingDown) return;
            this.shuttingDown = true;
            // Track the whole pipeline build, including native state creation after shader acquisition.
            while (this.activeCompilations != 0) {
                long remainingNs = deadline - System.nanoTime();
                if (remainingNs <= 0L) {
                    compilationsDrained = false;
                    break;
                }
                try {
                    this.compilationLock.wait(remainingNs / 1_000_000L, (int) (remainingNs % 1_000_000L));
                } catch (InterruptedException e) {
                    interrupted = true;
                }
            }
        }
        if (interrupted) Thread.currentThread().interrupt();
        if (StaticModels.ENABLED) StaticModels.release(this.handle);
        current = null;
        try {
            // The voxel volume owns native textures and a worker thread; free them with the device (no join: the worker is a daemon and is interrupted).
            io.github.imcinq.puremetal.visual.voxel.VoxelFeed.shutdown();
        } catch (RuntimeException | LinkageError error) {
            LOGGER.warn("Pure Metal: voxel volume cleanup failed at shutdown", error);
        }
        if (!compilationsDrained) {
            // A compilation thread may still be inside native device calls; leak the device rather than free under it.
            LOGGER.error("Pure Metal: background shader compilation did not finish at shutdown; the Metal device is left alive");
            return;
        }
        try {
            this.commandEncoder.destroy();
        } catch (MetalCommandEncoder.NotDrainedException error) {
            // Scratch was retained because GPU work did not drain; GPU-owned state may still be in use, so leave the device alive.
            LOGGER.error("Pure Metal: GPU work did not drain at shutdown; the Metal device is left alive", error);
            return;
        } catch (RuntimeException error) {
            // The drain was confirmed; only a completion callback or readback failed. Log it and still release everything.
            LOGGER.error("Pure Metal: a GPU completion callback failed at shutdown; releasing resources anyway", error);
        } catch (Error error) {
            LOGGER.error("Pure Metal: a GPU completion callback failed at shutdown; releasing resources anyway", error);
            releaseNative();
            throw error;
        }
        releaseNative();
    }

    private void releaseNative() {
        closeIsolated("samplers", this.samplers::close);
        closeIsolated("functions", this.functions::close);
        closeIsolated("depth states", this.depthStates::close);
        closeIsolated("buffer pool", this::closeBufferPool);
        MetalSurface surface = this.liveSurface;
        if (surface != null) closeIsolated("surface", surface::close);
        if (this.surfaceNotDrained) {
            LOGGER.error("Pure Metal: surface did not drain at shutdown; the Metal device is left alive");
            return;
        }
        MetalNative.deviceDestroy(this.handle);
    }

    private static void closeIsolated(final String what, final Runnable close) {
        try {
            close.run();
        } catch (RuntimeException error) {
            LOGGER.warn("Pure Metal: could not close {} at shutdown", what, error);
        }
    }

    // A Metal 4 speed switch: on by default, -Dpuremetal.<name>=false turns it off in native code.
    private boolean m4Switch(String name, int option) {
        boolean on = Boolean.parseBoolean(System.getProperty("puremetal." + name, "true"));
        if (!on) MetalNative.setOption(this.handle, option, 0);
        return on;
    }
}
