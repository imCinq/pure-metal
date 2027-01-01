package io.github.imcinq.puremetal.mixin.hidden.sodium;

import io.github.imcinq.puremetal.perf.HiddenTerrain;
import io.github.imcinq.puremetal.perf.sodium.OfWorld;
import net.caffeinemc.mods.sodium.client.render.chunk.compile.ChunkBuildContext;
import net.caffeinemc.mods.sodium.client.render.chunk.compile.ChunkBuildOutput;
import net.caffeinemc.mods.sodium.client.render.chunk.compile.tasks.ChunkBuilderMeshingTask;
import net.caffeinemc.mods.sodium.client.util.task.CancellationToken;
import net.caffeinemc.mods.sodium.client.world.cloned.ChunkRenderContext;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfoReturnable;

/** Sodium's mesher tells {@link HiddenTerrain} which ground is solid. */
@Mixin(value = ChunkBuilderMeshingTask.class, remap = false)
public abstract class ChunkBuilderMeshingTaskMixin implements OfWorld {
    @Shadow @Final private ChunkRenderContext renderContext;
    @Unique private Object puremetal$world;
    @Unique private long puremetal$stamp;

    @Override
    public void puremetal$setWorld(final Object world, final long stamp) {
        this.puremetal$world = world;
        this.puremetal$stamp = stamp;
    }

    @Inject(
        method = "execute(Lnet/caffeinemc/mods/sodium/client/render/chunk/compile/ChunkBuildContext;Lnet/caffeinemc/mods/sodium/client/util/task/CancellationToken;)Lnet/caffeinemc/mods/sodium/client/render/chunk/compile/ChunkBuildOutput;",
        at = @At(value = "INVOKE", target = "Lnet/caffeinemc/mods/sodium/client/render/chunk/compile/pipeline/BlockRenderer;prepare(Lnet/caffeinemc/mods/sodium/client/render/chunk/compile/ChunkBuildBuffers;Lnet/caffeinemc/mods/sodium/client/world/LevelSlice;Lnet/caffeinemc/mods/sodium/client/render/chunk/translucent_sorting/TranslucentGeometryCollector;)V")
    )
    private void puremetal$solidGround(final ChunkBuildContext context, final CancellationToken token, final CallbackInfoReturnable<ChunkBuildOutput> cir) {
        HiddenTerrain.meshing(this.puremetal$world, context.cache.getWorldSlice(), this.renderContext.getOrigin(), this.puremetal$stamp);
    }
}
