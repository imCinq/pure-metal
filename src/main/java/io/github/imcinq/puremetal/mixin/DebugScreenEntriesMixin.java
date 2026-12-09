package io.github.imcinq.puremetal.mixin;

import io.github.imcinq.puremetal.DebugLine;
import net.minecraft.client.gui.components.debug.DebugScreenEntries;
import net.minecraft.client.gui.components.debug.DebugScreenEntry;
import net.minecraft.core.Registry;
import net.minecraft.core.WritableRegistry;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Registers the Pure Metal line as a normal F3 debug entry (no Fabric API needed). 26.4 fills a client registry in bootstrap. */
@Mixin(DebugScreenEntries.class)
public abstract class DebugScreenEntriesMixin {
    @Inject(method = "bootstrap", at = @At("TAIL"), require = 1)
    private static void puremetal$register(final WritableRegistry<DebugScreenEntry> registry, final CallbackInfo ci) {
        Registry.register(registry, DebugLine.KEY, DebugLine.INSTANCE);
    }
}
