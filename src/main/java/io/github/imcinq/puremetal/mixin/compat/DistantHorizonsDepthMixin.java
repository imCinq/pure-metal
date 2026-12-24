package io.github.imcinq.puremetal.mixin.compat;

import com.mojang.renderpearl.api.textures.GpuTextureView;
import io.github.imcinq.puremetal.visual.ShaderPasses;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Pseudo;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Coerce;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** DH keeps its terrain in its own depth texture; our clouds need it. Reflection: DH is not a build dependency. */
@Pseudo
@Mixin(targets = "com.seibel.distanthorizons.common.render.blaze.BlazeDhMetaRenderer", remap = false)
abstract class DistantHorizonsDepthMixin {
    @Unique
    private static final float[] puremetal$matrix = new float[16];
    @Unique
    private static boolean puremetal$failed;

    @Inject(method = "copyToMcTexture", at = @At("HEAD"), require = 0, remap = false)
    private void puremetal$dhDepth(@Coerce Object param, CallbackInfo callback) {
        if (puremetal$failed || !ShaderPasses.dhHideClouds()) return;
        try {
            Object wrapper = getClass().getField("dhDepthTextureWrapper").get(this);
            Object view = wrapper.getClass().getMethod("getTextureView").invoke(wrapper);
            Object matrix = param.getClass().getField("dhMvmProjMatrix").get(param);
            for (int column = 0; column < 4; column++) {
                for (int row = 0; row < 4; row++) {
                    puremetal$matrix[column * 4 + row] = matrix.getClass().getField("m" + row + column).getFloat(matrix);
                }
            }
            if (view instanceof GpuTextureView depth) ShaderPasses.dhTerrainDepth(depth, puremetal$matrix);
        } catch (ReflectiveOperationException e) {
            puremetal$failed = true;
            org.slf4j.LoggerFactory.getLogger("Pure Metal").warn("Pure Metal: clouds cannot see Distant Horizons terrain ({})", e.toString());
        }
    }
}
