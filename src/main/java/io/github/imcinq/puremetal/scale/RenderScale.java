package io.github.imcinq.puremetal.scale;

import com.mojang.blaze3d.pipeline.RenderTarget;
import com.mojang.blaze3d.pipeline.TextureTarget;
import com.mojang.blaze3d.resource.CrossFrameResourcePool;
import com.mojang.blaze3d.systems.RenderSystem;
import com.mojang.renderpearl.api.GpuFormat;
import com.mojang.renderpearl.api.textures.GpuTexture;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import io.github.imcinq.puremetal.backend.MetalUpscaler;
import io.github.imcinq.puremetal.mixin.LevelRendererAccessor;
import net.minecraft.client.renderer.LevelRenderer;
import org.joml.Vector4fc;
import org.jspecify.annotations.Nullable;

/**
 * Draws the world at a fraction of the window size and upscales it before the HUD is drawn at full size.
 *
 * While the world renders, Minecraft's main target temporarily holds the smaller textures (its contents are swapped with
 * {@link #world}), so everything that draws the world, including objects that kept a reference to the main target such
 * as the sky renderer, lands in them. Afterwards the textures are swapped back and the world is upscaled into the main
 * target.
 */
public final class RenderScale {
    private static @Nullable TextureTarget world;
    private static boolean swapped;
    /** Set by beforeResize when a mod resizes mid-world so resized() leaves all targets full-size until the next frame. */
    private static boolean deferredResize;
    /** Starts set so the first frame sizes the world targets for the saved scale. */
    private static boolean dirty = true;
    private static boolean hadLevel;
    /** This frame's world is drawn jittered and upscaled by MetalFX temporal. */
    private static boolean temporal;
    /** The frame began temporal (the world was jittered), whatever became of it since. */
    private static boolean temporalBegun;
    private static volatile ScaleConfig.@Nullable Upscaler lastUsed;
    /** Where the hand's depth went this frame (a post effect gives it its own target), or null. */
    private static @Nullable RenderTarget handTarget;
    private static boolean temporalKeptWarm;
    private static boolean temporalPrewarmBlocked;

    private RenderScale() {
    }

    /** Render scale applies: below 100% and Minecraft is rendering through Pure Metal. */
    public static boolean enabled() {
        return ScaleConfig.scale() < ScaleConfig.MAX_SCALE && MetalUpscaler.active();
    }

    public static int scaled(final int size) {
        return enabled() ? Math.max(1, Math.round(size * ScaleConfig.worldFraction(ScaleConfig.scale()))) : size;
    }

    static void markDirty() {
        dirty = true;
    }

    /** The scale changed since the last call: the world-sized targets need resizing. */
    public static boolean takeDirty() {
        boolean d = dirty;
        dirty = false;
        return d;
    }

    /**
     * Restores main's full-size textures before GameRenderer.resize runs if a mod triggers a resize mid-world.
     * The remainder of that single frame may draw into an uncleared full-size main target (its clear was skipped while
     * scaling was active) rather than crashing on mismatched attachments; the next frame recovers via {@link #dirty}.
     */
    public static void beforeResize(final RenderTarget main) {
        temporalPrewarmBlocked = false;
        if (swapped && world != null) {
            ((TargetSwap)main).puremetal$swapWith(world);
            swapped = false;
            deferredResize = true;
            dirty = true;
            temporal = false;
            temporalBegun = false;
            handTarget = null;
            TemporalUpscaler.cancel();
        }
    }

    /** After GameRenderer.resize: size the world's own targets (3D HUD depth, entity outlines) to the render scale. */
    public static void resized(final RenderTarget main, final RenderTarget hud3dTarget, final LevelRenderer levelRenderer,
                               final int width, final int height, final boolean hasLevel) {
        if (deferredResize) {
            // Leave main, hud3dTarget and levelRenderer at matching full size for the rest of this frame; next frame re-applies scale.
            deferredResize = false;
            dirty = true;
            return;
        }
        if (!enabled() || !hasLevel) {
            releaseWorld(main, false);
            return;
        }
        int w = scaled(width);
        int h = scaled(height);
        hud3dTarget.resize(w, h);
        resizeOutlineTarget(levelRenderer, w, h);
        ensureWorldTarget(main, w, h);
    }

    /** Applies a scale or world-entry change without reallocating the full-size main target. */
    public static void applyScaleChange(final CrossFrameResourcePool resourcePool, final RenderTarget main,
                                        final RenderTarget hud3dTarget, final LevelRenderer levelRenderer, final boolean hasLevel) {
        if (deferredResize) {
            deferredResize = false;
            dirty = true;
            return;
        }
        if (swapped && world != null) {
            ((TargetSwap)main).puremetal$swapWith(world);
            swapped = false;
        }
        int fullW = main.width;
        int fullH = main.height;
        if (!enabled() || !hasLevel) {
            resourcePool.clear();
            releaseWorld(main, hasLevel && ScaleConfig.keepTemporalWarm());
            if (hud3dTarget.width != fullW || hud3dTarget.height != fullH) {
                hud3dTarget.resize(fullW, fullH);
            }
            resizeOutlineTarget(levelRenderer, fullW, fullH);
            return;
        }
        int w = scaled(fullW);
        int h = scaled(fullH);
        if (hud3dTarget.width != w || hud3dTarget.height != h) {
            resourcePool.clear();
            hud3dTarget.resize(w, h);
        }
        resizeOutlineTarget(levelRenderer, w, h);
        ensureWorldTarget(main, w, h);
    }

