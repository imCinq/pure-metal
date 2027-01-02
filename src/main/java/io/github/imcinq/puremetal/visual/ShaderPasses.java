package io.github.imcinq.puremetal.visual;

import com.mojang.renderpearl.api.commands.RenderPass;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import io.github.imcinq.puremetal.backend.MetalShaders;
import io.github.imcinq.puremetal.mixin.FrontendRenderPassAccessor;
import io.github.imcinq.puremetal.backend.MetalVoxels;
import io.github.imcinq.puremetal.bench.ShaderCostBench;
import io.github.imcinq.puremetal.visual.voxel.VoxelDebug;
import io.github.imcinq.puremetal.visual.voxel.VoxelFeed;
import io.github.imcinq.puremetal.visual.voxel.VoxelShapes;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.state.GameRenderState;
import net.minecraft.client.renderer.state.LightmapRenderState;
import net.minecraft.client.renderer.state.level.CameraRenderState;
import net.minecraft.client.renderer.state.level.SkyRenderState;
import net.minecraft.world.level.dimension.DimensionType;
import net.minecraft.world.level.material.FogType;
import net.minecraft.world.phys.Vec3;
import org.joml.Matrix4f;
import org.jspecify.annotations.Nullable;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Where the Shaders passes plug into the frame (phase 0: the pass segment and the level projection capture; phase 2: the P0 light
 * packing window and the P1 light pass; no effect is drawn yet). With the switch off nothing here runs beyond {@link #enabled()}.
 *
 * <p>Light packing contract (phase 2). Opaque terrain draws of the world pass write alpha = packed light / 255 (alpha below 128/255) through
 * their pack pipeline variant, but only inside the opaque window: it opens at the head of {@code executeSolid}
 * ({@link #beginOpaque}), applies to the pass that draws into the world color texture only, and closes before anything else can read
 * alpha, at the P1 hook ({@link #afterOpaqueClassic} on the classic path, {@link #afterOpaqueOit} on the OIT path), which decodes the
 * light and restores alpha to 1.0 for every packed pixel. A frame whose window closes without that restore (hook missing or the native pass
 * refused) turns packing off until the preset is changed, with one log line: one frame can then carry packed alpha in the world color.
 */
public final class ShaderPasses {
    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    /**
     * -Dpuremetal.shadersSegmentTest=true turns the phase 0 plumbing on without the Shaders setting (tests, A/B). The setting itself
     * (any preset but Off, so Shader Shadows off keeps the shared plumbing) is the real switch.
     */
    private static final boolean SEGMENT_TEST = Boolean.getBoolean("puremetal.shadersSegmentTest");

    // The effective level projection of the current frame: exactly the matrix handed to the level's projection buffer, jitter
    // included, column-major (JOML order). No consumer yet (AO reconstructs depth with it in phase 1).
    private static final float[] LEVEL_PROJECTION = new float[16];
    private static long levelProjectionFrame;
    private static boolean warnedNoSegment;
    private static boolean loggedSegment;
    private static boolean warnedNoSegmentOit;
    private static boolean loggedSegmentOit;

    /** -Dpuremetal.shadersDebug=light shows the decoded light after P1 (sky blue, block orange, no data magenta); anything else, or unset, is off. */
    private static final boolean DEBUG_LIGHT = "light".equals(System.getProperty("puremetal.shadersDebug"));
    private static final int LIGHT_DEBUG = 1;
    /**
     * -Dpuremetal.shadersDebug=voxels replaces the world color after P1 with a camera ray march through the voxel volume (shape class colors, a fake N.L,
     * unknown columns dark magenta); =voxeldiff tints the real image where the march and the depth buffer agree (green), disagree by more than a block
     * (red: the volume is nearer, blue: farther) or the volume has nothing where the depth buffer has geometry (yellow). Medium and High only.
     */
    private static final int VOXEL_DEBUG_MODE = "voxels".equals(System.getProperty("puremetal.shadersDebug")) ? VoxelDebug.MODE_VOXELS
        : "voxeldiff".equals(System.getProperty("puremetal.shadersDebug")) ? VoxelDebug.MODE_DIFF : 0;
    /**
     * Phase 4 debug views of the sun pass: -Dpuremetal.shadersDebug=shadow (visibility, white = lit), =normals (the reconstructed geometric normal), =relight (the relight
     * factor only, 0.5 = unchanged), =ao (phase 5 ambient occlusion, white = unoccluded). Medium and High only, and only where the sun is active.
     */
    private static final int SUN_DEBUG = switch (String.valueOf(System.getProperty("puremetal.shadersDebug"))) {
        case "shadow" -> SunPass.DEBUG_SHADOW;
        case "normals" -> SunPass.DEBUG_NORMALS;
        case "relight" -> SunPass.DEBUG_RELIGHT;
        case "ao" -> SunPass.DEBUG_AO;
        default -> SunPass.DEBUG_NONE;
    };
    /** The voxel debug data (camera, window, box table): a holder class, so nothing is allocated unless the debug view is asked for at Medium or High. */
    private static final class VoxelDebugData {
        static final float[] VIEW_PROJECTION = new float[16];
        static final byte[] BOX_TABLE = VoxelShapes.boxTable();
        static final int[] WINDOW = new int[11];
    }
    /** The camera of the level draw (captureCamera): the view rotation (vanilla's own matrix) and the position, which no bob moves. */
    private static final float[] VIEW_ROTATION = new float[16];
    private static double cameraX;
    private static double cameraY;
    private static double cameraZ;
    private static boolean haveCamera;
    // Phase 4: the sun of this frame (SunModel) and the frame data of the sun pass (SunPass), captured once per level frame by captureFrame.
    private static final SunModel SUN_LIGHT = new SunModel();
    private static final SunPass SUN_PASS = new SunPass();
    private static final double[] SUN_CAMERA = new double[3];
    private static final float[] SUN_VIEW_PROJECTION = new float[16];
    private static boolean sunFrameReady;
    private static boolean loggedSun;
    /** The packing window (render thread only): open between the head of executeSolid and the P1 hook, for passes that draw into {@link #packWorldColor}. */
    private static boolean packOpen;
    /** A light pass ran since the last release (its private light texture may exist). */
    private static boolean lightAllocated;
    private static @Nullable Object packWorldColor;
    private static int packedPipelines;
    private static boolean packBroken;
    private static long packBrokenGeneration;
    private static int framesWithoutPacked;
    private static boolean warnedNoPacked;

    /** Triangular dither amplitude of the P2b resolve: one step of the 8-bit target. */
    private static final float DITHER = 1.0F / 255.0F;
    // Per-frame data for the native side (layout: see MetalShaders.FRAME_FLOATS and PMShFrame in puremetal.m): [0] seconds on a real
    // time clock wrapped to [0, 4096), [1] unused, [2..3] render size, [4..6] camera position fraction, [7] unused, [8..23] the captured
    // level projection, [24..39] its inverse (column-major). The frame index goes as its own integer.
    private static final float[] FRAME = new float[MetalShaders.FRAME_FLOATS];
    private static final Matrix4f FRAME_MATRIX = new Matrix4f();
    private static final long START_NANOS = System.nanoTime();
    private static int frameIndex;

    private ShaderPasses() {
    }

    private static double animatedSeconds() {
        return ShaderCostBench.ENABLED ? ShaderCostBench.ANIMATION_SECONDS : System.nanoTime() * 1.0e-9;
    }

    /** True when the Shaders plumbing must run. Cheap: a static boolean and a volatile read. */
    public static boolean enabled() {
        return SEGMENT_TEST || Shaders.preset() != Shaders.Preset.OFF;
    }

    /**
     * After the opaque geometry, on the classic transparency path (the solid and the transparency stages share one render
     * pass there): splits the pass and runs the P1 light pass (decode and restore) in the gap. The OIT path has a real pass boundary instead (afterOpaqueOit).
     * TODO later phases: run AO here on the classic path and at the OIT boundary.
     */
    public static void afterOpaqueClassic(final RenderPass pass) {
        if (!enabled()) {
            return;
        }
        lightPassReached = true;
        boolean packed = closeWindow();
        if (!packed && !forceLightPass()) {
            if (needsLightData()) {
                noteFrameWithoutPacked();
            }
            return;
        }
        lightAllocated = true;
        long worldSize = pass instanceof FrontendRenderPassAccessor sizedPass ? MetalShaders.passSize(sizedPass.puremetal$backend()) : 0L;
        boolean skyStaged = worldSize != 0L && prepareSky((int)(worldSize >>> 32), (int)(worldSize & 0xFFFFFFFFL));
        boolean voxelDebug = false;
        if (voxelDebugWanted()) {
            long passSize = pass instanceof FrontendRenderPassAccessor sized ? MetalShaders.passSize(sized.puremetal$backend()) : 0L;
            voxelDebug = passSize != 0L && prepareVoxelDebug((int)(passSize >>> 32), (int)(passSize & 0xFFFFFFFFL));
        }
        boolean sun = false;
        if (!voxelDebug && sunWanted()) {
            long passSize = pass instanceof FrontendRenderPassAccessor sized ? MetalShaders.passSize(sized.puremetal$backend()) : 0L;
            sun = passSize != 0L && prepareSun((int)(passSize >>> 32), (int)(passSize & 0xFFFFFFFFL));
        }
        prepareReflections((int)(worldSize >>> 32), (int)(worldSize & 0xFFFFFFFFL), skyStaged, voxelDebug);
        boolean cloudsStaged = skyStaged && !voxelDebug && prepareClouds((int)(worldSize >>> 32), (int)(worldSize & 0xFFFFFFFFL));
        boolean waterSky = skyStaged || worldSize != 0L && prepareUnderwaterSky((int)(worldSize >>> 32), (int)(worldSize & 0xFFFFFFFFL));
        boolean waterStaged = waterSky && !voxelDebug && prepareWater((int)(worldSize >>> 32), (int)(worldSize & 0xFFFFFFFFL), false);
        boolean needLight = packed || needsLightData();
        int flags = lightFlags() | skyFlags(skyStaged) | (!needLight && skyStaged ? 8 : 0);
        boolean done;
        if (skyBeforeDh && !needLight && !voxelDebug && !sun && !cloudsStaged && !waterStaged) {
            done = true; // the sky was all there was to draw
        } else if (!needLight && skyStaged && !skyBeforeDh && !voxelDebug && !sun && !cloudsStaged && !waterStaged && !io.github.imcinq.puremetal.bench.PassTiming.ENABLED
            && pass instanceof FrontendRenderPassAccessor inPassAccessor && MetalShaders.skyInPass(inPassAccessor.puremetal$backend(), flags)) {
            done = true;
        } else {
            done = pass instanceof FrontendRenderPassAccessor accessor
                && MetalShaders.segmentLight(accessor.puremetal$backend(), flags, voxelDebug, sun);
        }
        if (!done && MetalShaders.lateCloudsPending()) {
            MetalShaders.cancelLateClouds();
        }
        openWaterWindow(waterStaged, false);
        noteSkyResult(skyStaged, done);
        if (!MetalShaders.lateCloudsPending()) noteCloudResult(cloudsStaged, done && MetalShaders.cloudsDrawn());
        if (done && !loggedSegment) {
            loggedSegment = true;
            long size = MetalShaders.passSize(((FrontendRenderPassAccessor)pass).puremetal$backend());
            LOGGER.info("Pure Metal: shaders segment active ({}x{})", size >>> 32, size & 0xFFFFFFFFL);
        }
        if (!done && !warnedNoSegment) {
            warnedNoSegment = true;
            LOGGER.warn("Pure Metal: the shaders pass segment was not available for this frame's world pass; the effects that need it stay off (logged once)");
        }
        if (packed && !done) {
            breakPacking("the world pass could not be split for the P1 light pass");
        }
    }

    /**
     * OIT path: the opaque world pass has just closed (all opaque draws are in the main target and its depth) and no translucent draw has
     * happened, so the probe runs as a standalone compute step against the main target's depth, no pass segment needed.
     */
    public static void afterOpaqueOit(final GpuTextureView color, final GpuTextureView depth) {
        if (!enabled()) {
            return;
        }
        lightPassReached = true;
        boolean packed = closeWindow();
        if (!packed && !forceLightPass()) {
            if (needsLightData()) {
                noteFrameWithoutPacked();
            }
            return;
        }
        if (color == null || depth == null) {
            return; // main target views gone (resize or teardown): no light pass this frame
        }
        lightAllocated = true;
        boolean skyStaged = prepareSky(depth.getWidth(0), depth.getHeight(0));
        boolean voxelDebug = voxelDebugWanted() && prepareVoxelDebug(depth.getWidth(0), depth.getHeight(0));
        boolean sun = !voxelDebug && sunWanted() && prepareSun(depth.getWidth(0), depth.getHeight(0));
        prepareReflections(depth.getWidth(0), depth.getHeight(0), skyStaged, voxelDebug);
        boolean cloudsStaged = skyStaged && !voxelDebug && prepareClouds(depth.getWidth(0), depth.getHeight(0));
        boolean waterSky = skyStaged || prepareUnderwaterSky(depth.getWidth(0), depth.getHeight(0));
        boolean waterStaged = waterSky && !voxelDebug && prepareWater(depth.getWidth(0), depth.getHeight(0), true);
        boolean needLight = packed || needsLightData();
        int flags = lightFlags() | skyFlags(skyStaged) | (!needLight && skyStaged ? 8 : 0);
        long size = MetalShaders.standaloneLight(color, depth, flags, voxelDebug, sun);
        if (size == 0 && MetalShaders.lateCloudsPending()) {
            MetalShaders.cancelLateClouds();
        }
        openWaterWindow(waterStaged, true);
        noteSkyResult(skyStaged, size != 0);
        if (!MetalShaders.lateCloudsPending()) noteCloudResult(cloudsStaged, size != 0 && MetalShaders.cloudsDrawn());
        if (size != 0 && !loggedSegmentOit) {
            loggedSegmentOit = true;
            LOGGER.info("Pure Metal: shaders segment active ({}x{}) (OIT)", size >>> 32, size & 0xFFFFFFFFL);
        }
        if (size == 0 && !warnedNoSegmentOit) {
            warnedNoSegmentOit = true;
            LOGGER.warn("Pure Metal: the shaders probe was not available on the OIT path; the effects that need it stay off (logged once)");
        }
        if (packed && size == 0) {
            breakPacking("the P1 light pass could not run on the OIT path");
        }
    }

    // ---- P0 light packing window -------------------------------------------------------------------------------------------

    /**
     * Head of {@code executeSolid}: opens the packing window for passes that draw into {@code worldColor} (the main target's color texture,
     * the RGBA16F one when the HDR world target is swapped in). Does nothing with Shaders off or after packing broke.
     */
    public static void beginOpaque(final @Nullable Object worldColor) {
        packedPipelines = 0;
        if (!enabled() || !needsLightData() || worldColor == null || (packBroken && packBrokenGeneration == Shaders.generation())) {
            packOpen = false;
            packWorldColor = null;
            return;
        }
        packWorldColor = worldColor;
        packOpen = true;
    }

    /** True when any pass this frame consumes the decoded RG8Uint light texture (False on Low and when Shadows + Glow are both off). */
    private static boolean needsLightData() {
        return DEBUG_LIGHT || SEGMENT_TEST || sunWanted() || atmosWanted || reflectWanted || voxelDebugWanted();
    }

    /** True while the window is open and {@code colorTexture} is the world color texture: pass setups of terrain pipelines may use their pack variant. */
    /** One static boolean read: false whenever Shaders is off (the window is only opened by beginOpaque with Shaders on). */
    public static boolean packWindowOpen() {
        return packOpen;
    }

    public static boolean packTarget(final Object colorTexture) {
        return packOpen && colorTexture == packWorldColor;
    }

    /** A pass set a pipeline's pack variant in the window: the frame has (or may have) packed alpha for P1 to decode. */
    public static void notePackedPipeline() {
        packedPipelines++;
    }

    /** Closes the window; true when a pack variant was set in it. */
    private static boolean closeWindow() {
        boolean packed = packedPipelines > 0;
        packOpen = false;
        packWorldColor = null;
        packedPipelines = 0;
        return packed;
    }

    /** After the level (GameRenderer): a window still open here means the P1 hook never ran after the opaque draws. */
    public static void endLevel() {
        if (MetalShaders.lateCloudsPending()) {
            MetalShaders.cancelLateClouds();
            CLOUDS.invalidate();
        }
        if (waterOpen) {
            // P1.5 never ran (no translucent stage this frame): the native prep stays open and the next prep clears the marks. Water this frame's OIT stages
            // discarded went unshaded: not armed again until a frame shades.
            waterOpen = false;
            diagAbandoned++;
            if (waterArmed) {
                waterArmNext = false;
            }
            waterArmed = false;
        }
        if (packOpen || packedPipelines > 0) {
            if (closeWindow()) {
                breakPacking("the P1 hook did not run after the opaque draws");
            }
        }
    }

    /** The voxel debug view is requested (-Dpuremetal.shadersDebug) and the voxel volume is on (Medium or High): flag checks only. */
    private static boolean voxelDebugWanted() {
        return VOXEL_DEBUG_MODE != 0 && VoxelFeed.wanted();
    }

    private static boolean forceLightPass() {
        return SEGMENT_TEST || skySuppressed || waterUnder || DEBUG_LIGHT || voxelDebugWanted() || (SUN_DEBUG != SunPass.DEBUG_NONE && sunWanted());
    }

    /** The sun pass has something to do this frame: Medium or High, a captured frame with a usable overworld light (or a sun debug view asked for). Flag checks only. */
    private static boolean sunWanted() {
        return sunFrameReady && Shaders.shadows() && VoxelFeed.wanted();
    }

    /**
     * Once per level frame (the level projection hook): captures the sky, weather, vanilla lightmap and fog values the sun pass needs and computes the light of this frame
     * ({@link SunModel}). Medium and High only, in dimensions with an overworld sky and sky light, and not while the camera is in a fluid (vanilla bakes that fog
     * into the colors); everything else leaves {@link #sunWanted} false so the image stays what vanilla draws.
     */
    public static void captureFrame(final GameRenderState state) {
        IceCeiling.frame();
        if (MetalShaders.lateCloudsPending()) {
            MetalShaders.cancelLateClouds();
            CLOUDS.invalidate();
        }
        sunFrameReady = false;
        skyTilt = false;
        boolean cloudsBefore = cloudsWanted;
        cloudsWanted = false;
        cloudsLoading = false;
        waterWanted = false;
        reflectWanted = false;
        waterUnder = false;
        skyWanted = false;
        skySuppressed = false;
        skyBeforeDh = false;
        lightPassReached = false;
        dhFades = 0;
        gradeOverworld = false;
        atmosWanted = false;
        if (!enabled()) {
            WaveSprites.clear();
            if (dhReady) {
                dhReady = false;
                MetalShaders.dhParams(null);
            }
            return;
        }
        boolean shadows = Shaders.shadows();
        ClientLevel level = Minecraft.getInstance().level;
        CameraRenderState camera = state.levelRenderState.cameraRenderState;
        SkyRenderState sky = state.levelRenderState.skyRenderState;
        LightmapRenderState lm = state.lightmapRenderState;
        if (level == null || camera == null || sky == null || camera.fogData == null) {
            WaveSprites.clear();
            return;
        }
        DimensionType dimension = level.dimensionType();
        boolean overworldSky = dimension.skybox() == DimensionType.Skybox.OVERWORLD && dimension.hasSkyLight();
        boolean atmospheric = camera.fogType == FogType.ATMOSPHERIC || camera.fogType == FogType.NONE;
        float partial = state.levelRenderState.worldPartialTicks;
        float rain = level.getRainLevel(partial);
        float thunder = level.getThunderLevel(partial);
        boolean lmOk = lm != null && lm.blockLightTint != null && lm.skyLightColor != null && lm.ambientColor != null && lm.nightVisionColor != null;
        // The sky renderer tilts the sun and moon sprites the same way the shadows are traced, whenever the sun pass can run (even at night, the moon follows too).
        skyTilt = shadows && atmospheric && overworldSky && lmOk && SunModel.TILT_DEGREES != 0.0;
        // Phase 6: the grading's time of day comes from the sun as the sky draws it; the analytic sky replaces vanilla's sky disc and sunrise fan (Low and up).
        gradeOverworld = overworldSky;
        gradeRain = rain;
        gradeThunder = thunder;
        // Waving Leaves (Low and up, when chosen): the wind block of this frame, on the real time clock; Off clears the flag and does nothing else.
        WaveSprites.update(animatedSeconds(), camera.pos.x, camera.pos.y, camera.pos.z, rain, thunder, partial);
        double tilt = skyTilt ? SunModel.TILT_DEGREES : 0.0;
        SunModel.direction(sky.sunAngle, tilt, SKY.sunDir);
        gradeSunElevation = SunModel.elevationOf(SKY.sunDir);
        if (Shaders.sky() && overworldSky && atmospheric && sky.skybox == DimensionType.Skybox.OVERWORLD && sky.skyColor != null && camera.fogData.color != null
            && !blindOrDark()) {
            fillSkyModel(sky, camera, rain, thunder, tilt);
            SKY.viewSky = ShadersIsolate.viewSky();
            SKY.compute();
            SKY.aurora = Aurora.update(level, camera.pos.x, camera.pos.y, camera.pos.z, gradeSunElevation, rain);
            SKY.auroraSeconds = animatedSeconds();
            SKY.rainbow = Rainbow.update(level, gradeSunElevation, rain);
            skyFogData = camera.fogData;
            skyWanted = true;
            // Phase 7: our clouds replace vanilla's (Medium and High, the vanilla cloud option not Off unless Distant Horizons disabled vanilla clouds, and a cloud
            // color that vanilla would draw). Vanilla skips its clouds when the color is transparent, so this frame's extracted color loses its alpha; the next extraction restores it.
            net.minecraft.client.renderer.state.level.LevelRenderState level0 = state.levelRenderState;
            if (Shaders.clouds() && (state.optionsRenderState.cloudStatus != net.minecraft.client.CloudStatus.OFF || DH_LOADED)
                && (level0.cloudColor >>> 24) != 0 && io.github.imcinq.puremetal.backend.MetalUpscaler.active() && cloudBackoff == 0) {
                if (MetalShaders.cloudsReady()) {
                    cloudsWanted = true;
                    cloudHeight = level0.cloudHeight;
                    cloudFogEnd = camera.fogData.renderDistanceEnd;
                    level0.cloudColor &= 0x00FFFFFF;
                } else {
                    cloudsLoading = MetalShaders.cloudsLoading();
                }
            }
        }
        if (cloudBackoff > 0) {
            cloudBackoff--;
        }
        if (!cloudsWanted) {
            if (!Shaders.clouds()) {
                releaseClouds(); // Low or Off, also when the clouds were already paused (one static check when nothing is allocated)
            } else if (cloudsBefore) {
                CLOUDS.invalidate(); // paused (vanilla option, dimension, fog type): the next cloud frame starts a new history
            }
        }
        if (camera.fogType != FogType.WATER) {
            surfaceSearched = false; // look again on the next dive
        }
        // Phase 9: under water the sky stays vanilla, but the water's slim pass (the marking and the underside's Snell's window) needs the sky model for its
        // hemisphere map: computed here, never staged for the light pass (the sky is not drawn).
        if (!skyWanted && Shaders.water() && io.github.imcinq.puremetal.backend.MetalUpscaler.active() && overworldSky && camera.fogType == FogType.WATER
            && sky.skybox == DimensionType.Skybox.OVERWORLD && sky.skyColor != null && camera.fogData.color != null && !blindOrDark()) {
            fillSkyModel(sky, camera, rain, thunder, tilt);
            SKY.viewSky = false;
            SKY.compute();
            SKY.aurora = 0.0;
            SKY.rainbow = 0.0;
            waterUnder = true;
            net.minecraft.client.multiplayer.ClientLevel waterLevel = net.minecraft.client.Minecraft.getInstance().level;
            WATER.exitX = WATER.exitY = WATER.exitZ = 0;
            if (waterLevel != null) {
                net.minecraft.world.level.material.FluidState fluid = waterLevel.getFluidState(net.minecraft.core.BlockPos.containing(camera.pos.x, camera.pos.y, camera.pos.z));
                WATER.flowing = !fluid.isEmpty() && !fluid.isSource();
                findSurface(waterLevel, camera);
                captureWaterExit(waterLevel, camera, fluid);
            }
        }
        // Phase 8: the water needs this frame's sky block (the analytic sky runs: overworld, not in a fluid, no blindness) and the temporal camera rule.
        if ((skyWanted || waterUnder) && Shaders.water() && io.github.imcinq.puremetal.backend.MetalUpscaler.active()) {
            waterWanted = true;
            waterPartial = partial;
            WATER.fog[0] = camera.fogData.environmentalStart;
            WATER.fog[1] = camera.fogData.environmentalEnd;
            WATER.fog[2] = camera.fogData.renderDistanceStart;
            WATER.fog[3] = camera.fogData.renderDistanceEnd;
            WATER.fogColor[0] = camera.fogData.color.x();
            WATER.fogColor[1] = camera.fogData.color.y();
            WATER.fogColor[2] = camera.fogData.color.z();
            WATER.fogColor[3] = camera.fogData.color.w();
            // vanilla's lightmap at full sky light (ambient or night vision, sky, darkness), the floor the water never goes under
            for (int i = 0; i < 3; i++) {
                double v = 1.0;
                if (lmOk) {
                    float[] amb = {lm.ambientColor.x(), lm.ambientColor.y(), lm.ambientColor.z()};
                    float[] nv = {lm.nightVisionColor.x(), lm.nightVisionColor.y(), lm.nightVisionColor.z()};
                    float[] sl = {lm.skyLightColor.x(), lm.skyLightColor.y(), lm.skyLightColor.z()};
                    v = Math.max(amb[i], nv[i] * lm.nightVisionEffectIntensity) + sl[i] * lm.skyFactor - lm.darknessEffectScale;
                }
                WATER.vanillaSky[i] = Math.max(0.0, Math.min(1.0, v));
            }
        } else if (!Shaders.water()) {
            releaseWater();
        }
        captureAtmosphere(level, camera, sky, dimension, overworldSky, rain, thunder);
        // Phase 9: dimensions without sky light (Nether, End) keep the GTAO: the sun pass runs with no sun and no ambient, where its relight is the AO alone.
        boolean aoOnly = !dimension.hasSkyLight() && Shaders.gtao();
        boolean dhOverworld = enabled() && overworldSky && atmospheric && sky.skybox == DimensionType.Skybox.OVERWORLD && !blindOrDark();
        boolean sunComputed = false;
        if (dhOverworld) {
            SUN_LIGHT.compute(sky.sunAngle, sky.moonAngle, sky.moonPhase.index(), rain, thunder, shadows);
            sunComputed = true;
        }
        stageDhParams(camera, dhOverworld, rain, thunder);
        captureReflections(camera, atmospheric, sunComputed && SUN_LIGHT.active, rain);
        if (!shadows || !atmospheric || !(overworldSky || aoOnly) || !lmOk) {
            return;
        }
        SunPass p = SUN_PASS;
        p.rain = aoOnly || Shaders.quality() < 2 ? 0.0F : rain;
        p.rainSeconds = p.rain > 0.0F ? (float)(animatedSeconds() % 1024.0) : 0.0F;
        if (aoOnly) {
            p.lightDir[0] = 0.0F;
            p.lightDir[1] = 1.0F;
            p.lightDir[2] = 0.0F;
            p.lightColor[0] = p.lightColor[1] = p.lightColor[2] = 0.0F;
            p.dayness = 0.0F;
            p.shadowFloor = 0.0F;
        } else {
            if (!sunComputed) {
                SUN_LIGHT.compute(sky.sunAngle, sky.moonAngle, sky.moonPhase.index(), rain, thunder);
            }
            if (!SUN_LIGHT.active && p.rain <= 0.0F && !MetalVoxels.hasColoredLight() && SUN_DEBUG == SunPass.DEBUG_NONE && !ShadersIsolate.viewActive()) {
                return;
            }
            for (int i = 0; i < 3; i++) {
                p.lightDir[i] = (float)SUN_LIGHT.dir[i];
                p.lightColor[i] = (float)SUN_LIGHT.color[i];
            }
            p.dayness = (float)SUN_LIGHT.dayness;
            p.shadowFloor = (float)SUN_LIGHT.shadowFloor;
        }
        set3(p.ambientColor, lm.ambientColor);
        p.skyFactor = lm.skyFactor;
        set3(p.skyLightColor, lm.skyLightColor);
        p.blockFactor = lm.blockFactor;
        set3(p.blockLightTint, lm.blockLightTint);
        p.brightness = lm.brightness;
        set3(p.nightVisionColor, lm.nightVisionColor);
        p.nightVisionFactor = lm.nightVisionEffectIntensity;
        p.darknessScale = lm.darknessEffectScale;
        p.bossDarkening = lm.bossOverlayWorldDarkening;
        for (int i = 0; i < 3; i++) {
            p.ambient[i] = aoOnly ? 0.0F : (float)SUN_LIGHT.ambient[i];
        }
        p.bounce = aoOnly ? 0.0F : (float)SUN_LIGHT.bounce;
        // Quality tiers (docs/SHADERS.md, Presets): Medium quarter resolution shadows, 12 taps; High half resolution, 12 taps (sharper, cheaper than
        // Ultra); Ultra half resolution, 16 taps. All 2 passes: with one, the soft edge of a leaf shadow shook as the camera moved. The AO is the high one from High up.
        int quality = Shaders.quality();
        boolean high = quality >= 2;
        p.divisor = high ? 2 : 4;
        p.taps = quality >= 3 ? 16 : 12;
        p.passes = 2;
        p.aoMode = !Shaders.gtao() ? SunPass.AO_OFF : high ? SunPass.AO_HIGH : SunPass.AO_MEDIUM;
        LeafMasks.fill(p.masks);
        p.fog[0] = camera.fogData.environmentalStart;
        p.fog[1] = camera.fogData.environmentalEnd;
        p.fog[2] = camera.fogData.renderDistanceStart;
        p.fog[3] = camera.fogData.renderDistanceEnd;
        p.fogAlpha = camera.fogData.color == null ? 1.0F : camera.fogData.color.w();
        if (camera.fogData.color != null) {
            p.fogColor[0] = camera.fogData.color.x();
            p.fogColor[1] = camera.fogData.color.y();
            p.fogColor[2] = camera.fogData.color.z();
        }
        // AO only: no trace and no contact shadows (there is no light to shadow); the relight with zero sun and ambient applies the AO to vanilla's own light.
        p.flags = aoOnly ? SunPass.FLAG_RELIGHT : SunPass.FLAG_TRACE | SunPass.FLAG_CONTACT | SunPass.FLAG_RELIGHT;
        p.debugMode = SUN_DEBUG;
        ShadersIsolate.apply(p);
        if (WaveSprites.ready()) {
            p.flags |= SunPass.FLAG_WAVING;
        }
        sunFrameReady = true;
    }

    /** True while the sky of this frame is drawn with the shadows' tilt (Medium and High, overworld sky): read by the sky renderer mixin. */
    private static boolean skyTilt;

    // ---- Phase 6: analytic sky (P1) and grading (P2b) --------------------------------------------------------------------------------------------------

    private static final SkyModel SKY = new SkyModel();
    private static final float[] SKY_VIEW_PROJECTION = new float[16];
    private static final float[] SKY_INVERSE = new float[16];
    /** The sky parameter block (direct, allocated on the first frame that draws the sky; never with Shaders Off). */
    private static java.nio.@Nullable ByteBuffer skyBlock;
    /** The analytic sky replaces vanilla's sky disc and sunrise fan this frame (captureFrame), and the sky renderer did leave them out (the mixin). */
    private static boolean skyWanted;
    private static boolean skySuppressed;
    /** The sky was already drawn this frame, under Distant Horizons' terrain: the light pass leaves it out. */
    private static boolean skyBeforeDh;
    /** The P1 hook ran this frame (then the sky is drawn, too late for {@link #skyBeforeDh(RenderPass)}). */
    private static boolean lightPassReached;
    private static net.minecraft.client.renderer.fog.@Nullable FogData skyFogData;
    private static boolean warnedSky;
    private static boolean loggedSky;
    private static boolean gradeOverworld;
    private static double gradeRain;
    private static double gradeThunder;
    private static double gradeSunElevation;
    private static final float[] GRADE = new float[SkyModel.GRADE_FLOATS];

    /**
     * Underwater, in lava and powder snow (fog type), with blindness or darkness, in the Nether and the End vanilla's sky stays (phase 9 draws the End sky and the
     * underwater and Nether looks in P2a instead). Logged once when the sky first runs.
     */
    private static boolean blindOrDark() {
        net.minecraft.world.entity.Entity e = Minecraft.getInstance().getCameraEntity();
        return e instanceof net.minecraft.world.entity.LivingEntity living
            && (living.hasEffect(net.minecraft.world.effect.MobEffects.BLINDNESS) || living.hasEffect(net.minecraft.world.effect.MobEffects.DARKNESS));
    }

    /** The sky renderer mixin asks: leave out vanilla's sky disc and sunrise fan this frame (the P1 sky draws them). One static check with Shaders Off. */
    public static boolean skyReplaceActive() {
        // The preset applies on every backend; only Pure Metal draws the replacement (OpenGL or Vulkan keep vanilla's sky).
        return skyWanted && enabled() && Shaders.sky() && io.github.imcinq.puremetal.backend.MetalUpscaler.active();
    }

    /** The sky renderer left the sky disc out this frame: P1 must draw the sky (even when no terrain was packed). */
    public static void noteSkySuppressed() {
        skySuppressed = true;
    }

    /** Stages the sky block for a world of the given size; false when the sky does not run this frame (the light pass then runs without it). */
    // ---- Phase 7: volumetric clouds and cloud shadows (P1, after the sun pass) ------------------------------------------------------------------------

    private static final CloudModel CLOUDS = new CloudModel();
    /** The level projection without the temporal jitter (vanilla's, with bobbing): the clouds are traced through the unjittered camera. */
    private static final float[] BASE_PROJECTION = new float[16];
    private static boolean haveBaseProjection;
    private static final double[] CLOUD_CAMERA = new double[3];
    /** Our clouds replace vanilla's this frame (captureFrame). */
    private static boolean cloudsWanted;
    /** Our clouds are on but still being built: Distant Horizons' stay hidden meanwhile, so they do not flash up in their place. */
    private static boolean cloudsLoading;
    private static boolean cloudsAllocated;
    private static double cloudHeight;
    private static double cloudFogEnd;
    /** The cloud parameter block (direct, allocated on the first cloud frame; never with Shaders Off or Low). */
    private static java.nio.@Nullable ByteBuffer cloudBlock;
    private static boolean loggedClouds;
    /** Frames left before vanilla's clouds are suppressed again after staged clouds were not drawn (a failed allocation: vanilla's draw meanwhile). */
    private static int cloudBackoff;
    private static boolean warnedClouds;
    /** -Dpuremetal.shadersDebug=clouds: the clouds alone over grey. */
    private static final boolean DEBUG_CLOUDS = "clouds".equals(System.getProperty("puremetal.shadersDebug"));
    private static final boolean DH_LOADED = detectDistantHorizons();

    private static boolean detectDistantHorizons() {
        try {
            Class.forName("com.seibel.distanthorizons.core.api.internal.ClientApi", false, ShaderPasses.class.getClassLoader());
            return true;
        } catch (ClassNotFoundException ignored) {
            return false;
        }
    }

    /** The level projection before the temporal jitter (the level projection hook, every frame). */
    public static void captureBaseProjection(final Matrix4f projection) {
        projection.get(BASE_PROJECTION);
        haveBaseProjection = true;
    }

    /** Stages the cloud block for a world of the given size (the sky block of this frame is staged); false when the clouds do not run this frame. */
    private static boolean prepareClouds(final int width, final int height) {
        java.nio.ByteBuffer sky = skyBlock;
        if (!cloudsWanted || sky == null || width <= 0 || height <= 0 || !haveBaseProjection || !cameraPosition(CLOUD_CAMERA)) {
            return false;
        }
        CloudModel m = CLOUDS;
        // The camera rule: the effective camera (rotation and position) with the projection before the jitter.
        EffectiveCamera.viewProjection(BASE_PROJECTION, VIEW_ROTATION, m.viewProjection);
        if (!EffectiveCamera.inverse(m.viewProjection, m.inverseViewProjection)) {
            return false;
        }
        m.high = Shaders.quality() >= 3;
        m.halfRes = Shaders.quality() >= 2;
        m.camX = CLOUD_CAMERA[0];
        m.camY = CLOUD_CAMERA[1];
        m.camZ = CLOUD_CAMERA[2];
        System.arraycopy(SKY.sunDir, 0, m.sunDir, 0, 3);
        System.arraycopy(SKY.moonDir, 0, m.moonDir, 0, 3);
        m.moonPhase = SKY.moonPhase;
        m.rain = gradeRain;
        m.thunder = gradeThunder;
        m.cloudHeight = cloudHeight;
        m.fogEnd = cloudFogEnd;
        m.fullWidth = width;
        m.fullHeight = height;
        m.generation = Shaders.generation();
        m.seconds = animatedSeconds();
        m.shadows = Shaders.cloudShadows() && sunFrameReady && SUN_LIGHT.active;
        System.arraycopy(SUN_LIGHT.dir, 0, m.shadowDir, 0, 3);
        m.shadowElevation = gradeSunElevation;
        m.debugMode = ShadersIsolate.viewCloudTransmittance() ? 2 : DEBUG_CLOUDS ? 1 : 0;
        m.compute();
        java.nio.ByteBuffer block = cloudBlock;
        if (block == null) {
            block = java.nio.ByteBuffer.allocateDirect(CloudModel.PARAM_BYTES).order(java.nio.ByteOrder.LITTLE_ENDIAN);
            cloudBlock = block;
        }
        boolean ok = m.fill(block) && MetalShaders.cloudParams(block, CloudModel.PARAM_BYTES, sky, SkyModel.PARAM_BYTES,
            m.camY >= m.cloudHeight && m.debugMode == 0);
        if (ok) {
            m.commit();
            cloudsAllocated = true;
        } else {
            m.invalidate();
        }
        return ok;
    }

    /** Logs the first cloud frame, warns once when staged clouds were not drawn (vanilla's were suppressed: no clouds that frame), and drops the history then. */
    private static void noteCloudResult(final boolean staged, final boolean drawn) {
        if (!staged) {
            return;
        }
        if (drawn && !loggedClouds) {
            loggedClouds = true;
            LOGGER.info("Pure Metal: shaders volumetric clouds active (trace {}x{} of {}x{})", CLOUDS.traceWidth, CLOUDS.traceHeight, CLOUDS.fullWidth,
                CLOUDS.fullHeight);
        }
        if (!drawn) {
            CLOUDS.invalidate();
            cloudBackoff = 240;
            if (!warnedClouds) {
                warnedClouds = true;
                LOGGER.warn("Pure Metal: the volumetric clouds were staged but not drawn this frame (logged once)");
            }
        }
    }

    /** Clouds turned off (preset, property or F3+K): frees the cloud targets and forgets the history. */
    private static void releaseClouds() {
        if (cloudsAllocated) {
            CLOUDS.invalidate();
            cloudsAllocated = false;
            MetalShaders.releaseClouds();
        }
    }

    // ---- Phase 9: haze, light shafts, bloom and the dimension looks (P2a, before the hand) ------------------------------------------------------------

    /** Created on the first Medium or High frame that wants an effect (a cold Off session never allocates it). */
    private static @Nullable AtmosModel atmos;
    /** The atmosphere pass runs this frame (captureFrame): Medium or High, a mode and at least one effect. */
    private static boolean atmosWanted;
    private static boolean atmosAllocated;
    private static java.nio.@Nullable ByteBuffer atmosBlock;
    private static boolean loggedAtmos;
    private static boolean warnedAtmos;
    /** Sky light at the camera, smoothed over frames (0..1): the haze weight of pixels without light data. */
    private static double cameraSky = 1.0;
    /** The level the smoothed camera sky light belongs to; null after a pause of the capture (re-seeded, not smoothed, on the next frame). */
    private static @Nullable ClientLevel cameraSkyLevel;

    private static boolean underwaterStaged;
    private static double waterSurfaceY = Double.NaN;
    private static boolean roofPending = true;
    private static boolean roofStaged;
    private static final OpenWater OPEN_WATER = new OpenWater();
    private static long openWaterAt;
    private static long openWaterSlot;
    private static boolean surfaceSearched;

    // A clipped face never writes a water mark. Supply only local exits to
    // air, independently of the basin height used by the lighting pass.
    private static void captureWaterExit(ClientLevel level, CameraRenderState camera, net.minecraft.world.level.material.FluidState fluid) {
        if (!fluid.is(net.minecraft.tags.FluidTags.WATER)) return;
        var pos = net.minecraft.core.BlockPos.containing(camera.pos.x, camera.pos.y, camera.pos.z);
        double x = camera.pos.x - pos.getX(), z = camera.pos.z - pos.getZ();
        double top = pos.getY() + fluid.getOwnHeight() - camera.pos.y;
        if (top >= -0.002 && top < 0.2 && level.getBlockState(pos.above()).isAir()) WATER.exitY = Math.max(0.00001, top);
        if (x < 0.2 && level.getBlockState(pos.west()).isAir()) WATER.exitX = -Math.max(0.00001, x);
        if (x > 0.8 && level.getBlockState(pos.east()).isAir()) WATER.exitX = 1 - x;
        if (z < 0.2 && level.getBlockState(pos.north()).isAir()) WATER.exitZ = -Math.max(0.00001, z);
        if (z > 0.8 && level.getBlockState(pos.south()).isAir()) WATER.exitZ = 1 - z;
        if (WATER.exitX != 0 || WATER.exitY != 0 || WATER.exitZ != 0)
            WATER.exitSky = Math.min(15, 1 + level.getBrightness(net.minecraft.world.level.LightLayer.SKY, pos));
    }

    /** Finds the water surface over the camera ({@link #waterSurfaceY}). The haze and the shaded water both need it, and either can be off. */
    private static void findSurface(final ClientLevel level, final CameraRenderState camera) {
        double y = camera.pos.y;
        int bx = (int)Math.floor(camera.pos.x), by = (int)Math.floor(y), bz = (int)Math.floor(camera.pos.z);
        // Only when the camera enters another block, and twice a second for blocks placed or broken around it.
        long at = net.minecraft.core.BlockPos.asLong(bx, by, bz), slot = level.getGameTime() / 10L;
        if (!surfaceSearched || at != openWaterAt || slot != openWaterSlot) {
            surfaceSearched = true;
            openWaterAt = at;
            openWaterSlot = slot;
            net.minecraft.core.BlockPos.MutableBlockPos pos = new net.minecraft.core.BlockPos.MutableBlockPos();
            OPEN_WATER.searchColumn(new OpenWater.Cells() {
                @Override
                public boolean water(final int cx, final int cy, final int cz) {
                    return level.getFluidState(pos.set(cx, cy, cz)).is(net.minecraft.tags.FluidTags.WATER);
                }

                @Override
                public int sky(final int cx, final int cy, final int cz) {
                    return level.getBrightness(net.minecraft.world.level.LightLayer.SKY, pos.set(cx, cy, cz));
                }
            }, bx, by, bz, level.getSeaLevel());
        }
        // Open sky over the water here or close by: that is the surface. Closed in, keep the last one found, or the sea level.
        if (OPEN_WATER.standaloneWall()) {
            // With no basin, anchor the wave phase to a fixed world height.
            waterSurfaceY = level.getSeaLevel() - 1.0 / 9.0;
        } else if (OPEN_WATER.open > 0.0 && (OPEN_WATER.top > by || OPEN_WATER.insideSheet())) {
            waterSurfaceY = OPEN_WATER.top - 1.0 / 9.0;
        } else if (OPEN_WATER.above > by && level.getBlockState(new net.minecraft.core.BlockPos(bx, OPEN_WATER.above, bz)).isAir()) {
            waterSurfaceY = OPEN_WATER.above - 1.0 / 9.0; // a pool in a cave
        } else if (!(waterSurfaceY > y && waterSurfaceY < y + 96.0)) {
            waterSurfaceY = level.getSeaLevel() > y ? level.getSeaLevel() - 1.0 / 9.0 : by + 2.0;
        }
    }

    /** Stages the roof map the sun shafts are blocked by. */
    private static void captureUnderwater(final ClientLevel level, final CameraRenderState camera, final AtmosModel m) {
        double x = camera.pos.x, y = camera.pos.y, z = camera.pos.z;
        int bx = (int)Math.floor(x), bz = (int)Math.floor(z);
        findSurface(level, camera);
        m.surfaceAbove = waterSurfaceY - y;
        // Crossing the adjacent lake height does not cross an interface
        // inside a sheet. Keep the beam phase, projection and roof map together.
        m.sheetSunScale = OPEN_WATER.insideSheet() ? 1.0 / Math.max(0.15, m.sunDir[1]) : 0.0;
        underwaterStaged &= m.underwaterRays == roofStaged; // rays switched on: fill the map at once, like on the first frame
        roofStaged = m.underwaterRays;
        if (!m.underwaterRays) {
            underwaterStaged = true;
            return;
        }
        roofPending |= WaterFloor.update(level, bx, bz, m.sunDir, waterSurfaceY, m.sheetSunScale, !underwaterStaged);
        // The shader subtracts the signed surface distance to recover camera Y, even inside a wall above the lake.
        roofPending = !MetalVoxels.stageUnderwater(WaterFloor.DATA, roofPending, bx, bz, (float)(x - bx), (float)(z - bz), (float)(y + m.surfaceAbove));
        underwaterStaged = true;
    }

    /**
     * Decides this frame's atmosphere: the dimension look (overworld, Nether, End, underwater), which effects run and their inputs. Lava, powder snow, blindness and
     * darkness keep vanilla's look (bloom alone stays in lava and powder snow). Medium and High only; Off and Low never get here with anything to do.
     */
    private static void captureAtmosphere(final ClientLevel level, final CameraRenderState camera, final SkyRenderState sky, final DimensionType dimension,
                                          final boolean overworldSky, final double rain, final double thunder) {
        boolean haze = Shaders.haze();
        boolean shafts = Shaders.shafts();
        boolean bloom = Shaders.bloom();
        if (!haze && !shafts && !bloom) {
            releaseAtmos();
            cameraSkyLevel = null;
            return;
        }
        if (blindOrDark()) {
            cameraSkyLevel = null;
            return;
        }
        AtmosModel m = atmos;
        if (m == null) {
            m = new AtmosModel();
            atmos = m;
        }
        FogType fogType = camera.fogType;
        boolean vanillaFog = fogType == FogType.LAVA || fogType == FogType.POWDER_SNOW;
        if (fogType == FogType.WATER) {
            m.mode = AtmosModel.MODE_UNDERWATER;
        } else if (sky.skybox == DimensionType.Skybox.END) {
            m.mode = AtmosModel.MODE_END;
        } else if (overworldSky) {
            m.mode = AtmosModel.MODE_OVERWORLD;
        } else {
            m.mode = AtmosModel.MODE_NETHER;
        }
        int flags = 0;
        if (haze && !vanillaFog) {
            flags |= AtmosModel.FLAG_HAZE;
            if (m.mode == AtmosModel.MODE_END) {
                flags |= AtmosModel.FLAG_END_SKY;
            }
        }
        if (shafts && !vanillaFog && m.mode == AtmosModel.MODE_OVERWORLD) {
            flags |= AtmosModel.FLAG_SHAFTS;
        }
        if (bloom) {
            flags |= AtmosModel.FLAG_BLOOM;
        }
        m.flags = flags;
        m.debugView = ShadersIsolate.viewBloom() ? AtmosModel.DEBUG_BLOOM : DEBUG_SHAFTS ? AtmosModel.DEBUG_SHAFTS : AtmosModel.DEBUG_NONE;
        m.high = Shaders.quality() >= 2;
        m.hazeLevel = AtmosModel.HAZE_LEVEL_DEFAULT;
        m.shaftTaps = Shaders.quality() >= 3 ? 12 : 8;
        m.rain = rain;
        m.thunder = thunder;
        System.arraycopy(SKY.sunDir, 0, m.sunDir, 0, 3);
        m.fog[0] = camera.fogData.environmentalStart;
        m.fog[1] = camera.fogData.environmentalEnd;
        m.fog[2] = camera.fogData.renderDistanceStart;
        m.fog[3] = camera.fogData.renderDistanceEnd;
        if (camera.fogData.color != null) {
            m.fogColor[0] = camera.fogData.color.x();
            m.fogColor[1] = camera.fogData.color.y();
            m.fogColor[2] = camera.fogData.color.z();
            m.fogColor[3] = camera.fogData.color.w();
        }
        m.camX = camera.pos.x;
        m.camY = camera.pos.y;
        m.camZ = camera.pos.z;
        int skyLight = level.getBrightness(net.minecraft.world.level.LightLayer.SKY, net.minecraft.core.BlockPos.containing(camera.pos.x, camera.pos.y, camera.pos.z));
        double skyNow = Math.max(0, Math.min(15, skyLight)) / 15.0;
        // Smoothed within one level; a new level (a dimension change) or a resumed capture starts from the current value.
        cameraSky = cameraSkyLevel == level ? cameraSky + (skyNow - cameraSky) * 0.08 : skyNow;
        cameraSkyLevel = level;
        m.cameraSky = cameraSky;
        // Sun shafts and caustics belong to the waves of the shaded surface: without it (Water Effects off) there are none.
        m.plainWater = !Shaders.water();
        m.underwaterRays = shafts && overworldSky && !m.plainWater;
        if (m.mode == AtmosModel.MODE_UNDERWATER) {
            captureUnderwater(level, camera, m);
        } else if (underwaterStaged) {
            underwaterStaged = false;
            MetalVoxels.stageUnderwater(null, false, 0, 0, 0.0F, 0.0F, 0.0F);
        }
        if (dhHazeDimension != level.dimension()) {
            resetDhHaze();
            dhHazeDimension = level.dimension();
        }
        long now = System.nanoTime();
        boolean lods = dhTerrainSeen && now - dhTerrainNanos < DH_TERRAIN_KEEP_NANOS;
        // About a second to change over, so terrain that starts or stops loading does not make the haze jump.
        double step = Math.max(0.0, Math.min(0.1, (now - lodLinkNanos) * 1.0e-9));
        lodLinkNanos = now;
        m.lodLink = lods ? Math.min(1.0, m.lodLink + step) : Math.max(0.0, m.lodLink - step);
        m.compute();
        atmosWanted = flags != 0;
    }

    /** Distant Horizons drew terrain this recently: nearby chunks use the haze they share with it (not per frame, or looking at the ground would change it). */
    private static final long DH_TERRAIN_KEEP_NANOS = 10_000_000_000L;
    private static final double[] LOD_HAZE = new double[3];
    private static boolean dhTerrainSeen;
    private static long dhTerrainNanos;
    private static long lodLinkNanos;
    private static net.minecraft.resources.@Nullable ResourceKey<net.minecraft.world.level.Level> dhHazeDimension;

    /** Another world or dimension: its haze starts without Distant Horizons terrain. */
    private static void resetDhHaze() {
        dhTerrainSeen = false;
        if (atmos != null) {
            atmos.lodLink = 0.0;
        }
    }

    /** Distant Horizons terrain is drawn with Pure Metal's shading this frame. */
    public static void noteDhTerrain() {
        dhTerrainSeen = true;
        dhTerrainNanos = System.nanoTime();
    }

    private static float dhFadeStart;
    private static float dhFadeEnd;
    private static int dhFades;

    /** Distant Horizons blends nearby chunks into its terrain between these distances now (once or twice a frame, its fade mode). */
    public static void noteDhFade(final float start, final float end) {
        dhFadeStart = start;
        dhFadeEnd = end;
        dhFades++;
    }

    private static volatile boolean dhReady;
    private static java.nio.@Nullable ByteBuffer dhBlock;

    /** True when Distant Horizons LOD terrain should draw with Pure Metal's shader variant this frame. */
    public static boolean dhReady() {
        return dhReady;
    }

    /** True when Pure Metal's volumetric clouds are active or loading and Distant Horizons' own blocky clouds should be suppressed. */
    public static boolean dhHideClouds() {
        // captureFrame stops running when Shaders is Off, so the flags alone would stay true: gate them on the current setting too.
        return (cloudsWanted || cloudsLoading) && Shaders.clouds();
    }

    /** Distant Horizons is compositing its terrain: our clouds need its depth, or they draw over its hills. {@code viewProjection}: column-major, camera-relative. */
    public static void dhTerrainDepth(final com.mojang.renderpearl.api.textures.GpuTextureView depth, final float[] viewProjection) {
        if (!cloudsWanted) {
            return;
        }
        new Matrix4f().set(new org.joml.Matrix4d(new Matrix4f().set(viewProjection)).invert()).get(0, DH_INVERSE);
        MetalShaders.cloudDistantHorizons(depth, DH_INVERSE);
    }

    private static final java.nio.ByteBuffer DH_INVERSE = java.nio.ByteBuffer.allocateDirect(64).order(java.nio.ByteOrder.LITTLE_ENDIAN);

    private static void stageDhParams(final CameraRenderState camera, final boolean active, final double rain, final double thunder) {
        if (!active || camera.fogData == null || camera.fogData.color == null) {
            if (dhReady) {
                dhReady = false;
                MetalShaders.dhParams(null);
            }
            return;
        }
        java.nio.ByteBuffer b = dhBlock;
        if (b == null) {
            b = java.nio.ByteBuffer.allocateDirect(DhShaderPatch.PARAM_FLOATS * 4).order(java.nio.ByteOrder.LITTLE_ENDIAN);
            dhBlock = b;
        }
        b.clear();
        // 0: sunDir (xyz), dayness (w)
        b.putFloat((float) SUN_LIGHT.dir[0]).putFloat((float) SUN_LIGHT.dir[1]).putFloat((float) SUN_LIGHT.dir[2]).putFloat((float) SUN_LIGHT.dayness);
        // 1: sunCol (xyz, sRGB scale matching pm_sh_sun_relight_fs), shadowFloor (w)
        b.putFloat((float) SUN_LIGHT.color[0]).putFloat((float) SUN_LIGHT.color[1]).putFloat((float) SUN_LIGHT.color[2]).putFloat((float) SUN_LIGHT.shadowFloor);
        // 2: ambCol (xyz, sRGB scale matching pm_sh_sun_relight_fs), bounce (w)
        b.putFloat((float) SUN_LIGHT.ambient[0]).putFloat((float) SUN_LIGHT.ambient[1]).putFloat((float) SUN_LIGHT.ambient[2]).putFloat((float) SUN_LIGHT.bounce);
        // 3: horizonCol (sRGB vanilla fog / horizon sky color), clearness (w)
        double rr = Math.max(0.0, Math.min(1.0, rain));
        // With the haze on for nearby chunks, the LODs get the same one: color, density and glow come from its model.
        AtmosModel near = atmosWanted && Shaders.haze() && atmos != null && atmos.mode == AtmosModel.MODE_OVERWORLD ? atmos : null;
        if (near != null) {
            near.overworldHazeColor(LOD_HAZE);
            b.putFloat((float) LOD_HAZE[0]).putFloat((float) LOD_HAZE[1]).putFloat((float) LOD_HAZE[2]);
        } else {
            b.putFloat(camera.fogData.color.x()).putFloat(camera.fogData.color.y()).putFloat(camera.fogData.color.z());
        }
        b.putFloat((float) (1.0 - 0.7 * rr));
        // 4: glowCol (sun forward glow), invFogEnd (w)
        double gs = AtmosModel.GLOW_STRENGTH * (1.0 - 0.8 * rr);
        double fogEnd = Math.max(camera.fogData.renderDistanceEnd, 64.0);
        if (near != null) {
            near.overworldGlow(LOD_HAZE);
            b.putFloat((float) LOD_HAZE[0]).putFloat((float) LOD_HAZE[1]).putFloat((float) LOD_HAZE[2]);
        } else {
            b.putFloat((float) (SUN_LIGHT.color[0] * gs)).putFloat((float) (SUN_LIGHT.color[1] * gs)).putFloat((float) (SUN_LIGHT.color[2] * gs));
        }
        b.putFloat((float) (1.0 / fogEnd));
        // 5: camX (wrapped), camZ (wrapped), animated time (s), fogEnd
        double cx = camera.pos.x;
        double cz = camera.pos.z;
        b.putFloat((float) (cx - Math.floor(cx / 1024.0) * 1024.0))
         .putFloat((float) (cz - Math.floor(cz / 1024.0) * 1024.0))
         .putFloat((float) animatedSeconds())
         .putFloat((float) fogEnd);
        // 6: skyCol (sRGB zenith sky color for DH water reflection), waterOn flag (w)
        b.putFloat((float) SKY.zenith[0]).putFloat((float) SKY.zenith[1]).putFloat((float) SKY.zenith[2]).putFloat(Shaders.water() ? 1.0F : 0.0F);
        // 7: LOD distance haze by preset: rate (per block), cap, desaturation
        int q = Shaders.quality();
        float hazeRate = q >= 3 ? 1.0F / 700.0F : q == 2 ? 1.0F / 850.0F : 1.0F / 1000.0F;
        float hazeCap = q >= 3 ? 0.68F : q == 2 ? 0.60F : 0.50F;
        float hazeDesat = q >= 3 ? 0.40F : q == 2 ? 0.35F : 0.30F;
        if (near != null) {
            b.putFloat((float) near.lodHazeDensity()).putFloat(0.85F).putFloat(0.0F).putFloat(1.0F);
        } else {
            b.putFloat(hazeRate).putFloat(hazeCap).putFloat(hazeDesat).putFloat(0.0F);
        }
        b.flip();
        dhReady = MetalShaders.dhParams(b);
    }

    /** -Dpuremetal.shadersDebug=shafts: the shaft visibility alone (white = open sky toward the sun). */
    private static final boolean DEBUG_SHAFTS = "shafts".equals(System.getProperty("puremetal.shadersDebug"));

    /**
     * P2a (GameRenderer, before the hand; the Temporal prepare hook): haze, shafts, bloom and the dimension looks over the RGBA16F world of {@code main}. Does
     * nothing unless captureFrame asked for it and the HDR world target is in place. One static check with Shaders Off.
     */
    public static void atmosphere(final com.mojang.blaze3d.pipeline.RenderTarget main) {
        if (!enabled()) {
            if (MetalShaders.lateCloudsPending()) {
                MetalShaders.cancelLateClouds();
                CLOUDS.invalidate();
            }
            return;
        }
        // After classic or OIT transparency, before the hand clears world depth.
        // Run even with glow off and on non-HDR targets.
        if (MetalShaders.lateCloudsPending()) {
            noteCloudResult(true, MetalShaders.finishLateClouds(main.getColorTextureView(), main.getDepthTextureView()));
        }
        if (!atmosWanted) {
            return;
        }
        atmosWanted = false;
        if (!WorldHdr.active()) {
            return;
        }
        GpuTextureView color = main.getColorTextureView();
        GpuTextureView depth = main.getDepthTextureView();
        if (color == null || depth == null) {
            return;
        }
        AtmosModel m = atmos;
        if (m == null) {
            return;
        }
        if (!effectiveViewProjection(m.viewProjection) || !EffectiveCamera.inverse(m.viewProjection, m.inverseViewProjection)) {
            return;
        }
        m.width = color.getWidth(0);
        m.height = color.getHeight(0);
        m.projectionY = LEVEL_PROJECTION[5];
        m.seconds = animatedSeconds();
        m.fadeStart = dhFadeStart;
        m.fadeEnd = dhFadeEnd;
        m.fades = dhReady ? dhFades : 0;
        java.nio.ByteBuffer block = atmosBlock;
        if (block == null) {
            block = java.nio.ByteBuffer.allocateDirect(AtmosModel.PARAM_BYTES).order(java.nio.ByteOrder.LITTLE_ENDIAN);
            atmosBlock = block;
        }
        if (!m.fill(block)) {
            return;
        }
        // Set before the call: a native failure after the targets were made (a pipeline, an encoder) still leaves them to free.
        atmosAllocated = true;
        int done = MetalShaders.atmosphere(color, depth, block, AtmosModel.PARAM_BYTES);
        if (done != 0 && !loggedAtmos) {
            loggedAtmos = true;
            LOGGER.info("Pure Metal: shaders atmosphere active ({}x{}, haze {}, shafts {}, bloom {})", m.width, m.height, (done & 1) != 0, (done & 2) != 0,
                (done & 4) != 0);
        }
        if (done == 0 && !warnedAtmos) {
            warnedAtmos = true;
            LOGGER.warn("Pure Metal: the shaders atmosphere pass (haze, shafts, bloom) could not run this frame (logged once)");
        }
    }

    /** Haze, shafts and bloom all off (preset, properties, F3+K): frees the bloom and shaft targets. One static check when nothing is allocated. */
    private static void releaseAtmos() {
        if (atmosAllocated) {
            atmosAllocated = false;
            MetalShaders.releaseAtmos();
        }
    }

    // ---- Phase 8: water (T in the translucent terrain draws, P1 prep, P1.5 in the world pass) --------------------------------------------------------

    private static final WaterModel WATER = new WaterModel();
    private static final double[] WATER_CAMERA = new double[3];
    /** The water runs this frame (captureFrame): Medium or High, the analytic sky staged, temporal camera rule. */
    private static boolean waterWanted;
    private static float waterPartial;
    /** Phase 9: this frame's water is the slim under water pass (captureFrame). */
    private static boolean waterUnder;
    private static boolean waterAllocated;
    private static java.nio.@Nullable ByteBuffer waterBlock;
    /**
     * The water window (render thread only): open from the P1 prep to P1.5, while terrain pipelines draw through their water mark variant. Variants that
     * discard (OIT stages) are used only when armed, decided once per frame as the window opens (openWaterWindow): the previous OIT frame had no miss and
     * shaded, every discarding variant requested so far is built and this frame's P1.5 shading pipelines exist. So one frame never mixes discarded and
     * vanilla water inside the OIT stages, and discarded water is always shaded (the first frames, while the variants build on a worker, stay vanilla).
     */
    private static boolean waterOpen;
    private static boolean waterOit;
    private static boolean waterArmed;
    /** The last OIT frame drew every discarding candidate through its variant and shaded P1.5: the next one may arm (if waterOitReady holds then). */
    private static boolean waterArmNext;
    private static boolean waterDiscardMiss;
    /** Water diagnostics (a window of frames): OIT frames with the window open, of those armed, vanilla fallbacks by reason, and the camera height range. */
    private static int diagFrames, diagArmed, diagNotNext, diagNotReady, diagMiss, diagUnshaded, diagAbandoned;
    private static double diagYMin = 1.0e9, diagYMax = -1.0e9;
    private static long diagLastNanos;
    /** With -Dpuremetal.shadersDebug: frames with water on screen, of those without this frame's clouds (the hemisphere map then has none), cloud base and camera y seen. */
    private static int diagWaterFrames, diagNoClouds;
    private static double diagCloudBase;
    private static boolean loggedWater;
    private static boolean warnedWater;
    /** -Dpuremetal.shadersDebug=water: the mark view (green: marked water, tinted by its sky light). */
    private static final boolean DEBUG_WATER = "water".equals(System.getProperty("puremetal.shadersDebug"));

    /** Stages the water block for a world of the given size (the sky block of this frame is staged); false when the water does not run this frame. */
    private static boolean prepareWater(final int width, final int height, final boolean oit) {
        java.nio.ByteBuffer sky = skyBlock;
        if (!waterWanted || sky == null || width <= 0 || height <= 0 || !haveBaseProjection || !cameraPosition(WATER_CAMERA)) {
            return false;
        }
        WaterModel m = WATER;
        // The camera rule: the effective (jittered) view-projection the level drew with, so the water's depth matches the terrain's exactly.
        if (!effectiveViewProjection(m.viewProjection) || !EffectiveCamera.inverse(m.viewProjection, m.inverseViewProjection)) {
            return false;
        }
        if (!waterSprites(m)) {
            return false;
        }
        m.projectionY = BASE_PROJECTION[5];
        m.width = width;
        m.height = height;
        m.camX = WATER_CAMERA[0];
        m.camY = WATER_CAMERA[1];
        m.camZ = WATER_CAMERA[2];
        System.arraycopy(SKY.sunDir, 0, m.sunDir, 0, 3);
        System.arraycopy(SKY.moonDir, 0, m.moonDir, 0, 3);
        m.moonPhase = SKY.moonPhase;
        m.rain = gradeRain;
        m.thunder = gradeThunder;
        m.seconds = animatedSeconds();
        m.high = Shaders.waterSsr() && !waterUnder;
        m.ssrHalf = Shaders.quality() < 3;
        m.under = waterUnder;
        m.lakeWall = waterUnder && OPEN_WATER.hasWall();
        m.insideSheet = waterUnder && OPEN_WATER.insideSheet();
        m.followDay = Shaders.haze();
        double above = waterSurfaceY - m.camY;
        m.surfaceAbove = above > 0.05 && !OPEN_WATER.standaloneWall() ? above : 0.05; // also before the first search (NaN)
        ClientLevel level = Minecraft.getInstance().level;
        if (level != null && Shaders.waterRipples() && !ShaderCostBench.ENABLED) {
            WaterRippleFeed.update(level, m.camX, m.camY, m.camZ, waterPartial, Shaders.quality() >= 3);
        } else {
            WaterRippleFeed.stop(true);
        }
        int view = ShadersIsolate.waterView();
        m.debugView = view != 0 ? view : DEBUG_WATER ? 1 : 0;
        m.compute();
        java.nio.ByteBuffer block = waterBlock;
        if (block == null) {
            block = java.nio.ByteBuffer.allocateDirect(WaterModel.PARAM_BYTES).order(java.nio.ByteOrder.LITTLE_ENDIAN);
            waterBlock = block;
        }
        boolean ok = m.fill(block) && MetalShaders.waterParams(block, WaterModel.PARAM_BYTES, sky, SkyModel.PARAM_BYTES);
        if (ok) {
            waterAllocated = true;
        }
        return ok;
    }

    /** The atlas rectangles of the still, flowing and overlay water sprites (the ones the terrain draws water with). */
    private static boolean waterSprites(final WaterModel m) {
        net.minecraft.client.renderer.block.FluidStateModelSet set = Minecraft.getInstance().getModelManager().getFluidStateModelSet();
        net.minecraft.client.renderer.block.FluidModel model = set == null ? null
            : set.get(net.minecraft.world.level.material.Fluids.WATER.defaultFluidState());
        if (model == null) {
            return false;
        }
        return rect(model.stillMaterial(), m.still) && rect(model.flowingMaterial(), m.flow) && rect(model.overlayMaterial(), m.over);
    }

    private static boolean rect(final net.minecraft.client.resources.model.sprite.Material.@Nullable Baked material, final float[] out) {
        net.minecraft.client.renderer.texture.TextureAtlasSprite sprite = material == null ? null : material.sprite();
        if (sprite == null) {
            return false;
        }
        out[0] = sprite.getU0();
        out[1] = sprite.getV0();
        out[2] = sprite.getU1();
        out[3] = sprite.getV1();
        return true;
    }

    /** After the P1 step: opens the water window when the water was prepared. */
    private static void openWaterWindow(final boolean staged, final boolean oit) {
        waterOpen = staged && MetalShaders.waterReady();
        waterOit = oit;
        waterDiscardMiss = false;
        // OIT: one discard decision for all stages of this frame, frozen here: the last OIT frame had no miss and shaded, every discarding variant drawn so
        // far is built now, and this frame's P1.5 pipelines and depth state exist (a discarded water is always shaded)
        boolean ready = waterOpen && oit && MetalShaders.waterOitReady();
        waterArmed = waterOpen && oit && waterArmNext && ready;
        if (waterOpen && oit) {
            diagFrames++;
            diagArmed += waterArmed ? 1 : 0;
            diagNotNext += waterArmNext ? 0 : 1;
            diagNotReady += ready ? 0 : 1;
            diagYMin = Math.min(diagYMin, WATER.camY);
            diagYMax = Math.max(diagYMax, WATER.camY);
        }
        if (waterOpen && ShadersIsolate.ENABLED) {
            diagWaterFrames++;
            diagNoClouds += (MetalShaders.cloudsDrawn() || MetalShaders.lateCloudsPending()) ? 0 : 1;
            diagCloudBase = cloudHeight;
        }
        if (waterOpen && !loggedWater) {
            loggedWater = true;
            LOGGER.info("Pure Metal: shaders water active ({}{})", Shaders.waterSsr() ? "with SSR" : "without SSR", oit ? ", OIT" : "");
        }
        if (staged && !waterOpen && !warnedWater) {
            warnedWater = true;
            LOGGER.warn("Pure Metal: the shaders water was staged but could not be prepared this frame; the water stays vanilla (logged once)");
        }
    }

    /** One static boolean read: false whenever the water is off (the window only opens after a successful P1 prep). */
    public static boolean waterWindowOpen() {
        return waterOpen;
    }

    /** Classic path: the translucent features drew (players are the one translucent entity model); the water's snapshot was taken before them. */
    public static void waterFeatures(final RenderPass pass) {
        if (waterOpen && !waterOit && pass instanceof FrontendRenderPassAccessor accessor) {
            MetalShaders.waterFeatures(accessor.puremetal$backend());
        }
    }

    public static boolean waterUnderwater() {
        return waterUnder;
    }

    /** A pipeline's water variant is ready: may it draw? Marking only variants always; discarding (OIT) ones once armed. */
    public static boolean waterUse(final boolean discards) {
        return !discards || waterArmed;
    }

    /** A water candidate drew without its variant (not built yet, or not armed, or the binding failed). */
    public static void noteWaterMiss(final boolean discards, final boolean ready) {
        if (discards && !ready) {
            waterDiscardMiss = true;
        }
    }

    /**
     * P1.5 (classic: after the translucent terrain, in the same pass; OIT: first thing in the composite pass). Closes the window and shades the water. The
     * OIT path arms the discarding variants for the next frame when every one of them was ready in this one.
     */
    public static void waterPass(final RenderPass pass, final boolean oit) {
        if (!waterOpen || oit != waterOit) {
            return;
        }
        waterOpen = false;
        // classic: the reactive alpha clear (RenderScale.afterTranslucentTerrain) ran right before this, in this frame
        boolean shaded = pass instanceof FrontendRenderPassAccessor accessor
            && MetalShaders.waterInPass(accessor.puremetal$backend(), !oit && io.github.imcinq.puremetal.scale.TemporalUpscaler.reactiveMarked(), oit && waterArmed);
        if (oit) {
            waterArmNext = !waterDiscardMiss && shaded;
            waterArmed = false;
            diagMiss += waterDiscardMiss ? 1 : 0;
            diagUnshaded += shaded ? 0 : 1;
            logWaterDiagnostics();
        }
    }

    /**
     * One line per second, only when some OIT frame in the window drew vanilla water (not armed): which condition held it back (the previous frame had a miss or
     * did not shade, the pipelines were not ready, P1.5 never ran) and the camera height range, to tie a visible colour flip to the arming state.
     */
    private static void logWaterDiagnostics() {
        long now = System.nanoTime();
        if (diagLastNanos == 0L) {
            diagLastNanos = now;
        }
        if (now - diagLastNanos < 1_000_000_000L) {
            return;
        }
        if (ShadersIsolate.ENABLED && diagWaterFrames > 0) {
            LOGGER.info("Pure Metal: water body inputs, last second: {} frames with water, clouds missing from the hemisphere map in {}; camera y {} to {}, cloud base {}, hemisphere sky origin y at most {}",
                diagWaterFrames, diagNoClouds, (int)diagYMin, (int)diagYMax, (int)diagCloudBase, (int)(diagCloudBase - 64.0));
        }
        diagWaterFrames = diagNoClouds = 0;
        if (diagArmed < diagFrames) {
            LOGGER.info("Pure Metal: water arming, last second: {} OIT frames, {} armed, vanilla water in {} (previous frame missed or unshaded {}, pipelines not ready {}); misses {}, unshaded {}, P1.5 skipped {}; camera y {} to {}",
                diagFrames, diagArmed, diagFrames - diagArmed, diagNotNext, diagNotReady, diagMiss, diagUnshaded, diagAbandoned,
                (int)diagYMin, (int)diagYMax);
        }
        diagFrames = diagArmed = diagNotNext = diagNotReady = diagMiss = diagUnshaded = diagAbandoned = 0;
        diagYMin = 1.0e9;
        diagYMax = -1.0e9;
        diagLastNanos = now;
    }

    /** Water turned off (preset, property, F3+K) or Shaders off: frees the water targets. One static check when nothing is allocated. */
    private static void releaseWater() {
        WaterRippleFeed.stop(true);
        waterOpen = false;
        waterArmed = false;
        waterArmNext = false;
        if (waterAllocated) {
            waterAllocated = false;
            MetalShaders.releaseWater();
        }
    }

    /** The sky model's inputs of this frame (vanilla's sky state; the fog color is set where the block is filled). */
    private static void fillSkyModel(final SkyRenderState sky, final CameraRenderState camera, final double rain, final double thunder, final double tilt) {
        SkyModel m = SKY;
        SunModel.direction(sky.moonAngle, tilt, m.moonDir);
        m.moonPhase = sky.moonPhase == null ? 0 : sky.moonPhase.index();
        m.rain = rain;
        m.thunder = thunder;
        m.skyColor[0] = sky.skyColor.x();
        m.skyColor[1] = sky.skyColor.y();
        m.skyColor[2] = sky.skyColor.z();
        org.joml.Vector4fc sr = sky.sunriseAndSunsetColor;
        m.sunriseColor[0] = sr == null ? 0.0 : sr.x();
        m.sunriseColor[1] = sr == null ? 0.0 : sr.y();
        m.sunriseColor[2] = sr == null ? 0.0 : sr.z();
        m.sunriseColor[3] = sr == null ? 0.0 : sr.w();
        m.skyEnd = camera.fogData.skyEnd;
    }

    /**
     * Phase 9, under water: fills the sky block for the water's hemisphere map only (not staged for the light pass: the sky stays vanilla). Vanilla's fog color
     * is the water's there, so the air's horizon color is approximated from the sky color (x 1.25, clamped).
     */
    private static boolean prepareUnderwaterSky(final int width, final int height) {
        if (!waterUnder || width <= 0 || height <= 0 || !effectiveViewProjection(SKY_VIEW_PROJECTION) || !EffectiveCamera.inverse(SKY_VIEW_PROJECTION, SKY_INVERSE)) {
            return false;
        }
        for (int i = 0; i < 3; i++) {
            SKY.fogColor[i] = Math.min(1.0, SKY.skyColor[i] * 1.25);
        }
        java.nio.ByteBuffer block = skyBlock;
        if (block == null) {
            block = java.nio.ByteBuffer.allocateDirect(SkyModel.PARAM_BYTES).order(java.nio.ByteOrder.LITTLE_ENDIAN);
            skyBlock = block;
        }
        return SKY.fill(block, SKY_INVERSE, width, height);
    }

    private static boolean prepareSky(final int width, final int height) {
        if (!skySuppressed || !Shaders.sky() || width <= 0 || height <= 0 || !effectiveViewProjection(SKY_VIEW_PROJECTION)
            || !EffectiveCamera.inverse(SKY_VIEW_PROJECTION, SKY_INVERSE)) {
            return false;
        }
        net.minecraft.client.renderer.fog.FogData fog = skyFogData;
        if (fog == null || fog.color == null) {
            return false;
        }
        // The world's clear color is the fog color handed to LevelRenderer.render (the same FogData), read here when it is final.
        SKY.fogColor[0] = fog.color.x();
        SKY.fogColor[1] = fog.color.y();
        SKY.fogColor[2] = fog.color.z();
        java.nio.ByteBuffer block = skyBlock;
        if (block == null) {
            block = java.nio.ByteBuffer.allocateDirect(SkyModel.PARAM_BYTES).order(java.nio.ByteOrder.LITTLE_ENDIAN);
            skyBlock = block;
        }
        boolean ok = SKY.fill(block, SKY_INVERSE, width, height) && MetalShaders.skyParams(block, SkyModel.PARAM_BYTES);
        if (ok && !loggedSky) {
            loggedSky = true;
            LOGGER.info("Pure Metal: shaders analytic sky active ({}x{}); vanilla's sky stays underwater, in lava and powder snow, with blindness or darkness, and in the Nether and the End",
                width, height);
        }
        return ok;
    }

    /**
     * Distant Horizons is about to draw its terrain into the world: draws the sky first. {@code pass}: the open world pass (classic transparency), or null when none
     * is open (OIT). When it cannot be drawn here, the light pass draws it as it does without Distant Horizons.
     */
    public static void skyBeforeDh(final @Nullable RenderPass pass) {
        if (!enabled() || skyBeforeDh || lightPassReached || !skySuppressed || SKY.viewSky) {
            return;
        }
        if (pass != null) {
            long size = pass instanceof FrontendRenderPassAccessor sized ? MetalShaders.passSize(sized.puremetal$backend()) : 0L;
            skyBeforeDh = size != 0L && prepareSky((int)(size >>> 32), (int)(size & 0xFFFFFFFFL))
                && MetalShaders.skyInPass(((FrontendRenderPassAccessor)pass).puremetal$backend(), 2 | 8);
            return;
        }
        com.mojang.blaze3d.pipeline.RenderTarget main = Minecraft.getInstance().gameRenderer.mainRenderTarget();
        GpuTextureView color = main.getColorTextureView();
        GpuTextureView depth = main.getDepthTextureView();
        skyBeforeDh = color != null && depth != null && prepareSky(depth.getWidth(0), depth.getHeight(0)) && MetalShaders.skyStandalone(color, depth);
    }

    /** Light pass flags with the sky bits when the sky block was staged and the sky is not drawn yet. */
    private static int skyFlags(final boolean staged) {
        return staged && !skyBeforeDh ? 2 | (SKY.viewSky ? 4 : 0) : 0;
    }

    private static void noteSkyResult(final boolean staged, final boolean done) {
        if (staged && !done && !warnedSky) {
            warnedSky = true;
            LOGGER.warn("Pure Metal: the shaders sky could not be drawn this frame (the light pass did not run); the sky shows the fog color only (logged once)");
        }
    }

    public static boolean skyTiltActive() {
        // captureFrame stops running when Shaders is Off, so the flag alone would stay true: gate it on the current preset too.
        return skyTilt && Shaders.shadows();
    }

    private static void set3(final float[] out, final org.joml.Vector3fc v) {
        out[0] = v.x();
        out[1] = v.y();
        out[2] = v.z();
    }

    /**
     * Fills the voxel block and the sun block for a world of the given size (camera rule: only the effective view-projection and the camera position); false when
     * something is missing (volume not ready, no camera, singular matrix): the frame then keeps vanilla's image.
     */
    private static boolean prepareSun(final int width, final int height) {
        if (!VoxelFeed.debugReady() || !VoxelFeed.debugWindow(VoxelDebugData.WINDOW) || !cameraPosition(SUN_CAMERA) || !effectiveViewProjection(SUN_VIEW_PROJECTION)) {
            return false;
        }
        java.nio.ByteBuffer vox = MetalVoxels.debugParams();
        java.nio.ByteBuffer sunBlock = MetalVoxels.sunParams();
        if (vox == null || sunBlock == null
            || !VoxelDebug.fill(vox, SUN_VIEW_PROJECTION, SUN_CAMERA[0], SUN_CAMERA[1], SUN_CAMERA[2], width, height, 0, VoxelDebugData.WINDOW, VoxelDebugData.BOX_TABLE)) {
            return false;
        }
        SunPass p = SUN_PASS;
        System.arraycopy(SUN_VIEW_PROJECTION, 0, p.viewProjection, 0, 16);
        if (!EffectiveCamera.inverse(SUN_VIEW_PROJECTION, p.inverseViewProjection)) {
            return false;
        }
        p.width = width;
        p.height = height;
        p.pixelsPerUnit = 0.5F * height * Math.abs(LEVEL_PROJECTION[5]);
        p.heightMinX = VoxelDebugData.WINDOW[0] - 128;
        p.heightMinZ = VoxelDebugData.WINDOW[2] - 128;
        p.heightValid = true;
        int top = io.github.imcinq.puremetal.visual.voxel.VoxelFeed.topY();
        p.heightTop = top <= 0 ? 384 : Math.min(384, top + 2);
        int htop = io.github.imcinq.puremetal.visual.voxel.VoxelFeed.heightTopY();
        p.heightmapTop = htop <= 0 ? 384 : Math.min(4096, htop + 2);
        // The MetalFX Temporal jitter of this frame: read here, after the level projection was captured (earlier in the frame it is still 0, and the
        // trace then never removed the jitter: Temporal shadows popped at some jitter phases even with a still camera).
        p.jitterClipX = io.github.imcinq.puremetal.scale.TemporalUpscaler.levelJitterClipX();
        p.jitterClipY = io.github.imcinq.puremetal.scale.TemporalUpscaler.levelJitterClipY();
        boolean ok = p.fill(sunBlock);
        sunAllocated |= ok;
        if (ok && !loggedSun) {
            loggedSun = true;
            LOGGER.info("Pure Metal: shaders sun pass active ({}x{}, {})", width, height, SUN_LIGHT.moon ? "moon" : "sun");
        }
        return ok;
    }

    /**
     * The camera of this frame's level draw: position and view rotation (vanilla's own matrices from the extracted camera state). Called where the
     * level projection is captured. Read-only; Shaders Off never gets here.
     */
    public static void captureCamera(final CameraRenderState camera) {
        if (!enabled()) {
            return;
        }
        camera.viewRotationMatrix.get(VIEW_ROTATION);
        cameraX = camera.pos.x;
        cameraY = camera.pos.y;
        cameraZ = camera.pos.z;
        haveCamera = true;
    }

    /**
     * The effective camera-relative view-projection of the level draw (the uploaded projection with bobbing, hurt tilt, nausea and jitter, times the view
     * rotation), the one matrix every pass must use to reconstruct world positions together with {@link #cameraPosition}. False before the first capture.
     */
    public static boolean effectiveViewProjection(final float[] out) {
        if (!haveCamera || levelProjectionFrame == 0) {
            return false;
        }
        EffectiveCamera.viewProjection(LEVEL_PROJECTION, VIEW_ROTATION, out);
        return true;
    }

    /** The camera position of the level draw (world, double precision) into out[0..2]; false before the first capture. */
    public static boolean cameraPosition(final double[] out) {
        if (!haveCamera) {
            return false;
        }
        out[0] = cameraX;
        out[1] = cameraY;
        out[2] = cameraZ;
        return true;
    }

    // ---- Reflective Materials (P1, after the sun pass) ----------------------------------------------------------------------------------------------

    private static final ReflectionModel REFLECTION = new ReflectionModel();
    private static final double[] REFLECT_CAMERA = new double[3];
    private static java.nio.@Nullable ByteBuffer reflectBlock;
    /** This frame may draw reflections (captureFrame): the option is on, a reflective block is loaded nearby, the camera is not in a fluid or blinded. */
    private static boolean reflectWanted;

    private static void captureReflections(final CameraRenderState camera, final boolean atmospheric, final boolean light, final float rain) {
        if (!Shaders.reflections()) {
            if (reflectBlock != null) {
                reflectBlock = null;
                MetalVoxels.releaseReflect();
            }
            return;
        }
        reflectWanted = atmospheric && !blindOrDark() && VoxelFeed.hasReflective();
        if (!reflectWanted) {
            return;
        }
        ReflectionModel m = REFLECTION;
        for (int i = 0; i < 3; i++) {
            m.lightDir[i] = light ? (float)SUN_LIGHT.dir[i] : i == 1 ? 1.0F : 0.0F;
            m.lightColor[i] = light ? (float)SUN_LIGHT.color[i] : 0.0F;
        }
        m.glint = light ? ReflectionModel.GLINT * (1.0F - Math.clamp(rain, 0.0F, 1.0F)) : 0.0F;
        m.fog[0] = camera.fogData.environmentalStart;
        m.fog[1] = camera.fogData.environmentalEnd;
        m.fog[2] = camera.fogData.renderDistanceStart;
        m.fog[3] = camera.fogData.renderDistanceEnd;
        if (camera.fogData.color != null) {
            m.fogColor[0] = camera.fogData.color.x();
            m.fogColor[1] = camera.fogData.color.y();
            m.fogColor[2] = camera.fogData.color.z();
            m.fogColor[3] = camera.fogData.color.w();
        }
    }

    /** Stages the reflection pass for this frame's P1 step when a reflective block is in view; otherwise clears it. */
    private static void prepareReflections(final int width, final int height, final boolean skyStaged, final boolean voxelDebug) {
        MetalVoxels.stageReflect(null, null, 0);
        if (!reflectWanted || voxelDebug || width <= 0 || height <= 0 || !haveBaseProjection || !VoxelFeed.debugReady()
            || !VoxelFeed.debugWindow(VoxelDebugData.WINDOW) || !cameraPosition(REFLECT_CAMERA) || !effectiveViewProjection(REFLECTION.viewProjection)
            || !VoxelFeed.reflectiveVisible(REFLECTION.viewProjection, REFLECT_CAMERA[0], REFLECT_CAMERA[1], REFLECT_CAMERA[2])) {
            return;
        }
        // The voxel block is the one the sun pass uses; it is filled again because the sun pass does not run in every frame that reflects.
        java.nio.ByteBuffer vox = MetalVoxels.debugParams();
        if (vox == null || !VoxelDebug.fill(vox, REFLECTION.viewProjection, REFLECT_CAMERA[0], REFLECT_CAMERA[1], REFLECT_CAMERA[2], width, height, 0,
            VoxelDebugData.WINDOW, VoxelDebugData.BOX_TABLE)) {
            return;
        }
        if (reflectBlock == null) {
            reflectBlock = java.nio.ByteBuffer.allocateDirect(ReflectionModel.PARAM_BYTES).order(java.nio.ByteOrder.LITTLE_ENDIAN);
        }
        REFLECTION.fill(reflectBlock, width, height, BASE_PROJECTION[5], skyStaged && skyBlock != null);
        MetalVoxels.stageReflect(reflectBlock, skyStaged ? skyBlock : null, SkyModel.PARAM_BYTES);
    }

    /** Fills the voxel debug block for a pass of the given size; true when the debug march should run after the light pass. */
    private static boolean prepareVoxelDebug(final int width, final int height) {
        if (!voxelDebugWanted()) {
            return false;
        }
        double[] camera = new double[3];
        if (!VoxelFeed.debugReady() || !VoxelFeed.debugWindow(VoxelDebugData.WINDOW) || !cameraPosition(camera)
            || !effectiveViewProjection(VoxelDebugData.VIEW_PROJECTION)) {
            return false;
        }
        java.nio.ByteBuffer params = MetalVoxels.debugParams();
        return params != null
            && VoxelDebug.fill(params, VoxelDebugData.VIEW_PROJECTION, camera[0], camera[1], camera[2], width, height, VOXEL_DEBUG_MODE, VoxelDebugData.WINDOW, VoxelDebugData.BOX_TABLE);
    }

    private static int lightFlags() {
        return DEBUG_LIGHT ? LIGHT_DEBUG : 0;
    }

    private static void noteFrameWithoutPacked() {
        if (enabled() && !packBroken && ++framesWithoutPacked == 600 && !warnedNoPacked) {
            warnedNoPacked = true;
            LOGGER.info("Pure Metal: no opaque terrain draw wrote shaders light data in 600 frames (no patched terrain program is in use, or its pack variant is not built); light dependent effects stay neutral (logged once)");
        }
    }

    private static void breakPacking(final String why) {
        packBroken = true;
        packBrokenGeneration = Shaders.generation();
        LOGGER.warn("Pure Metal: shaders light packing is off until the preset changes: {}", why);
    }

    private static boolean sunAllocated;

    /** Frees the half resolution sun targets (shadows turned off while Shaders stays on, for example Medium to Low). One native call, then nothing per frame. */
    public static void releaseSun() {
        if (!sunAllocated) {
            return;
        }
        sunAllocated = false;
        MetalShaders.releaseSun();
    }

    /** Frees the light texture on the native side (the HDR world target went away: Shaders off, no level). */
    public static void releaseLight() {
        MetalShaders.cancelLateClouds();
        WaveSprites.clear();
        resetDhHaze();
        releaseAtmos(); // independent of the light texture: the atmosphere can run without P1 (its targets are not tied to it)
        if (dhReady) {
            dhReady = false;
            MetalShaders.dhParams(null);
        }
        cameraSkyLevel = null;
        if (!lightAllocated) {
            return; // Off: nothing was ever allocated, no native call per frame
        }
        lightAllocated = false;
        sunAllocated = false;
        cloudsAllocated = false;
        CLOUDS.invalidate();
        releaseWater();
        MetalShaders.releaseLight();
    }

    /** Records the matrix the level projection buffer is about to upload (jitter included). Read-only: the matrix is not changed. */
    public static void captureLevelProjection(final Matrix4f uploaded) {
        if (!enabled()) {
            return;
        }
        uploaded.get(LEVEL_PROJECTION);
        levelProjectionFrame++;
    }

    /** The captured projection (column-major, 16 floats) for later phases; the array is reused, so copy what must outlive the frame. */
    public static float[] levelProjection() {
        return LEVEL_PROJECTION;
    }

    /** Incremented each time the projection is captured; 0 means never. */
    public static long levelProjectionFrame() {
        return levelProjectionFrame;
    }

    /**
     * P2b: resolves the RGBA16F world {@code source} into the 8-bit {@code destination} (one pass: clamp to [0, 1], triangular dither
     * of one 8-bit step, alpha carried through; the place bloom, the filmic curve, white balance and grading take over later) and
     * hands the frame data to the native side. Called by {@link WorldHdr} after the hand, outside any render pass. False: nothing was encoded.
     */
    static boolean resolveWorld(final GpuTextureView source, final GpuTextureView destination, final int width, final int height, final @Nullable Vec3 camera, final boolean keepDepth) {
        fillFrame(width, height, camera);
        float[] grade = null;
        if (Shaders.grading()) {
            SkyModel.grading(gradeSunElevation, gradeRain, gradeThunder, gradeOverworld, GRADE);
            grade = GRADE;
        }
        boolean ok = MetalShaders.resolve(source, destination, FRAME, ++frameIndex, DITHER, keepDepth, grade);
        io.github.imcinq.puremetal.perf.HdrHighlights.resolvedScene(ok && grade != null ? source : null);
        return ok;
    }

    private static void fillFrame(final int width, final int height, final @Nullable Vec3 camera) {
        float[] f = FRAME;
        f[0] = ShaderCostBench.ENABLED
            ? (float)ShaderCostBench.ANIMATION_SECONDS : (float)(((System.nanoTime() - START_NANOS) * 1.0e-9) % 4096.0);
        f[1] = 0.0F;
        f[2] = width;
        f[3] = height;
        f[4] = camera == null ? 0.0F : (float)(camera.x - Math.floor(camera.x));
        f[5] = camera == null ? 0.0F : (float)(camera.y - Math.floor(camera.y));
        f[6] = camera == null ? 0.0F : (float)(camera.z - Math.floor(camera.z));
        f[7] = 0.0F;
        boolean haveProjection = levelProjectionFrame > 0;
        if (haveProjection) {
            System.arraycopy(LEVEL_PROJECTION, 0, f, 8, 16);
            FRAME_MATRIX.set(LEVEL_PROJECTION).invert().get(f, 24);
            for (int i = 8; i < 40; i++) {
                if (!Float.isFinite(f[i])) {
                    haveProjection = false;
                    break;
                }
            }
        }
        if (!haveProjection) {
            // No projection captured yet (or a singular one): identity, so the data is always finite.
            FRAME_MATRIX.identity().get(f, 8);
            FRAME_MATRIX.get(f, 24);
        }
    }
}
