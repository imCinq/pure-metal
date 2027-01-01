package io.github.imcinq.puremetal.backend;

import io.github.imcinq.puremetal.Redact;
import com.mojang.logging.LogUtils;
import com.mojang.renderpearl.api.pipeline.ColorTargetState;
import com.mojang.renderpearl.api.pipeline.DepthStencilState;
import com.mojang.renderpearl.api.pipeline.PolygonMode;
import com.mojang.renderpearl.api.pipeline.PrimitiveTopology;
import com.mojang.renderpearl.api.pipeline.ShaderType;
import com.mojang.renderpearl.api.pipeline.UniformType;
import com.mojang.renderpearl.backend.api.BackendRenderPipeline;
import com.mojang.renderpearl.api.pipeline.CompiledRenderPipeline.CreateInfo;
import com.mojang.renderpearl.api.pipeline.SpvModule;
import java.nio.ByteBuffer;
import java.nio.IntBuffer;
import java.util.List;
import org.jspecify.annotations.Nullable;
import org.lwjgl.system.MemoryStack;
import org.slf4j.Logger;

/**
 * A compiled pipeline. Metal bakes the depth attachment format into the pipeline state, so one state is kept per
 * depth format actually used (none, D32 and so on); the common ones are built up front on the compile thread.
 */
final class MetalPipeline implements BackendRenderPipeline {
    private static final Logger LOGGER = LogUtils.getLogger();
    /** Buffer argument slots: uniforms 0..14, push constants 15, vertex buffers 16..23 (see puremetal.m). */
    static final int MAX_UNIFORM_BUFFERS = 15;
    static final int PUSH_CONSTANT_INDEX = 15;
    static final int MAX_SAMPLERS = 16;
    static final int MAX_TEXTURES = 31;
    private static final int NO_DEPTH = -1;
    /** Added to a depth format code to name the RGBA16F color variant; every plain key is below it ({@code HDR_KEY - 1} is the no-depth HDR key). */
    private static final int HDR_KEY = MetalConst.FORMAT_NAMES.size() + 1;

    private final MetalDevice device;
    private final String name;
    private final List<CreateInfo.Uniform> uniforms;
    private final Bindings bindings;
    private final long vertexFunction;
    /** Vertex variant with relaxed math, only built for the diagnostic fastMath A/B (see {@link MathGroups}); 0 otherwise. */
    private final long vertexFunctionFast;
    /** {@link MathGroups.Group} ordinal of this pipeline. */
    private final int mathGroup;
    private final long fragmentFunction;
    /** Fragment variant with the RGSS early-out specialized off; 0 unless the shader has it and the A/B tool is active. */
    private final long fragmentFunctionOff;
    /** Fragment variant with relaxed math, alternate to the safe one; only built for the fastTerrainMath and fastMath A/B runs. */
    private final long fragmentFunctionFast;
    /** Stock terrain pipeline (proved by TerrainShaderProof): the fastTerrainMath A/B variant applies to it. */
    private final boolean terrain;
    /** The primary functions are already compiled with relaxed math (shipped terrain default). */
    private final boolean relaxedBase;
    /** Bit 1: first draw with strict math logged, bit 2: first draw with relaxed math logged. */
    private volatile int drawLogged;
    /** Shared math mode of this terrain pipeline's shader family; null for every other pipeline. */
    private final io.github.imcinq.puremetal.perf.TerrainShaderProof.FamilyState family;
    /** One translated stage kept so the strict fallback can be built later; only for pipelines compiled relaxed. */
    private record StageSource(MetalShaderTranslator.Result msl, String label, int constant, boolean fragment) {}
    private final List<StageSource> strictSources;
    private long vertexFunctionStrict;
    private long fragmentFunctionStrict;
    /** Set once (after the strict functions and state exist) by the strict worker; until then a relaxed pipeline of a strict family draws nothing. */
    private volatile boolean strictReady;
    /** The strict build failed: the pipeline stays undrawn, never relaxed. */
    private volatile boolean strictFailed;
    private final java.util.concurrent.atomic.AtomicBoolean strictStarted = new java.util.concurrent.atomic.AtomicBoolean();
    private final Object strictLock = new Object();
    /** The family's view of this relaxed pipeline: it asks for the strict build and waits until it is done before the family switches. */
    private final io.github.imcinq.puremetal.perf.TerrainShaderProof.Member strictListener = new io.github.imcinq.puremetal.perf.TerrainShaderProof.Member() {
        @Override
        public void prepareStrict() {
            MetalPipeline.this.startStrictBuild();
        }

        @Override
        public boolean strictDone() {
            return MetalPipeline.this.strictReady || MetalPipeline.this.strictFailed;
        }
    };
    /** Family of a terrain pipeline that was refused: it is compiled strict and does not draw until the family has switched, so no frame mixes modes. */
    private final io.github.imcinq.puremetal.perf.TerrainShaderProof.FamilyState waitFamily;
    /** The pipeline has no depth state (it is drawn into passes with a depth attachment anyway). */
    private final boolean descriptorHasNoDepthState;
    /** Builds the strict fallbacks of relaxed terrain pipelines after their family turned strict; off the render thread. */
    private static final java.util.concurrent.ExecutorService STRICT_WORKERS = java.util.concurrent.Executors.newFixedThreadPool(4, task -> {
        Thread thread = new Thread(task, "Pure Metal strict fallback");
        thread.setDaemon(true);
        return thread;
    });
    private final long depthState;
    /** Depth-disabled state for stencil-only S8_UINT passes (keeps stencil ops when present). */
    private final long stencilOnlyDepthState;
    /** Stencil reference value (0..255) when the pipeline defines a stencil test, or -1 otherwise. */
    final int stencilRef;
    private final int[] descriptor;
    /**
     * Pipeline state per state key + 1 (index 0 = no depth attachment); 0 = not built yet. A state key is the depth format code
     * (-1 = none) for the pipeline's own color format, or {@code depth + HDR_KEY} for the variant whose first color attachment is
     * RGBA16F (the Shaders HDR world target), so the arrays hold two ranges.
     */
    private final long[][] states = new long[3][2 * (MetalConst.FORMAT_NAMES.size() + 1)];
    private final boolean[][] failedStates = new boolean[3][2 * (MetalConst.FORMAT_NAMES.size() + 1)];
    /** Strict fallback states per state key slot, built only by the strict workers: 0 = not built, {@link #STATE_FAILED} = failed. */
    private final java.util.concurrent.atomic.AtomicLongArray strictStates = new java.util.concurrent.atomic.AtomicLongArray(2 * (MetalConst.FORMAT_NAMES.size() + 1));
    /** Render thread only: strict states already queued for a background build. */
    private final boolean[] strictStateQueued = new boolean[2 * (MetalConst.FORMAT_NAMES.size() + 1)];
    private static final long STATE_FAILED = -1L;
    /**
     * Shaders phase 2 (P0 light packing): the translated stages of a terrain pipeline whose programs carry the PM_LIGHT_PACK specialization constant
     * (LightPackShaderPatch) and whose color target is a plain no-blend RGBA8 one, else null. The pack variant (both functions compiled with the constant
     * set, one state per depth format) is built lazily on a worker the first time a draw asks for it ({@link #packState}), never while Shaders is off.
     */
    private volatile @Nullable List<StageSource> packSources;
    private final Object packLock = new Object();
    private long vertexFunctionPack;
    private long fragmentFunctionPack;
    private boolean packFunctionsFailed;
    /** Pack states per state key slot: 0 = not built, {@link #STATE_FAILED} = failed. */
    private volatile java.util.concurrent.atomic.AtomicLongArray packStates; // allocated by the first packState request (never for pipelines that never pack)
    /** Render thread only: pack states already queued for a background build. */
    private boolean[] packStateQueued;
    /**
     * Shaders phase 8 (T): the translated stages of a terrain pipeline that may draw water (vanilla core/terrain or Sodium's block_layer_opaque, any shape but
     * the opaque one), else null. The water variant (both stages patched by WaterMarkPatch, so the draw also writes the water mark) is built lazily on a worker
     * the first time a draw in the water window asks for it ({@link #waterState}), never while the water is off.
     */
    private volatile @Nullable List<StageSource> waterSources;
    /** The variant also discards water fragments (OIT stage pipelines: P1.5 draws the water before the OIT composite instead). */
    private boolean waterDiscards;
    /** The discarding variant runs the depth test before the shader (the pipeline writes no depth), so a hidden water fragment never marks. */
    private boolean waterEarlyTests;
    private final Object waterLock = new Object();
    private long vertexFunctionWater;
    private long fragmentFunctionWater;
    private boolean waterFunctionsFailed;
    private volatile java.util.concurrent.atomic.@Nullable AtomicLongArray waterStates;
    /**
     * Waving Leaves: the stock vertex stage of a terrain pipeline with a plain no-blend color target (the shapes that draw leaves and plants), else null. The wave
     * variant is the same state with the vertex function patched by WavePatch (and the light packing vertex function in the opaque window), built lazily on a
     * worker the first time a draw asks for it ({@link #waveState}), never while Waving Leaves is off.
     */
    private volatile @Nullable StageSource waveVertex;
    private final Object waveLock = new Object();
    private long vertexFunctionWave;
    private long vertexFunctionWavePack;
    private boolean waveFailed;
    private boolean wavePackFailed;
    /** Wave states per (packed, state key slot): 0 = not built, {@link #STATE_FAILED} = failed. */
    private volatile java.util.concurrent.atomic.@Nullable AtomicLongArray waveStates;
    private boolean[] waveStateQueued;
    private boolean[] waterStateQueued;
    /** Distant Horizons LOD shader variant: patched fragment stage for DH's terrain renderer, built lazily on a worker when Shaders is on. */
    private volatile @Nullable StageSource dhFragment;
    private final Object dhLock = new Object();
    private long fragmentFunctionDh;
    /** DH terrain vertex stage with the water material bit (DhShaderPatch.vertex), compiled with fragmentFunctionDh; 0 when that patch did not fit. */
    private long vertexFunctionDh;
    private volatile @Nullable StageSource dhVertex;
    private boolean dhFailed;
    private volatile java.util.concurrent.atomic.@Nullable AtomicLongArray dhStates;
    private boolean[] dhStateQueued;
    /** Strict worker jobs running on this pipeline; guarded by strictLock. The last one releases a pipeline closed meanwhile. */
    private int strictJobs;
    final int primitive;
    final boolean triangleFan;
    final boolean cull;
    final boolean wireframe;
    final float depthBiasConstant;
    final float depthBiasSlope;
    /** 0 unsupported, 1 pinned vanilla transform, 2 pinned Sodium transform; captured per compilation. */
    final int terrainProbeTransform;
    final boolean terrainProbeReverse;
    private volatile boolean closed;

