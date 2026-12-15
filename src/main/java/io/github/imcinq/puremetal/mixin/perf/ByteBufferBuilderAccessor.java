package io.github.imcinq.puremetal.mixin.perf;

import com.mojang.blaze3d.vertex.ByteBufferBuilder;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Accessor;

/** Exposes native buffer pointer and offsets so SectionBufferBuilder can sort faces in place before appending baked quads. */
@Mixin(ByteBufferBuilder.class)
public interface ByteBufferBuilderAccessor {
    @Accessor("pointer")
    long puremetal$pointer();

    @Accessor("nextResultOffset")
    long puremetal$nextResultOffset();

    @Accessor("writeOffset")
    long puremetal$writeOffset();
}
