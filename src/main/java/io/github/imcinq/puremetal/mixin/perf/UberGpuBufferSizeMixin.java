package io.github.imcinq.puremetal.mixin.perf;

import com.llamalad7.mixinextras.sugar.Local;
import com.mojang.blaze3d.vertex.UberGpuBuffer;
import io.github.imcinq.puremetal.backend.EncodeProfile;
import io.github.imcinq.puremetal.backend.MetalVoxels;
import io.github.imcinq.puremetal.perf.TerrainHeapSize;
import java.util.List;
import net.minecraft.client.Minecraft;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.ModifyArg;

/** Terrain buffers as large as the chunks need instead of a fixed 64 MB per layer (see {@link TerrainHeapSize}). */
@Mixin(UberGpuBuffer.class)
public abstract class UberGpuBufferSizeMixin {
    @Shadow @Final private String name;
    @Shadow @Final private List<?> nodes;

    @ModifyArg(
        method = "uploadStagedAllocations",
        at = @At(
            value = "INVOKE",
            target = "Lcom/mojang/blaze3d/vertex/UberGpuBuffer$UberGpuBufferHeap;<init>(JLcom/mojang/renderpearl/api/device/GpuDevice;ILjava/lang/String;)V"
        ),
        index = 0
    )
    private long puremetal$heapSize(final long full, @Local(ordinal = 0) final long allocationSize) {
        if (!MetalVoxels.supported() || EncodeProfile.metal4Active()) {
            return full;
        }
        return TerrainHeapSize.of(full, this.nodes.size(), this.name.endsWith("translucent"),
            Minecraft.getInstance().options.getEffectiveRenderDistance(), allocationSize);
    }
}