    /** Where each frontend uniform index lands in Metal's argument tables. */
    record Bindings(UniformType[] types, int[] buffers, int[] textures, int[] samplers, int[] spvBindings, boolean[] directTexel) {
        private static final boolean DIRECT_TEXEL_ENABLED = !Boolean.getBoolean("puremetal.disableDirectTexelBuffer");

        int count() {
            return this.types.length;
        }

        boolean directTexel(final int i) {
            return this.directTexel[i];
        }

        void disableDirectTexel() {
            java.util.Arrays.fill(this.directTexel, false);
        }

        int bufferIndex(final int i) {
            return Math.max(this.buffers[i], 0);
        }

        int textureIndex(final int i) {
            return Math.max(this.textures[i], 0);
        }

        int samplerIndex(final int i) {
            return Math.max(this.samplers[i], 0);
        }

        static Bindings of(final List<CreateInfo.Uniform> uniforms) {
            int n = uniforms.size();
            UniformType[] types = new UniformType[n];
            int[] buffers = new int[n];
            int[] textures = new int[n];
            int[] samplers = new int[n];
            int[] spvBindings = new int[n];
            boolean[] directTexel = new boolean[n];
            int b = 0, t = 0, s = 0;
            for (int i = 0; i < n; i++) {
                types[i] = uniforms.get(i).type();
                buffers[i] = textures[i] = samplers[i] = -1;
                switch (types[i]) {
                    case UNIFORM_BUFFER -> buffers[i] = b++;
                    case COMBINED_IMAGE_SAMPLER -> {
                        textures[i] = t++;
                        samplers[i] = s++;
                    }
                    case TEXEL_BUFFER, INPUT_ATTACHMENT -> textures[i] = t++;
                }
                spvBindings[i] = uniforms.get(i).binding();
            }
            if (DIRECT_TEXEL_ENABLED) {
                for (int i = 0; i < n; i++) {
                    if (types[i] == UniformType.TEXEL_BUFFER
                        && uniforms.get(i).gpuFormat() == com.mojang.renderpearl.api.GpuFormat.RGBA32_UINT
                        && b < MAX_UNIFORM_BUFFERS) {
                        buffers[i] = b++;
                        directTexel[i] = true;
                    }
                }
            }
            if (b > MAX_UNIFORM_BUFFERS || t > MAX_TEXTURES || s > MAX_SAMPLERS) {
                throw new IllegalStateException("Too many bindings for Metal: " + b + " buffers, " + t + " textures, " + s + " samplers");
            }
            return new Bindings(types, buffers, textures, samplers, spvBindings, directTexel);
        }
    }

    private MetalPipeline(final MetalDevice device, final CreateInfo info, final Bindings bindings, final long vertexFunction, final long fragmentFunction, final long fragmentFunctionOff,
                          final long fragmentFunctionFast, final io.github.imcinq.puremetal.perf.TerrainShaderProof.FamilyState family,
                          final io.github.imcinq.puremetal.perf.TerrainShaderProof.FamilyState waitFamily, final boolean relaxedBase,
                          final List<StageSource> strictSources, final long vertexFunctionFast, final int mathGroup) {
        this.device = device;
        this.vertexFunctionFast = vertexFunctionFast;
        this.mathGroup = mathGroup;
        this.fragmentFunctionOff = fragmentFunctionOff;
        this.fragmentFunctionFast = fragmentFunctionFast;
        this.family = family;
        this.waitFamily = waitFamily;
        this.descriptorHasNoDepthState = info.depthStencilState() == null;
        this.terrain = family != null;
        this.relaxedBase = relaxedBase;
        this.strictSources = strictSources;
        this.name = info.name();
        this.uniforms = List.copyOf(info.uniforms());
        this.bindings = bindings;
        this.vertexFunction = vertexFunction;
        this.fragmentFunction = fragmentFunction;
        DepthStencilState depth = info.depthStencilState();
        if(io.github.imcinq.puremetal.perf.TerrainProbeScope.ENABLED && io.github.imcinq.puremetal.perf.TerrainShaderProof.current()!=0) {
            LOGGER.info("Pure Metal: terrain probe pipeline shape {} proof={} depth={} topology={} polygon={}",
                this.name,io.github.imcinq.puremetal.perf.TerrainShaderProof.current(),depth,info.primitiveTopology(),info.polygonMode());
        }
        this.terrainProbeReverse=depth!=null && (depth.depthTest()==com.mojang.renderpearl.api.pipeline.CompareOp.GREATER_THAN
            || depth.depthTest()==com.mojang.renderpearl.api.pipeline.CompareOp.GREATER_THAN_OR_EQUAL);
        this.terrainProbeTransform = io.github.imcinq.puremetal.perf.TerrainShaderProof.eligibleShape(depth,info.primitiveTopology(),info.polygonMode())
            ? io.github.imcinq.puremetal.perf.TerrainShaderProof.current() : 0;
        this.depthBiasConstant = depth == null ? 0.0F : depth.depthBiasConstant();
        this.depthBiasSlope = depth == null ? 0.0F : depth.depthBiasScaleFactor();
        this.primitive = MetalConst.primitive(info.primitiveTopology());
        this.triangleFan = info.primitiveTopology() == PrimitiveTopology.TRIANGLE_FAN;
        this.cull = info.cull();
        this.wireframe = info.polygonMode() == PolygonMode.WIREFRAME;
        this.descriptor = buildDescriptor(info);
        io.github.imcinq.puremetal.ModPlatform.StencilState stencil = depth == null ? null : io.github.imcinq.puremetal.ModPlatform.get().stencilState(depth);
        this.stencilRef = stencil == null ? -1 : stencil.referenceValue() & 0xFF;
        // Acquire native ownership last, after all fallible Java descriptor preparation.
        this.depthState = depth == null
            ? device.acquireDepthState(0, 0, 0)
            : device.acquireDepthState(1, MetalConst.compare(depth.depthTest()), depth.writeDepth() ? 1 : 0, stencil);
        if (depth == null) {
            this.stencilOnlyDepthState = 0L;
        } else {
            try {
                this.stencilOnlyDepthState = device.acquireDepthState(0, 0, 0, stencil);
            } catch (RuntimeException | Error failure) {
                device.releaseDepthState(this.depthState);
                throw failure;
            }
        }
    }

