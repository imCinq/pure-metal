package io.github.imcinq.puremetal.mixin.hidden;

import io.github.imcinq.puremetal.perf.HiddenTerrain;
import io.github.imcinq.puremetal.perf.Stamped;
import net.minecraft.client.renderer.chunk.RenderSectionRegion;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

/** Without Sodium: how old the blocks of a meshing task are, for {@link HiddenTerrain}. */
@Mixin(RenderSectionRegion.class)
public abstract class RenderSectionRegionMixin implements Stamped {
    @Unique private long puremetal$stamp;

    // NeoForge's region cache calls the longer constructor directly.
    @Inject(method = "<init>*", at = @At("RETURN"))
    private void puremetal$made(final CallbackInfo ci) {
        if (this.puremetal$stamp == 0L) this.puremetal$stamp = HiddenTerrain.stamp();
    }

    @Override
    public long puremetal$stamp() {
        return this.puremetal$stamp;
    }
}
