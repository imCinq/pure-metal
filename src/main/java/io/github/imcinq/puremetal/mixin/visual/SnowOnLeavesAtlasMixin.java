package io.github.imcinq.puremetal.mixin.visual;

import com.llamalad7.mixinextras.sugar.Local;
import io.github.imcinq.puremetal.visual.SnowOnLeaves;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;
import net.minecraft.client.renderer.texture.atlas.SpriteSource;
import net.minecraft.client.renderer.texture.atlas.SpriteSourceList;
import net.minecraft.client.renderer.texture.atlas.sources.SingleFile;
import net.minecraft.resources.Identifier;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.injection.At;
import org.spongepowered.asm.mixin.injection.ModifyArg;

/**
 * Adds the snow alias sprite (SnowOnLeaves) to the block atlas in code: mod assets only reach the resource manager through
 * Fabric API's resource loader, which a plain Fabric install does not have. Appended last, after every pack's sources, so it
 * reads minecraft:block/snow as the active resource packs provide it.
 */
@Mixin(SpriteSourceList.class)
public abstract class SnowOnLeavesAtlasMixin {
    private static final Identifier BLOCKS = Identifier.withDefaultNamespace("blocks");

    @ModifyArg(method = "load", require = 0,
        at = @At(value = "INVOKE", target = "Lnet/minecraft/client/renderer/texture/atlas/SpriteSourceList;<init>(Ljava/util/List;)V"))
    private static List<SpriteSource> puremetal$snowAlias(final List<SpriteSource> sources, @Local(argsOnly = true) final Identifier atlas) {
        if (!BLOCKS.equals(atlas)) {
            return sources;
        }
        List<SpriteSource> out = new ArrayList<>(sources);
        out.add(new SingleFile(SnowOnLeaves.SNOW_TEXTURE, Optional.of(SnowOnLeaves.ALIAS)));
        return out;
    }
}