    /** Compiles everything on the calling (worker) thread. Returns null, with a logged reason, if it can't. */
    static @Nullable MetalPipeline compile(final MetalDevice device, final CreateInfo info) {
        long vertexFunction = 0L;
        long fragmentFunction = 0L;
        long fragmentFunctionOff = 0L;
        long fragmentFunctionFast = 0L;
        long vertexFunctionFast = 0L;
        MetalPipeline pipeline = null;
        // Relaxed math (vertex and fragment together) for pipelines whose terrain shader sources proved stock; see FastTerrainMath.
        var family = io.github.imcinq.puremetal.perf.TerrainShaderProof.relaxedFamily(info);
        var waitFamily = io.github.imcinq.puremetal.perf.TerrainShaderProof.refusedFamily(info);
        boolean terrain = family != null;
        boolean ab = terrain && FastTerrainMath.AB;
        // Diagnostic fastMath group A/B only: classify (and allocate the shader name list) just then, never in a normal run.
        List<String> shaderNames = MathGroups.AB ? info.shaders().stream().map(s -> String.valueOf(s.name())).toList() : List.of();
        MathGroups.Group mathGroup = MathGroups.AB ? MathGroups.classify(info.name(), shaderNames) : MathGroups.Group.OTHER;
        boolean mathAb = MathGroups.AB && MathGroups.isSelected(mathGroup);
        boolean dhPipeline = dhPipeline(info);
        boolean relaxedBase = (terrain || (dhPipeline && FastTerrainMath.wanted())) && !ab && !MathGroups.AB;
        List<StageSource> strictSources = (terrain && relaxedBase) ? new java.util.ArrayList<>() : null;
        List<StageSource> packList = new java.util.ArrayList<>(2);
        List<StageSource> waterList = new java.util.ArrayList<>(2);
        StageSource waveVertex = null;
        StageSource dhFragment = null;
        StageSource dhVertex = null;
        boolean waveCandidate = waveCandidate(info);
        boolean waterCandidate = waterCandidate(info);
        boolean dhTerrainCandidate = dhPipeline && dhTerrainCandidate(info);
        if (MathGroups.AB) {
            MathGroups.record(mathGroup, info.name(), shaderNames);
        }
        try {
            Bindings bindings = Bindings.of(info.uniforms());
            boolean points = info.primitiveTopology() == PrimitiveTopology.POINTS;
            List<SpvModule> shaders = info.shaders();
            List<MetalShaderTranslator.Result> translated = new java.util.ArrayList<>(shaders.size());
            for (SpvModule shader : shaders) {
                translated.add(MetalShaderTranslator.translate(shader, bindings, points && shader.type() == ShaderType.VERTEX));
            }
            MetalShaderTranslator.promoteDirectTexelBuffers(translated, bindings);
            for (int si = 0; si < shaders.size(); si++) {
                SpvModule shader = shaders.get(si);
                MetalShaderTranslator.Result msl = translated.get(si);
                if (terrain && shader.type() == ShaderType.VERTEX) {
                    msl = MetalShaderTranslator.closeSectionGaps(msl); // before the variants below keep their copy
                }
                String label = info.name() + " (" + shader.name() + ") " + shader.type();
                int constant = shader.type() != ShaderType.VERTEX
                    && msl.source().contains("function_constant(" + io.github.imcinq.puremetal.lod.LodTextureRepeat.EARLY_OUT_CONSTANT_ID + ")")
                    ? io.github.imcinq.puremetal.lod.LodTextureRepeat.EARLY_OUT_CONSTANT_ID : -1;
                boolean fragment = shader.type() != ShaderType.VERTEX;
                if (strictSources != null) {
                    strictSources.add(new StageSource(msl, label, constant, fragment));
                }
                if (waterCandidate) {
                    waterList.add(new StageSource(msl, label, constant, fragment));
                }
                if (waveCandidate && !fragment) {
                    waveVertex = new StageSource(msl, label, constant, false);
                }
                if (dhTerrainCandidate && fragment) {
                    dhFragment = new StageSource(msl, label, constant, true);
                }
                if (dhTerrainCandidate && !fragment) {
                    dhVertex = new StageSource(msl, label, constant, false);
                }
                if (msl.source().contains("function_constant(" + io.github.imcinq.puremetal.lod.LightPackShaderPatch.CONSTANT_ID + ")")) {
                    packList.add(new StageSource(msl, label, io.github.imcinq.puremetal.lod.LightPackShaderPatch.CONSTANT_ID, fragment));
                }
                if (terrain && relaxedBase && "minecraft:core/terrain".equals(String.valueOf(shader.name()))) {
                    msl = MetalShaderTranslator.optimizeTerrain(msl, fragment);
                }
                long function = constant >= 0
                    ? device.compileFunction(msl, label, constant, 1, relaxedBase)
                    : device.compileFunction(msl, label, -1, 0, relaxedBase);
                if (shader.type() == ShaderType.VERTEX) {
                    device.releaseFunction(vertexFunction);
                    vertexFunction = function;
                } else {
                    device.releaseFunction(fragmentFunction);
                    fragmentFunction = function;
                }
                if (ab || mathAb) {
                    long fast = constant >= 0 ? device.compileFunction(msl, label, constant, 1, true) : device.compileFunction(msl, label, -1, 0, true);
                    if (fragment) {
                        device.releaseFunction(fragmentFunctionFast);
                        fragmentFunctionFast = fast;
                        LOGGER.info("Pure Metal: relaxed math A/B variant built for {} (terrain {}, math group {})", info.name(), terrain, mathGroup);
                    } else {
                        device.releaseFunction(vertexFunctionFast);
                        vertexFunctionFast = fast;
                    }
                }
                if (constant >= 0 && io.github.imcinq.puremetal.bench.Bench.abRequested()) {
                    device.releaseFunction(fragmentFunctionOff);
                    fragmentFunctionOff = 0L;
                    fragmentFunctionOff = device.compileFunction(msl, label, constant, 0, relaxedBase);
                    LOGGER.info("Pure Metal: RGSS early-out A/B variants built for {}", info.name());
                }
            }
            if (vertexFunction == 0L) {
                throw new IllegalStateException("no vertex shader");
            }
            pipeline = new MetalPipeline(device, info, bindings, vertexFunction, fragmentFunction, fragmentFunctionOff, fragmentFunctionFast, family, waitFamily, relaxedBase, strictSources, vertexFunctionFast, mathGroup.ordinal());
            if (packList.size() == 2 && packList.get(0).fragment() != packList.get(1).fragment() && packEligible(info)
                && !ab && !mathAb && fragmentFunctionOff == 0L && fragmentFunctionFast == 0L && !io.github.imcinq.puremetal.bench.Bench.abRequested()) {
                pipeline.packSources = packList;
            }
            if (waveVertex != null && !ab && !mathAb && fragmentFunctionOff == 0L && fragmentFunctionFast == 0L && !io.github.imcinq.puremetal.bench.Bench.abRequested()) {
                pipeline.waveVertex = waveVertex;
            }
            if (dhFragment != null) {
                pipeline.dhVertex = dhVertex;
                pipeline.dhFragment = dhFragment;
            }
            if (waterCandidate && waterList.size() == 2 && waterList.get(0).fragment() != waterList.get(1).fragment()
                && !ab && !mathAb && fragmentFunctionOff == 0L && fragmentFunctionFast == 0L && !io.github.imcinq.puremetal.bench.Bench.abRequested()) {
                pipeline.waterSources = waterList;
                pipeline.waterDiscards = waterDiscards(info);
                pipeline.waterEarlyTests = pipeline.waterDiscards && info.depthStencilState() != null && !info.depthStencilState().writeDepth();
            }
            if (relaxedBase) {
                LOGGER.info("Pure Metal: relaxed {} math (vertex and fragment) compiled for {}", terrain ? "terrain" : "DH", info.name());
                if (family != null) {
                    // If the family has to switch to strict math (now or later) this pipeline builds its strict variant in the background first.
                    family.register(pipeline.strictListener);
                }
            }
            // Build the variants up front so the render thread never stalls on a first draw. Vanilla only uses
            // D32_FLOAT depth targets; pipelines without depth testing still get drawn into passes that have one.
            int d32 = MetalConst.format(com.mojang.renderpearl.api.GpuFormat.D32_FLOAT);
            for (int variant = 0; variant < 3; variant++) {
                if ((variant == 1 && fragmentFunctionOff == 0L) || (variant == 2 && fragmentFunctionFast == 0L)) {
                    continue;
                }
                // D32 first: a failed no-depth build of a depth-writing shader (26.4 blit_clouds) makes Metal reject every later
                // build from the same library, the valid D32 one included; built after D32, the no-depth state succeeds too.
                pipeline.state(d32, variant);
                if (info.depthStencilState() == null) {
                    pipeline.state(NO_DEPTH, variant);
                }
            }
            return pipeline;
        } catch (RuntimeException e) {
            LOGGER.error("Pure Metal couldn't compile pipeline {}: {}", info.name(), Redact.home(e.getMessage()));
            if (pipeline != null) {
                pipeline.close();
            } else {
                device.releaseFunction(vertexFunction);
                device.releaseFunction(fragmentFunction);
                device.releaseFunction(fragmentFunctionOff);
                device.releaseFunction(fragmentFunctionFast);
                device.releaseFunction(vertexFunctionFast);
            }
            return null;
        }
    }

