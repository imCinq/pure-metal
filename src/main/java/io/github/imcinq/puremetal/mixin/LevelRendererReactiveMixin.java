package io.github.imcinq.puremetal.mixin;

import com.mojang.renderpearl.api.pipeline.CompiledRenderPipeline;
import com.llamalad7.mixinextras.injector.wrapoperation.WrapOperation;
import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import com.mojang.blaze3d.pipeline.RenderTarget;
import com.mojang.renderpearl.api.commands.RenderPass;
import io.github.imcinq.puremetal.scale.RenderScale;
import io.github.imcinq.puremetal.visual.ShaderPasses;
import net.minecraft.client.renderer.GameRenderer;
import net.minecraft.client.renderer.LevelRenderer;
import net.minecraft.client.renderer.chunk.ChunkSectionsToRender;
import net.minecraft.client.renderer.SubmitNodeCollection;
import net.minecraft.client.renderer.SubmitNodeStorage;
import net.minecraft.client.renderer.feature.FeatureRenderDispatcher;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Marks the solid pass, then clears world alpha after translucent terrain so particles, clouds and weather (not water, glass or translucent entities drawn before them) feed MetalFX's reactive mask. */
@Mixin(LevelRenderer.class)
public abstract class LevelRendererReactiveMixin {
    @Shadow
    @Final
    private GameRenderer gameRenderer;

    /** Shaders P0: the opaque window opens at the head of the solid stage (see ShaderPasses.beginOpaque); it closes at the P1 hook below. Off: one static check. */
    @Inject(method = "executeSolid", at = @At("HEAD"), require = 0)
    private void puremetal$shadersOpenOpaqueWindow(final CallbackInfo ci) {
        if (ShaderPasses.enabled()) {
            ShaderPasses.beginOpaque(this.gameRenderer.mainRenderTarget().getColorTexture());
        }
    }

    @Inject(method = "executeSolid", at = @At("TAIL"), require = 0)
    private void puremetal$markOpaqueForTemporal(final CallbackInfo ci) {
        RenderScale.afterSolid(this.gameRenderer.mainRenderTarget());
    }

    /**
     * Shaders: the end of the opaque geometry on the classic path. {@code executeSolid} cannot be used: it also ends the solid pass
     * under OIT, whose pass closes for real right after (handled by the executeOit hook below). {@code executeClassicTransparency}
     * only runs on the classic path, in the same render pass, and its first draw is the translucent features, so its head is the
     * boundary between the opaque and the transparent world. Off: one static check, nothing else.
     */
    @Inject(method = "executeClassicTransparency", at = @At("HEAD"), require = 0)
    private void puremetal$shadersAfterOpaque(
        final ChunkSectionsToRender chunkSections, final ChunkSectionsToRender.ImprovedFogTextures fogTextures,
        final FeatureRenderDispatcher.PreparedFrame frame, final RenderPass pass, final boolean improvedFog, final CallbackInfo ci
    ) {
        if (ShaderPasses.enabled()) {
            ShaderPasses.afterOpaqueClassic(pass);
        }
    }

    @Inject(method = "executeClassicTransparency", at = @At(value = "INVOKE",
        target = "Lnet/minecraft/client/renderer/feature/FeatureRenderDispatcher$PreparedFrame;executeTranslucentAfterTerrain(Lcom/mojang/renderpearl/api/commands/RenderPass;)V"), require = 0)
    private void puremetal$markTranslucentTerrainForTemporal(
        final ChunkSectionsToRender chunkSections, final ChunkSectionsToRender.ImprovedFogTextures fogTextures,
        final FeatureRenderDispatcher.PreparedFrame frame, final RenderPass pass, final boolean improvedFog, final CallbackInfo ci
    ) {
        RenderScale.afterTranslucentTerrain(this.gameRenderer.mainRenderTarget());
        // Shaders phase 8, P1.5 on the classic path: the water is shaded in this pass right after the translucent terrain (and after the reactive alpha
        // clear above, so the water's own reactive weight survives). Off: one static boolean read.
        if (ShaderPasses.waterWindowOpen()) {
            ShaderPasses.waterPass(pass, false);
        }
    }