    private static void resizeOutlineTarget(final LevelRenderer levelRenderer, final int width, final int height) {
        RenderTarget outlineTarget = ((LevelRendererAccessor)levelRenderer).puremetal$entityOutlineTarget();
        if (outlineTarget != null && (outlineTarget.width != width || outlineTarget.height != height)) {
            outlineTarget.resize(width, height);
        }
    }

    private static void ensureWorldTarget(final RenderTarget main, final int w, final int h) {
        if (swapped && world != null) {
            ((TargetSwap)main).puremetal$swapWith(world);
            swapped = false;
        }
        GpuFormat colorFormat = main.getColorTexture() != null ? main.getColorTexture().getFormat() : GpuFormat.RGBA8_UNORM;
        GpuFormat depthFormat = main.getDepthTexture() != null ? main.getDepthTexture().getFormat() : GpuFormat.D32_FLOAT;
        if (world != null && !formatsMatch(world, colorFormat, depthFormat)) {
            world.destroyBuffers();
            world = null;
        }
        if (world == null) {
            world = new TextureTarget("Pure Metal world", w, h, colorFormat, depthFormat);
        } else if (world.width != w || world.height != h) {
            world.resize(w, h);
        }
    }

    /** Render-thread lifecycle: menus do not need scaled world targets or an upscale pipeline. */
    public static void prepareFrame(final RenderTarget main, final boolean hasLevel) {
        deferredResize = false;
        if (ScaleConfig.refreshEffective()) {
            dirty = true; // the upscaler that really runs (or the Temporal output size) changed under the same settings
            temporalPrewarmBlocked = false;
            if (!enabled()) {
                temporalKeptWarm = false;
            }
        }
        AutoScale.frame(hasLevel);
        if (!hasLevel) {
            if (world != null || hadLevel || temporalKeptWarm || temporalPrewarmBlocked) {
                releaseWorld(main, false);
                MetalUpscaler.trimPoolIfActive();
            }
        } else {
            if (temporalKeptWarm && !ScaleConfig.keepTemporalWarm()) {
                MetalUpscaler.releaseResources();
                temporalKeptWarm = false;
                temporalPrewarmBlocked = false;
            }
            if (!hadLevel && enabled()) {
                // Recreate the targets through the scale-change path on entering a world.
                dirty = true;
            } else if (enabled() ? !ready(main) : world != null) {
                dirty = true; // the targets no longer match the size this frame wants
            }
            if (!enabled() && !temporalKeptWarm && !temporalPrewarmBlocked
                    && ScaleConfig.keepTemporalWarm() && canPrewarmTemporal(main)) {
                GpuTextureView mainView = main.getColorTextureView();
                if (mainView != null && MetalUpscaler.temporalPrewarm(mainView, mainView, ScaleConfig.temporalOutputScale(), TemporalUpscaler.reactiveEnabled())) {
                    temporalKeptWarm = true;
                    TemporalUpscaler.onPrewarm();
                } else {
                    temporalPrewarmBlocked = true;
                }
            }
        }
        hadLevel = hasLevel;
    }

    private static boolean canPrewarmTemporal(final RenderTarget main) {
        if (!temporalDepthSupported(main)) {
            return false;
        }
        float output = ScaleConfig.temporalOutputScale();
        int outW = output < 0.999F ? Math.round(main.width * output) : main.width;
        int outH = output < 0.999F ? Math.round(main.height * output) : main.height;
        int autoW = Math.max(1, Math.round(main.width * ScaleConfig.worldFraction(85)));
        int autoH = Math.max(1, Math.round(main.height * ScaleConfig.worldFraction(85)));
        return outW > autoW && outH > autoH;
    }

    private static void releaseWorld(final RenderTarget main, final boolean keepTemporalWarm) {
        temporal = false;
        temporalBegun = false;
        handTarget = null;
        TemporalUpscaler.cancel();
        if (world != null) {
            if (swapped) {
                ((TargetSwap)main).puremetal$swapWith(world);
                swapped = false;
            }
            world.destroyBuffers();
            world = null;
        }
        if (keepTemporalWarm) {
            temporalKeptWarm = true;
        } else {
            temporalKeptWarm = false;
            temporalPrewarmBlocked = false;
            MetalUpscaler.releaseResources();
        }
    }

    /** The scaler that produced the last upscaled frame (for the F3 line), or null before the first one. */
    public static ScaleConfig.@Nullable Upscaler lastUsedUpscaler() {
        return lastUsed;
    }

    private static boolean formatsMatch(final RenderTarget target, final GpuFormat colorFormat, final GpuFormat depthFormat) {
        GpuTexture color = target.getColorTexture();
        GpuTexture depth = target.getDepthTexture();
        return color != null && color.getFormat() == colorFormat
            && depth != null && depth.getFormat() == depthFormat;
    }

