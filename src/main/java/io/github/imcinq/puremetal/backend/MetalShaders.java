package io.github.imcinq.puremetal.backend;

import com.mojang.renderpearl.api.textures.GpuTextureView;
import com.mojang.renderpearl.backend.api.RenderPassBackend;
import io.github.imcinq.puremetal.visual.Shaders;
import java.nio.FloatBuffer;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;

/** Entry points of the Shaders feature into the Metal backend; everything else here stays package private. */
public final class MetalShaders {
    /**
     * The water snapshot and the clouds are drawn inside the relight pass, which saves two trips of the whole world color through memory. Not in frames with
     * Reflective Materials in view: those are drawn between the relight and the snapshot, so the water and the clouds would miss them.
     */
    private static final boolean FUSE_RELIGHT = !Boolean.getBoolean("puremetal.disableRelightFusion");
    /** Floats of frame data handed to the native side with the resolve (see {@code PMShFrame} in puremetal.m). */
    public static final int FRAME_FLOATS = 40;

    private MetalShaders() {
    }

    /**
     * Splits the pass behind {@code backend} (store, the P1 light pass, reload, state replay). Returns false when the native pass skipped (the pass is
     * reopened and replayed anyway), or, with nothing changed, when the backend is not a Pure Metal pass or the pass does not meet the segment contract.
     * {@code flags}: bit 0 = show the decoded light as color (debug view).
     */
    public static boolean segmentLight(final RenderPassBackend backend, final int flags) {
        return segmentLight(backend, flags, false);
    }

    /** As above; {@code voxelDebug}: after the light pass the voxel debug view runs in the same gap (it only paints the world color, so a failure of it changes nothing else). */
    public static boolean segmentLight(final RenderPassBackend backend, final int flags, final boolean voxelDebug) {
        return segmentLight(backend, flags, voxelDebug, false);
    }

    /** As above; {@code sun}: after the light pass the sun pass (shadows and relight) runs in the same gap, its parameter blocks already filled for this frame. */
    public static boolean segmentLight(final RenderPassBackend backend, final int flags, final boolean voxelDebug, final boolean sun) {
        return backend instanceof MetalRenderPass pass && pass.segment((device, color, depth) -> {
            boolean light = MetalNative.shadersLightPass(device, color, depth, flags) != 0;
            if (voxelDebug) {
                MetalVoxels.debugPass(device, color, depth);
            } else {
                // Phase 7: the cloud shadow map before the sun pass (its relight reads it), the clouds after it. Both do nothing unless a cloud block was staged.
                MetalNative.shadersCloudShadow(device);
                if (sun && light) {
                    if (FUSE_RELIGHT && !MetalVoxels.reflectWaiting()) MetalNative.shadersP1Plan(device, (waterStaged ? 1 : 0) | (lateClouds ? 0 : 2));
                    MetalVoxels.sunPass(device, color, depth);
                }
                if (light) {
                    MetalVoxels.reflectPass(device, color, depth);
                }
            }
            if (voxelDebug || !light) {
                cancelLateClouds();
            }
            boolean water = light && !voxelDebug && waterPrep(device, color, depth);
            cloudsDrawn = !lateClouds && MetalNative.shadersClouds(device, color, depth) == 1;
            waterSky(device, water);
            return light;
        });
    }

    /**
     * The P1 light pass as a standalone step (no render pass open): decodes the packed alpha of {@code color} (it is loaded and stored by the step, only its
     * alpha written, and read through the pass itself) with the geometry mask from {@code depth}. Returns the size as {@code width << 32 | height}, or 0
     * when it was not encoded.
     */
    public static long standaloneLight(final GpuTextureView color, final GpuTextureView depth, final int flags) {
        return standaloneLight(color, depth, flags, false);
    }

    /** As above with the voxel debug view run after the light pass. */
    public static long standaloneLight(final GpuTextureView color, final GpuTextureView depth, final int flags, final boolean voxelDebug) {
        return standaloneLight(color, depth, flags, voxelDebug, false);
    }

