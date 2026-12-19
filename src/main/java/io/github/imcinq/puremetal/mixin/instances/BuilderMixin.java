package io.github.imcinq.puremetal.mixin.instances;

import com.mojang.blaze3d.vertex.BufferBuilder;
import io.github.imcinq.puremetal.backend.StaticModels;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;

@Mixin(BufferBuilder.class)
public abstract class BuilderMixin implements StaticModels.Count {
    @Shadow private int vertices;
    @Override
    public int puremetal$vertices() {
        return vertices;
    }
}
