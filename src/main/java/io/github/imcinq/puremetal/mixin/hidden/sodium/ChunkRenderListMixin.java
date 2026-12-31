package io.github.imcinq.puremetal.mixin.hidden.sodium;

import com.llamalad7.mixinextras.injector.ModifyReturnValue;
import io.github.imcinq.puremetal.perf.HiddenTerrain;
import io.github.imcinq.puremetal.perf.sodium.HiddenSections;
import io.github.imcinq.puremetal.perf.sodium.ShownSections;
import java.util.Arrays;
import net.caffeinemc.mods.sodium.client.render.chunk.LocalSectionIndex;
import net.caffeinemc.mods.sodium.client.render.chunk.lists.ChunkRenderList;
import net.caffeinemc.mods.sodium.client.render.chunk.region.RenderRegion;
import net.caffeinemc.mods.sodium.client.util.iterator.ByteIterator;
import org.spongepowered.asm.mixin.Final;
import org.spongepowered.asm.mixin.Mixin;
import org.spongepowered.asm.mixin.Shadow;
import org.spongepowered.asm.mixin.Unique;
import org.spongepowered.asm.mixin.injection.At;

/**
 * Leaves hidden sections out when Sodium fills the draw batches of a region. The batches are kept until something changes, so a new answer clears them, but
 * only where it hides other sections than the last one. The list itself stays whole: meshing, block entities and animated textures work from it.
 */
@Mixin(value = ChunkRenderList.class, remap = false)
public abstract class ChunkRenderListMixin implements HiddenSections {
    @Shadow @Final private RenderRegion region;
    @Shadow @Final private long[] sectionsWithGeometryMap;

    /** Of all 256 sections of the region, with a mesh or not: a list built again later under the same answer stays right. */
    @Unique private long[] puremetal$hidden;
    @Unique private long[] puremetal$scratch;
    @Unique private Object puremetal$token;
    @Unique private boolean puremetal$any;

    @Override
    public void puremetal$refreshHidden() {
        Object token = HiddenTerrain.token();
        long[] map = this.sectionsWithGeometryMap;
        if (this.puremetal$hidden == null) {
            this.puremetal$hidden = new long[4];
            this.puremetal$scratch = new long[4];
        }
        if (token != this.puremetal$token) {
            this.puremetal$token = token;
            long[] next = this.puremetal$scratch;
            Arrays.fill(next, 0L);
            boolean any = false;
            if (token != null) {
                int x0 = this.region.getChunkX(), y0 = this.region.getChunkY(), z0 = this.region.getChunkZ();
                for (int i = 0; i < 256; i++) {
                    if (HiddenTerrain.hidden(x0 + LocalSectionIndex.unpackX(i), y0 + LocalSectionIndex.unpackY(i), z0 + LocalSectionIndex.unpackZ(i))) {
                        next[i >> 6] |= 1L << i;
                        any = true;
                    }
                }
            }
            long[] last = this.puremetal$hidden;
            long changed = 0L;
            for (int i = 0; i < 4; i++) changed |= (next[i] ^ last[i]) & map[i];
            this.puremetal$hidden = next;
            this.puremetal$scratch = last;
            this.puremetal$any = any;
            if (changed != 0L) this.region.clearAllCachedBatches();
        }
        int all = 0, hidden = 0;
        for (int i = 0; i < 4; i++) {
            all += Long.bitCount(map[i]);
            hidden += Long.bitCount(map[i] & this.puremetal$hidden[i]);
        }
        HiddenTerrain.countSections(all, hidden);
    }

    @ModifyReturnValue(method = "sectionsWithGeometryIterator", at = @At("RETURN"))
    private ByteIterator puremetal$leaveOutHidden(final ByteIterator all) {
        return all == null || !this.puremetal$any ? all : new ShownSections(all, this.puremetal$hidden);
    }
}
