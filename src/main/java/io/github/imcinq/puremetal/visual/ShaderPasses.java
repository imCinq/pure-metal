package io.github.imcinq.puremetal.visual;

import com.mojang.renderpearl.api.commands.RenderPass;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import io.github.imcinq.puremetal.backend.MetalShaders;
import io.github.imcinq.puremetal.mixin.FrontendRenderPassAccessor;
import io.github.imcinq.puremetal.backend.MetalVoxels;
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
     * ({@link Shaders#ao()}) is the real switch.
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

    /** True when the Shaders plumbing must run. Cheap: a static boolean and a volatile read. */
    public static boolean enabled() {
        return SEGMENT_TEST || Shaders.ao();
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
        boolean packed = closeWindow();
        if (!packed && !forceLightPass()) {
            noteFrameWithoutPacked();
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
        boolean cloudsStaged = skyStaged && !voxelDebug && prepareClouds((int)(worldSize >>> 32), (int)(worldSize & 0xFFFFFFFFL));
        boolean done = pass instanceof FrontendRenderPassAccessor accessor
            && MetalShaders.segmentLight(accessor.puremetal$backend(), lightFlags() | skyFlags(skyStaged), voxelDebug, sun);
        noteSkyResult(skyStaged, done);
        noteCloudResult(cloudsStaged, done && MetalShaders.cloudsDrawn());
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
        boolean packed = closeWindow();
        if (!packed && !forceLightPass()) {
            noteFrameWithoutPacked();
            return;
        }
        lightAllocated = true;
        boolean skyStaged = prepareSky(depth.getWidth(0), depth.getHeight(0));
        boolean voxelDebug = voxelDebugWanted() && prepareVoxelDebug(depth.getWidth(0), depth.getHeight(0));
        boolean sun = !voxelDebug && sunWanted() && prepareSun(depth.getWidth(0), depth.getHeight(0));
        boolean cloudsStaged = skyStaged && !voxelDebug && prepareClouds(depth.getWidth(0), depth.getHeight(0));
        long size = MetalShaders.standaloneLight(color, depth, lightFlags() | skyFlags(skyStaged), voxelDebug, sun);
        noteSkyResult(skyStaged, size != 0);
        noteCloudResult(cloudsStaged, size != 0 && MetalShaders.cloudsDrawn());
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
        if (!Shaders.ao() || worldColor == null || (packBroken && packBrokenGeneration == Shaders.generation())) {
            packOpen = false;
            packWorldColor = null;
            return;
        }
        packWorldColor = worldColor;
        packOpen = true;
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
        return SEGMENT_TEST || skySuppressed || DEBUG_LIGHT || voxelDebugWanted() || (SUN_DEBUG != SunPass.DEBUG_NONE && sunWanted());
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
        sunFrameReady = false;
        skyTilt = false;
        boolean cloudsBefore = cloudsWanted;
        cloudsWanted = false;
        skyWanted = false;
        skySuppressed = false;
        gradeOverworld = false;
        if (!enabled()) {
            return;
        }
        boolean shadows = Shaders.shadows();
        ClientLevel level = Minecraft.getInstance().level;
        CameraRenderState camera = state.levelRenderState.cameraRenderState;
        SkyRenderState sky = state.levelRenderState.skyRenderState;
        LightmapRenderState lm = state.lightmapRenderState;
        if (level == null || camera == null || sky == null || camera.fogData == null) {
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
        double tilt = skyTilt ? SunModel.TILT_DEGREES : 0.0;
        SunModel.direction(sky.sunAngle, tilt, SKY.sunDir);
        gradeSunElevation = SunModel.elevationOf(SKY.sunDir);
        if (Shaders.sky() && overworldSky && atmospheric && sky.skybox == DimensionType.Skybox.OVERWORLD && sky.skyColor != null && camera.fogData.color != null
            && !blindOrDark()) {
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
            m.viewSky = ShadersIsolate.viewSky();
            m.compute();
            skyFogData = camera.fogData;
            skyWanted = true;
            // Phase 7: our clouds replace vanilla's (Medium and High, the vanilla cloud option not Off, a cloud color that vanilla would draw). Vanilla skips
            // its clouds when the color is transparent, so this frame's extracted color loses its alpha; the next extraction restores it.
            net.minecraft.client.renderer.state.level.LevelRenderState level0 = state.levelRenderState;
            if (Shaders.clouds() && state.optionsRenderState.cloudStatus != net.minecraft.client.CloudStatus.OFF
                && (level0.cloudColor >>> 24) != 0 && io.github.imcinq.puremetal.backend.MetalUpscaler.active() && cloudBackoff == 0
                && MetalShaders.cloudsReady()) {
                cloudsWanted = true;
                cloudHeight = level0.cloudHeight;
                cloudFogEnd = camera.fogData.renderDistanceEnd;
                level0.cloudColor &= 0x00FFFFFF;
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
        if (!shadows || !atmospheric || !overworldSky || !lmOk) {
            return;
        }
        SUN_LIGHT.compute(sky.sunAngle, sky.moonAngle, sky.moonPhase.index(), rain, thunder);
        if (!SUN_LIGHT.active && SUN_DEBUG == SunPass.DEBUG_NONE && !ShadersIsolate.viewActive()) {
            return;
        }
        SunPass p = SUN_PASS;
        for (int i = 0; i < 3; i++) {
            p.lightDir[i] = (float)SUN_LIGHT.dir[i];
            p.lightColor[i] = (float)SUN_LIGHT.color[i];
        }
        p.dayness = (float)SUN_LIGHT.dayness;
        p.shadowFloor = (float)SUN_LIGHT.shadowFloor;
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
            p.ambient[i] = (float)SUN_LIGHT.ambient[i];
        }
        p.bounce = (float)SUN_LIGHT.bounce;
        boolean high = Shaders.preset() == Shaders.Preset.HIGH;
        p.divisor = high ? 2 : 4;
        p.taps = high ? 16 : 12;
        p.passes = high ? 2 : 1;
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
        p.flags = SunPass.FLAG_TRACE | SunPass.FLAG_CONTACT | SunPass.FLAG_RELIGHT;
        p.debugMode = SUN_DEBUG;
        ShadersIsolate.apply(p);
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
    private static net.minecraft.client.renderer.fog.@Nullable FogData skyFogData;
    private static boolean warnedSky;
    private static boolean loggedSky;
    private static boolean gradeOverworld;
    private static double gradeRain;
    private static double gradeThunder;
    private static double gradeSunElevation;
    private static boolean gradedFrame;
    private static final float[] GRADE = new float[SkyModel.GRADE_FLOATS];

    /**
     * Underwater, in lava and powder snow (fog type), with blindness or darkness, in the Nether and the End vanilla's sky stays: the dimension and effect looks are
     * phase 9. Logged once when the sky first runs.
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
        m.high = Shaders.preset() == Shaders.Preset.HIGH;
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
        m.seconds = System.nanoTime() * 1.0e-9;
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
        boolean ok = m.fill(block) && MetalShaders.cloudParams(block, CloudModel.PARAM_BYTES, sky, SkyModel.PARAM_BYTES);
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

    /** Light pass flags with the sky bits when the sky block was staged. */
    private static int skyFlags(final boolean staged) {
        return staged ? 2 | (SKY.viewSky ? 4 : 0) : 0;
    }

    private static void noteSkyResult(final boolean staged, final boolean done) {
        if (staged && !done && !warnedSky) {
            warnedSky = true;
            LOGGER.warn("Pure Metal: the shaders sky could not be drawn this frame (the light pass did not run); the sky shows the fog color only (logged once)");
        }
    }

    /** The resolve graded this frame's world (read once by HDR Highlights at the world/HUD boundary, which then takes the pre-tonemap weight). */
    public static boolean consumeGradedFrame() {
        boolean g = gradedFrame;
        gradedFrame = false;
        return g;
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
        if (Shaders.ao() && !packBroken && ++framesWithoutPacked == 600 && !warnedNoPacked) {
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
        if (!lightAllocated) {
            return; // Off: nothing was ever allocated, no native call per frame
        }
        lightAllocated = false;
        sunAllocated = false;
        cloudsAllocated = false;
        CLOUDS.invalidate();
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
        gradedFrame = ok && grade != null;
        return ok;
    }

    private static void fillFrame(final int width, final int height, final @Nullable Vec3 camera) {
        float[] f = FRAME;
        f[0] = (float)(((System.nanoTime() - START_NANOS) * 1.0e-9) % 4096.0);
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
