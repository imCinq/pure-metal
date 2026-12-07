package io.github.imcinq.puremetal.mixin;

import io.github.imcinq.puremetal.visual.ShaderPasses;
import net.minecraft.client.renderer.SubmitNodeCollection;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.ModifyVariable;

/**
 * Shaders: opaque blocks' crack overlay is drawn in the solid phase, over the packed G-buffer, where its multiply blend scrambles the packed values
 * (rainbow cracks). Treat every block as translucent so the overlay waits for the translucent phase, after deferred wrote screen colours.
 * Both overloads: vanilla's, and the Fabric Renderer API's with a mesh (with Fabric API installed, LevelRenderer calls that one instead). The
 * priority above the default 1000 lets this inject into the overload Fabric's own mixin merges into the class.
 */
@Mixin(value = SubmitNodeCollection.class, priority = 1500)
public abstract class SubmitNodeCollectionBreakingMixin {
    @ModifyVariable(method = {
        "submitBreakingBlockModel(Lcom/mojang/blaze3d/vertex/PoseStack;Ljava/util/List;IZ)V",
        "submitBreakingBlockModel(Lcom/mojang/blaze3d/vertex/PoseStack;Ljava/util/List;Lnet/fabricmc/fabric/api/client/renderer/v1/mesh/Mesh;IZ)V"
    }, at = @At("HEAD"), argsOnly = true, ordinal = 0, require = 0)
    private boolean puremetal$breakingAfterDeferred(final boolean isBlockTranslucent) {
        return isBlockTranslucent || ShaderPasses.enabled();
    }
}
