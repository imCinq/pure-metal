package io.github.imcinq.puremetal.mixin.voxel;

import io.github.imcinq.puremetal.visual.WaterFloor;
import io.github.imcinq.puremetal.visual.voxel.VoxelFeed;
import net.minecraft.client.multiplayer.ClientChunkCache;
import net.minecraft.world.level.ChunkPos;
import net.minecraft.world.level.chunk.LevelChunk;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/**
 * Shaders voxel volume: chunk load and unload on the client. {@code replaceWithPacketData} creates or replaces a chunk from a chunk packet (all of its
 * sections are final when it returns); {@code drop} removes one that left the view distance. Both run on the client thread. With the volume off the
 * hooks cost one volatile read.
 */
@Mixin(ClientChunkCache.class)
public abstract class ClientChunkCacheVoxelMixin {
    @Inject(method = "replaceWithPacketData", at = @At("RETURN"), require = 0)
    private void puremetal$voxelChunkLoaded(final int x, final int z, final net.minecraft.network.protocol.game.ClientboundLevelChunkPacketData data, final CallbackInfoReturnable<LevelChunk> cir) {
        LevelChunk chunk = cir.getReturnValue();
        if (chunk == null) {
            return;
        }
        WaterFloor.changed(chunk);
        if (VoxelFeed.running()) {
            VoxelFeed.onChunkLoaded(chunk);
        }
    }

    @Inject(method = "drop", at = @At("HEAD"), require = 0)
    private void puremetal$voxelChunkDropped(final ChunkPos pos, final CallbackInfo ci) {
        if (VoxelFeed.running()) {
            VoxelFeed.onChunkDropped(pos);
        }
    }

    /** updateViewRadius builds a new storage and keeps only the chunks still in range, without calling drop for the others. */
    @Inject(method = "updateViewRadius", at = @At("RETURN"), require = 0)
    private void puremetal$voxelViewRadius(final int radius, final CallbackInfo ci) {
        if (VoxelFeed.running()) {
            VoxelFeed.onViewRadiusChanged();
        }
    }
}
