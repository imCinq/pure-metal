package io.github.imcinq.puremetal.mixin;

import io.github.imcinq.puremetal.OffNotice;
import net.minecraft.client.multiplayer.ClientPacketListener;
import net.minecraft.network.protocol.game.ClientboundLoginPacket;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Tells the player in chat why Pure Metal is not rendering, each time a world or server is joined. */
@Mixin(ClientPacketListener.class)
abstract class JoinNoticeMixin {
    // TAIL is only reached on the render thread: on the network thread handleLogin hands itself over and exits by exception.
    @Inject(method = "handleLogin", at = @At("TAIL"))
    private void puremetal$offNotice(final ClientboundLoginPacket packet, final CallbackInfo ci) {
        OffNotice.showIfOff();
    }
}