    /** The pack variant only makes sense for a single plain RGBA8 color target without blending that writes every channel (alpha is the carrier). */
    private static boolean packEligible(final CreateInfo info) {
        List<@Nullable ColorTargetState> colors = info.colorTargetStates();
        if (colors.size() != 1 || colors.get(0) == null) {
            return false;
        }
        ColorTargetState color = colors.get(0);
        return color.blendFunction().isEmpty() && color.writeMask() == ColorTargetState.WRITE_ALL && colorFormat(info, 0) == com.mojang.renderpearl.api.GpuFormat.RGBA8_UNORM;
    }

    /** 26.4: a color target's format comes from the pipeline's render pass layout (its subpass's i-th color attachment), not from the target state. */
    static com.mojang.renderpearl.api.@Nullable GpuFormat colorFormat(final CreateInfo info, final int i) {
        var subpass = info.subpass();
        if (subpass == null || i < 0 || i >= subpass.colorAttachments().size()) {
            return null;
        }
        int index = subpass.colorAttachments().getByte(i) & 0xFF;
        List<com.mojang.renderpearl.api.GpuFormat> formats = subpass.renderPassLayout().attachmentFormats();
        return index < formats.size() ? formats.get(index) : null;
    }

    /** Waving Leaves: vanilla or Sodium terrain programs in the plain no-blend shape (solid, cutout): the pipelines that draw leaves and plants. */
    private static boolean waveCandidate(final CreateInfo info) {
        boolean terrain = false;
        for (SpvModule shader : info.shaders()) {
            String name = String.valueOf(shader.name());
            terrain |= name.contains("core/terrain") || name.contains("blocks/block_layer_opaque");
        }
        return terrain && packEligible(info);
    }

    /** Waving Leaves: this pipeline has a wave variant (its draws ask {@link #waveState} while Waving Leaves is on). */
    boolean waveCandidate() {
        return this.waveVertex != null;
    }

    /**
     * The state of the wave variant (the same state with the wave vertex function) for a pass with this depth format, or 0 when it is not (yet) available: the
     * caller then draws the state it has (the light packing state or the plain one), so no draw is skipped or stalled. {@code packed}: the draw is in the light
     * packing window, so the variant is built from the light packing functions. The first call per format queues the build on a worker. Never for a pipeline
     * whose family waits, drew strict, or that is closed. Render thread only.
     */
    long waveState(final int depthFormat, final boolean hdrColor, final boolean packed) {
        if (this.waveVertex == null || this.closed || (this.waitFamily != null && !this.waitFamily.strict()) || (this.terrain && this.family.strict())
            || (packed && this.packSources == null)) {
            return 0L;
        }
        int key = hdrColor ? depthFormat + HDR_KEY : depthFormat;
        int slots = 2 * (MetalConst.FORMAT_NAMES.size() + 1);
        int slot = (packed ? slots : 0) + key + 1;
        java.util.concurrent.atomic.AtomicLongArray states = this.waveStates;
        if (states == null) {
            this.waveStateQueued = new boolean[2 * slots];
            this.waveStates = states = new java.util.concurrent.atomic.AtomicLongArray(2 * slots);
        }
        long state = states.get(slot);
        if (state > 0L) {
            return state;
        }
        if (state == 0L && !this.waveStateQueued[slot]) {
            this.waveStateQueued[slot] = true;
            STRICT_WORKERS.execute(() -> this.buildWaveState(key, packed, slot));
        }
        return 0L;
    }

    /** Worker thread: patches and compiles the wave vertex function once per kind, then builds the state for one state key and publishes it. */
    private void buildWaveState(final int key, final boolean packed, final int slot) {
        if (!this.beginStrictJob()) {
            return;
        }
        java.util.concurrent.atomic.AtomicLongArray states = this.waveStates;
        try {
            long vertex = this.ensureWaveFunction(packed);
            long fragment = vertex == 0L ? 0L : packed ? (this.ensurePackFunctions() ? this.fragmentFunctionPack : 0L) : this.fragmentFunction;
            if (vertex == 0L || fragment == 0L) {
                states.set(slot, STATE_FAILED);
                return;
            }
            long state = this.createState(key, vertex, fragment);
            states.set(slot, state == 0L ? STATE_FAILED : state);
            if (state != 0L) {
                LOGGER.info("Pure Metal: Waving Leaves variant ready for {} (state key {}{})", this.name, key, packed ? ", light packing" : "");
            }
        } catch (RuntimeException e) {
            states.set(slot, STATE_FAILED);
            LOGGER.error("Pure Metal couldn't build the Waving Leaves variant for {}; its terrain stays still: {}", this.name, Redact.home(e.getMessage()));
        } finally {
            this.endStrictJob();
        }
    }

    /** The wave vertex function (0 when the patch does not fit or the compile fails); packed: built from the light packing vertex stage. */
    private long ensureWaveFunction(final boolean packed) {
        synchronized (this.waveLock) {
            if (packed ? this.wavePackFailed : this.waveFailed) {
                return 0L;
            }
            long existing = packed ? this.vertexFunctionWavePack : this.vertexFunctionWave;
            if (existing != 0L) {
                return existing;
            }
            StageSource stage = this.waveVertex;
            if (packed) {
                stage = null;
                for (StageSource candidate : this.packSources) {
                    if (!candidate.fragment()) {
                        stage = candidate;
                    }
                }
            }
            try {
                String text = stage == null ? null : io.github.imcinq.puremetal.visual.WavePatch.vertex(stage.msl().source());
                if (text == null) {
                    LOGGER.info("Pure Metal: the Waving Leaves patch does not fit {}; its terrain stays still", this.name);
                } else {
                    MetalShaderTranslator.Result patched = new MetalShaderTranslator.Result(text, stage.msl().entryPoint());
                    String label = stage.label() + " wave";
                    long function = stage.constant() >= 0
                        ? this.device.compileFunction(patched, label, stage.constant(), 1, this.relaxedBase)
                        : this.device.compileFunction(patched, label, -1, 0, this.relaxedBase);
                    if (function != 0L) {
                        if (packed) {
                            this.vertexFunctionWavePack = function;
                        } else {
                            this.vertexFunctionWave = function;
                        }
                        return function;
                    }
                }
            } catch (RuntimeException e) {
                LOGGER.error("Pure Metal couldn't compile the Waving Leaves function for {}: {}", this.name, Redact.home(e.getMessage()));
            }
            if (packed) {
                this.wavePackFailed = true;
            } else {
                this.waveFailed = true;
            }
            return 0L;
        }
    }

