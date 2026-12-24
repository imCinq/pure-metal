package io.github.imcinq.puremetal.mixin;

import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import com.llamalad7.mixinextras.injector.wrapoperation.WrapOperation;
import com.mojang.renderpearl.api.buffers.GpuBufferSlice;
import io.github.imcinq.puremetal.scale.RenderScale;
import io.github.imcinq.puremetal.scale.TemporalUpscaler;
import io.github.imcinq.puremetal.visual.ShaderPasses;
import net.minecraft.client.renderer.GameRenderer;
import net.minecraft.client.renderer.ProjectionMatrixBuffer;
import net.minecraft.client.renderer.state.GameRenderState;
import net.minecraft.client.renderer.state.level.CameraRenderState;
import org.joml.Matrix4f;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;

/**
 * MetalFX Temporal: the world's projection is jittered by a sub-pixel amount each frame. Optional (require = 0); if it does not apply or does not run,
 * Temporal turns itself off (TemporalUpscaler.hooksIntact). Only the level's own projection buffer is touched (renderLevel has a single such call in vanilla).
 *
 * <p>A mixin of its own with a priority above the default: Sodium wraps the same getBuffer call and keeps a copy of the matrix it is handed for its terrain.
 * Applied after Sodium's, this wrapper is the outer one and runs first, so Sodium's terrain gets the jittered matrix too. With Sodium's wrapper outside,
 * Sodium's terrain was drawn unjittered while everything else (and the Shaders passes reconstructing positions from depth) used the jittered one, and large
 * parts of the world flickered with MetalFX Temporal and Shaders on.
 */
@Mixin(value = GameRenderer.class, priority = 1500)
public abstract class GameRendererJitterMixin {
    @Shadow
    @Final
    private GameRenderState gameRenderState;
    @Shadow
    @Final
    private ProjectionMatrixBuffer levelProjectionMatrixBuffer;

    @WrapOperation(method = "renderLevel", require = 0, at = @At(value = "INVOKE", ordinal = 0, target = "Lnet/minecraft/client/renderer/ProjectionMatrixBuffer;getBuffer(Lorg/joml/Matrix4f;)Lcom/mojang/renderpearl/api/buffers/GpuBufferSlice;"))
    private GpuBufferSlice puremetal$jitterWorldProjection(final ProjectionMatrixBuffer buffer, final Matrix4f projection, final Operation<GpuBufferSlice> original) {
        if (buffer != this.levelProjectionMatrixBuffer) {
            return original.call(buffer, projection);
        }
        TemporalUpscaler.hookRan(TemporalUpscaler.HOOK_LEVEL);
        if (ShaderPasses.enabled()) {
            ShaderPasses.captureCamera(this.gameRenderState.levelRenderState.cameraRenderState);
            ShaderPasses.captureFrame(this.gameRenderState);
            ShaderPasses.captureBaseProjection(projection);
        } else {
            // Shaders turned Off: no wave variant may bind (captureFrame, which clears the flag, only runs while Shaders is on)
            io.github.imcinq.puremetal.visual.WaveSprites.clear();
            io.github.imcinq.puremetal.visual.IceCeiling.frame();
        }
        if (!RenderScale.temporalFrame()) {
            if (ShaderPasses.enabled()) {
                ShaderPasses.captureLevelProjection(projection);
            }
            return original.call(buffer, projection);
        }
        CameraRenderState camera = this.gameRenderState.levelRenderState.cameraRenderState;
        Matrix4f uploaded = TemporalUpscaler.levelProjection(projection, camera);
        if (ShaderPasses.enabled()) {
            // The exact matrix that is uploaded: vanilla's projection plus this frame's jitter.
            ShaderPasses.captureLevelProjection(uploaded);
        }
        return original.call(buffer, uploaded);
    }
}
