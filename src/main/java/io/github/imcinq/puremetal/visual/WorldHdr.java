package io.github.imcinq.puremetal.visual;

import com.mojang.blaze3d.pipeline.RenderTarget;
import com.mojang.blaze3d.pipeline.TextureTarget;
import com.mojang.renderpearl.api.GpuFormat;
import com.mojang.renderpearl.api.textures.GpuTexture;
import com.mojang.renderpearl.api.textures.GpuTextureView;
import io.github.imcinq.puremetal.backend.MetalShaders;
import io.github.imcinq.puremetal.backend.MetalUpscaler;
import io.github.imcinq.puremetal.scale.TargetSwap;
import net.minecraft.world.phys.Vec3;
import org.jspecify.annotations.Nullable;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * The Shaders HDR world target. While the level and the hand are drawn, the main target's color texture is exchanged for an
 * RGBA16F texture of the same size (the target's own depth, size and everything else stay); right after the hand, one resolve
 * pass (P2b) turns it back into the 8-bit texture, which is swapped in again, so everything after the world (screenshots, vanilla
 * post effects, the entity outline blit, Render Scale's upscale, MetalFX, HDR Highlights, the HUD) sees exactly the textures it sees
 * with Shaders Off. The 8-bit main target is RGBA8_UNORM (not sRGB): vanilla shaders write display-referred values and the hardware
 * encodes nothing, so the 16F texture holds that same quantity and the resolve only clamps and dithers.
 *
 * <p>Independent of Render Scale's swap: at 100 % the main target itself is the 8-bit side, below 100 % it is the smaller world
 * texture Render Scale swapped in (the color swap is applied on top of it and undone before it). Nothing here exists or runs
 * unless {@link ShaderPasses#enabled()}; the target is released as soon as that turns false, in menus and on any failure.
 */
public final class WorldHdr {
    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");

    /** Holds the 16F color texture; while swapped in, its color slot holds the 8-bit texture the resolve writes. Color only, no depth. */
    private static @Nullable TextureTarget target;
    private static boolean swapped;
    /** The RGBA16F texture while it is swapped in as the main target's color (identity check for the pipeline variant). */
    private static @Nullable GpuTexture hdrTexture;
    /** HDR is off for the rest of this switch session (reset when the switch turns off): the reason was logged once. */
    private static boolean disabled;
    private static boolean resolveChecked;
    private static boolean loggedActive;

    private WorldHdr() {
    }

    /** The world should draw into RGBA16F this frame (before the target and the pipeline are checked). */
    public static boolean wanted() {
        if (!ShaderPasses.enabled()) {
            disabled = false;
            resolveChecked = false; // a later re-enable goes through the resolve preflight again
            return false;
        }
        return !disabled && MetalUpscaler.active();
    }

    /** True when {@code texture} is the RGBA16F world texture currently swapped in. */
    public static boolean isHdrTexture(final GpuTexture texture) {
        return swapped && texture == hdrTexture;
    }

    /** True from {@link #swapIn} until the resolve (or an abort): the main target's color texture is the RGBA16F one. */
    public static boolean active() {
        return swapped;
    }

    /**
     * The 8-bit texture of the world while the 16F one is swapped in (what the resolve will write, what MetalFX Temporal is built
     * against), or null when no HDR target is swapped in.
     */
    public static @Nullable GpuTextureView sdrView() {
        TextureTarget t = target;
        return swapped && t != null ? t.getColorTextureView() : null;
    }

    /**
     * Before the world draws, with the main target at the size the world is drawn at: swaps the 16F color texture in. Returns false
     * (nothing changed, the world draws into the 8-bit target exactly as with Shaders Off) when HDR is not wanted or cannot be used.
     */
    public static boolean swapIn(final RenderTarget main) {
        if (swapped) {
            return true;
        }
        if (!wanted()) {
            release(main);
            return false;
        }
        GpuTexture color = main.getColorTexture();
        if (color == null || color.getFormat() != GpuFormat.RGBA8_UNORM || main.getDepthTexture() == null) {
            disable(main, "the main target is not an RGBA8_UNORM color target with depth");
            return false;
        }
        if (!resolveChecked) {
            resolveChecked = true;
            if (!MetalShaders.resolveReady()) {
                disable(main, "the resolve pipeline could not be built");
                return false;
            }
        }
        int width = main.width;
        int height = main.height;
        try {
            TextureTarget t = target;
            if (t == null) {
                target = t = new TextureTarget("Pure Metal HDR world", width, height, GpuFormat.RGBA16_FLOAT, null);
            } else if (t.width != width || t.height != height) {
                t.resize(width, height);
            }
            if (t.getColorTexture() == null || t.getColorTextureView() == null) {
                disable(main, "the RGBA16F texture was not created");
                return false;
            }
        } catch (RuntimeException e) {
            disable(main, "the RGBA16F texture could not be allocated (" + e.getMessage() + ")");
            return false;
        }
        hdrTexture = target.getColorTexture();
        ((TargetSwap)main).puremetal$swapColorWith(target);
        swapped = true;
        return true;
    }

    /**
     * After the hand: resolves the 16F world into the 8-bit texture and puts the 8-bit texture back as the main target's color.
     * {@code camera} (may be null) only feeds the frame data. {@code keepDepth}: the world depth is still read afterwards (MetalFX Temporal's hand patch, vanilla post effects), so the world pass must store it; false lets it drop the depth. Returns false when there was nothing to resolve (HDR not swapped in) or
     * the resolve could not run (HDR is then off for the rest of the session; this one frame's world is lost).
     */
    public static boolean resolve(final RenderTarget main, final @Nullable Vec3 camera, final boolean keepDepth) {
        TextureTarget t = target;
        if (!swapped || t == null) {
            return false;
        }
        GpuTextureView source = main.getColorTextureView();
        GpuTextureView destination = t.getColorTextureView();
        boolean ok = source != null && destination != null && ShaderPasses.resolveWorld(source, destination, main.width, main.height, camera, keepDepth);
        ((TargetSwap)main).puremetal$swapColorWith(t);
        swapped = false;
        hdrTexture = null;
        if (!ok) {
            disable(main, "the resolve pass could not be encoded");
            return false;
        }
        if (!loggedActive) {
            loggedActive = true;
            LOGGER.info("Pure Metal: shaders HDR world target active ({}x{}, RGBA16F)", main.width, main.height);
        }
        return true;
    }

    /** Puts the 8-bit texture back without resolving (a resize or a teardown in the middle of the world); the 16F content is dropped. */
    public static void abort(final RenderTarget main) {
        TextureTarget t = target;
        if (swapped && t != null) {
            ((TargetSwap)main).puremetal$swapColorWith(t);
        }
        swapped = false;
        hdrTexture = null;
    }

    /** Frame start: nothing may be swapped in here; the target is freed when the switch is off or there is no level (menus). */
    public static void prepareFrame(final RenderTarget main, final boolean hasLevel) {
        if (swapped) {
            abort(main);
        }
        if (target != null && (!hasLevel || !wanted())) {
            release(main);
        }
        // The light texture does not depend on the HDR target (it also exists on the 8-bit fallback when the HDR setup failed): freed when Shaders is
        // off or there is no level. A resize reallocates it in the native pass.
        if (!hasLevel || !ShaderPasses.enabled()) {
            ShaderPasses.releaseLight();
        } else if (!Shaders.shadows()) {
            ShaderPasses.releaseSun(); // Medium to Low: the sun targets (tens of MB) go, the light texture stays
        }
    }

    /** Frees the 16F target (after putting the 8-bit texture back if it was swapped in). */
    public static void release(final RenderTarget main) {
        abort(main);
        TextureTarget t = target;
        if (t != null) {
            target = null;
            t.destroyBuffers();
        }
    }

    private static void disable(final RenderTarget main, final String why) {
        if (!disabled) {
            LOGGER.warn("Pure Metal: the shaders HDR world target is off, the world draws in 8 bits: {} (logged once)", why);
        }
        disabled = true;
        release(main);
    }
}
