package io.github.imcinq.puremetal.mixin.hidden.sodium;

import io.github.imcinq.puremetal.perf.HiddenTerrain;
import io.github.imcinq.puremetal.perf.sodium.HiddenSections;
import io.github.imcinq.puremetal.perf.sodium.OfWorld;
import java.util.Iterator;
import net.caffeinemc.mods.sodium.client.render.chunk.ChunkRenderMatrices;
import net.caffeinemc.mods.sodium.client.render.chunk.RenderSection;
import net.caffeinemc.mods.sodium.client.render.chunk.RenderSectionManager;
import net.caffeinemc.mods.sodium.client.render.chunk.compile.tasks.ChunkBuilderMeshingTask;
import net.caffeinemc.mods.sodium.client.render.chunk.lists.SortedRenderLists;
import net.minecraft.client.multiplayer.ClientLevel;
import net.minecraft.world.phys.Vec3;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/** The frame and the world of each meshing task, for {@link HiddenTerrain} with Sodium. */
@Mixin(value = RenderSectionManager.class, remap = false)
public abstract class RenderSectionManagerMixin {
    @Shadow @Final private ClientLevel level;

    @Shadow
    public abstract SortedRenderLists getRenderLists();

    @Inject(method = "createRebuildTask", at = @At("RETURN"))
    private void puremetal$made(
        final RenderSection section, final int frame, final boolean important, final long time, final CallbackInfoReturnable<ChunkBuilderMeshingTask> cir
    ) {
        if ((Object) cir.getReturnValue() instanceof OfWorld task) {
            task.puremetal$setWorld(HiddenTerrain.enter(this.level), HiddenTerrain.stamp());
        }
    }

    @Inject(method = "prepareChunkRendering", at = @At("HEAD"))
    private void puremetal$hideTerrain(
        final ChunkRenderMatrices matrices, final double x, final double y, final double z, final boolean sortTranslucent, final CallbackInfo ci
    ) {
        HiddenTerrain.frame(this.level, new Vec3(x, y, z));
        Iterator<?> lists = this.getRenderLists().iterator(false);
        while (lists.hasNext()) {
            if (lists.next() instanceof HiddenSections list) list.puremetal$refreshHidden();
        }
    }
}
