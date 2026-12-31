package io.github.imcinq.puremetal.mixin.perf;

import com.mojang.blaze3d.vertex.UberGpuBuffer;
import io.github.imcinq.puremetal.perf.TerrainDrawList;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Every upload frees the mesh's old place first, so this one method sees all changes of where a mesh is (see {@link TerrainDrawList}). */
@Mixin(UberGpuBuffer.class)
public abstract class UberGpuBufferSlotsMixin {
    @Inject(method = "freeAllocation", at = @At("HEAD"))
    private void puremetal$forgetPlace(final Object key, final CallbackInfo ci) {
        TerrainDrawList.allocationChanged(key);
    }

    @Inject(method = "close", at = @At("HEAD"))
    private void puremetal$forgetAll(final CallbackInfo ci) {
        TerrainDrawList.buffersClosed();
    }
}
