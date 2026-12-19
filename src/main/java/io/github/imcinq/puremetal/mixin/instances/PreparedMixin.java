package io.github.imcinq.puremetal.mixin.instances;

import com.llamalad7.mixinextras.injector.wrapoperation.Operation;
import com.llamalad7.mixinextras.injector.wrapoperation.WrapOperation;
import com.llamalad7.mixinextras.sugar.Local;
import com.mojang.renderpearl.api.commands.RenderPass;
import io.github.imcinq.puremetal.backend.StaticModels;
import net.minecraft.client.renderer.StagedVertexBuffer;
import net.minecraft.client.renderer.rendertype.PreparedRenderType;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;

@Mixin(PreparedRenderType.class)
public abstract class PreparedMixin {
    @WrapOperation(method = "draw",
            at = @At(value = "INVOKE", target = "Lcom/mojang/renderpearl/api/commands/RenderPass;drawIndexed(IIIII)V"))
    private void puremetal$execute(RenderPass pass, int count, int n, int first, int base, int start, Operation<Void> original,
            @Local(argsOnly = true) StagedVertexBuffer.ExecuteInfo info) {
        StaticModels.bind(info);
        try {
            original.call(pass, count, n, first, base, start);
        } finally {
            StaticModels.unbind();
        }
    }
}
