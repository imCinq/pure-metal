package io.github.imcinq.puremetal.mixin.hidden;

import io.github.imcinq.puremetal.perf.HiddenTerrain;
import net.minecraft.client.multiplayer.ClientChunkCache;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.network.protocol.game.ClientboundLevelChunkPacketData;
import net.minecraft.world.level.ChunkPos;
import net.minecraft.world.level.chunk.LevelChunk;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/** Tells {@link HiddenTerrain} about ground that goes away without a new mesh, with and without Sodium. */
@Mixin(ClientChunkCache.class)
public abstract class ClientChunkCacheMixin {
    @Shadow @Final private ClientLevel level;

    @Inject(method = "onSectionEmptinessChanged", at = @At("HEAD"))
    private void puremetal$emptied(final int x, final int y, final int z, final boolean empty, final CallbackInfo ci) {
        if (empty) HiddenTerrain.emptied(this.level, x, y, z);
    }

    @Inject(method = "replaceWithPacketData", at = @At("RETURN"))
    private void puremetal$arrived(final int x, final int z, final ClientboundLevelChunkPacketData data, final CallbackInfoReturnable<LevelChunk> cir) {
        HiddenTerrain.chunk(this.level, x, z, true);
    }

    @Inject(method = "drop", at = @At("HEAD"))
    private void puremetal$left(final ChunkPos pos, final CallbackInfo ci) {
        HiddenTerrain.chunk(this.level, pos.x(), pos.z(), false);
    }
}
