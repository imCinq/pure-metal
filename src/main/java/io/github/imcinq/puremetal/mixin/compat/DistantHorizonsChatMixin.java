package io.github.imcinq.puremetal.mixin.compat;

import com.mojang.blaze3d.systems.RenderSystem;
import io.github.imcinq.puremetal.Lang;
import io.github.imcinq.puremetal.backend.DistantHorizonsExperiment;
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

    /** 10 seconds: after the chat lines DH writes itself when a world opens, so this one is not buried under them. */
    @Unique
    private static final int DELAY_TICKS = 200;

    @Unique
    private int puremetal$wait;

    @Inject(method = "handleLogin", at = @At("TAIL"), require = 0)
    private void puremetal$dhJoined(CallbackInfo callback) {
        puremetal$wait = DELAY_TICKS;
    }

    @Inject(method = "tick", at = @At("TAIL"), require = 0)
    private void puremetal$dhHint(CallbackInfo callback) {
        if (puremetal$wait <= 0 || --puremetal$wait > 0) return;
        var device = RenderSystem.tryGetDevice();
        if (puremetal$told || device == null || !"Metal".equals(device.getDeviceInfo().backendName())
                || !DistantHorizonsExperiment.antiAliasingOn()) return;
        puremetal$told = true;
        Minecraft.getInstance().gui.hud.getChat()
            .addClientSystemMessage(Lang.text("puremetal.dh.antiAliasingHint").copy().withColor(0x7FD4FF)); // light blue: the chat's own blue is hard to read on its dark box
    }
}
