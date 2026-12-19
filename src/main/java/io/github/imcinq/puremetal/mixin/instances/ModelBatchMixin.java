package io.github.imcinq.puremetal.mixin.instances;

import com.llamalad7.mixinextras.sugar.Local;
import com.mojang.blaze3d.vertex.VertexConsumer;
import io.github.imcinq.puremetal.backend.StaticModels;
import net.minecraft.client.renderer.feature.ModelFeatureRenderer;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(ModelFeatureRenderer.class)
public abstract class ModelBatchMixin {
    @Inject(method = "prepareModel",
            at = @At(value = "INVOKE", ordinal = 0,
                    target = "Lnet/minecraft/client/renderer/feature/ModelFeatureRenderer$Submit;sheetedDecalPose()Lcom/mojang/"
                             + "blaze3d/vertex/PoseStack$Pose;"),
            cancellable = true)
    private void puremetal$static(ModelFeatureRenderer.Submit<?> submit, CallbackInfo ci, @Local VertexConsumer sink) {
        if (StaticModels.accept(submit, sink))
            ci.cancel();
    }
}
