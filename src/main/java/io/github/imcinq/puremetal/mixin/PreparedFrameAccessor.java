package io.github.imcinq.puremetal.mixin;

import java.util.List;
import java.util.Map;
import net.minecraft.client.renderer.SubmitNodeStorage;
import net.minecraft.client.renderer.feature.FeatureRenderDispatcher;
import org.jspecify.annotations.Nullable;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.gen.Accessor;

/** Reaches what a frame submitted, to know whether a player was drawn before the water. */
@Mixin(FeatureRenderDispatcher.PreparedFrame.class)
public interface PreparedFrameAccessor {
    @Accessor("submitNodeStorage")
    @Nullable SubmitNodeStorage puremetal$submitNodeStorage();

    /** What is drawn, by phase: the phases themselves are emptied when the frame is prepared. */
    @Accessor("groupsByPhase")
    Map<?, ? extends List<?>> puremetal$groupsByPhase();
}
