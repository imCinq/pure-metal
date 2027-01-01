package io.github.imcinq.puremetal.backend;

import io.github.imcinq.puremetal.ModPlatform;
import io.github.imcinq.puremetal.Redact;
import java.io.IOException;
import java.io.InputStream;
import java.lang.foreign.Arena;
import java.lang.foreign.FunctionDescriptor;
import java.lang.foreign.Linker;
import java.lang.foreign.MemoryLayout;
import java.lang.foreign.SymbolLookup;
import java.lang.invoke.MethodHandle;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.Arrays;
import java.util.HexFormat;

import static java.lang.foreign.ValueLayout.JAVA_DOUBLE;
import static java.lang.foreign.ValueLayout.JAVA_FLOAT;
import static java.lang.foreign.ValueLayout.JAVA_INT;
import static java.lang.foreign.ValueLayout.JAVA_LONG;

/**
 * Bindings to {@code libpuremetal.dylib}. Every pointer crosses as a {@code long}; Java passes native memory
 * (LWJGL stack/heap allocations) by address, so no Java heap is ever exposed to native code.
 */
public final class MetalNative {
    private static final String LIBRARY = "libpuremetal.dylib";
    private static SymbolLookup lookup;

    // Formats and device.
    private static MethodHandle H_formatCount, H_pixelFormatSupported;
    private static volatile MethodHandle H_powerState, H_perfCoreCount, H_setThreadQos;
    private static volatile int cachedPerfCores = -1;
    private static MethodHandle H_deviceCheck, H_deviceCreate, H_deviceName, H_deviceMaxBufferLength, H_deviceWorkingSet;
    private static MethodHandle H_deviceLastError, H_deviceFailed, H_deviceDestroy, H_release, H_setLabel;
    private static MethodHandle H_traceEnable, H_traceMark, H_traceRead, H_encEnable, H_encTake;
    private static MethodHandle H_takeGpuNs, H_takeGpuFrames, H_takeStat, H_takeUploadGpuNs, H_takeUploadGpuCommands;
    private static MethodHandle H_profileEnable, H_takeProfileStat;
    private static MethodHandle H_shaderBenchCapture, H_takeShaderBench;
    private static MethodHandle H_passTimingEnable, H_passTimingReset, H_takePassTiming, H_takePassTimingDropped;
    private static MethodHandle H_modelsInit, H_modelReset, H_modelReady, H_modelStore, H_modelRender;
    private static MethodHandle H_probeEnable, H_takeProbeStats, H_passProbeQueries, H_takePassTrace, H_setOption, H_metal4Switch, H_metal4Enable, H_metal4Encoding;
    private static MethodHandle H_submit, H_completed, H_waitSubmit, H_waitIdle;
    private static MethodHandle H_sampleGpuTimestampNs, H_queryPoolCreate, H_queryPoolDestroy, H_queryWrite, H_queryRead, H_queryReadRange;
    // Resources.
    private static MethodHandle H_bufferCreate, H_bufferContents, H_deviceAllocatedSize, H_textureCreate, H_textureView, H_bufferTexture, H_samplerCreate;
    private static MethodHandle H_libraryCreate, H_libraryFunction, H_libraryFunctionBool, H_pipelineCreate, H_depthStateCreate, H_depthStencilStateCreate;
    // Copies.
    private static MethodHandle H_copyBuffer, H_copyBufferEarly, H_copyBufferToTexture, H_copyTextureToBuffer, H_copyTextureToTexture, H_clearTexture, H_clearStencil;
    // Render passes.
    private static MethodHandle H_passBegin, H_passEnd, H_pushDebugGroup, H_popDebugGroup, H_passSetPipeline, H_passSetScissor, H_passSetViewport, H_passSetStencilRef;
    private static MethodHandle H_passSetVertexBuffer, H_passSetIndexBuffer, H_passBind, H_passSetBytes;
    private static MethodHandle H_passDraw, H_passDrawIndexed, H_passMultiDrawIndexed, H_passMultiDrawIndexedSeparate;
    private static MethodHandle H_passMultiDraw, H_passMultiDrawSeparate, H_passDrawIndexedIndirect, H_passDrawIndirect;
    // Surface.
    private static MethodHandle H_surfaceCreate, H_surfaceConfigure, H_surfaceBlit, H_surfaceDestroy, H_surfaceTakeStats, H_surfaceShownTotal, H_surfaceTakePresentGpu, H_surfaceTextureBusy, H_surfaceSetPacing, H_surfaceDisplaySync, H_surfaceSetHdr, H_surfaceSetDisplayP3, H_surfaceSetHdrBoost, H_surfaceEdrHeadroom, H_surfaceEdrMax, H_surfaceHdrLinear, H_surfaceHdrState;
    private static MethodHandle H_upscale, H_upscaleReset, H_clearAlpha, H_temporalSupported, H_temporalNativeAaSupported, H_temporalMarkOpaque, H_temporalPrewarm, H_temporalPrepare, H_temporalUpscale, H_temporalInfo, H_shadersLightPass, H_shadersSkyInpass, H_shadersLightRelease, H_shadersSunRelease, H_temporalPrepareSpec, H_shadersResolvePrepare, H_shadersResolve, H_texture3dCreate, H_copy3dBatch, H_shadersVoxelDebug, H_shadersSunPass, H_shadersSkyParams, H_shadersResolveGraded, H_clearAlphaGraded, H_clearAlphaScene, H_shadersPrewarm, H_shadersCloudsReady, H_shadersCloudDh, H_shadersCloudParams, H_shadersCloudShadow, H_shadersClouds, H_shadersCloudsRelease, H_shadersWaterParams, H_shadersWaterFeatures, H_shadersWaterPrep, H_passBindWater, H_passBindWave, H_waveGrid, H_waveParams, H_wavePlayer, H_dhParams, H_passBindDh, H_shadersWaterSky, H_shadersWaterInpass, H_shadersWaterRelease, H_shadersAtmos, H_shadersAtmosRelease, H_shadersReflect, H_shadersReflectRelease, H_shadersUnderwater, H_shadersWaterRipples, H_shadersP1Plan;

    private MetalNative() {
    }