    /** The world targets match the main target at the current scale, so this frame can be scaled. */
    public static boolean ready(final RenderTarget main) {
        if (!enabled() || world == null || world.width != scaled(main.width) || world.height != scaled(main.height)) {
            return false;
        }
        GpuTexture mainColor = main.getColorTexture();
        GpuTexture mainDepth = main.getDepthTexture();
        return mainColor != null && mainDepth != null && formatsMatch(world, mainColor.getFormat(), mainDepth.getFormat());
    }

    /** Before the world renders: point the main target at the smaller textures and clear them. */
    public static void begin(final RenderTarget main, final Vector4fc clearColor) {
        if (swapped) {
            return;
        }
        if (!ready(main)) {
            TemporalUpscaler.cancel();
            return;
        }
        // Decide while main is still full-size and world is input-size; the swap exchanges their sizes.
        int dstW = main.width;
        int dstH = main.height;
        temporal = ScaleConfig.effectiveUpscaler() == ScaleConfig.Upscaler.TEMPORAL && temporalDepthSupported(main) && temporalUpscales(main);
        ((TargetSwap)main).puremetal$swapWith(world);
        swapped = true;
        temporalBegun = temporal;
        handTarget = null;
        if (temporal) {
            temporalKeptWarm = false;
            TemporalUpscaler.beginFrame(main.width, main.height, dstW, dstH);
        } else {
            TemporalUpscaler.cancel();
        }
        RenderSystem.getDevice().createCommandEncoder().clearColorAndDepthTextures(main.getColorTexture(), clearColor, main.getDepthTexture(), 0.0);
    }

    private static boolean temporalDepthSupported(final RenderTarget main) {
        GpuTexture depth = main.getDepthTexture();
        if (depth == null) {
            return false;
        }
        GpuFormat format = depth.getFormat();
        return format == GpuFormat.D32_FLOAT || format == GpuFormat.D32_FLOAT_S8_UINT;
    }

    /** Call before the swap (main full-size, world input-size). MetalFX Temporal needs an output larger than the world's image; at 1:1 (rounding at very small sizes) it is skipped. */
    private static boolean temporalUpscales(final RenderTarget main) {
        float output = ScaleConfig.temporalOutputScale();
        int outW = output < 0.999F ? Math.round(main.width * output) : main.width;
        int outH = output < 0.999F ? Math.round(main.height * output) : main.height;
        return outW > world.width && outH > world.height;
    }

    /** The world is being drawn with temporal jitter. */
    public static boolean temporalFrame() {
        return swapped && temporal;
    }

    /** After solid geometry in the world pass: marks opaque pixels so later translucent draws feed the reactive mask. */
    public static void afterSolid(final RenderTarget main) {
        if (swapped && temporal) {
            TemporalUpscaler.afterSolid(main.getColorTextureView());
        }
    }

    /**
     * Just before the hand is drawn (it clears the depth): captures what MetalFX temporal needs from the world's depth.
     * {@code postEffects}: a post effect is active, so the hand's depth goes to {@code hud3d} and the world's stays intact.
     */
    public static void prepareTemporal(final RenderTarget main, final RenderTarget hud3d, final boolean postEffects) {
        if (swapped && temporal) {
            handTarget = postEffects ? hud3d : null;
            if (!TemporalUpscaler.prepare(main.getDepthTextureView(), main.getColorTextureView(), world.getColorTextureView())) {
                temporal = false;
            }
        }
    }

    /** After the world and its post effects: restore the full-size textures and upscale the world into them. */
    public static boolean end(final RenderTarget main) {
        if (!swapped) {
            return false;
        }
        swapped = false;
        ((TargetSwap)main).puremetal$swapWith(world);
        boolean hooks = !temporalBegun || TemporalUpscaler.hooksIntact();
        RenderTarget handDepth = handTarget != null ? handTarget : world;
        boolean done = temporal && hooks && TemporalUpscaler.upscale(
            world.getColorTextureView(),
            handDepth.width == world.width && handDepth.height == world.height ? handDepth.getDepthTextureView() : null,
            main.getColorTextureView()
        );
        temporal = false;
        temporalBegun = false;
        handTarget = null;
        if (done) {
            lastUsed = ScaleConfig.Upscaler.TEMPORAL;
        } else {
            TemporalUpscaler.cancel();
            boolean keepTemporal = hooks && ScaleConfig.effectiveUpscaler() == ScaleConfig.Upscaler.TEMPORAL && ScaleConfig.keepTemporalWarm();
            boolean spatial = MetalUpscaler.upscale(
                world.getColorTextureView(), main.getColorTextureView(), ScaleConfig.effectiveUpscaler() == ScaleConfig.Upscaler.METALFX,
                ScaleConfig.sharpening().amount, keepTemporal
            );
            lastUsed = spatial ? ScaleConfig.Upscaler.METALFX : ScaleConfig.Upscaler.BILINEAR;
        }
        return true;
    }
}
