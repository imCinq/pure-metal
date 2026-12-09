package io.github.imcinq.puremetal.backend;

import com.mojang.renderpearl.api.textures.GpuTextureView;
import com.mojang.renderpearl.backend.api.RenderPassBackend;
import java.io.IOException;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.nio.IntBuffer;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.jspecify.annotations.Nullable;
import org.lwjgl.stb.STBImage;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Runs Pure Metal's Vibrant Visuals passes (vibrantvisuals/shaders, translated to Metal at build time by tools/vibrantvisuals/TranslateVibrantVisuals.java) over
 * the world: the passes of the pass table ({@code assets/puremetal/vibrantvisuals/passes.txt}) in order, with Iris' buffer rules (a pass that reads the buffer it writes writes the
 * other texture of its pair, which then becomes the current one; buffers marked clear start each frame cleared, the others keep their content).
 *
 * <p>Two steps per frame: {@link #segmentDeferred} after the opaque world (depth copy, unpacking the world color into the G-buffer, the deferred
 * lighting, written back into the world color) and {@link #composite} before the hand (the composite chain and the final
 * pass, written into the world color). Render thread only. Everything is freed by {@link #release}.
 */
public final class MetalVibrantVisuals {
    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    private static final String ROOT = "/assets/puremetal/vibrantvisuals/";
    /** Format codes of pm_vv_texture / pm_vv_pipeline. */
    private static final int F_RGBA8 = 0, F_RGBA16 = 1, F_RGBA16F = 2, F_RGBA32F = 3, F_R11G11B10F = 4, F_R32F = 5;
    private static final int BUFFERS = 16;
    /** Target index of the pass table meaning "the world color" ("out" of final; the deferred pass also writes its colortex0 there). */
    private static final int OUT = -1;

    private record Pass(String name, int[] targets, String[] samplers, long label) {
    }

    private static final class Table {
        int uboSize;
        final Map<String, int[]> uniforms = new LinkedHashMap<>();
        final Map<String, List<Pass>> passes = new HashMap<>();
        final int[] format = new int[BUFFERS];
        final boolean[] clear = new boolean[BUFFERS];
        final float[][] size = new float[BUFFERS][];
    }

    private static @Nullable Table table;
    private static boolean tableFailed;

    // ---- per dimension state (freed by release) ------------------------------------------------------------------------------------
    private static @Nullable String dimension;
    private static long library;
    private static final Map<String, Long> PIPELINES = new HashMap<>();
    private static boolean libraryFailed;
    private static final long[][] TEX = new long[BUFFERS][2];
    private static final int[] CURRENT = new int[BUFFERS];
    private static final boolean[] NEEDS_ALT = new boolean[BUFFERS];
    private static final boolean[] CLEAR_EACH_FRAME = new boolean[BUFFERS];
    private static long depth0, depth1, shadowPlaceholder;
    /**
     * The two shadow maps traced from the voxel volume (pm_vv_shadow), the front one being shadowtex0, and their pipeline; shadowReady: the front holds this
     * frame's plan ({@link #SHADOW}).
     */
    private static final long[] shadowMaps = new long[2];
    private static int shadowFront;
    private static long shadowPipe;
    /** The shadow map passes of each frame, planned by Vibrant Visuals before its uniforms (the held shadow angle) and run here. */
    public static final io.github.imcinq.puremetal.visual.vibrantvisuals.VibrantVisualsShadow.Schedule SHADOW = new io.github.imcinq.puremetal.visual.vibrantvisuals.VibrantVisualsShadow.Schedule();
    /** -Dpuremetal.vibrantVisualsShadows=false: no traced map, shadowtex0 stays the lit placeholder (A/B). */
    private static final boolean SHADOWS_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.vibrantVisualsShadows"));
    private static final boolean WATER_OFF = "false".equalsIgnoreCase(System.getProperty("puremetal.vibrantVisualsWater"));
    private static boolean shadowPipeFailed, shadowReady, warnedShadow;
    private static @Nullable ByteBuffer shadowBlock, shadowRects, shadowBoxes;
    private static int shadowBoxCount;
    /**
     * Vibrant Visuals' water: the mark buffer the translucent terrain's water mark variants write (w x h x 8 bytes), its resolve texture (pmWater) and pipeline, and the
     * 64 byte info block of the variants (still, flow and overlay sprite rectangles, the size, z = 1: water writes color 0). The window is open from the end of
     * the deferred step (the buffer just cleared) to the composite.
     */
    private static long waterMark, waterTex, waterPipe;
    private static boolean waterPipeFailed, waterWindow, waterCleared, waterSpritesKnown, warnedWater;
    private static @Nullable ByteBuffer waterInfo;
    /** Distant Horizons' LOD depth of this frame (VibrantVisuals.fill), 0 without DH. */
    private static long dhDepth;
    private static int width, height;
    private static final Map<String, Long> CUSTOM = new HashMap<>();
    private static long samplerLinearClamp, samplerNearestClamp, samplerNearestRepeat;
    /** Textures made this frame: under Metal 4 they are resident from the next command buffer on, so the passes wait a frame. */
    private static boolean freshTargets;
    private static boolean keepCleared;
    /** The deferred step ran this frame (composite then reads its colortex0 from the world color). */
    private static boolean deferredDone;
    private static boolean worldIsColortex0;
    private static boolean warnedPass;

    private MetalVibrantVisuals() {
    }

    /** True when the pass table and the dimension's library can be used (loads them on first use). */
    public static boolean ready(final String dim) {
        Table t = table();
        if (t == null) {
            return false;
        }
        MetalDevice device = MetalDevice.current;
        if (device == null) {
            return false;
        }
        if (!dim.equals(dimension)) {
            release();
            dimension = dim;
        }
        if (library == 0L && !libraryFailed) {
            library = loadLibrary(device.handle(), dim);
            libraryFailed = library == 0L;
            if (library != 0L) {
                LOGGER.info("Pure Metal: Vibrant Visuals loaded ({}, {} passes)", dim, t.passes.get(dim).size());
            }
        }
        return library != 0L;
    }

    /** The uniform block size and the byte offset of each uniform (name to {offset, type code}); null when the table is missing. */
    public static @Nullable Map<String, int[]> uniformLayout() {
        Table t = table();
        return t == null ? null : t.uniforms;
    }

    public static int uniformBytes() {
        Table t = table();
        return t == null ? 0 : t.uboSize;
    }

    /** Hands a custom texture (PNG bytes) to the passes, by its sampler name; replaces an earlier one. False when it does not decode. */
    public static boolean customTexture(final String sampler, final ByteBuffer png) {
        MetalDevice device = MetalDevice.current;
        if (device == null || CUSTOM.containsKey(sampler)) {
            return device != null;
        }
        try (MemoryStack stack = MemoryStack.stackPush()) {
            IntBuffer w = stack.mallocInt(1), h = stack.mallocInt(1), c = stack.mallocInt(1);
            ByteBuffer pixels = STBImage.stbi_load_from_memory(png, w, h, c, 4);
            if (pixels == null) {
                LOGGER.warn("Pure Metal: Vibrant Visuals texture {} did not decode ({})", sampler, STBImage.stbi_failure_reason());
                return false;
            }
            try {
                long tex = MetalNative.vvTextureRgba8(device.handle(), w.get(0), h.get(0), MemoryUtil.memAddress(pixels));
                if (tex == 0L) {
                    return false;
                }
                CUSTOM.put(sampler, tex);
                freshTargets = true;
                return true;
            } finally {
                STBImage.stbi_image_free(pixels);
            }
        }
    }

    /** True once the named custom texture was handed over. */
    public static boolean hasCustomTexture(final String sampler) {
        return CUSTOM.containsKey(sampler);
    }

    /**
     * Makes the buffers for a world of {@code w} x {@code h}. Returns true when the passes can run this frame: false when something was made just now (the
     * passes wait one frame, see {@link #freshTargets}) or could not be made.
     */
    public static boolean prepareFrame(final int w, final int h) {
        Table t = table();
        MetalDevice device = MetalDevice.current;
        if (t == null || device == null || library == 0L || w <= 0 || h <= 0) {
            return false;
        }
        deferredDone = false;
        worldIsColortex0 = false;
        waterWindow = waterCleared = false;
        if (w != width || h != height || depth0 == 0L) {
            releaseTargets();
            if (!allocate(device.handle(), t, w, h)) {
                releaseTargets();
                return false;
            }
            width = w;
            height = h;
            freshTargets = true;
        }
        if (freshTargets) {
            freshTargets = false;
            return false;
        }
        return true;
    }

    /**
     * After the opaque world, inside the world pass behind {@code backend} (classic path): splits the pass and runs the deferred step in the gap.
     * {@code ubo}: the uniform block of this frame (direct, {@link #uniformBytes} long). False when nothing ran.
     */
    public static boolean segmentDeferred(final RenderPassBackend backend, final ByteBuffer ubo) {
        return backend instanceof MetalRenderPass pass && pass.segment((device, color, depth) -> deferred(device, color, depth, ubo));
    }

    /** The deferred step without a render pass open (the OIT path, where the opaque world pass has just closed). */
    public static boolean standaloneDeferred(final GpuTextureView color, final GpuTextureView depth, final ByteBuffer ubo) {
        if (!(color instanceof MetalTextureView c) || !(depth instanceof MetalTextureView d) || c.isClosed() || d.isClosed()) {
            return false;
        }
        MetalDevice device = MetalDevice.current;
        if (device == null) {
            return false;
        }
        c.metalTexture().beforeWrite(false);
        return deferred(device.handle(), c.handle(), d.handle(), ubo);
    }

    /** Before the hand (P2a): the composite chain and the final pass over the world color {@code color} with the final depth. False when nothing ran. */
    public static boolean composite(final GpuTextureView color, final GpuTextureView depth, final ByteBuffer ubo) {
        if (!deferredDone || !(color instanceof MetalTextureView c) || !(depth instanceof MetalTextureView d) || c.isClosed() || d.isClosed()) {
            return false;
        }
        deferredDone = false;
        MetalDevice device = MetalDevice.current;
        Table t = table;
        if (device == null || t == null) {
            return false;
        }
        c.metalTexture().beforeWrite(false);
        long dev = device.handle();
        List<Pass> passes = t.passes.get(dimension);
        boolean after = false;
        for (Pass p : passes) {
            boolean water = p.name.equals("pm_water");
            if (!after && (water || p.name.equals("pm_rescale"))) {
                after = true;
                // The depth copy again, now with the translucents: depthtex0 of the composite passes.
                if (!run(dev, t, passes.get(0), c.handle(), d.handle(), ubo, false)) {
                    return false;
                }
            }
            if (water && !resolveWater(dev)) {
                return false;
            }
            if (after && !run(dev, t, p, c.handle(), d.handle(), ubo, false)) {
                return false;
            }
        }
        return true;
    }

    private static boolean deferred(final long dev, final long color, final long depth, final ByteBuffer ubo) {
        Table t = table;
        if (t == null || library == 0L || depth0 == 0L) {
            return false;
        }
        if (!clearBuffers(dev)) {
            return false;
        }
        shadowPass(dev);
        for (Pass p : t.passes.get(dimension)) {
            if (p.name.equals("pm_water") || p.name.equals("pm_rescale")) {
                break;
            }
            if (!run(dev, t, p, color, depth, ubo, true)) {
                return false;
            }
        }
        // the water marks of this frame's translucent draws start now
        waterCleared = !WATER_OFF && waterSpritesKnown && waterMark != 0L && MetalNative.vvBufferClear(dev, waterMark) == 1;
        waterWindow = waterCleared;
        deferredDone = true;
        return true;
    }

    /** Clears the buffers a frame reads before writing and, once, the buffers that keep their content. */
    private static boolean clearBuffers(final long dev) {
        try (MemoryStack stack = MemoryStack.stackPush()) {
            List<Long> list = new ArrayList<>();
            List<float[]> colors = new ArrayList<>();
            for (int i = 0; i < BUFFERS; i++) {
                if (CLEAR_EACH_FRAME[i] && TEX[i][CURRENT[i]] != 0L) {
                    list.add(TEX[i][CURRENT[i]]);
                    colors.add(new float[] {0, 0, 0, 0});
                }
                if (!keepCleared) {
                    for (int k = 0; k < 2; k++) {
                        if (TEX[i][k] != 0L && !(CLEAR_EACH_FRAME[i] && k == CURRENT[i])) {
                            list.add(TEX[i][k]);
                            colors.add(new float[] {0, 0, 0, 0});
                        }
                    }
                }
            }
            if (!keepCleared) {
                // shadow.glsl's "no caster" (the placeholder stands in for the shadow map and DH's depth while they are missing)
                list.add(shadowPlaceholder);
                colors.add(new float[] {-1.0e30F, -1.0e30F, -1.0e30F, -1.0e30F});
                keepCleared = true;
            }
            if (list.isEmpty()) {
                return true;
            }
            ByteBuffer targets = stack.malloc(list.size() * 8);
            ByteBuffer rgba = stack.malloc(list.size() * 16);
            for (int i = 0; i < list.size(); i++) {
                targets.putLong(i * 8, list.get(i));
                for (int k = 0; k < 4; k++) {
                    rgba.putFloat(i * 16 + k * 4, colors.get(i)[k]);
                }
            }
            return MetalNative.vvClear(dev, MemoryUtil.memAddress(targets), MemoryUtil.memAddress(rgba), list.size()) == list.size();
        }
    }

    /** Encodes one pass. {@code deferredStep}: the pass runs after the opaque world (depthtex0 is the opaque depth then, as in Iris' deferred). */
    private static boolean run(final long dev, final Table t, final Pass p, final long world, final long worldDepth, final ByteBuffer ubo, final boolean deferredStep) {
        boolean depthPass = p.name.equals("pm_depth");
        int n = p.targets.length;
        int[] formats = new int[n];
        long[] targets = new long[n];
        int[] flip = new int[n];
        boolean[] toWorld = new boolean[n];
        for (int i = 0; i < n; i++) {
            int b = p.targets[i];
            flip[i] = -1;
            if (depthPass) {
                // pm_depth's one target: the opaque depth copy in the deferred step, the final one before composite.
                boolean opaque = deferredStep;
                targets[i] = opaque ? depth1 : depth0;
                formats[i] = F_R32F;
            } else if (b == OUT || (b == 0 && p.name.equals("deferred"))) {
                targets[i] = world;
                formats[i] = F_RGBA16F;
                toWorld[i] = true;
            } else {
                boolean reads = reads(p, b);
                int side = reads && !(b == 0 && worldIsColortex0) ? 1 - CURRENT[b] : CURRENT[b];
                targets[i] = TEX[b][side];
                formats[i] = t.format[b];
                flip[i] = side;
            }
            if (targets[i] == 0L) {
                return fail(p, "target " + b + " missing");
            }
        }
        long pipe = pipeline(dev, p, formats);
        if (pipe == 0L) {
            return fail(p, "no pipeline");
        }
        int count = p.samplers.length;
        try (MemoryStack stack = MemoryStack.stackPush()) {
            ByteBuffer tb = stack.malloc(Math.max(1, n) * 8);
            for (int i = 0; i < n; i++) {
                tb.putLong(i * 8, targets[i]);
            }
            ByteBuffer tex = stack.malloc(Math.max(1, count) * 8);
            ByteBuffer smp = stack.malloc(Math.max(1, count) * 8);
            for (int i = 0; i < count; i++) {
                String s = p.samplers[i];
                long texture = texture(s, world, worldDepth, deferredStep);
                if (texture == 0L) {
                    return fail(p, "texture " + s + " missing");
                }
                tex.putLong(i * 8, texture);
                smp.putLong(i * 8, sampler(s));
            }
            if (MetalNative.vvPass(dev, pipe, MemoryUtil.memAddress(tb), n, MemoryUtil.memAddress(tex), MemoryUtil.memAddress(smp), count,
                MemoryUtil.memAddress(ubo), t.uboSize, p.label) != 1) {
                return fail(p, "refused");
            }
        }
        for (int i = 0; i < n; i++) {
            int b = p.targets[i];
            if (toWorld[i]) {
                if (b == 0) {
                    worldIsColortex0 = true;
                }
            } else if (flip[i] >= 0) {
                CURRENT[b] = flip[i];
                if (b == 0) {
                    worldIsColortex0 = false;
                }
            }
        }
        return true;
    }

    private static boolean reads(final Pass p, final int buffer) {
        String name = "colortex" + buffer;
        for (String s : p.samplers) {
            if (s.equals(name)) {
                return true;
            }
        }
        return false;
    }

    private static boolean fail(final Pass p, final String why) {
        if (!warnedPass) {
            warnedPass = true;
            LOGGER.warn("Pure Metal: Vibrant Visuals pass {} could not run ({}); the frame keeps what was drawn so far (logged once)", p.name, why);
        }
        return false;
    }

    /**
     * This frame's shadow maps: {@code planned} when {@link #SHADOW} holds this frame's plan and {@code boxes} its {@code boxCount} player boxes (VVBox floats);
     * false when the map cannot be traced this frame (shadowtex0 is then the lit placeholder). The voxel block (MetalVoxels.debugParams) must be filled.
     */
    public static void shadowFrame(final boolean planned, final float[] boxes, final int boxCount) {
        if (!planned || SHADOWS_OFF) {
            SHADOW.reset();
            shadowReady = false;
            return;
        }
        if (shadowBlock == null) {
            int f = io.github.imcinq.puremetal.visual.vibrantvisuals.VibrantVisualsShadow.FLOATS;
            shadowBlock = ByteBuffer.allocateDirect(f * 4).order(java.nio.ByteOrder.LITTLE_ENDIAN);
            shadowRects = ByteBuffer.allocateDirect(64 * 16).order(java.nio.ByteOrder.LITTLE_ENDIAN);
            shadowBoxes = ByteBuffer.allocateDirect(io.github.imcinq.puremetal.visual.vibrantvisuals.VibrantVisualsShadow.MAX_BOXES * 48).order(java.nio.ByteOrder.LITTLE_ENDIAN);
        }
        shadowBoxCount = Math.min(boxCount, io.github.imcinq.puremetal.visual.vibrantvisuals.VibrantVisualsShadow.MAX_BOXES);
        for (int i = 0; i < shadowBoxCount * 12; i++) {
            shadowBoxes.putFloat(i * 4, boxes[i]);
        }
    }

    /**
     * Runs this frame's shadow plan (VibrantVisualsShadow.Schedule: a whole trace, the scroll after a cell change, a slice of a job, the player box patch), before
     * the deferred passes. A plan runs once; a failed step forgets both maps (the next plan traces anew).
     */
    private static void shadowPass(final long dev) {
        io.github.imcinq.puremetal.visual.vibrantvisuals.VibrantVisualsShadow.Schedule s = SHADOW;
        if (!s.pending()) {
            return;
        }
        if (shadowPipe == 0L && !shadowPipeFailed) {
            shadowPipe = MetalNative.vvShadowPipeline(dev);
            shadowPipeFailed = shadowPipe == 0L;
        }
        long vol = MetalVoxels.volumeHandle(), coarse = MetalVoxels.coarseHandle(), vox = MetalVoxels.debugParamsAddress();
        boolean ok = shadowPipe != 0L && shadowMaps[0] != 0L && shadowMaps[1] != 0L && vol != 0L && coarse != 0L && vox != 0L && shadowBlock != null;
        int f = shadowFront;
        int res = io.github.imcinq.puremetal.visual.vibrantvisuals.VibrantVisualsShadow.RESOLUTION;
        ok = ok && (!s.full || shadowTrace(dev, f, s.display, null, 0, 0, vol, coarse, vox));
        ok = ok && (s.cleanCount == 0 || shadowTrace(dev, f, s.clean, s.cleanRects, s.cleanCount, 0, vol, coarse, vox));
        if (ok && s.scroll) {
            ok = shadowTrace(dev, 1 - f, s.scrollParams, null, 0, 0, vol, coarse, vox);
            f = 1 - f;
        }
        if (ok && s.sliceY0 >= 0) {
            ok = shadowTrace(dev, 1 - f, s.jobParams, new int[] {0, s.sliceY0, res, s.sliceY1 - s.sliceY0}, 1, 0, vol, coarse, vox);
            f = s.swapAfterSlice ? 1 - f : f;
        }
        ok = ok && (s.patchCount == 0 || shadowTrace(dev, f, s.display, s.patchRects, s.patchCount, shadowBoxCount, vol, coarse, vox));
        shadowFront = f;
        shadowReady = ok;
        if (ok) {
            s.executed();
        } else {
            s.reset();
            if (!warnedShadow) {
                warnedShadow = true;
                LOGGER.warn("Pure Metal: Vibrant Visuals' shadow map could not be traced (pipeline {}); shadows stay off (logged once)", shadowPipe != 0L ? "ready" : "missing");
            }
        }
    }

    /** One pm_vv_shadow call into map {@code target} (the other map is the one it reuses), over {@code rectCount} rects of {@code rects} or the whole map. */
    private static boolean shadowTrace(final long dev, final int target, final float[] params, final int @Nullable [] rects, final int rectCount, final int boxes,
        final long vol, final long coarse, final long vox) {
        ByteBuffer block = shadowBlock, rb = shadowRects, bb = shadowBoxes;
        for (int i = 0; i < params.length; i++) {
            block.putFloat(i * 4, params[i]);
        }
        for (int i = 0; i < rectCount * 4; i++) {
            rb.putInt(i * 4, rects[i]);
        }
        return MetalNative.vvShadow(dev, shadowPipe, shadowMaps[target], shadowMaps[1 - target], vol, coarse, vox, MetalVoxels.DEBUG_PARAM_BYTES,
            MemoryUtil.memAddress(block), block.capacity(), MemoryUtil.memAddress(rb), rectCount, MemoryUtil.memAddress(bb), boxes) == 1;
    }

    /**
     * This frame's water sprite rectangles (u0, v0, u1, v1 of the still, flowing and overlay sprite, 12 floats), or null when they are unknown (the window then
     * stays shut: no water is marked and the game's water draws as it is).
     */
    public static void waterSprites(final float @Nullable [] rects) {
        waterSpritesKnown = rects != null;
        if (rects == null) {
            return;
        }
        ByteBuffer b = waterInfo;
        if (b == null) {
            b = waterInfo = ByteBuffer.allocateDirect(64).order(java.nio.ByteOrder.LITTLE_ENDIAN);
        }
        for (int i = 0; i < 12; i++) {
            b.putFloat(i * 4, rects[i]);
        }
        b.putInt(48, width);
        b.putInt(52, height);
        b.putInt(56, 1);
        b.putInt(60, 0);
    }

    /** True from the end of the deferred step to the composite while the water is marked: translucent terrain then draws through its water variant. */
    public static boolean waterWindowOpen() {
        return waterWindow;
    }

    /** Binds the mark buffer and the info block for a water mark variant in the open render pass. False: the variant must not draw. */
    static boolean bindWater(final long device) {
        ByteBuffer info = waterInfo;
        return waterWindow && info != null && info.getInt(48) == width && info.getInt(52) == height
            && MetalNative.vvBindWater(device, waterMark, MemoryUtil.memAddress(info)) == 1;
    }

    /**
     * Before pm_water: the marks of this frame into pmWater, or pmWater cleared when there are none (water.fsh then writes no water and keeps colortex1/2).
     * Closes the window. False when nothing could be encoded.
     */
    private static boolean resolveWater(final long dev) {
        boolean marked = waterWindow && waterCleared;
        waterWindow = false;
        if (marked && waterPipe == 0L && !waterPipeFailed) {
            waterPipe = MetalNative.vvWaterPipeline(dev);
            waterPipeFailed = waterPipe == 0L;
        }
        if (marked && waterPipe != 0L && MetalNative.vvWaterResolve(dev, waterPipe, waterTex, waterMark) == 1) {
            return true;
        }
        if (marked && !warnedWater) {
            warnedWater = true;
            LOGGER.warn("Pure Metal: Vibrant Visuals' water marks could not be resolved; the water stays without Vibrant Visuals' surface (logged once)");
        }
        try (MemoryStack stack = MemoryStack.stackPush()) {
            ByteBuffer targets = stack.malloc(8);
            targets.putLong(0, waterTex);
            ByteBuffer rgba = stack.calloc(16);
            return waterTex != 0L && MetalNative.vvClear(dev, MemoryUtil.memAddress(targets), MemoryUtil.memAddress(rgba), 1) == 1;
        }
    }

    /** This frame's Distant Horizons depth texture (read by depth.fsh where the game drew nothing), or null. */
    public static void dhDepth(final com.mojang.renderpearl.api.textures.@Nullable GpuTexture texture) {
        dhDepth = texture instanceof MetalTexture t && !t.isClosed() ? t.handle() : 0L;
    }

    private static long texture(final String s, final long world, final long worldDepth, final boolean deferredStep) {
        if (s.startsWith("colortex")) {
            int b = Integer.parseInt(s.substring(8));
            return b == 0 && worldIsColortex0 ? world : TEX[b][CURRENT[b]];
        }
        return switch (s) {
            case "depthtex0" -> deferredStep ? depth1 : depth0;
            case "depthtex1", "depthtex2" -> depth1;
            case "shadowtex0", "shadowtex1" -> shadowReady ? shadowMaps[shadowFront] : shadowPlaceholder;
            case "pmDhDepth" -> dhDepth != 0L ? dhDepth : shadowPlaceholder;
            case "pmWater" -> waterTex;
            case "pmWorld" -> world;
            case "pmDepth", "pmDepthOpaque" -> worldDepth;
            default -> {
                Long c = CUSTOM.get(s);
                yield c == null ? 0L : c;
            }
        };
    }

    private static long sampler(final String s) {
        // buffers filtered and clamped; the game's own textures (cloudTex) nearest and repeating; depth nearest.
        if (s.startsWith("colortex")) {
            return samplerLinearClamp;
        }
        if (CUSTOM.containsKey(s)) {
            return samplerNearestRepeat;
        }
        return samplerNearestClamp;
    }

    private static long pipeline(final long dev, final Pass p, final int[] formats) {
        StringBuilder key = new StringBuilder(p.name);
        for (int f : formats) {
            key.append(':').append(f);
        }
        String k = key.toString();
        Long cached = PIPELINES.get(k);
        if (cached != null) {
            return cached;
        }
        long pipe;
        try (MemoryStack stack = MemoryStack.stackPush()) {
            ByteBuffer vs = stack.UTF8("vv_" + p.name + "_vs");
            ByteBuffer fs = stack.UTF8("vv_" + p.name + "_fs");
            IntBuffer f = stack.mallocInt(formats.length);
            f.put(formats).flip();
            pipe = MetalNative.vvPipeline(dev, library, MemoryUtil.memAddress(vs), MemoryUtil.memAddress(fs), MemoryUtil.memAddress(f), formats.length);
        }
        PIPELINES.put(k, pipe);
        return pipe;
    }

    private static boolean allocate(final long dev, final Table t, final int w, final int h) {
        List<Pass> passes = t.passes.get(dimension);
        java.util.Arrays.fill(NEEDS_ALT, false);
        java.util.Arrays.fill(CLEAR_EACH_FRAME, false);
        boolean[] used = new boolean[BUFFERS];
        boolean[] written = new boolean[BUFFERS];
        for (Pass p : passes) {
            for (String s : p.samplers) {
                if (s.startsWith("colortex")) {
                    int b = Integer.parseInt(s.substring(8));
                    used[b] = true;
                    if (!written[b] && t.clear[b]) {
                        CLEAR_EACH_FRAME[b] = true;
                    }
                }
            }
            for (int b : p.targets) {
                if (b >= 0 && b < BUFFERS) {
                    used[b] = true;
                    written[b] = true;
                    if (reads(p, b)) {
                        NEEDS_ALT[b] = true;
                    }
                }
            }
        }
        for (int b = 0; b < BUFFERS; b++) {
            if (!used[b]) {
                continue;
            }
            float[] s = t.size[b];
            int bw = s[0] > 1.0F ? (int)s[0] : Math.max(1, (int)(w * s[0]));
            int bh = s[1] > 1.0F ? (int)s[1] : Math.max(1, (int)(h * s[1]));
            for (int k = 0; k < (NEEDS_ALT[b] ? 2 : 1); k++) {
                TEX[b][k] = texture(dev, t.format[b], bw, bh, "colortex" + b + (k == 0 ? "" : " alt"));
                if (TEX[b][k] == 0L) {
                    return false;
                }
            }
            CURRENT[b] = 0;
        }
        depth0 = texture(dev, F_R32F, w, h, "depthtex0");
        depth1 = texture(dev, F_R32F, w, h, "depthtex1");
        waterTex = texture(dev, F_RGBA32F, w, h, "pmWater");
        waterMark = MetalNative.vvBuffer(dev, (long)w * h * 12L);   // three words per pixel (WaterMarkPatch)
        if (shadowPlaceholder == 0L) {
            shadowPlaceholder = texture(dev, F_R32F, 1, 1, "shadowtex0");
        }
        for (int i = 0; i < 2; i++) {
            if (shadowMaps[i] == 0L) {
                int r = io.github.imcinq.puremetal.visual.vibrantvisuals.VibrantVisualsShadow.RESOLUTION;
                shadowMaps[i] = texture(dev, F_R32F, r, r, "shadowtex0 voxels " + i);
            }
        }
        // new buffers: the maps are traced anew
        shadowReady = false;
        SHADOW.reset();
        if (samplerLinearClamp == 0L) {
            samplerLinearClamp = MetalNative.samplerCreate(dev, 1, 1, 1, 1, 0, 1, 0.0F);
            samplerNearestClamp = MetalNative.samplerCreate(dev, 1, 1, 0, 0, 0, 1, 0.0F);
            samplerNearestRepeat = MetalNative.samplerCreate(dev, 0, 0, 0, 0, 0, 1, 0.0F);
        }
        keepCleared = false;
        return depth0 != 0L && depth1 != 0L && waterTex != 0L && waterMark != 0L && shadowPlaceholder != 0L && shadowMaps[0] != 0L && shadowMaps[1] != 0L && samplerLinearClamp != 0L && samplerNearestClamp != 0L
            && samplerNearestRepeat != 0L;
    }

    private static long texture(final long dev, final int format, final int w, final int h, final String name) {
        try (MemoryStack stack = MemoryStack.stackPush()) {
            return MetalNative.vvTexture(dev, format, w, h, MemoryUtil.memAddress(stack.UTF8(name)));
        }
    }

    private static void releaseTargets() {
        for (int b = 0; b < BUFFERS; b++) {
            for (int k = 0; k < 2; k++) {
                if (TEX[b][k] != 0L) {
                    MetalNative.release(TEX[b][k]);
                    TEX[b][k] = 0L;
                }
            }
            CURRENT[b] = 0;
        }
        if (depth0 != 0L) {
            MetalNative.release(depth0);
        }
        if (depth1 != 0L) {
            MetalNative.release(depth1);
        }
        for (long r : new long[] {waterTex, waterMark}) {
            if (r != 0L) {
                MetalNative.release(r);
            }
        }
        depth0 = depth1 = waterTex = waterMark = 0L;
        waterWindow = waterCleared = false;
        width = height = 0;
        deferredDone = false;
    }

    /** Frees everything (Vibrant Visuals turned off, a new dimension, no level). The pass table stays. */
    public static void release() {
        releaseTargets();
        for (long p : PIPELINES.values()) {
            if (p != 0L) {
                MetalNative.release(p);
            }
        }
        PIPELINES.clear();
        for (long c : CUSTOM.values()) {
            MetalNative.release(c);
        }
        CUSTOM.clear();
        for (long s : new long[] {shadowPlaceholder, shadowMaps[0], shadowMaps[1], shadowPipe, waterPipe, samplerLinearClamp, samplerNearestClamp, samplerNearestRepeat, library}) {
            if (s != 0L) {
                MetalNative.release(s);
            }
        }
        waterPipe = 0L;
        waterPipeFailed = warnedWater = false;
        shadowPlaceholder = shadowMaps[0] = shadowMaps[1] = shadowPipe = samplerLinearClamp = samplerNearestClamp = samplerNearestRepeat = library = 0L;
        shadowPipeFailed = shadowReady = warnedShadow = false;
        SHADOW.reset();
        libraryFailed = false;
        dimension = null;
        keepCleared = false;
        warnedPass = false;
    }

    private static long loadLibrary(final long dev, final String dim) {
        byte[] bytes = resource(dim + ".metallib");
        if (bytes == null) {
            LOGGER.warn("Pure Metal: Vibrant Visuals library {} is missing from the jar", dim);
            return 0L;
        }
        ByteBuffer data = MemoryUtil.memAlloc(bytes.length);
        try {
            data.put(bytes).flip();
            return MetalNative.vvLibrary(dev, MemoryUtil.memAddress(data), bytes.length);
        } finally {
            MemoryUtil.memFree(data);
        }
    }

    private static byte @Nullable [] resource(final String name) {
        try (InputStream in = MetalVibrantVisuals.class.getResourceAsStream(ROOT + name)) {
            return in == null ? null : in.readAllBytes();
        } catch (IOException e) {
            return null;
        }
    }

    private static long label(final String name) {
        byte[] b = ("Vibrant Visuals " + name + "\0").getBytes(StandardCharsets.UTF_8);
        ByteBuffer buf = MemoryUtil.memAlloc(b.length); // shortcut: one small allocation per pass name, kept for the game's lifetime (a few dozen)
        buf.put(b).flip();
        return MemoryUtil.memAddress(buf);
    }

    private static @Nullable Table table() {
        if (table != null || tableFailed) {
            return table;
        }
        byte[] bytes = resource("passes.txt");
        if (bytes == null) {
            tableFailed = true;
            LOGGER.warn("Pure Metal: Vibrant Visuals pass table is missing from the jar");
            return null;
        }
        try {
            table = parse(new String(bytes, StandardCharsets.UTF_8));
        } catch (RuntimeException e) {
            tableFailed = true;
            LOGGER.warn("Pure Metal: Vibrant Visuals pass table is broken: {}", e.toString());
        }
        return table;
    }

    /** Parses passes.txt (see TranslateVibrantVisuals: ubo, u, pass/vs/fs triples per dimension, buffer lines). */
    static Table parse(final String text) {
        Table t = new Table();
        String[] lines = text.split("\n");
        for (int i = 0; i < lines.length; i++) {
            String line = lines[i].trim();
            if (line.isEmpty() || line.startsWith("#")) {
                continue;
            }
            String[] w = line.split(" ");
            switch (w[0]) {
                case "ubo" -> t.uboSize = Integer.parseInt(w[1]);
                case "u" -> t.uniforms.put(w[1], new int[] {Integer.parseInt(w[3]), typeCode(w[2])});
                case "pass" -> {
                    // pass <dim> <name> targets <list>, then "vs ..." and "fs slot:name ..."
                    String dim = w[1];
                    String name = w[2];
                    String[] list = w[4].split(",");
                    int[] targets = new int[list.length];
                    for (int k = 0; k < list.length; k++) {
                        targets[k] = list[k].equals("out") ? OUT : Integer.parseInt(list[k]);
                    }
                    String fs = lines[i + 2].trim();
                    if (!lines[i + 1].trim().equals("vs") || !fs.startsWith("fs")) {
                        throw new IllegalStateException("vertex samplers or a missing fs line at pass " + name);
                    }
                    String[] slots = fs.length() > 2 ? fs.substring(3).trim().split(" ") : new String[0];
                    String[] samplers = new String[slots.length];
                    for (int k = 0; k < slots.length; k++) {
                        String[] sv = slots[k].split(":");
                        if (Integer.parseInt(sv[0]) != k) {
                            throw new IllegalStateException("sampler slots out of order at pass " + name);
                        }
                        samplers[k] = sv[1];
                    }
                    t.passes.computeIfAbsent(dim, d -> new ArrayList<>()).add(new Pass(name, targets, samplers, label(name)));
                    i += 2;
                }
                case "buffer" -> {
                    int b = Integer.parseInt(w[1]);
                    t.format[b] = switch (w[2]) {
                        case "RGBA8" -> F_RGBA8;
                        case "RGBA16" -> F_RGBA16;
                        case "RGBA16F" -> F_RGBA16F;
                        case "RGBA32F" -> F_RGBA32F;
                        case "R11F_G11F_B10F" -> F_R11G11B10F;
                        default -> throw new IllegalStateException("unknown format " + w[2]);
                    };
                    t.clear[b] = w[3].equals("clear");
                    String[] s = w[4].split("x");
                    t.size[b] = s.length == 1 ? new float[] {Float.parseFloat(s[0]), Float.parseFloat(s[0])}
                        : new float[] {Float.parseFloat(s[0]), Float.parseFloat(s[1])};
                }
                default -> throw new IllegalStateException("unknown line " + line);
            }
        }
        if (t.uboSize <= 0 || t.passes.isEmpty()) {
            throw new IllegalStateException("empty table");
        }
        return t;
    }

    /** Uniform type codes for the writer: 0 float, 1 int, 2 bool, 3 vec2, 4 ivec2, 5 vec3, 6 ivec3, 7 vec4, 8 mat4. */
    private static int typeCode(final String type) {
        return switch (type) {
            case "float" -> 0;
            case "int" -> 1;
            case "bool" -> 2;
            case "vec2" -> 3;
            case "ivec2" -> 4;
            case "vec3" -> 5;
            case "ivec3" -> 6;
            case "vec4" -> 7;
            case "mat4" -> 8;
            default -> throw new IllegalStateException("unsupported uniform type " + type);
        };
    }
}