    /** As above with the sun pass run after the light pass (parameter blocks filled for this frame). */
    public static long standaloneLight(final GpuTextureView color, final GpuTextureView depth, final int flags, final boolean voxelDebug, final boolean sun) {
        if (!(color instanceof MetalTextureView c) || !(depth instanceof MetalTextureView d) || c.isClosed() || d.isClosed()) {
            cloudsDrawn = false;
            return 0L;
        }
        MetalDevice device = MetalDevice.current;
        if (device == null) {
            cloudsDrawn = false;
            return 0L;
        }
        // The color is loaded and written: a presented target must be on its current native texture first (same as a pass that loads it).
        c.metalTexture().beforeWrite(false);
        if (MetalNative.shadersLightPass(device.handle(), c.handle(), d.handle(), flags) == 0) {
            cloudsDrawn = false;
            cancelLateClouds();
            return 0L;
        }
        if (voxelDebug) {
            cancelLateClouds();
            MetalVoxels.debugPass(device.handle(), c.handle(), d.handle());
        } else {
            MetalNative.shadersCloudShadow(device.handle());
            if (sun) {
                if (FUSE_RELIGHT && !MetalVoxels.reflectWaiting()) MetalNative.shadersP1Plan(device.handle(), (waterStaged ? 1 : 0) | (lateClouds ? 0 : 2));
                MetalVoxels.sunPass(device.handle(), c.handle(), d.handle());
            }
            MetalVoxels.reflectPass(device.handle(), c.handle(), d.handle());
        }
        boolean water = !voxelDebug && waterPrep(device.handle(), c.handle(), d.handle());
        cloudsDrawn = !lateClouds && MetalNative.shadersClouds(device.handle(), c.handle(), d.handle()) == 1;
        waterSky(device.handle(), water);
        return ((long)d.getWidth(0) << 32) | (d.getHeight(0) & 0xFFFFFFFFL);
    }

    /** Stages the phase 6 sky parameter block for the next light pass with the sky flag (it is copied). False: refused (nothing staged). */
    public static boolean skyParams(final java.nio.ByteBuffer block, final int bytes) {
        MetalDevice device = MetalDevice.current;
        return device != null && block.isDirect() && MetalNative.shadersSkyParams(device.handle(), MemoryUtil.memAddress(block), bytes) == 1;
    }

    /** Draws the analytic sky directly inside the open world pass (Low / light-free classic path, no pass split). False: fallback to segmentLight. */
    public static boolean skyInPass(final RenderPassBackend backend, final int flags) {
        return backend instanceof MetalRenderPass pass && pass.inPass(device -> MetalNative.shadersSkyInpass(device, flags) == 1);
    }

    /** Draws only the staged analytic sky, in a pass of its own (no render pass open). The packed light in the color's alpha is left alone. False: nothing drawn. */
    public static boolean skyStandalone(final GpuTextureView color, final GpuTextureView depth) {
        MetalDevice device = MetalDevice.current;
        if (device == null || !(color instanceof MetalTextureView c) || !(depth instanceof MetalTextureView d) || c.isClosed() || d.isClosed()) {
            return false;
        }
        c.metalTexture().beforeWrite(false);
        return MetalNative.shadersLightPass(device.handle(), c.handle(), d.handle(), 2 | 8 | 16) == 1;
    }

    // Inside or above the layer, translucent terrain must already be in the
    // target when cloud transmittance is applied. The shadow map stays in P1.
    private static boolean lateClouds;
    private static boolean cloudsDrawn;

    public static boolean lateCloudsPending() {
        return lateClouds;
    }

    public static void cancelLateClouds() {
        cloudsDrawn = false;
        if (!lateClouds) return;
        lateClouds = false;
        MetalDevice device = MetalDevice.current;
        if (device != null) MetalNative.shadersCloudParams(device.handle(), 0L, 0, 0L, 0);
    }

    public static boolean finishLateClouds(final GpuTextureView color, final GpuTextureView depth) {
        MetalDevice device = MetalDevice.current;
        if (!lateClouds || device == null || !(color instanceof MetalTextureView c)
                || !(depth instanceof MetalTextureView d) || c.isClosed() || d.isClosed()) {
            cancelLateClouds();
            cloudsDrawn = false;
            return false;
        }
        lateClouds = false;
        c.metalTexture().beforeWrite(false);
        cloudsDrawn = MetalNative.shadersClouds(device.handle(), c.handle(), d.handle()) == 1;
        return cloudsDrawn;
    }

    /** Phase 7: true when the last P1 step composited the volumetric clouds. */
    public static boolean cloudsDrawn() {
        return cloudsDrawn;
    }

    /** Compiles the pipelines of the chosen preset in the background, so that entering a world does not wait for them (render thread). */
    public static void prewarm() {
        MetalDevice device = MetalDevice.current;
        if (device != null) {
            prewarm(device.handle());
        }
    }

