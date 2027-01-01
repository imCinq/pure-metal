package io.github.imcinq.puremetal.mixin.lod.sodium;

import com.llamalad7.mixinextras.injector.v2.WrapWithCondition;
import com.llamalad7.mixinextras.sugar.Local;
import io.github.imcinq.puremetal.lod.sodium.FaceMergeHost;
import io.github.imcinq.puremetal.lod.sodium.SodiumFaceMerger;
import net.caffeinemc.mods.sodium.client.model.quad.properties.ModelQuadFacing;
import net.caffeinemc.mods.sodium.client.render.chunk.compile.pipeline.BlockRenderer;
import net.caffeinemc.mods.sodium.client.render.chunk.terrain.material.Material;
import net.caffeinemc.mods.sodium.client.render.chunk.vertex.builder.ChunkMeshBufferBuilder;
import net.caffeinemc.mods.sodium.client.render.chunk.vertex.format.ChunkVertexEncoder;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;

/** Hands the full block faces of a far section to the face merger instead of storing them one by one. */
@Mixin(value = BlockRenderer.class, remap = false)
public abstract class BlockRendererFacesMixin implements FaceMergeHost {
    @Unique private SodiumFaceMerger puremetal$merger;

    @Override
    public void puremetal$setFaceMerger(final SodiumFaceMerger merger) {
        this.puremetal$merger = merger;
    }

    @WrapWithCondition(
        method = "bufferQuad", require = 0,
        at = @At(value = "INVOKE", target = "Lnet/caffeinemc/mods/sodium/client/render/chunk/vertex/builder/ChunkMeshBufferBuilder;push([Lnet/caffeinemc/mods/sodium/client/render/chunk/vertex/format/ChunkVertexEncoder$Vertex;I)V")
    )
    private boolean puremetal$collectFace(
        final ChunkMeshBufferBuilder builder, final ChunkVertexEncoder.Vertex[] vertices, final int bits,
        @Local(argsOnly = true) final Material material, @Local final ModelQuadFacing facing, @Local final TextureAtlasSprite sprite
    ) {
        SodiumFaceMerger merger = this.puremetal$merger;
        return merger == null || !merger.add(vertices, material.pass, bits, facing, sprite);
    }
}