    /** Extracts the bundled library into {@code <gameDir>/.puremetal/} (named by content hash) and binds it. */
    public static synchronized void load() throws IOException {
        if (lookup != null) {
            return;
        }
        byte[] bytes;
        try (InputStream in = MetalNative.class.getResourceAsStream("/natives/" + LIBRARY)) {
            if (in == null) {
                throw new IOException("Pure Metal's native library is missing from the jar");
            }
            bytes = in.readAllBytes();
        }
        String hash;
        try {
            hash = HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(bytes)).substring(0, 16);
        } catch (NoSuchAlgorithmException e) {
            throw new IOException(Redact.error(e), e);
        }
        Path dir = ModPlatform.get().gameDir().resolve(".puremetal");
        Files.createDirectories(dir);
        Path target = dir.resolve("libpuremetal-" + hash + ".dylib");
        // Rewritten unless it is byte-for-byte this jar's library, so a changed file in the game folder is never loaded.
        if (!Files.exists(target) || !Arrays.equals(Files.readAllBytes(target), bytes)) {
            Path tmp = Files.createTempFile(dir, "libpuremetal", ".tmp");
            Files.write(tmp, bytes);
            Files.move(tmp, target, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE);
        }
        lookup = SymbolLookup.libraryLookup(target, Arena.global());
        bind();
    }

    private static MethodHandle fn(final String name, final boolean critical, final MemoryLayout ret, final MemoryLayout... args) {
        FunctionDescriptor descriptor = ret == null ? FunctionDescriptor.ofVoid(args) : FunctionDescriptor.of(ret, args);
        Linker.Option[] options = critical ? new Linker.Option[]{Linker.Option.critical(false)} : new Linker.Option[0];
        return Linker.nativeLinker().downcallHandle(
            lookup.find(name).orElseThrow(() -> new IllegalStateException("Missing native symbol " + name)), descriptor, options
        );
    }

    private static void bind() {
        final MemoryLayout I = JAVA_INT, L = JAVA_LONG, F = JAVA_FLOAT, D = JAVA_DOUBLE;
        H_formatCount = fn("pm_format_count", true, I);
        H_powerState = fn("pm_power_state", false, I);
        H_perfCoreCount = fn("pm_perf_core_count", false, I);
        H_setThreadQos = fn("pm_set_thread_qos", false, I, I);
        H_pixelFormatSupported = fn("pm_pixel_format_supported", true, I, I);
        H_deviceCheck = fn("pm_device_check", false, I, L, I);
        H_deviceCreate = fn("pm_device_create", false, L, I, I);
        H_deviceName = fn("pm_device_name", false, null, L, L, I);
        H_deviceMaxBufferLength = fn("pm_device_max_buffer_length", true, L, L);
        H_deviceWorkingSet = fn("pm_device_working_set", true, L, L);
        H_deviceLastError = fn("pm_device_last_error", false, null, L, L, I);
        H_deviceFailed = fn("pm_device_failed", true, I, L);
        H_deviceDestroy = fn("pm_device_destroy", false, null, L);
        H_release = fn("pm_release", false, null, L);
        H_setLabel = fn("pm_set_label", false, null, L, L);
        H_submit = fn("pm_submit", false, null, L, L);
        H_completed = fn("pm_completed", true, L, L);
        H_waitSubmit = fn("pm_wait", false, I, L, L, L);
        H_waitIdle = fn("pm_wait_idle", false, I, L);
        H_sampleGpuTimestampNs = fn("pm_sample_gpu_timestamp_ns", false, L, L);
        H_queryPoolCreate = fn("pm_query_pool_create", false, L, I);
        H_queryPoolDestroy = fn("pm_query_pool_destroy", false, null, L);
        H_queryWrite = fn("pm_query_write", false, I, L, L, I, I);
        H_queryRead = fn("pm_query_read", false, L, L, I);
        H_queryReadRange = fn("pm_query_read_range", false, null, L, I, I, L);
        H_traceEnable = fn("pm_trace_enable", false, null);
        H_traceMark = fn("pm_trace_mark", false, null, I, L, L, L);
        H_traceRead = fn("pm_trace_read", false, I, L, I);
        H_encEnable = fn("pm_enc_enable", false, null);
        H_encTake = fn("pm_enc_take", false, null, L);
        H_takeGpuNs = fn("pm_take_gpu_ns", true, L, L);
        H_takeGpuFrames = fn("pm_take_gpu_frames", true, L, L);
        H_takeUploadGpuNs = fn("pm_take_upload_gpu_ns", true, L, L);
        H_takeUploadGpuCommands = fn("pm_take_upload_gpu_commands", true, L, L);
        H_profileEnable = fn("pm_profile_enable", false, I, L);
        H_takeProfileStat = fn("pm_take_profile_stat", true, L, L, I);
        H_shaderBenchCapture = fn("pm_shader_bench_capture", false, I, L, I);
        H_takeShaderBench = fn("pm_take_shader_bench", false, I, L, L, I);
        H_passTimingEnable = fn("pm_pass_timing_enable", false, I, L);
        H_takePassTiming = fn("pm_take_pass_timing", false, I, L, L, I);
        H_passTimingReset = fn("pm_pass_timing_reset", false, null, L);
        H_takePassTimingDropped = fn("pm_take_pass_timing_dropped", true, L, L, I);
        H_modelsInit = fn("pm_models_init", false, I, L, L, I);
        H_modelReset = fn("pm_model_reset", false, I, L);
        H_modelReady = fn("pm_model_ready", false, I, L);
        H_modelStore = fn("pm_model_store", false, I, L, L, I);
        H_modelRender = fn("pm_model_render", false, L, L, L, I, I, I);
        H_probeEnable = fn("pm_probe_enable", false, I, L, L);
        H_takeProbeStats = fn("pm_take_probe_stats", false, null, L, L);
        H_takePassTrace = fn("pm_take_pass_trace", false, I, L, L, I);
        H_passProbeQueries = fn("pm_pass_probe_queries", false, I, L, L, I, I);
        H_takeStat = fn("pm_take_stat", true, L, L, I);
        H_setOption = fn("pm_set_option", false, null, L, I, I);
        H_metal4Enable = fn("pm_metal4_enable", false, I, L, I, L, I);
        H_metal4Switch = fn("pm_metal4_switch", false, I, L, L, I, L, I);
        H_metal4Encoding = fn("pm_metal4_encoding", false, I, L, L, I);

        H_bufferCreate = fn("pm_buffer_create", false, L, L, L);
        H_bufferContents = fn("pm_buffer_contents", false, L, L);
        H_deviceAllocatedSize = fn("pm_device_allocated_size", true, L, L);
        H_textureCreate = fn("pm_texture_create", false, L, L, I, I, I, I, I, I);
        H_textureView = fn("pm_texture_view", false, L, L, I, I, I);
        H_bufferTexture = fn("pm_buffer_texture", false, L, L, L, L, I, I);
        H_samplerCreate = fn("pm_sampler_create", false, L, L, I, I, I, I, I, I, F, F);
        H_libraryCreate = fn("pm_library_create", false, L, L, L, L, I, I);
        H_libraryFunction = fn("pm_library_function", false, L, L, L);
        H_libraryFunctionBool = fn("pm_library_function_bool", false, L, L, L, I, I);
        H_pipelineCreate = fn("pm_pipeline_create", false, L, L, L, L, L, L, L, I);
        H_depthStateCreate = fn("pm_depth_state_create", false, L, L, I, I, I);
        H_depthStencilStateCreate = fn("pm_depth_stencil_state_create", false, L, L, I, I, I, I, I, I, I, I, I, I, I, I, I);

        H_copyBuffer = fn("pm_copy_buffer", false, null, L, L, L, L, L, L);
        H_copyBufferEarly = fn("pm_copy_buffer_early", false, null, L, L, L, L, L, L);
        H_copyBufferToTexture = fn("pm_copy_buffer_to_texture", false, null, L, L, L, I, I, L, I, I, I, I, I, I);
        H_copyTextureToBuffer = fn("pm_copy_texture_to_buffer", false, null, L, L, I, I, I, I, I, I, L, L, I);
        H_copyTextureToTexture = fn("pm_copy_texture_to_texture", false, null, L, L, L, I, I, I, I, I, I, I);
        H_clearTexture = fn("pm_clear_texture", false, null, L, L, F, F, F, F, D);
        H_clearStencil = fn("pm_clear_stencil", false, null, L, L, I);

        H_passBegin = fn("pm_pass_begin", false, I, L, I, L, L, L, L, I, D, I, I, I, I, I, I, L);
        H_passEnd = fn("pm_pass_end", false, null, L);
        H_pushDebugGroup = fn("pm_push_debug_group", false, null, L, L);
        H_popDebugGroup = fn("pm_pop_debug_group", false, null, L);
        H_passSetPipeline = fn("pm_pass_set_pipeline", false, null, L, L, L, I, I, F, F);
        H_passSetScissor = fn("pm_pass_set_scissor", false, null, L, I, I, I, I);
        H_passSetViewport = fn("pm_pass_set_viewport", false, null, L, I, I, I, I);
        H_passSetStencilRef = fn("pm_pass_set_stencil_ref", false, null, L, I);
        H_passSetVertexBuffer = fn("pm_pass_set_vertex_buffer", false, null, L, I, L, L);
        H_passSetIndexBuffer = fn("pm_pass_set_index_buffer", false, null, L, L, I);
        H_passBind = fn("pm_pass_bind", false, null, L, I, L, L, L, L);
        H_passSetBytes = fn("pm_pass_set_bytes", false, null, L, L, I, I);
        H_passDraw = fn("pm_pass_draw", false, null, L, I, I, I, I, I);
        H_passDrawIndexed = fn("pm_pass_draw_indexed", false, null, L, I, I, I, I, I, I);
        H_passMultiDrawIndexed = fn("pm_pass_multi_draw_indexed", false, I, L, I, L, I, I, I);
        H_passMultiDrawIndexedSeparate = fn("pm_pass_multi_draw_indexed_separate", false, I, L, I, L, L, L, I);
        H_passMultiDraw = fn("pm_pass_multi_draw", false, I, L, I, L, I, I, I);
        H_passMultiDrawSeparate = fn("pm_pass_multi_draw_separate", false, I, L, I, L, L, I);
        H_passDrawIndexedIndirect = fn("pm_pass_draw_indexed_indirect", false, null, L, I, L, L, I);
        H_passDrawIndirect = fn("pm_pass_draw_indirect", false, null, L, I, L, L, I);

        H_surfaceCreate = fn("pm_surface_create", false, L, L, L, I);
        H_surfaceConfigure = fn("pm_surface_configure", false, null, L, I, I, I, I);
        H_surfaceSetPacing = fn("pm_surface_set_pacing", false, null, L, L, L, L, I, I);
        H_surfaceDisplaySync = fn("pm_surface_display_sync", false, I, L);
        H_surfaceSetDisplayP3 = fn("pm_surface_set_display_p3", false, null, L, I);
        H_surfaceSetHdr = fn("pm_surface_set_hdr", false, null, L, I);
        H_surfaceSetHdrBoost = fn("pm_surface_set_hdr_boost", false, null, L, F);
        H_surfaceEdrHeadroom = fn("pm_surface_edr_headroom", false, F, L);
        H_surfaceEdrMax = fn("pm_surface_edr_max", false, F, L);
        H_surfaceHdrLinear = fn("pm_surface_hdr_linear", false, I, L);
        H_surfaceHdrState = fn("pm_surface_hdr_state", false, I, L);
        H_surfaceBlit = fn("pm_surface_blit", false, I, L, L, L, L, I, I);
        H_surfaceTextureBusy = fn("pm_surface_texture_busy", false, I, L, L);
        H_surfaceDestroy = fn("pm_surface_destroy", false, I, L);
        H_surfaceShownTotal = fn("pm_surface_shown_total", true, L, L);
        H_surfaceTakeStats = fn("pm_surface_take_stats", true, null, L, L);
        H_surfaceTakePresentGpu = fn("pm_surface_take_present_gpu", true, null, L, L);
        H_upscale = fn("pm_upscale", false, I, L, L, L, I, F, I);
        H_upscaleReset = fn("pm_upscale_reset", false, null, L);
        H_clearAlpha = fn("pm_clear_alpha", false, null, L, L);
        H_temporalSupported = fn("pm_temporal_supported", false, I, L);
        H_temporalNativeAaSupported = fn("pm_temporal_native_aa_supported", false, I, L);
        H_temporalMarkOpaque = fn("pm_temporal_mark_opaque", false, I, L, L);
        H_temporalPrewarm = fn("pm_temporal_prewarm", false, I, L, L, L, F, I);
        H_temporalPrepare = fn("pm_temporal_prepare", false, I, L, L, L, L, L, I);
        H_temporalUpscale = fn("pm_temporal_upscale", false, I, L, L, L, L, F, F, I);
        H_temporalInfo = fn("pm_temporal_info", false, I, L, L, I);
        H_shadersLightPass = fn("pm_shaders_light_pass", false, I, L, L, L, I);
        H_shadersSkyInpass = fn("pm_shaders_sky_inpass", false, I, L, I);
        H_shadersLightRelease = fn("pm_shaders_light_release", false, null, L);
        H_shadersSunRelease = fn("pm_shaders_sun_release", false, null, L);
        H_temporalPrepareSpec = fn("pm_temporal_prepare_spec", false, I, L, L, L, L, L, L, I);
        H_shadersResolvePrepare = fn("pm_shaders_resolve_prepare", false, I, L);
        H_shadersResolve = fn("pm_shaders_resolve", false, I, L, L, L, L, I, F, I);
        H_texture3dCreate = fn("pm_texture3d_create", false, L, L, I, I, I, I);
        H_copy3dBatch = fn("pm_copy_buffer_to_texture3d_batch", false, I, L, L, L, I, L);
        H_shadersVoxelDebug = fn("pm_shaders_voxel_debug", false, I, L, L, L, L, L, L, I);
        H_shadersSunPass = fn("pm_shaders_sun_pass_lit", false, I, L, L, L, L, L, L, L, I, L, I, L, I, I, I, I);
        H_shadersSkyParams = fn("pm_shaders_sky_params", false, I, L, L, I);
        H_shadersResolveGraded = fn("pm_shaders_resolve_graded", false, I, L, L, L, L, I, F, I, L);
        H_clearAlphaScene = fn("pm_clear_alpha_scene", false, null, L, L, L);
        H_clearAlphaGraded = fn("pm_clear_alpha_graded", false, null, L, L, I);
        H_shadersPrewarm = fn("pm_shaders_prewarm", false, I, L, I, I);
        H_shadersCloudsReady = fn("pm_shaders_clouds_ready", false, I, L);
        H_shadersCloudDh = fn("pm_shaders_cloud_dh", false, null, L, L, L);
        H_shadersCloudParams = fn("pm_shaders_cloud_params", false, I, L, L, I, L, I);
        H_shadersCloudShadow = fn("pm_shaders_cloud_shadow", false, I, L);
        H_shadersP1Plan = fn("pm_shaders_p1_plan", false, null, L, I);
        H_shadersClouds = fn("pm_shaders_clouds", false, I, L, L, L);
        H_shadersCloudsRelease = fn("pm_shaders_clouds_release", false, null, L);
        H_shadersWaterParams = fn("pm_shaders_water_params", false, I, L, L, I, L, I);
        H_shadersWaterPrep = fn("pm_shaders_water_prep", false, I, L, L, L);
        H_shadersWaterFeatures = fn("pm_shaders_water_features", false, I, L, L, L);
        H_passBindWater = fn("pm_pass_bind_water", false, I, L);
        H_passBindWave = fn("pm_pass_bind_wave", false, I, L);
        H_waveGrid = fn("pm_wave_grid", false, I, L, L, I, I);
        H_waveParams = fn("pm_wave_params", false, I, L, L);
        H_wavePlayer = fn("pm_wave_player", false, null, L, F, F);
        H_dhParams = fn("pm_dh_params", false, I, L, L);
        H_passBindDh = fn("pm_pass_bind_dh", false, I, L);
        H_shadersWaterSky = fn("pm_shaders_water_sky", false, I, L);
        H_shadersWaterInpass = fn("pm_shaders_water_inpass", false, I, L, I);
        H_shadersWaterRelease = fn("pm_shaders_water_release", false, null, L);
        H_shadersAtmos = fn("pm_shaders_atmos", false, I, L, L, L, L, I);
        H_shadersReflect = fn("pm_shaders_reflect", false, I, L, L, L, L, L, L, L, I, L, I, L, I);
        H_shadersReflectRelease = fn("pm_shaders_reflect_release", false, null, L);
        H_shadersAtmosRelease = fn("pm_shaders_atmos_release", false, null, L);
        H_shadersWaterRipples = fn("pm_shaders_water_ripples", false, I, L, L, I, F, F, F, I);
        H_shadersUnderwater = fn("pm_shaders_underwater", false, I, L, L, I, I, I, F, F, F);
    }

    /**
     * Battery Saver and thread QoS: the thermal state (0 nominal, 1 fair, 2 serious, 3 critical). 0 when the library is not loaded.
     * Callers poll this about once a second.
     */
    public static int powerState() {
        MethodHandle handle = H_powerState;
        if (handle == null) {
            return 0;
        }
        try {
            return (int) handle.invokeExact();
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Number of macOS non-efficiency cores (Super + Performance via {@code hw.perflevelN}), or 0 if unavailable. */
    public static int perfCoreCount() {
        int cached = cachedPerfCores;
        if (cached >= 0) {
            return cached;
        }
        MethodHandle handle = H_perfCoreCount;
        if (handle == null) {
            return 0;
        }
        try {
            int count = (int) handle.invokeExact();
            cachedPerfCores = Math.max(0, count);
            return cachedPerfCores;
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /**
     * Sets the calling thread's macOS QoS class (0=default, 1=utility, 2=user-initiated, 3=user-interactive).
     * Returns 0 on success, or -1 when the native library is not loaded.
     */
    public static int setThreadQos(final int level) {
        MethodHandle handle = H_setThreadQos;
        if (handle == null) {
            return -1;
        }
        try {
            return (int) handle.invokeExact(level);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int formatCount() {
        try {
            return (int) H_formatCount.invokeExact();
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int pixelFormatSupported(final int a0) {
        try {
            return (int) H_pixelFormatSupported.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int deviceCheck(final long a0, final int a1) {
        try {
            return (int) H_deviceCheck.invokeExact(a0, a1);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Creates the device; {@code metal4} asks for the Metal 4 command model ({@link #metal4Switch} changes it later). */
    static long deviceCreate(final int a0, final int metal4) {
        try {
            return (long) H_deviceCreate.invokeExact(a0, metal4);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void deviceName(final long a0, final long a1, final int a2) {
        try {
            H_deviceName.invokeExact(a0, a1, a2);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long deviceMaxBufferLength(final long a0) {
        try {
            return (long) H_deviceMaxBufferLength.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long deviceWorkingSet(final long a0) {
        try {
            return (long) H_deviceWorkingSet.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void deviceLastError(final long a0, final long a1, final int a2) {
        try {
            H_deviceLastError.invokeExact(a0, a1, a2);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int deviceFailed(final long a0) {
        try {
            return (int) H_deviceFailed.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void deviceDestroy(final long a0) {
        try {
            H_deviceDestroy.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void release(final long a0) {
        try {
            H_release.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void setLabel(final long a0, final long a1) {
        try {
            H_setLabel.invokeExact(a0, a1);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void submit(final long a0, final long a1) {
        try {
            H_submit.invokeExact(a0, a1);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long completed(final long a0) {
        try {
            return (long) H_completed.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int waitSubmit(final long a0, final long a1, final long a2) {
        try {
            return (int) H_waitSubmit.invokeExact(a0, a1, a2);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int waitIdle(final long device) {
        try {
            return (int) H_waitIdle.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long bufferCreate(final long a0, final long a1) {
        try {
            return (long) H_bufferCreate.invokeExact(a0, a1);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long deviceAllocatedSize(final long a0) {
        try {
            return (long) H_deviceAllocatedSize.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long bufferContents(final long a0) {
        try {
            return (long) H_bufferContents.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long textureCreate(final long a0, final int a1, final int a2, final int a3, final int a4, final int a5, final int a6) {
        try {
            return (long) H_textureCreate.invokeExact(a0, a1, a2, a3, a4, a5, a6);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long textureView(final long a0, final int a1, final int a2, final int a3) {
        try {
            return (long) H_textureView.invokeExact(a0, a1, a2, a3);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long bufferTexture(final long a0, final long a1, final long a2, final int a3, final int a4) {
        try {
            return (long) H_bufferTexture.invokeExact(a0, a1, a2, a3, a4);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long samplerCreate(final long a0, final int a1, final int a2, final int a3, final int a4, final int a5, final int a6, final float a7, final float a8) {
        try {
            return (long) H_samplerCreate.invokeExact(a0, a1, a2, a3, a4, a5, a6, a7, a8);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long libraryCreate(final long a0, final long a1, final long a2, final int a3, final int a4) {
        try {
            return (long) H_libraryCreate.invokeExact(a0, a1, a2, a3, a4);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long libraryFunction(final long a0, final long a1) {
        try {
            return (long) H_libraryFunction.invokeExact(a0, a1);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long libraryFunctionBool(final long a0, final long a1, final int a2, final int a3) {
        try {
            return (long) H_libraryFunctionBool.invokeExact(a0, a1, a2, a3);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long pipelineCreate(final long a0, final long a1, final long a2, final long a3, final long a4, final long a5, final int a6) {
        try {
            return (long) H_pipelineCreate.invokeExact(a0, a1, a2, a3, a4, a5, a6);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long depthStateCreate(final long a0, final int a1, final int a2, final int a3) {
        try {
            return (long) H_depthStateCreate.invokeExact(a0, a1, a2, a3);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void copyBufferEarly(final long a0, final long a1, final long a2, final long a3, final long a4, final long a5) {
        try {
            H_copyBufferEarly.invokeExact(a0, a1, a2, a3, a4, a5);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void copyBuffer(final long a0, final long a1, final long a2, final long a3, final long a4, final long a5) {
        try {
            H_copyBuffer.invokeExact(a0, a1, a2, a3, a4, a5);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void copyBufferToTexture(final long a0, final long a1, final long a2, final int a3, final int a4, final long a5, final int a6, final int a7, final int a8, final int a9, final int a10, final int a11) {
        try {
            H_copyBufferToTexture.invokeExact(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void copyTextureToBuffer(final long a0, final long a1, final int a2, final int a3, final int a4, final int a5, final int a6, final int a7, final long a8, final long a9, final int a10) {
        try {
            H_copyTextureToBuffer.invokeExact(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void copyTextureToTexture(final long a0, final long a1, final long a2, final int a3, final int a4, final int a5, final int a6, final int a7, final int a8, final int a9) {
        try {
            H_copyTextureToTexture.invokeExact(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void clearTexture(final long a0, final long a1, final float a2, final float a3, final float a4, final float a5, final double a6) {
        try {
            H_clearTexture.invokeExact(a0, a1, a2, a3, a4, a5, a6);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int passBegin(final long a0, final int a1, final long a2, final long a3, final long a4, final long a5, final int a6, final double a7, final int a8, final int a9, final int a10, final int a11, final int a12, final int a13, final long a14) {
        try {
            return (int) H_passBegin.invokeExact(a0, a1, a2, a3, a4, a5, a6, a7, a8, a9, a10, a11, a12, a13, a14);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void passEnd(final long a0) {
        try {
            H_passEnd.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void pushDebugGroup(final long a0, final long a1) {
        try {
            H_pushDebugGroup.invokeExact(a0, a1);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void popDebugGroup(final long a0) {
        try {
            H_popDebugGroup.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void passSetPipeline(final long a0, final long a1, final long a2, final int a3, final int a4, final float a5, final float a6) {
        try {
            H_passSetPipeline.invokeExact(a0, a1, a2, a3, a4, a5, a6);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void passSetScissor(final long a0, final int a1, final int a2, final int a3, final int a4) {
        try {
            H_passSetScissor.invokeExact(a0, a1, a2, a3, a4);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void passSetVertexBuffer(final long a0, final int a1, final long a2, final long a3) {
        try {
            H_passSetVertexBuffer.invokeExact(a0, a1, a2, a3);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void passSetIndexBuffer(final long a0, final long a1, final int a2) {
        try {
            H_passSetIndexBuffer.invokeExact(a0, a1, a2);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void passBind(final long a0, final int a1, final long a2, final long a3, final long a4, final long a5) {
        try {
            H_passBind.invokeExact(a0, a1, a2, a3, a4, a5);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void passSetBytes(final long a0, final long a1, final int a2, final int a3) {
        try {
            H_passSetBytes.invokeExact(a0, a1, a2, a3);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void passDraw(final long a0, final int a1, final int a2, final int a3, final int a4, final int a5) {
        try {
            H_passDraw.invokeExact(a0, a1, a2, a3, a4, a5);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void passDrawIndexed(final long a0, final int a1, final int a2, final int a3, final int a4, final int a5, final int a6) {
        try {
            H_passDrawIndexed.invokeExact(a0, a1, a2, a3, a4, a5, a6);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int passMultiDrawIndexed(final long a0, final int a1, final long a2, final int a3, final int a4, final int a5) {
        try {
            return (int)H_passMultiDrawIndexed.invokeExact(a0, a1, a2, a3, a4, a5);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int passMultiDrawIndexedSeparate(final long a0, final int a1, final long a2, final long a3, final long a4, final int a5) {
        try {
            return (int)H_passMultiDrawIndexedSeparate.invokeExact(a0, a1, a2, a3, a4, a5);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int passMultiDraw(final long a0, final int a1, final long a2, final int a3, final int a4, final int a5) {
        try {
            return (int)H_passMultiDraw.invokeExact(a0, a1, a2, a3, a4, a5);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int passMultiDrawSeparate(final long a0, final int a1, final long a2, final long a3, final int a4) {
        try {
            return (int)H_passMultiDrawSeparate.invokeExact(a0, a1, a2, a3, a4);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void passDrawIndexedIndirect(final long a0, final int a1, final long a2, final long a3, final int a4) {
        try {
            H_passDrawIndexedIndirect.invokeExact(a0, a1, a2, a3, a4);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void passDrawIndirect(final long a0, final int a1, final long a2, final long a3, final int a4) {
        try {
            H_passDrawIndirect.invokeExact(a0, a1, a2, a3, a4);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long surfaceCreate(final long a0, final long a1, final int a2) {
        try {
            return (long) H_surfaceCreate.invokeExact(a0, a1, a2);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void surfaceConfigure(final long a0, final int a1, final int a2, final int a3, final int a4) {
        try {
            H_surfaceConfigure.invokeExact(a0, a1, a2, a3, a4);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void surfaceSetPacing(final long surface, final long refreshNs, final long pacingIntervalNs,
                                 final long expectedIntervalNs, final int pacing, final int allowTearing) {
        try {
            H_surfaceSetPacing.invokeExact(surface, refreshNs, pacingIntervalNs, expectedIntervalNs, pacing, allowTearing);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int surfaceDisplaySync(final long a0) {
        try {
            return (int) H_surfaceDisplaySync.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void surfaceSetHdrBoost(final long a0, final float a1) {
        try {
            H_surfaceSetHdrBoost.invokeExact(a0, a1);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void surfaceSetDisplayP3(final long surface, final int enable) {
        try {
            H_surfaceSetDisplayP3.invokeExact(surface, enable);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void surfaceSetHdr(final long surface, final int enable) {
        try {
            H_surfaceSetHdr.invokeExact(surface, enable);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** HDR Highlights weight into alpha; {@code graded} 1: the world was graded by the Shaders P2b resolve this frame (the pre-tonemap weight is used). */
    static void clearAlphaGraded(final long device, final long colorView, final int graded) {
        try {
            H_clearAlphaGraded.invokeExact(device, colorView, graded);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void clearAlphaScene(final long device, final long colorView, final long sceneView) {
        try {
            H_clearAlphaScene.invokeExact(device, colorView, sceneView);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void clearAlpha(final long device, final long colorView) {
        try {
            H_clearAlpha.invokeExact(device, colorView);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static float surfaceEdrMax(final long a0) {
        try {
            return (float) H_surfaceEdrMax.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** 0 = not applied yet, 1 = HDR active, 2 = this screen has no HDR. */
    static int surfaceHdrState(final long a0) {
        try {
            return (int) H_surfaceHdrState.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static boolean surfaceHdrLinear(final long a0) {
        try {
            return (int) H_surfaceHdrLinear.invokeExact(a0) != 0;
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static float surfaceEdrHeadroom(final long a0) {
        try {
            return (float) H_surfaceEdrHeadroom.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void traceEnable() {
        try {
            H_traceEnable.invokeExact();
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static boolean loaded() {
        return lookup != null;
    }

    static void encEnable() {
        try {
            H_encEnable.invokeExact();
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void encTake(final long out) {
        try {
            H_encTake.invokeExact(out);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void traceMark(final int type, final long a, final long b, final long c) {
        try {
            H_traceMark.invokeExact(type, a, b, c);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int traceRead(final long out, final int cap) {
        try {
            return (int) H_traceRead.invokeExact(out, cap);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static boolean surfaceTextureBusy(final long surface, final long texture) {
        try {
            return (int) H_surfaceTextureBusy.invokeExact(surface, texture) != 0;
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Returns 0 not presented, 1 presented through a staging copy, 2 presented straight from the texture (see pm_surface_blit). */
    static int surfaceBlit(final long a0, final long a1, final long a2, final long a3, final int a4, final int a5) {
        try {
            return (int) H_surfaceBlit.invokeExact(a0, a1, a2, a3, a4, a5);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void upscaleReset(final long device) {
        try {
            H_upscaleReset.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static boolean temporalSupported(final long device) {
        try {
            return (int) H_temporalSupported.invokeExact(device) != 0;
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static boolean temporalNativeAaSupported(final long device) {
        try {
            return (int) H_temporalNativeAaSupported.invokeExact(device) != 0;
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int temporalMarkOpaque(final long device, final long colorView) {
        try {
            return (int) H_temporalMarkOpaque.invokeExact(device, colorView);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int temporalPrewarm(final long a0, final long a1, final long a2, final float a3, final int reactive) {
        try {
            return (int) H_temporalPrewarm.invokeExact(a0, a1, a2, a3, reactive);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int temporalPrepare(final long a0, final long a1, final long a2, final long a3, final long a4, final int flags) {
        try {
            return (int) H_temporalPrepare.invokeExact(a0, a1, a2, a3, a4, flags);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Like {@link #temporalPrepare} with the texture the scaler is built against given separately (the HDR world target case). */
    static int temporalPrepareSpec(final long device, final long depth, final long source, final long spec, final long destination, final long params, final int flags) {
        try {
            return (int) H_temporalPrepareSpec.invokeExact(device, depth, source, spec, destination, params, flags);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Builds the Shaders P2b resolve pipeline for the 8-bit main target format. 1 = ready. */
    static int shadersResolvePrepare(final long device) {
        try {
            return (int) H_shadersResolvePrepare.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /**
     * The Shaders P2b resolve: the RGBA16F {@code source} into the 8-bit {@code destination} as one render pass. {@code frame} is the
     * address of 40 floats of frame data (or 0), {@code frameIndex} seeds the dither, {@code dither} is its amplitude,
     * {@code keepDepth} 0 lets the ended world pass drop its depth. 1 = encoded or pending.
     */
    static int shadersResolve(final long device, final long source, final long destination, final long frame, final int frameIndex, final float dither, final int keepDepth) {
        try {
            return (int) H_shadersResolve.invokeExact(device, source, destination, frame, frameIndex, dither, keepDepth);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** As {@link #shadersResolve} with the phase 6 grading block ({@code grade}: address of 8 floats, or 0 for no grading). */
    static int shadersResolveGraded(final long device, final long source, final long destination, final long frame, final int frameIndex, final float dither, final int keepDepth,
        final long grade) {
        try {
            return (int) H_shadersResolveGraded.invokeExact(device, source, destination, frame, frameIndex, dither, keepDepth, grade);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Stages the phase 6 sky parameter block ({@code bytes} at {@code params}) for the next light pass with flags bit 1. 1 = staged. */
    static int shadersSkyParams(final long device, final long params, final int bytes) {
        try {
            return (int) H_shadersSkyParams.invokeExact(device, params, bytes);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /**
     * The Shaders P1 light pass (a render pass of its own, between the halves of a split world pass or standalone): decodes the packed alpha of the
     * color view into the private light texture and restores the alpha. {@code flags} bit 0: debug view; bit 1: the phase 6 sky (staged block); bit 2: the sky view.
     * 1 = encoded, 0 = skipped.
     */
    static int shadersLightPass(final long device, final long colorView, final long depthView, final int flags) {
        try {
            return (int) H_shadersLightPass.invokeExact(device, colorView, depthView, flags);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Low / light-free classic path: draws the analytic sky directly inside the open world pass with hardware Early-Z; 1 = encoded, 0 = fallback. */
    static int shadersSkyInpass(final long device, final int flags) {
        try {
            return (int) H_shadersSkyInpass.invokeExact(device, flags);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Shaders phase 3: a private 3D texture ({@code kind} 0 = R8Uint, 1 = R16Uint) of the given size; 0 when it could not be created. */
    static long texture3dCreate(final long device, final int kind, final int width, final int height, final int depth) {
        try {
            return (long) H_texture3dCreate.invokeExact(device, kind, width, height, depth);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Copies {@code count} 48 byte PMCopy3D records (see puremetal.m) from the shared buffer {@code src} into the 3D texture {@code dst}; returns the number encoded (0 = refused, nothing encoded). */
    static int copyBufferToTexture3dBatch(final long device, final long src, final long copies, final int count, final long dst) {
        try {
            return (int) H_copy3dBatch.invokeExact(device, src, copies, count, dst);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** The Shaders phase 3 voxel debug view over the world color (a PMVoxDebugParams of {@code paramBytes} bytes at {@code params}); 1 = encoded, 0 = skipped. */
    static int shadersVoxelDebug(final long device, final long colorView, final long depthView, final long volume, final long coarse, final long params, final int paramBytes) {
        try {
            return (int) H_shadersVoxelDebug.invokeExact(device, colorView, depthView, volume, coarse, params, paramBytes);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** The Shaders phase 4 sun pass (trace, filter, relight) over the world color; 1 = encoded, 0 = skipped. Block sizes are checked against the native structs. */
    static int shadersSunPass(
        final long device, final long colorView, final long depthView, final long volume, final long coarse, final long height, final long voxParams, final int voxBytes,
        final long sunParams, final int sunBytes, final long colored, final int x, final int y, final int z, final int strength
    ) {
        try {
            return (int) H_shadersSunPass.invokeExact(device, colorView, depthView, volume, coarse, height, voxParams, voxBytes, sunParams, sunBytes, colored, x, y, z, strength);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Builds the shader pipelines of a preset on background threads (1: started, 0: one is still running). */
    static int shadersPrewarm(final long device, final int quality, final int flags) {
        try {
            return (int) H_shadersPrewarm.invokeExact(device, quality, flags);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Phase 7: 1 when the cloud noise is built (the first call starts the build on a worker; never encodes). */
    static int shadersCloudsReady(final long device) {
        try {
            return (int) H_shadersCloudsReady.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void shadersCloudDh(final long device, final long depth, final long inverse) {
        try {
            H_shadersCloudDh.invokeExact(device, depth, inverse);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Phase 7: stages the cloud block and a copy of the sky block for this frame's cloud passes. 1 = staged. */
    static int shadersCloudParams(final long device, final long params, final int bytes, final long sky, final int skyBytes) {
        try {
            return (int) H_shadersCloudParams.invokeExact(device, params, bytes, sky, skyBytes);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Phase 7: the cloud shadow map of the staged block (before the sun pass). 1 = encoded. */
    static int shadersCloudShadow(final long device) {
        try {
            return (int) H_shadersCloudShadow.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** What follows the next sun pass in the same gap (1: water prep, 2: clouds), so its relight pass can take their final draws. */
    static void shadersP1Plan(final long device, final int flags) {
        try {
            H_shadersP1Plan.invokeExact(device, flags);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Phase 7: trace, temporal and composite of the staged clouds into {@code color}. 1 = composited. Consumes the staged block. */
    static int shadersClouds(final long device, final long color, final long depth) {
        try {
            return (int) H_shadersClouds.invokeExact(device, color, depth);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Phase 8: stages the water block and a copy of the sky block for this frame's water. 1 = staged. */
    static int shadersWaterParams(final long device, final long params, final int bytes, final long sky, final int skyBytes) {
        try {
            return (int) H_shadersWaterParams.invokeExact(device, params, bytes, sky, skyBytes);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Phase 8, P1 after the sun pass: the color and depth snapshot and the mark clear; opens the mark binding. 1 = prepared. */
    static int shadersWaterPrep(final long device, final long color, final long depth) {
        try {
            return (int) H_shadersWaterPrep.invokeExact(device, color, depth);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Classic path: adds the translucent features (players) to the water's snapshot. 1 = done. */
    static int shadersWaterFeatures(final long device, final long color, final long depth) {
        try {
            return (int) H_shadersWaterFeatures.invokeExact(device, color, depth);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Phase 8: binds the water mark buffer and info block in the open pass for a water variant draw. 1 = bound. */
    static int passBindWater(final long device) {
        try {
            return (int) H_passBindWater.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Waving Leaves: binds the sprite class grid and the frame block at vertex buffers 30 and 31 in the open pass. 1 = bound. */
    static int passBindWave(final long device) {
        try {
            return (int) H_passBindWave.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Waving Leaves: replaces the sprite class grid (null clears it). 1 = a grid is held. */
    static int waveGrid(final long device, final long grid, final int width, final int height) {
        try {
            return (int) H_waveGrid.invokeExact(device, grid, width, height);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Waving Leaves: the twelve floats of this frame's wind block. 1 = accepted. */
    static int waveParams(final long device, final long params) {
        try {
            return (int) H_waveParams.invokeExact(device, params);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Waving Leaves: player XZ offset relative to camera for plant contact. */
    static void wavePlayer(final long device, final float offX, final float offZ) {
        try {
            H_wavePlayer.invokeExact(device, offX, offZ);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Distant Horizons LOD shaders: the 28 floats of this frame's shading block (0 clears). */
    static int dhParams(final long device, final long params) {
        try {
            return (int) H_dhParams.invokeExact(device, params);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Distant Horizons LOD shaders: binds the fragment shading block at buffer 27 in the open pass. */
    static int passBindDh(final long device) {
        try {
            return (int) H_passBindDh.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Phase 8, P1 after the clouds: the sky and cloud hemisphere map and (High) the Hi-Z pyramid. 1 = encoded. */
    static int shadersWaterSky(final long device) {
        try {
            return (int) H_shadersWaterSky.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Phase 8, P1.5 in the open world pass: shades the marked water. 1 = drawn. The encoder state is unknown afterwards (the caller replays its own). */
    static int shadersWaterInpass(final long device, final int flags) {
        try {
            return (int) H_shadersWaterInpass.invokeExact(device, flags);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** The ripple slopes (see WaterRipples; 0 keeps the last ones) and where they are; {@code quality} 0: none, 1 High, 2 Ultra. */
    static int shadersWaterRipples(final long device, final long slopes, final int size, final float x, final float z, final float inverseSpan, final int quality) {
        try {
            return (int)H_shadersWaterRipples.invokeExact(device, slopes, size, x, z, inverseSpan, quality);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** The roof map (see WaterFloor, 0: none) and the camera for the underwater sun shafts. */
    static int shadersUnderwater(final long device, final long roof, final int changed, final int camX, final int camZ, final float fracX, final float fracZ,
                                 final float surfaceY) {
        try {
            return (int)H_shadersUnderwater.invokeExact(device, roof, changed, camX, camZ, fracX, fracZ, surfaceY);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void shadersReflectRelease(final long device) {
        try {
            H_shadersReflectRelease.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Reflective Materials over the world color, after the sun pass; 1 = encoded, 0 = skipped. {@code sky} 0: no sky block this frame. */
    static int shadersReflect(
        final long device, final long colorView, final long depthView, final long volume, final long coarse, final long material, final long voxParams,
        final int voxBytes, final long params, final int bytes, final long sky, final int skyBytes
    ) {
        try {
            return (int) H_shadersReflect.invokeExact(device, colorView, depthView, volume, coarse, material, voxParams, voxBytes, params, bytes, sky, skyBytes);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void shadersWaterRelease(final long device) {
        try {
            H_shadersWaterRelease.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Phase 9, P2a: haze, shafts, bloom and the dimension looks over {@code color} (RGBA16F world). Returns the bits of what was encoded, 0 for nothing. */
    static int shadersAtmos(final long device, final long color, final long depth, final long params, final int bytes) {
        try {
            return (int) H_shadersAtmos.invokeExact(device, color, depth, params, bytes);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void shadersAtmosRelease(final long device) {
        try {
            H_shadersAtmosRelease.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void shadersCloudsRelease(final long device) {
        try {
            H_shadersCloudsRelease.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void shadersSunRelease(final long device) {
        try {
            H_shadersSunRelease.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void shadersLightRelease(final long device) {
        try {
            H_shadersLightRelease.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int temporalInfo(final long a0, final long a1, final int a2) {
        try {
            return (int) H_temporalInfo.invokeExact(a0, a1, a2);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int temporalUpscale(final long a0, final long a1, final long a2, final long a3, final float a4, final float a5, final int a6) {
        try {
            return (int) H_temporalUpscale.invokeExact(a0, a1, a2, a3, a4, a5, a6);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int upscale(final long a0, final long a1, final long a2, final int a3, final float a4, final int keepTemporal) {
        try {
            return (int) H_upscale.invokeExact(a0, a1, a2, a3, a4, keepTemporal);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void surfaceTakePresentGpu(final long a0, final long a1) {
        try {
            H_surfaceTakePresentGpu.invokeExact(a0, a1);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long surfaceShownTotal(final long a0) {
        try {
            return (long) H_surfaceShownTotal.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void surfaceTakeStats(final long a0, final long a1) {
        try {
            H_surfaceTakeStats.invokeExact(a0, a1);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int surfaceDestroy(final long a0) {
        try {
            return (int) H_surfaceDestroy.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Turns the Metal 4 shader compile path on or off; returns 1 if active, with the reason written to reason. */
    static int metal4Enable(final long device, final int enable, final long reason, final int cap) {
        try {
            return (int) H_metal4Enable.invokeExact(device, enable, reason, cap);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /**
     * Switches the command model between two submits. Returns 1 when the device runs the one asked for, 0 when it stays on the old one,
     * with the reason written to reason, and -1 when something is being recorded and it has to be tried again after the next submit.
     */
    static int metal4Switch(final long device, final long surface, final int enable, final long reason, final int cap) {
        try {
            return (int) H_metal4Switch.invokeExact(device, surface, enable, reason, cap);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Returns 1 if the device submits through the Metal 4 command model, with the reason it does not written to reason otherwise. */
    static int metal4Encoding(final long device, final long reason, final int cap) {
        try {
            return (int) H_metal4Encoding.invokeExact(device, reason, cap);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void setOption(final long device, final int which, final int value) {
        try {
            H_setOption.invokeExact(device, which, value);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long takeStat(final long a0, final int a1) {
        try {
            return (long) H_takeStat.invokeExact(a0, a1);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long takeGpuNs(final long a0) {
        try {
            return (long) H_takeGpuNs.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long takeUploadGpuNs(final long device) {
        try {
            return (long) H_takeUploadGpuNs.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int profileEnable(final long device) {
        try { return (int) H_profileEnable.invokeExact(device); }
        catch (Throwable t) { throw rethrow(t); }
    }
    static boolean shaderBenchCapture(final long device, final boolean enabled) {
        try { return (int) H_shaderBenchCapture.invokeExact(device, enabled ? 1 : 0) != 0; }
        catch (Throwable t) { throw rethrow(t); }
    }

    static int takeShaderBench(final long device, final long out, final int capacity) {
        try { return (int) H_takeShaderBench.invokeExact(device, out, capacity); }
        catch (Throwable t) { throw rethrow(t); }
    }

    static int passTimingEnable(final long device) {
        try { return (int) H_passTimingEnable.invokeExact(device); }
        catch (Throwable t) { throw rethrow(t); }
    }
    static int takePassTiming(final long device, final long out, final int capacity) {
        try { return (int) H_takePassTiming.invokeExact(device, out, capacity); }
        catch (Throwable t) { throw rethrow(t); }
    }
    static void passTimingReset(final long device) {
        try { H_passTimingReset.invokeExact(device); }
        catch (Throwable t) { throw rethrow(t); }
    }
    static long takePassTimingDropped(final long device, final int which) {
        try { return (long) H_takePassTimingDropped.invokeExact(device, which); }
        catch (Throwable t) { throw rethrow(t); }
    }
    static boolean modelsInit(long device, long code, int cpu) {
        try {
            return (int) H_modelsInit.invokeExact(device, code, cpu) != 0;
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }
    static boolean modelReset(long device) {
        try { return (int) H_modelReset.invokeExact(device) != 0; }
        catch (Throwable t) { throw rethrow(t); }
    }
    static boolean modelReady(long device) {
        try {
            return (int) H_modelReady.invokeExact(device) != 0;
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }
    static int modelStore(long device, long vertices, int count) {
        try {
            return (int) H_modelStore.invokeExact(device, vertices, count);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }
    static long modelRender(long device, long records, int n, int original, int base) {
        try {
            return (long) H_modelRender.invokeExact(device, records, n, original, base);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }
    static int probeEnable(long device,long source) {
        try {return (int)H_probeEnable.invokeExact(device,source);} catch(Throwable t) {throw rethrow(t);}
    }
    static int takePassTrace(long device, long out, int capacity) {
        try {return (int)H_takePassTrace.invokeExact(device,out,capacity);} catch(Throwable t) {throw rethrow(t);}
    }
    static void takeProbeStats(long device,long out) {
        try {H_takeProbeStats.invokeExact(device,out);} catch(Throwable t) {throw rethrow(t);}
    }
    static int passProbeQueries(long device,long queries,int count,int reverse) {
        try {return (int)H_passProbeQueries.invokeExact(device,queries,count,reverse);} catch(Throwable t) {throw rethrow(t);}
    }

    static long takeProfileStat(final long device, final int which) {
        try { return (long) H_takeProfileStat.invokeExact(device, which); }
        catch (Throwable t) { throw rethrow(t); }
    }

    static long takeUploadGpuCommands(final long device) {
        try {
            return (long) H_takeUploadGpuCommands.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long takeGpuFrames(final long a0) {
        try {
            return (long) H_takeGpuFrames.invokeExact(a0);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long sampleGpuTimestampNs(final long device) {
        try {
            return (long) H_sampleGpuTimestampNs.invokeExact(device);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long queryPoolCreate(final int size) {
        try {
            return (long) H_queryPoolCreate.invokeExact(size);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void queryPoolDestroy(final long pool) {
        try {
            H_queryPoolDestroy.invokeExact(pool);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static int queryWrite(final long device, final long pool, final int index, final int inRenderPass) {
        try {
            return (int) H_queryWrite.invokeExact(device, pool, index, inRenderPass);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long queryRead(final long pool, final int index) {
        try {
            return (long) H_queryRead.invokeExact(pool, index);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void queryReadRange(final long pool, final int index, final int count, final long out) {
        try {
            H_queryReadRange.invokeExact(pool, index, count, out);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static long depthStencilStateCreate(
        final long device, final int enabled, final int compare, final int write,
        final int frontFail, final int frontDepthFail, final int frontPass, final int frontCompare,
        final int backFail, final int backDepthFail, final int backPass, final int backCompare,
        final int readMask, final int writeMask
    ) {
        try {
            return (long)H_depthStencilStateCreate.invokeExact(
                device, enabled, compare, write,
                frontFail, frontDepthFail, frontPass, frontCompare,
                backFail, backDepthFail, backPass, backCompare,
                readMask, writeMask
            );
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void passSetStencilRef(final long device, final int ref) {
        try {
            H_passSetStencilRef.invokeExact(device, ref);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void clearStencil(final long device, final long texture, final int stencil) {
        try {
            H_clearStencil.invokeExact(device, texture, stencil);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    static void passSetViewport(final long device, final int x, final int y, final int width, final int height) {
        try {
            H_passSetViewport.invokeExact(device, x, y, width, height);
        } catch (Throwable t) {
            throw rethrow(t);
        }
    }

    /** Rethrows anything a downcall throws; downcalls themselves never throw checked exceptions. */
    static RuntimeException rethrow(final Throwable t) {
        if (t instanceof RuntimeException r) {
            return r;
        }
        if (t instanceof Error e) {
            throw e;
        }
        return new IllegalStateException(t);
    }
}