    static void prewarm(final long device) {
        int quality = Shaders.quality();
        if (quality > 0) {
            if (Shaders.clouds()) {
                MetalNative.shadersCloudsReady(device); // the cloud noise is slow to build: start it now, not at the first world frame
            }
            MetalNative.shadersPrewarm(device, quality, (Shaders.shadows() ? 1 : 0) | (Shaders.gtao() ? 2 : 0) | (Shaders.clouds() ? 4 : 0)
                | (Shaders.water() ? 8 : 0) | (Shaders.haze() || Shaders.shafts() || Shaders.bloom() ? 16 : 0));
        }
    }

    /** Phase 7: true when the cloud noise is ready (the first call starts building it on a worker thread; nothing is encoded). */
    public static boolean cloudsReady() {
        MetalDevice device = MetalDevice.current;
        return device != null && MetalNative.shadersCloudsReady(device.handle()) == 1;
    }

    /** True while the cloud noise is still being built (not once it is ready, and not when it failed). */
    public static boolean cloudsLoading() {
        MetalDevice device = MetalDevice.current;
        return device != null && MetalNative.shadersCloudsReady(device.handle()) == 0;
    }

    /** Distant Horizons' depth and inverse view-projection (16 floats, column-major) for this frame's clouds. */
    public static void cloudDistantHorizons(final GpuTextureView depth, final java.nio.ByteBuffer inverse) {
        MetalDevice device = MetalDevice.current;
        if (device != null && depth instanceof MetalTextureView view && inverse.isDirect()) {
            MetalNative.shadersCloudDh(device.handle(), view.handle(), MemoryUtil.memAddress(inverse));
        }
    }

    /** Phase 7: stages the cloud block and the sky block (both copied) for this frame's P1 step. False: refused (nothing staged). */
    public static boolean cloudParams(final java.nio.ByteBuffer block, final int bytes, final java.nio.ByteBuffer sky, final int skyBytes, final boolean late) {
        MetalDevice device = MetalDevice.current;
        boolean staged = device != null && block.isDirect() && sky.isDirect()
            && MetalNative.shadersCloudParams(device.handle(), MemoryUtil.memAddress(block), bytes, MemoryUtil.memAddress(sky), skyBytes) == 1;
        lateClouds = staged && late;
        return staged;
    }

    /** Phase 7: frees the cloud targets and the cloud shadow map (clouds turned off). */
    public static void releaseClouds() {
        lateClouds = false;
        cloudsDrawn = false;
        MetalDevice device = MetalDevice.current;
        if (device != null) {
            MetalNative.shadersCloudsRelease(device.handle());
        }
    }

    // ---- Waving Leaves -------------------------------------------------------------------------------------------------------------------------------

    /** Replaces the sprite class grid of the wave variants (width x height bytes, direct buffer); a null grid clears it. True: a grid is held. */
    public static boolean waveGrid(final java.nio.ByteBuffer grid, final int width, final int height) {
        MetalDevice device = MetalDevice.current;
        if (device == null) {
            return false;
        }
        return MetalNative.waveGrid(device.handle(), grid != null && grid.isDirect() ? MemoryUtil.memAddress(grid) : 0L, width, height) == 1;
    }

    /** Stages this frame's wind block (twelve floats in a direct buffer); null clears it. True: accepted. */
    public static boolean waveParams(final java.nio.ByteBuffer block) {
        MetalDevice device = MetalDevice.current;
        if (device == null) {
            return false;
        }
        return MetalNative.waveParams(device.handle(), block != null && block.isDirect() && block.remaining() >= 48 ? MemoryUtil.memAddress(block) : 0L) == 1;
    }

    /** Player XZ offset relative to camera for plant contact (supports both first and third person). */
    public static void wavePlayer(final float offX, final float offZ) {
        MetalDevice device = MetalDevice.current;
        if (device != null) {
            MetalNative.wavePlayer(device.handle(), offX, offZ);
        }
    }

    /** Stages this frame's Distant Horizons LOD shader block (28 floats in a direct buffer); null clears it. */
    public static boolean dhParams(final java.nio.ByteBuffer block) {
        MetalDevice device = MetalDevice.current;
        if (device == null) {
            return false;
        }
        return MetalNative.dhParams(device.handle(), block != null && block.isDirect() && block.remaining() >= 128 ? MemoryUtil.memAddress(block) : 0L) == 1;
    }

    // ---- Phase 8: water ----------------------------------------------------------------------------------------------------------------------------

    /** A water block was staged for this frame's P1 step (consumed by it). */
    private static boolean waterStaged;
    /** The last P1 step prepared the water (snapshot, hemisphere map, Hi-Z): the mark window may open and P1.5 may run. */
    private static boolean waterReady;