    boolean dhCandidate() {
        return this.dhFragment != null;
    }

    /** Distant Horizons LOD shader variant for this pass's depth and color format (0 until built or if patch fails). */
    long dhState(final int depthFormat, final boolean hdrColor) {
        if (this.dhFragment == null || this.closed) {
            return 0L;
        }
        int key = hdrColor ? depthFormat + HDR_KEY : depthFormat;
        int slots = 2 * (MetalConst.FORMAT_NAMES.size() + 1);
        int slot = key + 1;
        java.util.concurrent.atomic.AtomicLongArray states = this.dhStates;
        if (states == null) {
            this.dhStateQueued = new boolean[slots];
            this.dhStates = states = new java.util.concurrent.atomic.AtomicLongArray(slots);
        }
        long state = states.get(slot);
        if (state > 0L) {
            return state;
        }
        if (state == 0L && !this.dhStateQueued[slot]) {
            this.dhStateQueued[slot] = true;
            STRICT_WORKERS.execute(() -> this.buildDhState(key, slot));
        }
        return 0L;
    }

    private void buildDhState(final int key, final int slot) {
        if (!this.beginStrictJob()) {
            return;
        }
        java.util.concurrent.atomic.AtomicLongArray states = this.dhStates;
        try {
            long fragment = this.ensureDhFunction();
            if (fragment == 0L) {
                states.set(slot, STATE_FAILED);
                return;
            }
            long vertex;
            synchronized (this.dhLock) {
                vertex = this.vertexFunctionDh != 0L ? this.vertexFunctionDh : this.vertexFunction;
            }
            long state = this.createState(key, vertex, fragment);
            states.set(slot, state == 0L ? STATE_FAILED : state);
            if (state != 0L) {
                LOGGER.info("Pure Metal: Distant Horizons LOD shader variant ready for {} (state key {})", this.name, key);
            }
        } catch (RuntimeException e) {
            states.set(slot, STATE_FAILED);
            LOGGER.error("Pure Metal couldn't build the Distant Horizons LOD shader variant for {}: {}", this.name, Redact.home(e.getMessage()));
        } finally {
            this.endStrictJob();
        }
    }

    private long ensureDhFunction() {
        synchronized (this.dhLock) {
            if (this.dhFailed) {
                return 0L;
            }
            if (this.fragmentFunctionDh != 0L) {
                return this.fragmentFunctionDh;
            }
            StageSource stage = this.dhFragment;
            StageSource vertexStage = this.dhVertex;
            long vertexFn = 0L;
            try {
                // Water by DH's block material needs both stages patched together; if the vertex patch or its compile fails, the fragment falls back
                // to the translucent-blue heuristic with the stock vertex stage (never a patched fragment with an unpatched vertex, or the reverse).
                String vertexText = vertexStage == null ? null : io.github.imcinq.puremetal.visual.DhShaderPatch.vertex(vertexStage.msl().source());
                if (vertexText != null) {
                    try {
                        vertexFn = this.device.compileFunction(new MetalShaderTranslator.Result(vertexText, vertexStage.msl().entryPoint()),
                            vertexStage.label() + " dh-water", -1, 0, this.relaxedBase);
                    } catch (RuntimeException e) {
                        LOGGER.warn("Pure Metal: Distant Horizons water material patch did not compile for {}: {}", this.name, Redact.home(e.getMessage()));
                        vertexFn = 0L;
                    }
                }
                // First the material fragment (with the patched vertex), then, if that does not fit or compile, the translucency-only fragment with the stock
                // vertex stage, so a failed water patch never costs DH the rest of its shading.
                for (int attempt = vertexFn != 0L ? 0 : 1; attempt < 2; attempt++) {
                    boolean waterBit = attempt == 0;
                    String text = stage == null ? null : io.github.imcinq.puremetal.visual.DhShaderPatch.fragment(stage.msl().source(), waterBit);
                    long fn = 0L;
                    if (text != null) {
                        try {
                            fn = this.device.compileFunction(new MetalShaderTranslator.Result(text, stage.msl().entryPoint()), stage.label() + " dh-shaders", -1, 0, this.relaxedBase);
                        } catch (RuntimeException e) {
                            LOGGER.warn("Pure Metal: Distant Horizons LOD shader patch did not compile for {}{}: {}", this.name, waterBit ? " (water material)" : "", Redact.home(e.getMessage()));
                        }
                    }
                    if (fn != 0L) {
                        if (!waterBit) {
                            this.device.releaseFunction(vertexFn);
                            vertexFn = 0L;
                        }
                        this.fragmentFunctionDh = fn;
                        this.vertexFunctionDh = vertexFn;
                        LOGGER.info("Pure Metal: Distant Horizons LOD water {} for {}", waterBit ? "by block material" : "by translucency only", this.name);
                        return fn;
                    }
                }
                this.device.releaseFunction(vertexFn);
                vertexFn = 0L;
            } catch (RuntimeException e) {
                this.device.releaseFunction(vertexFn);
                LOGGER.error("Pure Metal couldn't compile the Distant Horizons LOD shader function for {}: {}", this.name, Redact.home(e.getMessage()));
            }
            this.dhFailed = true;
            return 0L;
        }
    }

    private static boolean dhPipeline(final CreateInfo info) {
        String pName = String.valueOf(info.name()).toLowerCase(java.util.Locale.ROOT);
        if (pName.contains("distanthorizons")) {
            return true;
        }
        for (SpvModule shader : info.shaders()) {
            if (String.valueOf(shader.name()).toLowerCase(java.util.Locale.ROOT).contains("distanthorizons")) {
                return true;
            }
        }
        return false;
    }

    private static boolean dhTerrainCandidate(final CreateInfo info) {
        String pName = String.valueOf(info.name()).toLowerCase(java.util.Locale.ROOT);
        if (pName.contains("terrain")) {
            return true;
        }
        for (SpvModule shader : info.shaders()) {
            if (String.valueOf(shader.name()).toLowerCase(java.util.Locale.ROOT).contains("terrain")) {
                return true;
            }
        }
        return false;
    }

    /** Phase 8: vanilla or Sodium terrain programs in any shape but the opaque one (translucent, the OIT stages): the pipelines that may draw water. */
    private static boolean waterCandidate(final CreateInfo info) {
        boolean terrain = false;
        for (SpvModule shader : info.shaders()) {
            String name = String.valueOf(shader.name());
            terrain |= name.contains("core/terrain") || name.contains("blocks/block_layer_opaque");
        }
        return terrain && !packEligible(info);
    }

    /** Phase 8: anything but the classic translucent shape (one blended RGBA8 color target) is an OIT stage, whose water variant discards the water. */
    private static boolean waterDiscards(final CreateInfo info) {
        List<@Nullable ColorTargetState> colors = info.colorTargetStates();
        return !(colors.size() == 1 && colors.get(0) != null && colors.get(0).blendFunction().isPresent()
            && colorFormat(info, 0) == com.mojang.renderpearl.api.GpuFormat.RGBA8_UNORM);
    }

    /** Phase 8: this pipeline has a water mark variant (its draws in the water window ask {@link #waterState}). */
    boolean waterCandidate() {
        return this.waterSources != null;
    }

