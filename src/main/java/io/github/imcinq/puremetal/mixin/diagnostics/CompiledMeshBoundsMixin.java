package io.github.imcinq.puremetal.mixin.diagnostics;

import com.mojang.renderpearl.api.GpuFormat;
import io.github.imcinq.puremetal.perf.LayerBounds;
import io.github.imcinq.puremetal.perf.MeshBounds;
import java.util.HashMap;
import java.util.Map;
import net.minecraft.client.renderer.chunk.CompiledSectionMesh;
import net.minecraft.client.renderer.chunk.SectionCompiler;
import org.jspecify.annotations.Nullable;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.Inject;
import org.spongepowered.asm.mixin.injection.callback.CallbackInfo;

@Mixin(CompiledSectionMesh.class)
public abstract class CompiledMeshBoundsMixin implements LayerBounds {
    @Unique private Map<Object, MeshBounds> puremetal$meshBounds;
    @Inject(method = "<init>", at = @At("RETURN"))
    private void puremetal$measureBounds(CallbackInfo ci, @com.llamalad7.mixinextras.sugar.Local(argsOnly = true) SectionCompiler.Results results) {
        // 26.4 vanilla sections are vertex-pulled (packed per-face data plus a baked quad table): there is no Position attribute to scan,
        // so the dev-only terrain diagnostics see no vanilla mesh bounds (Sodium meshes are still measured by the sodium mixins).
        var measured = new HashMap<Object, MeshBounds>();
        this.puremetal$meshBounds = Map.copyOf(measured);
    }
    @Override public @Nullable MeshBounds puremetal$bounds(Object layer) {
        return this.puremetal$meshBounds == null ? null : this.puremetal$meshBounds.get(layer);
    }
}