    /** Phase 8: stages the water block and the sky block (both copied) for this frame's P1 step. False: refused (nothing staged). */
    public static boolean waterParams(final java.nio.ByteBuffer block, final int bytes, final java.nio.ByteBuffer sky, final int skyBytes) {
        MetalDevice device = MetalDevice.current;
        waterStaged = device != null && block.isDirect() && sky.isDirect()
            && MetalNative.shadersWaterParams(device.handle(), MemoryUtil.memAddress(block), bytes, MemoryUtil.memAddress(sky), skyBytes) == 1;
        return waterStaged;
    }

    private static boolean waterPrep(final long device, final long color, final long depth) {
        waterReady = false;
        if (!waterStaged) {
            return false;
        }
        waterStaged = false;
        return MetalNative.shadersWaterPrep(device, color, depth) == 1;
    }

    /** Classic path, between the translucent features and the translucent terrain: players in the water become part of what is seen through it. */
    public static void waterFeatures(final RenderPassBackend backend) {
        if (backend instanceof MetalRenderPass pass) {
            pass.segment((device, color, depth) -> MetalNative.shadersWaterFeatures(device, color, depth) == 1);
        }
    }

    private static void waterSky(final long device, final boolean prepared) {
        waterReady = prepared && MetalNative.shadersWaterSky(device) == 1;
    }

    /** Phase 8: true when the last P1 step prepared the water (read once per frame right after it). */
    public static boolean waterReady() {
        return waterReady;
    }

    /**
     * Phase 8, P1.5: shades the marked water inside the open pass behind {@code backend} (classic: after the translucent terrain; OIT: first thing in the
     * composite pass), then replays the frontend's state. Always closes the native prep. False when nothing was drawn. {@code reactive}: the MetalFX reactive
     * mask was cleared before this pass (classic), the water writes its reactive weight.
     */
    public static boolean waterInPass(final RenderPassBackend backend, final boolean reactive) {
        return waterInPass(backend, reactive, false);
    }

    /** As above; {@code oit}: the OIT composite pass (the OIT stages discarded the water; under water the slim pass then also shades its other faces). */
    public static boolean waterInPass(final RenderPassBackend backend, final boolean reactive, final boolean oit) {
        waterReady = false;
        int flags = (reactive ? 1 : 0) | (oit ? 4 : 0);
        if (!(backend instanceof MetalRenderPass pass)) {
            return false;
        }
        if (io.github.imcinq.puremetal.bench.PassTiming.ENABLED) {
            String label = io.github.imcinq.puremetal.visual.ShaderPasses.waterUnderwater()
                ? "Pure Metal water underside" : "Pure Metal water resolve";
            return pass.timedSegment(label, device -> MetalNative.shadersWaterInpass(device, flags) == 1);
        }
        return pass.inPass(device -> MetalNative.shadersWaterInpass(device, flags) == 1);
    }

    /**
     * Phase 8, OIT: right after the P1 step, before any water is discarded: the P1.5 shading pipelines (every target format) and depth state of this frame
     * exist, and every discarding water variant drawn so far is built. Builds what is missing on first use. The prep stays open.
     */
    public static boolean waterOitReady() {
        MetalDevice device = MetalDevice.current;
        return waterReady && device != null && MetalPipeline.oitWaterReady() && MetalNative.shadersWaterInpass(device.handle(), 2) == 1;
    }

    /**
     * The ripples of this frame (see WaterRipples): {@code slopes} when {@code changed}, else the last ones; {@code x}, {@code z}: their corner relative to the camera.
     * {@code size} 0: none. False when there is nothing to draw.
     */
    public static boolean waterRipples(final java.nio.@org.jspecify.annotations.Nullable ByteBuffer slopes, final boolean changed, final int size, final float x, final float z, final boolean ultra) {
        MetalDevice device = MetalDevice.current;
        return device != null && MetalNative.shadersWaterRipples(device.handle(), changed && slopes != null ? MemoryUtil.memAddress(slopes, 0) : 0L, size, x, z,
            1.0F / io.github.imcinq.puremetal.visual.WaterRipples.SPAN, size == 0 ? 0 : ultra ? 2 : 1) == 1;
    }

    /** Phase 8: frees the water targets (water turned off). */
    public static void releaseWater() {
        waterStaged = false;
        waterReady = false;
        MetalDevice device = MetalDevice.current;
        if (device != null) {
            MetalNative.shadersWaterRelease(device.handle());
        }
    }