    boolean waterDiscards() {
        return this.waterDiscards;
    }

    /**
     * The state of the water mark variant for a pass with this depth format, or 0 when it is not (yet) available (the caller draws the plain state). The
     * first call per format queues the build on a worker. Never for a pipeline whose family waits, drew strict, or that is closed. Render thread only.
     */
    long waterState(final int depthFormat, final boolean hdrColor) {
        if (this.waterSources == null || this.closed || (this.waitFamily != null && !this.waitFamily.strict()) || (this.terrain && this.family.strict())) {
            return 0L;
        }
        int key = hdrColor ? depthFormat + HDR_KEY : depthFormat;
        int slot = key + 1;
        java.util.concurrent.atomic.AtomicLongArray states = this.waterStates;
        if (states == null) {
            this.waterStateQueued = new boolean[2 * (MetalConst.FORMAT_NAMES.size() + 1)];
            this.waterStates = states = new java.util.concurrent.atomic.AtomicLongArray(2 * (MetalConst.FORMAT_NAMES.size() + 1));
        }
        long state = states.get(slot);
        if (state > 0L) {
            return state;
        }
        if (state == 0L && !this.waterStateQueued[slot]) {
            this.waterStateQueued[slot] = true;
            if (this.waterDiscards) {
                OIT_WATER.add(this);
                OIT_WATER_SLOTS.add(slot);
            }
            STRICT_WORKERS.execute(() -> this.buildWaterState(key));
        }
        return 0L;
    }

    /** Every discarding (OIT stage) water variant ever requested, with its state slot (render thread only). */
    private static final java.util.ArrayList<MetalPipeline> OIT_WATER = new java.util.ArrayList<>();
    private static final java.util.ArrayList<Integer> OIT_WATER_SLOTS = new java.util.ArrayList<>();

    /**
     * Phase 8, OIT: every discarding water variant a draw has asked for so far is built (closed pipelines are dropped). Read once per frame when the water
     * window opens: the discard decision is then frozen for all OIT stages of the frame, so no stage discards its water while another draws it plain.
     * Render thread only.
     */
    static boolean oitWaterReady() {
        for (int i = OIT_WATER.size() - 1; i >= 0; i--) {
            MetalPipeline p = OIT_WATER.get(i);
            if (p.closed) {
                OIT_WATER.remove(i);
                OIT_WATER_SLOTS.remove(i);
                continue;
            }
            java.util.concurrent.atomic.AtomicLongArray states = p.waterStates;
            if (states == null || states.get(OIT_WATER_SLOTS.get(i)) <= 0L) {
                return false;
            }
        }
        return true;
    }

    /** Worker thread: patches and compiles the water functions once, then builds the state for one state key and publishes it. */
    private void buildWaterState(final int key) {
        if (!this.beginStrictJob()) {
            return;
        }
        java.util.concurrent.atomic.AtomicLongArray states = this.waterStates;
        try {
            int slot = key + 1;
            if (!this.ensureWaterFunctions()) {
                states.set(slot, STATE_FAILED);
                return;
            }
            long state = this.createState(key, this.vertexFunctionWater, this.fragmentFunctionWater);
            states.set(slot, state == 0L ? STATE_FAILED : state);
            if (state != 0L) {
                LOGGER.info("Pure Metal: water mark variant ready for {} (state key {}{})", this.name, key, this.waterDiscards ? ", discards" : "");
            }
        } catch (RuntimeException e) {
            states.set(key + 1, STATE_FAILED);
            LOGGER.error("Pure Metal couldn't build the water mark variant for {}; its water stays vanilla: {}", this.name, Redact.home(e.getMessage()));
        } finally {
            this.endStrictJob();
        }
    }

    private boolean ensureWaterFunctions() {
        synchronized (this.waterLock) {
            if (this.waterFunctionsFailed) {
                return false;
            }
            if (this.vertexFunctionWater != 0L && this.fragmentFunctionWater != 0L) {
                return true;
            }
            List<StageSource> sources = this.waterSources;
            try {
                for (StageSource stage : sources) {
                    String text = stage.fragment()
                        ? io.github.imcinq.puremetal.visual.WaterMarkPatch.fragment(stage.msl().source(), this.waterDiscards, this.waterEarlyTests)
                        : io.github.imcinq.puremetal.visual.WaterMarkPatch.vertex(stage.msl().source());
                    if (text == null) {
                        this.waterFunctionsFailed = true;
                        LOGGER.info("Pure Metal: the water mark patch does not fit {} ({}); its water stays vanilla", this.name, stage.label());
                        return false;
                    }
                    MetalShaderTranslator.Result patched = new MetalShaderTranslator.Result(text, stage.msl().entryPoint());
                    String label = stage.label() + " water";
                    long function = stage.constant() >= 0
                        ? this.device.compileFunction(patched, label, stage.constant(), 1, this.relaxedBase)
                        : this.device.compileFunction(patched, label, -1, 0, this.relaxedBase);
                    if (stage.fragment()) {
                        this.fragmentFunctionWater = function;
                    } else {
                        this.vertexFunctionWater = function;
                    }
                }
                return this.vertexFunctionWater != 0L && this.fragmentFunctionWater != 0L;
            } catch (RuntimeException e) {
                this.waterFunctionsFailed = true;
                LOGGER.error("Pure Metal couldn't compile the water mark functions for {}: {}", this.name, Redact.home(e.getMessage()));
                return false;
            }
        }
    }

    /** True when this pipeline has a light packing variant (its draws in the opaque window may ask {@link #packState}). */
    boolean packable() {
        return this.packSources != null;
    }

    /**
     * The state of the light packing variant for a pass with this depth format, or 0 when it is not (yet) available: the caller then draws the plain
     * state, so no draw is ever skipped or stalled. The first call per format queues the build on a worker (functions with PM_LIGHT_PACK set, then the
     * state); later calls return it once published. Never available for a pipeline whose family drew or turned strict (the strict fallback has no pack
     * variant) or that is closed. Render thread only.
     */
    long packState(final int depthFormat, final boolean hdrColor) {
        if (this.packSources == null || this.closed || (this.waitFamily != null && !this.waitFamily.strict()) || (this.terrain && this.family.strict())) {
            return 0L;
        }
        int key = hdrColor ? depthFormat + HDR_KEY : depthFormat;
        int slot = key + 1;
        java.util.concurrent.atomic.AtomicLongArray states = this.packStates;
        if (states == null) {
            this.packStateQueued = new boolean[2 * (MetalConst.FORMAT_NAMES.size() + 1)];
            this.packStates = states = new java.util.concurrent.atomic.AtomicLongArray(2 * (MetalConst.FORMAT_NAMES.size() + 1));
        }
        long state = states.get(slot);
        if (state > 0L) {
            return state;
        }
        if (state == 0L && !this.packStateQueued[slot]) {
            this.packStateQueued[slot] = true;
            STRICT_WORKERS.execute(() -> this.buildPackState(key));
        }
        return 0L;
    }

    /** Worker thread: compiles the pack functions once, then builds the state for one state key and publishes it. */
    private void buildPackState(final int key) {
        if (!this.beginStrictJob()) {
            return;
        }
        try {
            int slot = key + 1;
            if (!this.ensurePackFunctions()) {
                this.packStates.set(slot, STATE_FAILED);
                return;
            }
            long state = this.createState(key, this.vertexFunctionPack, this.fragmentFunctionPack);
            this.packStates.set(slot, state == 0L ? STATE_FAILED : state);
            if (state != 0L) {
                LOGGER.info("Pure Metal: light packing variant ready for {} (state key {})", this.name, key);
            }
        } catch (RuntimeException e) {
            this.packStates.set(key + 1, STATE_FAILED);
            LOGGER.error("Pure Metal couldn't build the light packing variant for {}; it draws without light data: {}", this.name, Redact.home(e.getMessage()));
        } finally {
            this.endStrictJob();
        }
    }

