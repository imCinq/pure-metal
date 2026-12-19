package io.github.imcinq.puremetal.mixin.instances;

import com.mojang.blaze3d.vertex.VertexSorting;
import com.mojang.blaze3d.vertex.VertexFormat;
import com.mojang.renderpearl.api.pipeline.PrimitiveTopology;
import net.minecraft.client.renderer.StagedVertexBuffer;
import io.github.imcinq.puremetal.backend.StaticModels;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.Final;

@Mixin(StagedVertexBuffer.Draw.class)
public abstract class DrawMixin implements StaticModels.Layout {
    @Shadow private int vertexCount;
    @Shadow @Final private VertexSorting quadSorting;
    @Shadow @Final private VertexFormat format;
    @Shadow @Final private PrimitiveTopology primitiveTopology;
    @Override
    public int puremetal$vertices() {
        return vertexCount;
    }
    @Override
    public VertexFormat puremetal$format() {
        return format;
    }
    @Override
    public boolean puremetal$unsorted() {
        return quadSorting == null && primitiveTopology == PrimitiveTopology.QUADS;
    }
}