    /**
     * Phase 9, P2a (before the hand, outside any render pass): haze, light shafts, bloom and the dimension looks over the RGBA16F world {@code color} with
     * {@code depth}, from the parameter block {@code params} (PMAtmosParams, {@code bytes} long, direct). Returns the bits of what was encoded (0: nothing).
     */
    public static int atmosphere(final GpuTextureView color, final GpuTextureView depth, final java.nio.ByteBuffer params, final int bytes) {
        if (!(color instanceof MetalTextureView c) || !(depth instanceof MetalTextureView d) || c.isClosed() || d.isClosed() || !params.isDirect()) {
            return 0;
        }
        MetalDevice device = MetalDevice.current;
        if (device == null) {
            return 0;
        }
        // The color is loaded and written: a presented target must be on its current native texture first (same as a pass that loads it).
        c.metalTexture().beforeWrite(false);
        return MetalNative.shadersAtmos(device.handle(), c.handle(), d.handle(), MemoryUtil.memAddress(params), bytes);
    }

    /** Phase 9: frees the bloom and shaft targets (haze, shafts and bloom all off). */
    public static void releaseAtmos() {
        MetalDevice device = MetalDevice.current;
        if (device != null) {
            MetalNative.shadersAtmosRelease(device.handle());
        }
    }

    /** Releases the half resolution sun targets (reallocated on demand). */
    public static void releaseSun() {
        MetalDevice device = MetalDevice.current;
        if (device != null) {
            MetalNative.shadersSunRelease(device.handle());
        }
    }

    /** Releases the private light texture (it is reallocated on demand). */
    public static void releaseLight() {
        MetalDevice device = MetalDevice.current;
        if (device != null) {
            MetalNative.shadersLightRelease(device.handle());
        }
    }

    /** The size of the pass behind {@code backend} as {@code width << 32 | height}, or 0 when it is not a Pure Metal pass. */
    public static long passSize(final RenderPassBackend backend) {
        return backend instanceof MetalRenderPass pass ? ((long)pass.passWidth() << 32) | (pass.passHeight() & 0xFFFFFFFFL) : 0L;
    }

    /** Builds the resolve pipeline for the 8-bit main target ahead of the first HDR frame. False: the HDR world target must stay off. */
    public static boolean resolveReady() {
        MetalDevice device = MetalDevice.current;
        return device != null && MetalNative.shadersResolvePrepare(device.handle()) == 1;
    }

    /**
     * P2b: resolves the RGBA16F {@code source} into the 8-bit {@code destination} (same size) as one render pass and hands the frame data
     * to the native side. Must run outside a render pass. {@code keepDepth}: something still reads the world depth afterwards. {@code dither} is the dither amplitude in color units (1/255 in the game).
     * False: nothing was encoded.
     */
    public static boolean resolve(
        final GpuTextureView source, final GpuTextureView destination, final float[] frame, final int frameIndex, final float dither,
        final boolean keepDepth
    ) {
        return resolve(source, destination, frame, frameIndex, dither, keepDepth, null);
    }

    /** As above with the phase 6 grading ({@code grade}: 12 floats, see SkyModel.grading; null: no grading, the plain resolve). */
    public static boolean resolve(
        final GpuTextureView source, final GpuTextureView destination, final float[] frame, final int frameIndex, final float dither,
        final boolean keepDepth, final float @org.jspecify.annotations.Nullable [] grade
    ) {
        MetalDevice device = MetalDevice.current;
        if (device == null || !(source instanceof MetalTextureView src) || !(destination instanceof MetalTextureView dst) || frame.length < FRAME_FLOATS) {
            return false;
        }
        dst.metalTexture().beforeWrite(true);
        try (MemoryStack stack = MemoryStack.stackPush()) {
            FloatBuffer data = stack.mallocFloat(FRAME_FLOATS);
            data.put(frame, 0, FRAME_FLOATS).flip();
            if (grade == null || grade.length < 12) {
                return MetalNative.shadersResolve(device.handle(), src.handle(), dst.handle(), MemoryUtil.memAddress(data), frameIndex, dither, keepDepth ? 1 : 0) == 1;
            }
            FloatBuffer g = stack.mallocFloat(12);
            g.put(grade, 0, 12).flip();
            return MetalNative.shadersResolveGraded(device.handle(), src.handle(), dst.handle(), MemoryUtil.memAddress(data), frameIndex, dither, keepDepth ? 1 : 0,
                MemoryUtil.memAddress(g)) == 1;
        }
    }
}