    private boolean ensurePackFunctions() {
        synchronized (this.packLock) {
            if (this.packFunctionsFailed) {
                return false;
            }
            if (this.vertexFunctionPack != 0L && this.fragmentFunctionPack != 0L) {
                return true;
            }
            List<StageSource> sources = this.packSources;
            try {
                for (StageSource stage : sources) {
                    long function = this.device.compileFunction(stage.msl(), stage.label(), stage.constant(), 1, this.relaxedBase);
                    if (stage.fragment()) {
                        this.fragmentFunctionPack = function;
                    } else {
                        this.vertexFunctionPack = function;
                    }
                }
                return this.vertexFunctionPack != 0L && this.fragmentFunctionPack != 0L;
            } catch (RuntimeException e) {
                this.packFunctionsFailed = true;
                LOGGER.error("Pure Metal couldn't compile the light packing functions for {}: {}", this.name, Redact.home(e.getMessage()));
                return false;
            }
        }
    }

    private static int[] buildDescriptor(final CreateInfo info) {
        List<CreateInfo.VertexBuffer> buffers = info.vertexBuffers();
        List<CreateInfo.AttribBinding> attributes = info.attribBindings();
        List<@Nullable ColorTargetState> colors = info.colorTargetStates();
        int[] d = new int[5 + buffers.size() * 3 + attributes.size() * 4 + colors.size() * 9];
        d[0] = MetalConst.primitive(info.primitiveTopology());
        d[1] = NO_DEPTH;
        d[2] = buffers.size();
        d[3] = attributes.size();
        d[4] = colors.size();
        int c = 5;
        for (CreateInfo.VertexBuffer buffer : buffers) {
            d[c++] = buffer.bufferSlot();
            d[c++] = buffer.stride();
            d[c++] = buffer.stepRate();
        }
        for (CreateInfo.AttribBinding attribute : attributes) {
            d[c++] = attribute.location();
            d[c++] = attribute.bufferSlot();
            d[c++] = attribute.offset();
            d[c++] = MetalConst.format(attribute.format());
        }
        for (int ci = 0; ci < colors.size(); ci++) {
            ColorTargetState color = colors.get(ci);
            com.mojang.renderpearl.api.GpuFormat format = colorFormat(info, ci);
            if (color == null || format == null) {
                d[c] = -1;
                c += 9;
                continue;
            }
            d[c++] = MetalConst.format(format);
            d[c++] = color.writeMask();
            if (color.blendFunction().isPresent()) {
                var blend = color.blendFunction().get();
                d[c++] = 1;
                d[c++] = MetalConst.blendFactor(blend.color().sourceFactor());
                d[c++] = MetalConst.blendFactor(blend.color().destFactor());
                d[c++] = MetalConst.blendOp(blend.color().op());
                d[c++] = MetalConst.blendFactor(blend.alpha().sourceFactor());
                d[c++] = MetalConst.blendFactor(blend.alpha().destFactor());
                d[c++] = MetalConst.blendOp(blend.alpha().op());
            } else {
                d[c++] = 0;
                c += 6;
            }
        }
        return d;
    }

    /** The pipeline state for a pass whose depth attachment has this format code (-1 = none); 0 if it can't be built or must not draw yet. */
    long state(final int depthFormat) {
        return this.stateForKey(depthFormat);
    }

    /**
     * Like {@link #state(int)}; with {@code hdrColor} the state whose first color attachment is RGBA16F instead of the pipeline's own
     * RGBA8 (the Shaders HDR world target; everything else in the state is identical, blending included). Built on first use, and 0
     * (draw skipped, logged once) for a pipeline whose first color attachment is not RGBA8, which cannot be drawn into that target.
     */
    long state(final int depthFormat, final boolean hdrColor) {
        return this.stateForKey(hdrColor ? depthFormat + HDR_KEY : depthFormat);
    }

    private long stateForKey(final int depthFormat) {
        // The family mode only changes at a frame boundary, so every pass of a frame sees the same value. A refused (strict) terrain pipeline waits for
        // the switch so it never draws strict next to relaxed siblings.
        if (this.waitFamily != null && !this.waitFamily.strict()) {
            return 0L;
        }
        boolean familyStrict = this.terrain && this.family.strict();
        boolean strictFallback = familyStrict && this.relaxedBase;
        if (strictFallback && !this.strictReady) {
            // Only reachable when this pipeline's strict build failed (the family waits for every member): fail closed, never draw it relaxed.
            this.startStrictBuild();
            return 0L;
        }
        boolean fast = !familyStrict && this.fragmentFunctionFast != 0L && this.device.fastVariantOn(this.terrain, this.mathGroup);
        if (this.terrain) {
            // Log the math mode actually bound the first time each mode is drawn (once per pipeline and mode).
            int bit = fast || this.relaxedBase && !strictFallback ? 2 : 1;
            if ((this.drawLogged & bit) == 0) {
                this.drawLogged |= bit;
                FastTerrainMath.noteDraw(this.name, bit == 2);
            }
        }
        if (strictFallback) {
            return this.strictState(depthFormat);
        }
        if (fast) {
            return this.state(depthFormat, 2);
        }
        return this.state(depthFormat, this.fragmentFunctionOff != 0L && !this.device.rgssEarlyOut ? 1 : 0);
    }

    /** Starts (once) the background build of the strict functions and state of a pipeline that was compiled relaxed. */
    private void startStrictBuild() {
        if (!this.relaxedBase || !this.strictStarted.compareAndSet(false, true)) {
            return;
        }
        LOGGER.info("Pure Metal: strict math variant requested for {}; it keeps drawing relaxed until its whole family switches", this.name);
        STRICT_WORKERS.execute(this::buildStrict);
    }

    /** Worker thread: compile the strict functions and the state the draws will bind, then publish. Nothing is published on failure. */
    private void buildStrict() {
        if (!this.beginStrictJob()) {
            this.strictFailed = true;
            return;
        }
        try {
            for (StageSource stage : this.strictSources) {
                long function = stage.constant() >= 0
                    ? this.device.compileFunction(stage.msl(), stage.label(), stage.constant(), 1, false)
                    : this.device.compileFunction(stage.msl(), stage.label(), -1, 0, false);
                if (stage.fragment()) {
                    this.fragmentFunctionStrict = function;
                } else {
                    this.vertexFunctionStrict = function;
                }
            }
            // Same depth formats the compile step prebuilds, so the render thread normally only reads them.
            int d32 = MetalConst.format(com.mojang.renderpearl.api.GpuFormat.D32_FLOAT);
            boolean noDepth = this.descriptorHasNoDepthState;
            // D32 first, as in the compile step (a failed no-depth build would poison the library for the D32 one).
            if (!this.buildStrictStateNow(d32) || noDepth && !this.buildStrictStateNow(NO_DEPTH)) {
                throw new IllegalStateException("strict pipeline state could not be built");
            }
            if (io.github.imcinq.puremetal.visual.ShaderPasses.enabled()) {
                // The Shaders HDR world target draws through RGBA16F states: build them before the family switch publishes, or its first
                // HDR draws would be skipped while a worker builds them. Best effort: a pipeline that cannot draw there stays skipped (logged).
                this.buildStrictStateNow(d32 + HDR_KEY);
                if (noDepth) {
                    this.buildStrictStateNow(NO_DEPTH + HDR_KEY);
                }
            }
            this.strictReady = true;
            LOGGER.info("Pure Metal: strict math variant ready for {} (waiting for the family switch)", this.name);
        } catch (RuntimeException e) {
            this.strictFailed = true;
            LOGGER.error("Pure Metal couldn't build the strict fallback for {}; its draws stay skipped so the family never mixes math modes: {}", this.name, Redact.home(e.getMessage()));
        } finally {
            this.endStrictJob();
        }
    }

    /** Render thread: the strict state for this depth format, or 0 while a worker builds it (the draw is skipped, never stalled or drawn relaxed). */
    private long strictState(final int depthFormat) {
        int slot = depthFormat + 1;
        long state = this.strictStates.get(slot);
        if (state == 0L && !this.strictStateQueued[slot]) {
            this.strictStateQueued[slot] = true;
            STRICT_WORKERS.execute(() -> {
                if (this.beginStrictJob()) {
                    try {
                        this.buildStrictStateNow(depthFormat);
                    } finally {
                        this.endStrictJob();
                    }
                }
            });
        }
        return state == STATE_FAILED ? 0L : state;
    }