    /** Shaders phase 8: players draw here, after the water's snapshot. Without this they vanish behind the water. Off or no such model: a boolean read and a short loop. */
    @Inject(method = "executeClassicTransparency", at = @At(value = "INVOKE", shift = At.Shift.AFTER,
        target = "Lnet/minecraft/client/renderer/feature/FeatureRenderDispatcher$PreparedFrame;executeTranslucent(Lcom/mojang/renderpearl/api/commands/RenderPass;)V"), require = 0)
    private void puremetal$shadersWaterFeatures(
        final ChunkSectionsToRender chunkSections, final ChunkSectionsToRender.ImprovedFogTextures fogTextures,
        final FeatureRenderDispatcher.PreparedFrame frame, final RenderPass pass, final boolean improvedFog, final CallbackInfo ci
    ) {
        if (!ShaderPasses.waterWindowOpen()) {
            return;
        }
        SubmitNodeStorage submits = ((PreparedFrameAccessor)frame).puremetal$submitNodeStorage();
        if (submits == null) {
            return;
        }
        java.util.Map<?, ? extends java.util.List<?>> groups = ((PreparedFrameAccessor)frame).puremetal$groupsByPhase();
        for (SubmitNodeCollection c : submits.getSubmitsPerOrder().values()) {
            java.util.List<?> drawn = groups.get(c.translucentModels);
            if (drawn != null && !drawn.isEmpty()) {
                ShaderPasses.waterFeatures(pass);
                return;
            }
        }
    }

    @Inject(method = "executeOit", at = @At("HEAD"), require = 0)
    private void puremetal$oitForTemporal(final CallbackInfo ci) {
        RenderScale.oitPass();
    }

    /**
     * Shaders, OIT path: in {@code renderLevel} the solid pass (the only pass that ran {@code executeSolid}) is closed before
     * {@code executeOit} is called, and {@code executeOit} runs first thing (before its water mask pass and every OIT translucent
     * pass). So at its head all opaque draws are done and no translucent draw has happened: a real pass boundary, no segment needed.
     */
    /**
     * Shaders phase 8, P1.5 on the OIT path: 26.4 runs OIT as one render pass with five subpasses (Depth Bounds, Depth Bounds Cull, Transmittance,
     * Accumulate, Composite). The Composite subpass is the old composite pass (world color and depth): the water is shaded first in it, right before the
     * OIT_COMPOSITE pipeline is bound, then the composite brings the OIT translucents on top. Every setPipeline of executeOit is wrapped and only the one in
     * the Composite subpass acts, so an ordinal shift cannot move the water into another subpass. Off: one static boolean read.
     */
    @WrapOperation(method = "executeOit", at = @At(value = "INVOKE",
        target = "Lcom/mojang/renderpearl/api/commands/RenderPass;setPipeline(Lcom/mojang/renderpearl/api/pipeline/CompiledRenderPipeline;)V"), require = 0)
    private void puremetal$shadersWaterOit(final RenderPass pass, final CompiledRenderPipeline pipeline, final Operation<Void> original) {
        if (ShaderPasses.waterWindowOpen() && pass.activeSubpass() != null && "Composite".equals(pass.activeSubpass().name())) {
            ShaderPasses.waterPass(pass, true);
        }
        original.call(pass, pipeline);
    }

    @Inject(method = "executeOit", at = @At("HEAD"), require = 0)
    private void puremetal$shadersAfterOpaqueOit(final CallbackInfo ci) {
        if (ShaderPasses.enabled()) {
            RenderTarget main = this.gameRenderer.mainRenderTarget();
            ShaderPasses.afterOpaqueOit(main.getColorTextureView(), main.getDepthTextureView());
        }
    }
}
