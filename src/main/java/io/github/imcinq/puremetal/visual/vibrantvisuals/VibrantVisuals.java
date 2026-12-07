package io.github.imcinq.puremetal.visual.vibrantvisuals;

import com.mojang.renderpearl.api.commands.RenderPass;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import io.github.imcinq.puremetal.backend.MetalVibrantVisuals;
import io.github.imcinq.puremetal.backend.MetalShaders;
import io.github.imcinq.puremetal.backend.MetalUpscaler;
import io.github.imcinq.puremetal.mixin.FrontendRenderPassAccessor;
import io.github.imcinq.puremetal.visual.ShaderPasses;
import io.github.imcinq.puremetal.visual.Shaders;
import io.github.imcinq.puremetal.visual.SunModel;
import io.github.imcinq.puremetal.visual.WorldHdr;
import io.github.imcinq.puremetal.visual.voxel.VoxelDebug;
import io.github.imcinq.puremetal.visual.voxel.VoxelFeed;
import io.github.imcinq.puremetal.visual.voxel.VoxelShapes;
import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.Map;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.client.renderer.state.GameRenderState;
import net.minecraft.client.renderer.state.level.CameraRenderState;
import net.minecraft.client.renderer.state.level.SkyRenderState;
import net.minecraft.core.BlockPos;
import net.minecraft.resources.Identifier;
import net.minecraft.world.entity.Entity;
import net.minecraft.world.item.BlockItem;
import net.minecraft.world.item.ItemStack;
import net.minecraft.world.level.CardinalLighting;
import net.minecraft.world.level.LightLayer;
import net.minecraft.world.level.biome.Biome;
import net.minecraft.world.level.dimension.DimensionType;
import net.minecraft.world.level.material.FogType;
import org.joml.Matrix4f;
import org.joml.Vector4f;
import org.jspecify.annotations.Nullable;
import org.lwjgl.system.MemoryUtil;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Shader Style Vibrant Visuals: Pure Metal's Vibrant Visuals passes (vibrantvisuals/shaders) run instead of its other effects (see
 * MetalVibrantVisuals for the passes). This class captures what the passes read as uniforms, once per frame, in Iris' conventions (OpenGL depth, view space
 * positions at distance 100) plus the daylight (VibrantVisualsSky) and the shadow map's light space, and calls the two steps at the shaders hooks: after
 * the opaque world and before the hand. Render thread only. Otherwise nothing here runs beyond {@link #active()}.
 */
public final class VibrantVisuals {
    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    /** Iris' near plane; the far plane of the OpenGL projection Vibrant Visuals reconstructs with is vanilla's depth far. */
    private static final float NEAR = 0.05F;

    private static @Nullable ByteBuffer ubo;
    private static @Nullable Map<String, int[]> layout;
    private static final VibrantVisualsSky SKY = new VibrantVisualsSky();
    /** Smoothed shares at the camera: a snowing biome, a biome with any precipitation, the eye under water (it opens the underwater fog). */
    private static float snow, precipitation, submerged;
    private static boolean weatherStarted;
    private static boolean captured;
    private static boolean loggedActive;
    private static boolean warnedSkip;
    /** The deferred step ran in the last frame: only then may the terrain pack its G-buffer (unread packing would show as black). */
    private static boolean deferredRan;
    private static boolean allocated;

    // This frame's values (capture), the matrices filled at the deferred step (the projection is final then).
    private static String dimension = "overworld";
    private static final float[] VIEW = new float[16];
    private static final float[] PROJECTION = new float[16];
    private static final float[] PREV_VIEW = new float[16];
    private static final float[] PLAIN = new float[16];
    private static final Matrix4f BOB = new Matrix4f();
    private static final float[] PREV_PROJECTION = new float[16];
    private static final double[] CAMERA = new double[3];
    // The voxel traced shadow map (VibrantVisualsShadow, MetalVibrantVisuals.shadowFrame)
    private static final int[] SHADOW_WINDOW = new int[11];
    /** The volume boxes copied since the last shadow plan (MetalVoxels.drainDirty). */
    private static final int[] SHADOW_DIRTY = new int[io.github.imcinq.puremetal.backend.MetalVoxels.DIRTY_MAX * 6];
    private static final float[] PLAYER_BOXES = new float[VibrantVisualsShadow.MAX_BOXES * VibrantVisualsShadow.BOX_FLOATS];
    private static final float[] IDENTITY = {1.0F, 0.0F, 0.0F, 0.0F, 0.0F, 1.0F, 0.0F, 0.0F, 0.0F, 0.0F, 1.0F, 0.0F, 0.0F, 0.0F, 0.0F, 1.0F};
    private static byte @Nullable [] boxTable;
    // The water sprites the translucent terrain's water mark variants recognise (MetalVibrantVisuals.waterSprites)
    private static final float[] WATER_STILL = new float[4], WATER_FLOW = new float[4], WATER_OVER = new float[4], WATER_RECTS = new float[12];
    private static final double[] PREV_CAMERA = new double[3];
    private static boolean havePrevious;
    private static float sunAngle, shadowAngle, rain, thunder, nightVision, cloudHeight, cloudTime, endFlash, depthFar, far;
    private static final float[] FOG = new float[3];
    /** The level's face shade (CardinalLighting: up, down, north, west; its two presets shade south as north and east as west), for unpack.fsh. */
    private static final float[] FACE_SHADE = {1.0F, 1.0F, 1.0F, 1.0F};
    private static final float[] SUN_DIR = new float[3];
    private static final float[] MOON_DIR = new float[3];
    private static int worldTime, isEyeInWater, heightLimit, bedrockLevel, heldLight, heldLight2;
    private static boolean hasCeiling, hasSkylight;
    private static double eyeBlock, eyeSky;
    private static boolean eyeStarted;
    private static long lastNanos;
    private static double frameTime, frameTimeCounter;
    private static int frameCounter;
    private static float partialTick;
    /** Counts captured frames (VibrantVisualsDh stamps its data with it). */
    private static int serial;

    private VibrantVisuals() {
    }

    /** Shader Style Vibrant Visuals, and the Metal renderer runs. */
    public static boolean active() {
        return Shaders.vibrantVisuals() && MetalUpscaler.active();
    }

    static int frameSerial() {
        return serial;
    }

    /** True when this frame's terrain may draw Vibrant Visuals' G-buffer variant (ShaderPasses.beginOpaque). */
    public static boolean packReady() {
        return deferredRan && active();
    }

    /** Once per level frame (ShaderPasses.captureFrame): the camera, sky, weather and biome values of this frame. */
    public static void capture(final GameRenderState state) {
        captured = false;
        if (!active()) {
            release();
            return;
        }
        ClientLevel level = Minecraft.getInstance().level;
        CameraRenderState camera = state.levelRenderState.cameraRenderState;
        SkyRenderState sky = state.levelRenderState.skyRenderState;
        if (level == null || camera == null || sky == null || camera.fogData == null) {
            return;
        }
        DimensionType type = level.dimensionType();
        dimension = type.skybox() == DimensionType.Skybox.END ? "end" : type.hasCeiling() && !type.hasSkyLight() ? "nether" : "overworld";
        CardinalLighting shade = level.cardinalLighting();
        FACE_SHADE[0] = shade.up();
        FACE_SHADE[1] = shade.down();
        FACE_SHADE[2] = shade.north();
        FACE_SHADE[3] = shade.west();
        float partial = state.levelRenderState.worldPartialTicks;
        partialTick = partial;
        long now = System.nanoTime();
        frameTime = lastNanos == 0L ? 0.0 : Math.min(1.0, (now - lastNanos) * 1.0e-9);
        lastNanos = now;
        frameTimeCounter = (frameTimeCounter + frameTime) % 3600.0;
        frameCounter = (frameCounter + 1) % 720720;
        serial++;

        // Iris: sunAngle 0 at sunrise, 0.25 at noon; the game's sun angle (radians) is 0 at noon.
        double celestial = sky.sunAngle / (2.0 * Math.PI);
        celestial -= Math.floor(celestial);
        sunAngle = (float)(celestial < 0.75 ? celestial + 0.25 : celestial - 0.75);
        shadowAngle = sunAngle > 0.5F ? sunAngle - 0.5F : sunAngle;
        double[] d = new double[3];
        SunModel.direction(sky.sunAngle, 0.0, d);
        set(SUN_DIR, d);
        SunModel.direction(sky.moonAngle, 0.0, d);
        set(MOON_DIR, d);
        endFlash = sky.endFlashIntensity;
        rain = level.getRainLevel(partial);
        thunder = level.getThunderLevel(partial);
        worldTime = (int)Math.floorMod(level.getDefaultClockTime(), 24000L);
        cloudHeight = state.levelRenderState.cloudHeight;
        // vanilla's scroll: (gameTime mod (texture width x 400) + partial) x 0.03, one period of the grid (with 1 000 000 the cells drifted off
        // the drawn clouds once a world was older than that). shortcut: assumes the vanilla 256 wide cloud texture, read its width for resource packs
        cloudTime = (float)(((state.levelRenderState.gameTime % (256L * 400L)) + partial) * 0.03);
        // the game's clouds only lay their depth (alpha 1 of 255; vanilla skips a transparent cloud color): rescale.fsh lights them
        if ((state.levelRenderState.cloudColor >>> 24) != 0) {
            state.levelRenderState.cloudColor = state.levelRenderState.cloudColor & 0x00FFFFFF | 0x01000000;
        }
        if (camera.fogData.color != null) {
            FOG[0] = camera.fogData.color.x();
            FOG[1] = camera.fogData.color.y();
            FOG[2] = camera.fogData.color.z();
        }
        isEyeInWater = camera.fogType == FogType.WATER ? 1 : camera.fogType == FogType.LAVA ? 2 : camera.fogType == FogType.POWDER_SNOW ? 3 : 0;
        nightVision = state.lightmapRenderState == null ? 0.0F : state.lightmapRenderState.nightVisionEffectIntensity;
        hasCeiling = type.hasCeiling();
        hasSkylight = type.hasSkyLight();
        heightLimit = level.getHeight();
        bedrockLevel = level.getMinY();
        depthFar = camera.depthFar > NEAR ? camera.depthFar : 1024.0F;
        far = Minecraft.getInstance().options.getEffectiveRenderDistance() * 16.0F;

        BlockPos eye = BlockPos.containing(camera.pos.x, camera.pos.y, camera.pos.z);
        double block = level.getBrightness(LightLayer.BLOCK, eye) * 16.0;
        double skyLight = level.getBrightness(LightLayer.SKY, eye) * 16.0;
        // Iris' eyeBrightnessSmooth: half-life of one second.
        double k = eyeStarted ? 1.0 - Math.pow(2.0, -frameTime) : 1.0;
        eyeBlock += (block - eyeBlock) * k;
        eyeSky += (skyLight - eyeSky) * k;
        eyeStarted = true;

        Entity viewer = Minecraft.getInstance().getCameraEntity();
        heldLight = viewer instanceof net.minecraft.world.entity.LivingEntity living ? lightOf(living.getMainHandItem()) : 0;
        heldLight2 = viewer instanceof net.minecraft.world.entity.LivingEntity living ? lightOf(living.getOffhandItem()) : 0;

        Biome.Precipitation fall = level.getBiome(eye).value().getPrecipitationAt(eye, level.getSeaLevel());
        // weather of the biome: half-life one second; under water: opens over about 30 s (half-life 5.5 s), resets at once on leaving
        double w = weatherStarted ? 1.0 - Math.pow(2.0, -frameTime) : 1.0;
        snow += (float)(((fall == Biome.Precipitation.SNOW ? 1.0 : 0.0) - snow) * w);
        precipitation += (float)(((fall != Biome.Precipitation.NONE ? 1.0 : 0.0) - precipitation) * w);
        submerged = isEyeInWater == 1 ? submerged + (float)((1.0 - submerged) * (1.0 - Math.pow(2.0, -frameTime / 5.5))) : 0.0F;
        weatherStarted = true;
        SKY.update(dimension, sunAngle, SUN_DIR[1], MOON_DIR[1], rain, thunder, snow, precipitation, far, FOG, endFlash);
        // Vibrant Visuals draws its own sky: vanilla's sky disc and sunrise fan stay out (the sun, moon and stars are kept and extracted by the unpack pass).
        captured = true;
    }

    /** True while Vibrant Visuals replaces vanilla's sky disc and sunrise fan this frame (the sky renderer mixin asks). */
    public static boolean replacesSky() {
        return captured && active() && !dimension.equals("end");
    }

    private static int lightOf(final ItemStack stack) {
        return stack.getItem() instanceof BlockItem item ? item.getBlock().defaultBlockState().getLightEmission() : 0;
    }

    private static void set(final float[] out, final double[] in) {
        out[0] = (float)in[0];
        out[1] = (float)in[1];
        out[2] = (float)in[2];
    }

    /** The P1 hook on the classic path: splits the world pass and runs Vibrant Visuals' deferred step in the gap. */
    public static void afterOpaqueClassic(final RenderPass pass) {
        if (!(pass instanceof FrontendRenderPassAccessor accessor)) {
            return;
        }
        long size = MetalShaders.passSize(accessor.puremetal$backend());
        ByteBuffer block = frame((int)(size >>> 32), (int)(size & 0xFFFFFFFFL));
        deferredRan = block != null && MetalVibrantVisuals.segmentDeferred(accessor.puremetal$backend(), block);
        if (block != null) {
            noteResult(deferredRan);
        }
    }

    /** The P1 hook on the OIT path: the opaque world pass has just closed. */
    public static void afterOpaqueOit(final @Nullable GpuTextureView color, final @Nullable GpuTextureView depth) {
        deferredRan = false;
        if (color == null || depth == null) {
            return;
        }
        ByteBuffer block = frame(depth.getWidth(0), depth.getHeight(0));
        deferredRan = block != null && MetalVibrantVisuals.standaloneDeferred(color, depth, block);
        if (block != null) {
            noteResult(deferredRan);
        }
    }

    /** P2a (before the hand): the composite chain and the final pass over the RGBA16F world. */
    public static void composite(final com.mojang.blaze3d.pipeline.RenderTarget main) {
        ByteBuffer block = ubo;
        if (!captured || block == null || !WorldHdr.active()) {
            return;
        }
        GpuTextureView color = main.getColorTextureView();
        GpuTextureView depth = main.getDepthTextureView();
        if (color != null && depth != null && MetalVibrantVisuals.composite(color, depth, block) && !loggedActive) {
            loggedActive = true;
            LOGGER.info("Pure Metal: Vibrant Visuals active ({}x{}, {})", color.getWidth(0), color.getHeight(0), dimension);
        }
    }

    private static void noteResult(final boolean ran) {
        if (!ran && !warnedSkip) {
            warnedSkip = true;
            LOGGER.warn("Pure Metal: Vibrant Visuals' deferred step did not run this frame; the world keeps the vanilla look (logged once)");
        }
    }

    /** Readies the passes for a world of {@code w} x {@code h} and fills this frame's uniform block; null when Vibrant Visuals does not run this frame. */
    private static @Nullable ByteBuffer frame(final int w, final int h) {
        if (!captured || w <= 0 || h <= 0 || !WorldHdr.active() || !MetalVibrantVisuals.ready(dimension)) {
            return null;
        }
        allocated = true;
        loadTextures();
        if (!MetalVibrantVisuals.prepareFrame(w, h)) {
            return null;
        }
        Map<String, int[]> l = layout;
        if (l == null) {
            l = MetalVibrantVisuals.uniformLayout();
            layout = l;
            if (l == null) {
                return null;
            }
        }
        ByteBuffer b = ubo;
        if (b == null) {
            b = ByteBuffer.allocateDirect(MetalVibrantVisuals.uniformBytes()).order(ByteOrder.LITTLE_ENDIAN);
            ubo = b;
        }
        return fill(b, l, w, h) ? b : null;
    }

    private static boolean fill(final ByteBuffer b, final Map<String, int[]> l, final int w, final int h) {
        float[] level = ShaderPasses.levelProjection();
        if (ShaderPasses.levelProjectionFrame() == 0L || !ShaderPasses.cameraPosition(CAMERA)) {
            return false;
        }
        System.arraycopy(ShaderPasses.viewRotation(), 0, VIEW, 0, 16);
        // The view bobbing goes into gbufferModelView as under Iris, gbufferProjection stays a plain perspective (VibrantVisualsBob): with the bob in the
        // projection the sky's glow moved against the world while walking.
        if (VibrantVisualsBob.split(level, PLAIN, BOB)) {
            level = PLAIN;
            new Matrix4f(BOB).mul(new Matrix4f().set(VIEW)).get(VIEW);
        }
        // The game's projection is reverse Z ([0, 1], near at 1). Its depth row is d = (a z + b) / -z; Vibrant Visuals' OpenGL one is (c z + e) / -z. With
        // w = -z (the bobbing is a rigid transform folded in from the right, so a and b come out of the matrix as below) the OpenGL depth row is
        // (e / b) row2 + (e a / b - c) row3: the same clip x, y and w, OpenGL depth.
        float a = -level[10] / level[11];
        float bb = level[14] + a * level[15];
        if (!Float.isFinite(a) || !Float.isFinite(bb) || bb == 0.0F) {
            return false;
        }
        // Distant Horizons: its LODs go into Vibrant Visuals' depth (depth.fsh), so the OpenGL far plane and the render distance reach out to them
        com.mojang.renderpearl.api.textures.GpuTexture dh = VibrantVisualsDh.depth();
        MetalVibrantVisuals.dhDepth(dh);
        float dhFar = dh != null ? VibrantVisualsDh.farPlane() : 0.0F;
        float n = NEAR, f = Math.max(depthFar, dhFar);
        float c = -(f + n) / (f - n), e = -2.0F * f * n / (f - n);
        System.arraycopy(level, 0, PROJECTION, 0, 16);
        for (int col = 0; col < 4; col++) {
            PROJECTION[col * 4 + 2] = (e / bb) * level[col * 4 + 2] + (e * a / bb - c) * level[col * 4 + 3];
        }
        if (!havePrevious) {
            System.arraycopy(VIEW, 0, PREV_VIEW, 0, 16);
            System.arraycopy(PROJECTION, 0, PREV_PROJECTION, 0, 16);
            System.arraycopy(CAMERA, 0, PREV_CAMERA, 0, 3);
            havePrevious = true;
        }
        b.clear();
        MemoryUtil.memSet(MemoryUtil.memAddress(b), 0, b.capacity());
        Matrix4f view = new Matrix4f().set(VIEW);
        Matrix4f projection = new Matrix4f().set(PROJECTION);
        mat(b, l, "gbufferModelView", view);
        mat(b, l, "gbufferModelViewInverse", new Matrix4f(view).invert());
        mat(b, l, "gbufferProjection", projection);
        mat(b, l, "gbufferProjectionInverse", new Matrix4f(projection).invert());
        mat(b, l, "gbufferPreviousModelView", new Matrix4f().set(PREV_VIEW));
        mat(b, l, "gbufferPreviousProjection", new Matrix4f().set(PREV_PROJECTION));
        mat(b, l, "dhProjection", projection);
        mat(b, l, "dhProjectionInverse", new Matrix4f(projection).invert());
        shadowFrame(b, l);
        boolean sprites = ShaderPasses.waterSpriteRects(WATER_STILL, WATER_FLOW, WATER_OVER);
        if (sprites) {
            System.arraycopy(WATER_STILL, 0, WATER_RECTS, 0, 4);
            System.arraycopy(WATER_FLOW, 0, WATER_RECTS, 4, 4);
            System.arraycopy(WATER_OVER, 0, WATER_RECTS, 8, 4);
        }
        MetalVibrantVisuals.waterSprites(sprites ? WATER_RECTS : null);
        VibrantVisualsMaterials.update();

        vec(b, l, "cameraPosition", (float)CAMERA[0], (float)CAMERA[1], (float)CAMERA[2], 0.0F);
        vec(b, l, "eyePosition", (float)CAMERA[0], (float)CAMERA[1], (float)CAMERA[2], 0.0F);
        vec(b, l, "previousCameraPosition", (float)PREV_CAMERA[0], (float)PREV_CAMERA[1], (float)PREV_CAMERA[2], 0.0F);
        vec(b, l, "fogColor", FOG[0], FOG[1], FOG[2], 0.0F);
        Vector4f sun = celestial(view, SUN_DIR);
        Vector4f moon = celestial(view, MOON_DIR);
        vec(b, l, "sunPosition", sun.x, sun.y, sun.z, 0.0F);
        vec(b, l, "moonPosition", moon.x, moon.y, moon.z, 0.0F);
        Vector4f light = sunAngle <= 0.5F ? sun : moon;
        vec(b, l, "shadowLightPosition", light.x, light.y, light.z, 0.0F);
        vec(b, l, "entityColor", 0.0F, 0.0F, 0.0F, 0.0F);
        vec(b, l, "pmDepthParams", a, bb, n, f);
        vec(b, l, "pmFlags", 0.0F, 0.0F, 0.0F, 0.0F);
        vec(b, l, "pmSkyClear", FOG[0], FOG[1], FOG[2], replacesSky() ? 1.0F : 0.0F);
        vec(b, l, "pmFaceShade", FACE_SHADE[0], FACE_SHADE[1], FACE_SHADE[2], FACE_SHADE[3]);
        vec(b, l, "pmDhDepthParams", VibrantVisualsDh.m22(), VibrantVisualsDh.m23(), dh != null ? 1.0F : 0.0F, VibrantVisualsDh.m22() > 0.0F ? 0.0F : 1.0F);
        ivec2(b, l, "eyeBrightnessSmooth", (int)Math.round(eyeBlock), (int)Math.round(eyeSky));

        scalar(b, l, "alphaTestRef", 0.1);
        scalar(b, l, "bedrockLevel", bedrockLevel);
        scalar(b, l, "cloudHeight", cloudHeight);
        scalar(b, l, "cloudTime", cloudTime);
        scalar(b, l, "dhRenderDistance", 0);
        scalar(b, l, "endFlashIntensity", endFlash);
        // Iris' dhRenderDistance is DH's LOD distance in blocks; DH's far plane is (that + 512) * sqrt(2)
        scalar(b, l, "far", dh != null ? Math.max(far, dhFar / (float)Math.sqrt(2.0) - 512.0F) : far);
        scalar(b, l, "near", n);
        scalar(b, l, "frameCounter", frameCounter);
        scalar(b, l, "frameTime", frameTime);
        scalar(b, l, "frameTimeCounter", frameTimeCounter);
        scalar(b, l, "hasCeiling", hasCeiling ? 1 : 0);
        scalar(b, l, "hasSkylight", hasSkylight ? 1 : 0);
        scalar(b, l, "heightLimit", heightLimit);
        scalar(b, l, "heldBlockLightValue", heldLight);
        scalar(b, l, "heldBlockLightValue2", heldLight2);
        scalar(b, l, "isEyeInWater", isEyeInWater);
        scalar(b, l, "nightVision", nightVision);
        scalar(b, l, "rainStrength", rain);
        scalar(b, l, "thunderStrength", thunder);
        scalar(b, l, "sunAngle", sunAngle);
        scalar(b, l, "shadowAngle", shadowAngle);
        scalar(b, l, "viewWidth", w);
        scalar(b, l, "viewHeight", h);
        scalar(b, l, "worldTime", worldTime);
        vec4(b, l, "vvSun", SKY.sun);
        vec4(b, l, "vvMoon", SKY.moon);
        vec4(b, l, "vvKey", SKY.key);
        vec4(b, l, "vvZenith", SKY.zenith);
        vec4(b, l, "vvHorizon", SKY.horizon);
        vec4(b, l, "vvHalo", SKY.halo);
        vec4(b, l, "vvAmbient", SKY.ambient);
        vec4(b, l, "vvFog", SKY.fog);
        vec(b, l, "vvWeather", snow, precipitation, submerged, 0.0F);
        System.arraycopy(VIEW, 0, PREV_VIEW, 0, 16);
        System.arraycopy(PROJECTION, 0, PREV_PROJECTION, 0, 16);
        System.arraycopy(CAMERA, 0, PREV_CAMERA, 0, 3);
        return true;
    }

    /** Iris' sunPosition / moonPosition: the body's direction at distance 100 in view space. */
    private static Vector4f celestial(final Matrix4f view, final float[] dir) {
        return view.transform(new Vector4f(dir[0] * 100.0F, dir[1] * 100.0F, dir[2] * 100.0F, 0.0F));
    }

    /**
     * This frame's shadow map plan (VibrantVisualsShadow.Schedule, run by MetalVibrantVisuals before the deferred passes) and the receivers' light space
     * (vvShadowX/Y/Z rows, vvShadowOrigin in player space with w 1, vvShadowParams: half size, texel, resolution): overworld only (the light is the stepped sun
     * or moon), while Pure Metal's voxel volume is ready; the players are boxes. While the back map is traced the shadow angle is held at the front's, so
     * the light space matches the map. Without a plan vvShadowOrigin.w is 0 and shadowtex0 the placeholder (nothing casts).
     */
    private static void shadowFrame(final ByteBuffer b, final Map<String, int[]> l) {
        vec(b, l, "vvShadowOrigin", 0.0F, 0.0F, 0.0F, 0.0F);
        ByteBuffer vox = io.github.imcinq.puremetal.backend.MetalVoxels.debugParams();
        if (!"overworld".equals(dimension) || vox == null || !VoxelFeed.debugReady() || !VoxelFeed.debugWindow(SHADOW_WINDOW)) {
            MetalVibrantVisuals.shadowFrame(false, PLAYER_BOXES, 0);
            return;
        }
        byte[] boxes = boxTable;
        if (boxes == null) {
            boxes = boxTable = VoxelShapes.boxTable();
        }
        // the voxel block only lends its window, filled columns and box table to the trace; its camera rows go unused there
        if (!VoxelDebug.fill(vox, IDENTITY, CAMERA[0], CAMERA[1], CAMERA[2], 1, 1, 0, SHADOW_WINDOW, boxes)) {
            MetalVibrantVisuals.shadowFrame(false, PLAYER_BOXES, 0);
            return;
        }
        int players = VibrantVisualsPlayers.collect(partialTick, CAMERA, SHADOW_WINDOW, PLAYER_BOXES);
        VibrantVisualsShadow.Schedule plan = MetalVibrantVisuals.SHADOW;
        int dirty = io.github.imcinq.puremetal.backend.MetalVoxels.drainDirty(SHADOW_DIRTY);
        plan.plan(shadowAngle, CAMERA, SHADOW_WINDOW, VoxelFeed.topY(), SHADOW_DIRTY, dirty, frameCounter, PLAYER_BOXES, players);
        shadowAngle = plan.heldAngle;
        MetalVibrantVisuals.shadowFrame(true, PLAYER_BOXES, players);
        float[] p = plan.display;
        vec(b, l, "vvShadowX", p[0], p[1], p[2], 0.0F);
        vec(b, l, "vvShadowY", p[4], p[5], p[6], 0.0F);
        vec(b, l, "vvShadowZ", p[8], p[9], p[10], 0.0F);
        vec(b, l, "vvShadowOrigin", (float)(p[12] + SHADOW_WINDOW[0] - CAMERA[0]), (float)(p[13] + SHADOW_WINDOW[1] - CAMERA[1]),
            (float)(p[14] + SHADOW_WINDOW[2] - CAMERA[2]), 1.0F);
        vec(b, l, "vvShadowParams", p[20], p[21], p[22], 0.0F);
    }

    private static void mat(final ByteBuffer b, final Map<String, int[]> l, final String name, final Matrix4f m) {
        int[] at = l.get(name);
        if (at != null) {
            m.get(at[0], b);
        }
    }

    private static void vec4(final ByteBuffer b, final Map<String, int[]> l, final String name, final float[] v) {
        vec(b, l, name, v[0], v[1], v[2], v[3]);
    }

    private static void vec(final ByteBuffer b, final Map<String, int[]> l, final String name, final float x, final float y, final float z, final float w) {
        int[] at = l.get(name);
        if (at == null) {
            return;
        }
        b.putFloat(at[0], x).putFloat(at[0] + 4, y).putFloat(at[0] + 8, z);
        if (at[1] == 7) {
            b.putFloat(at[0] + 12, w);
        }
    }

    private static void ivec2(final ByteBuffer b, final Map<String, int[]> l, final String name, final int x, final int y) {
        int[] at = l.get(name);
        if (at != null) {
            b.putInt(at[0], x).putInt(at[0] + 4, y);
        }
    }

    /** A float, int or bool uniform (as its declared type). */
    private static void scalar(final ByteBuffer b, final Map<String, int[]> l, final String name, final double v) {
        int[] at = l.get(name);
        if (at == null) {
            return;
        }
        if (at[1] == 0) {
            b.putFloat(at[0], (float)v);
        } else {
            b.putInt(at[0], (int)Math.round(v));
        }
    }

    /** The game's cloud texture (the cloud cells the passes light), handed over once per dimension load. */
    private static void loadTextures() {
        if (!MetalVibrantVisuals.hasCustomTexture("cloudTex")) {
            try (InputStream in = Minecraft.getInstance().getResourceManager().open(Identifier.withDefaultNamespace("textures/environment/clouds.png"))) {
                upload("cloudTex", in.readAllBytes());
            } catch (IOException e) {
                LOGGER.warn("Pure Metal: Vibrant Visuals could not read the cloud texture");
            }
        }
    }

    private static void upload(final String sampler, final byte[] png) {
        ByteBuffer data = MemoryUtil.memAlloc(png.length);
        try {
            data.put(png).flip();
            MetalVibrantVisuals.customTexture(sampler, data);
        } finally {
            MemoryUtil.memFree(data);
        }
    }

    /** Frees Vibrant Visuals' buffers, textures and pipelines (another preset, no level). One static check when nothing is allocated. */
    public static void release() {
        captured = false;
        deferredRan = false;
        if (!allocated) {
            return;
        }
        allocated = false;
        havePrevious = false;
        MetalVibrantVisuals.release();
    }
}