    /** Worker thread inside a strict job: builds and publishes the strict state for one depth format; false if it failed. */
    private boolean buildStrictStateNow(final int depthFormat) {
        int slot = depthFormat + 1;
        if (this.strictStates.get(slot) != 0L) {
            return this.strictStates.get(slot) != STATE_FAILED;
        }
        long state = this.createState(depthFormat, this.vertexFunctionStrict, this.fragmentFunctionStrict);
        this.strictStates.set(slot, state == 0L ? STATE_FAILED : state);
        return state != 0L;
    }

    /** Joins the device compilations and this pipeline's strict jobs; false if either is closing. */
    private boolean beginStrictJob() {
        if (!this.device.enterCompilation()) {
            return false;
        }
        synchronized (this.strictLock) {
            if (!this.closed) {
                this.strictJobs++;
                return true;
            }
        }
        this.device.exitCompilation();
        return false;
    }

    /** Ends a strict job; the last job of a pipeline closed meanwhile releases its native state (before the device may shut down). */
    private void endStrictJob() {
        boolean release;
        synchronized (this.strictLock) {
            release = --this.strictJobs == 0 && this.closed;
        }
        try {
            if (release) {
                this.releaseNative();
            }
        } finally {
            this.device.exitCompilation();
        }
    }

    private long state(final int depthFormat, final int variant) {
        int slot = depthFormat + 1;
        long state = this.states[variant][slot];
        if (state != 0L || this.failedStates[variant][slot]) {
            return state;
        }
        state = this.createState(depthFormat,
            variant == 2 && this.vertexFunctionFast != 0L ? this.vertexFunctionFast : this.vertexFunction,
            variant == 2 ? this.fragmentFunctionFast : variant == 1 ? this.fragmentFunctionOff : this.fragmentFunction);
        if (state == 0L) {
            this.failedStates[variant][slot] = true;
        }
        this.states[variant][slot] = state;
        return state;
    }

    /** Builds one pipeline state (0 on failure, logged); stores nothing. */
    private long createState(final int stateKey, final long vertex, final long fragment) {
        long state;
        boolean hdrColor = stateKey >= HDR_KEY - 1;
        int depthFormat = hdrColor ? stateKey - HDR_KEY : stateKey;
        try (MemoryStack stack = MemoryStack.stackPush()) {
            IntBuffer desc = stack.mallocInt(this.descriptor.length);
            desc.put(0, this.descriptor);
            desc.put(1, depthFormat);
            if (hdrColor) {
                // The first color attachment: after the five header ints, the vertex buffers (3 ints each) and the attributes (4 each).
                int color0 = 5 + this.descriptor[2] * 3 + this.descriptor[3] * 4;
                int rgba16 = MetalConst.format(com.mojang.renderpearl.api.GpuFormat.RGBA16_FLOAT);
                if (this.descriptor[4] >= 1 && this.descriptor[color0] == rgba16) {
                    // Already an RGBA16F pipeline (for example the OIT targets): the variant is the plain state.
                    hdrColor = false;
                } else if (this.descriptor[4] < 1 || this.descriptor[color0] != MetalConst.format(com.mojang.renderpearl.api.GpuFormat.RGBA8_UNORM)) {
                    LOGGER.error("Pure Metal: pipeline {} cannot draw into the RGBA16F world target (its first color format is not RGBA8); its draws are skipped", this.name);
                    return 0L;
                }
                if (hdrColor) {
                    desc.put(color0, rgba16);
                }
            }
            ByteBuffer label = stack.UTF8(this.name);
            ByteBuffer err = stack.calloc(1024);
            state = MetalNative.pipelineCreate(
                this.device.handle(), vertex, fragment,
                org.lwjgl.system.MemoryUtil.memAddress(desc), org.lwjgl.system.MemoryUtil.memAddress(label),
                org.lwjgl.system.MemoryUtil.memAddress(err), err.capacity()
            );
            if (state == 0L) {
                LOGGER.error("Pure Metal couldn't build pipeline {} (depth format {}): {}", this.name, depthFormat,
                    Redact.home(org.lwjgl.system.MemoryUtil.memUTF8(org.lwjgl.system.MemoryUtil.memAddress(err))));
            }
        }
        return state;
    }

    Bindings bindings() {
        return this.bindings;
    }

    long depthState(final boolean hasDepth) {
        return !hasDepth && this.stencilOnlyDepthState != 0L ? this.stencilOnlyDepthState : this.depthState;
    }

    String name() {
        return this.name;
    }

    List<CreateInfo.Uniform> uniforms() {
        return this.uniforms;
    }

    @Override
    public boolean isClosed() {
        return this.closed;
    }

    @Override
    public void close() {
        if (this.family != null) {
            this.family.removeOnStrict(this.strictListener);
        }
        // Never waits for a strict compile: a running strict job sees the pipeline closed and the last one releases it.
        boolean release;
        synchronized (this.strictLock) {
            if (this.closed) {
                return;
            }
            this.closed = true;
            release = this.strictJobs == 0;
        }
        if (release) {
            this.releaseNative();
        }
    }

    private void releaseNative() {
        for (long[] variantStates : this.states) {
            for (long state : variantStates) {
                MetalNative.release(state);
            }
        }
        for (int i = 0; i < this.strictStates.length(); i++) {
            long state = this.strictStates.get(i);
            if (state != 0L && state != STATE_FAILED) {
                MetalNative.release(state);
            }
        }
        this.device.releaseDepthState(this.depthState);
        if (this.stencilOnlyDepthState != 0L) {
            this.device.releaseDepthState(this.stencilOnlyDepthState);
        }
        this.device.releaseFunction(this.vertexFunction);
        this.device.releaseFunction(this.fragmentFunction);
        this.device.releaseFunction(this.fragmentFunctionOff);
        this.device.releaseFunction(this.fragmentFunctionFast);
        this.device.releaseFunction(this.vertexFunctionFast);
        this.device.releaseFunction(this.vertexFunctionStrict);
        this.device.releaseFunction(this.fragmentFunctionStrict);
        java.util.concurrent.atomic.AtomicLongArray states = this.packStates;
        for (int i = 0; states != null && i < states.length(); i++) {
            long state = states.get(i);
            if (state != 0L && state != STATE_FAILED) {
                MetalNative.release(state);
            }
        }
        synchronized (this.packLock) {
            this.device.releaseFunction(this.vertexFunctionPack);
            this.device.releaseFunction(this.fragmentFunctionPack);
        }
        java.util.concurrent.atomic.AtomicLongArray wave = this.waveStates;
        for (int i = 0; wave != null && i < wave.length(); i++) {
            long state = wave.get(i);
            if (state != 0L && state != STATE_FAILED) {
                MetalNative.release(state);
            }
        }
        synchronized (this.waveLock) {
            this.device.releaseFunction(this.vertexFunctionWave);
            this.device.releaseFunction(this.vertexFunctionWavePack);
        }
        java.util.concurrent.atomic.AtomicLongArray water = this.waterStates;
        for (int i = 0; water != null && i < water.length(); i++) {
            long state = water.get(i);
            if (state != 0L && state != STATE_FAILED) {
                MetalNative.release(state);
            }
        }
        synchronized (this.waterLock) {
            this.device.releaseFunction(this.vertexFunctionWater);
            this.device.releaseFunction(this.fragmentFunctionWater);
        }
        java.util.concurrent.atomic.AtomicLongArray dh = this.dhStates;
        for (int i = 0; dh != null && i < dh.length(); i++) {
            long state = dh.get(i);
            if (state != 0L && state != STATE_FAILED) {
                MetalNative.release(state);
            }
        }
        synchronized (this.dhLock) {
            this.device.releaseFunction(this.fragmentFunctionDh);
            this.device.releaseFunction(this.vertexFunctionDh);
        }
    }
}
