package io.github.imcinq.puremetal.mixin.voxel;

import io.github.imcinq.puremetal.visual.WaterFloor;
import io.github.imcinq.puremetal.visual.voxel.VoxelFeed;
import net.minecraft.core.BlockPos;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.chunk.LevelChunk;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/**
 * Shaders voxel volume: every block state change of a chunk goes through {@code LevelChunk.setBlockState} (place, break, server updates, block
 * entity replacements; flags do not matter), which returns the previous state when something changed and null otherwise. The same method runs on
 * the integrated server's chunks on the server thread: {@link VoxelFeed#onBlockChanged} ignores chunks of any level but the client's, and with the
 * volume off the hook is one volatile read.
 */
@Mixin(LevelChunk.class)
public abstract class LevelChunkVoxelMixin {
    @Inject(method = "setBlockState", at = @At("RETURN"), require = 0)
    private void puremetal$voxelBlockChanged(final BlockPos pos, final BlockState state, final int flags, final CallbackInfoReturnable<BlockState> cir) {
        if (cir.getReturnValue() == null) {
            return;
        }
        LevelChunk chunk = (LevelChunk)(Object)this;
        WaterFloor.changed(chunk); // the underwater light also runs without the volume
        if (VoxelFeed.running()) {
            VoxelFeed.onBlockChanged(chunk, pos);
        }
    }
}
