package io.github.imcinq.puremetal.mixin.compat;

import com.mojang.blaze3d.systems.RenderSystem;
import io.github.imcinq.puremetal.Lang;
import io.github.imcinq.puremetal.backend.DistantHorizonsExperiment;
import net.minecraft.ChatFormatting;
import net.minecraft.client.Minecraft;
import net.minecraft.client.multiplayer.ClientPacketListener;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Once per game start, on joining a world: DH's own anti-aliasing makes its terrain flicker, so say where to turn it off. */
@Mixin(ClientPacketListener.class)
abstract class DistantHorizonsChatMixin {
    @Unique
    private static boolean puremetal$told;

    @Inject(method = "handleLogin", at = @At("TAIL"), require = 0)
    private void puremetal$dhHint(CallbackInfo callback) {
        var device = RenderSystem.tryGetDevice();
        if (puremetal$told || device == null || !"Metal".equals(device.getDeviceInfo().backendName())
                || !DistantHorizonsExperiment.antiAliasingOn()) return;
        puremetal$told = true;
        Minecraft.getInstance().gui.hud.getChat()
            .addClientSystemMessage(Lang.text("puremetal.dh.antiAliasingHint").copy().withStyle(ChatFormatting.BLUE));
    }
}
