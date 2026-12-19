package io.github.imcinq.puremetal.mixin.instances;

import com.mojang.blaze3d.vertex.VertexConsumer;
import io.github.imcinq.puremetal.backend.StaticModels;
import net.minecraft.client.renderer.StagedVertexBuffer;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(StagedVertexBuffer.class)
public abstract class StageMixin {
    @Inject(method = "getVertexBuilder", at = @At("RETURN"))
    private void puremetal$prepare(StagedVertexBuffer.Draw draw, CallbackInfoReturnable<VertexConsumer> cir) {
        StaticModels.builder(draw, cir.getReturnValue());
    }
    @Inject(method = "getExecuteInfo", at = @At("RETURN"))
    private void puremetal$execute(StagedVertexBuffer.Draw draw, CallbackInfoReturnable<StagedVertexBuffer.ExecuteInfo> cir) {
        StaticModels.execution(draw, cir.getReturnValue());
    }
    @Inject(method = "endFrame", at = @At("HEAD"))
    private void puremetal$finish(CallbackInfo ci) {
        StaticModels.end();
    }
}
