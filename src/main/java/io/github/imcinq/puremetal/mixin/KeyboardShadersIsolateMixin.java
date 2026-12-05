package io.github.imcinq.puremetal.mixin;

import com.mojang.blaze3d.platform.InputConstants;
import io.github.imcinq.puremetal.visual.ShadersIsolate;
import net.minecraft.client.KeyboardHandler;
import net.minecraft.client.input.KeyEvent;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/** F3 + K cycles the shader isolation modes ({@link ShadersIsolate}). Applied only with -Dpuremetal.shadersDebug (see PureMetalMixinPlugin); K is free among the F3 combos of 26.3. */
@Mixin(KeyboardHandler.class)
public abstract class KeyboardShadersIsolateMixin {
    @Shadow
    private void debugFeedback(final String message) {
        throw new AssertionError();
    }

    /** The action of the key event being handled (handleDebugKeys does not receive it): 1 press, 2 repeat. */
    @Unique
    private int puremetal$keyAction;

    @Inject(method = "keyPress", at = @At("HEAD"))
    private void puremetal$keyAction(final long handle, final int action, final KeyEvent event, final CallbackInfo ci) {
        this.puremetal$keyAction = action;
    }

    @Inject(method = "handleDebugKeys", at = @At("HEAD"), cancellable = true)
    private void puremetal$isolateKey(final KeyEvent event, final CallbackInfoReturnable<Boolean> cir) {
        if (InputConstants.getKey(event).getValue() == InputConstants.KEY_K) {
            if (this.puremetal$keyAction == InputConstants.PRESS) { // holding the key repeats: only the press cycles
                debugFeedback(ShadersIsolate.cycle());
            }
            cir.setReturnValue(true);
        }
    }
}
