package io.github.imcinq.puremetal.visual;

import java.util.ArrayList;
import java.util.IdentityHashMap;
import java.util.List;
import net.minecraft.client.Minecraft;
import net.minecraft.client.model.geom.builders.UVPair;
import net.minecraft.client.renderer.block.dispatch.BlockStateModel;
import net.minecraft.client.renderer.block.dispatch.BlockStateModelPart;
import net.minecraft.client.renderer.texture.TextureAtlas;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.client.resources.model.sprite.Material;
import net.minecraft.core.BlockPos;
import net.minecraft.core.Direction;
import net.minecraft.resources.Identifier;
import net.minecraft.tags.BlockTags;
import net.minecraft.util.RandomSource;
import net.minecraft.world.level.BlockGetter;
import net.minecraft.world.level.block.Blocks;
import net.minecraft.world.level.block.state.BlockState;
import org.jspecify.annotations.Nullable;

/**
 * Snow layers resting on leaves wave with them. The block atlas holds an alias of the snow texture
 * (SnowOnLeavesAtlasMixin adds a single source with its own sprite id: same pixels, resource packs included), and
 * {@link WaveSprites} paints that alias as a leaf. At mesh time a snow layer whose block below is leaves draws its snow
 * faces through the alias instead, so the shader moves its vertices exactly like the leaf corners under them. Looks identical
 * when waving is off; anything unexpected (alias missing, a pack retexturing snow) leaves the model untouched.
 */
public final class SnowOnLeaves {
    public static final Identifier ALIAS = Identifier.fromNamespaceAndPath("puremetal", "block/snow_on_leaves");
    public static final Identifier SNOW_TEXTURE = Identifier.withDefaultNamespace("block/snow");
    private static final ThreadLocal<IdentityHashMap<BakedQuad, BakedQuad>> REMAPPED = ThreadLocal.withInitial(IdentityHashMap::new);
    private static final org.slf4j.Logger LOGGER = org.slf4j.LoggerFactory.getLogger("Pure Metal");
    // One line each, the first time: which step a snow layer on leaves reached (diagnoses "snow does not sway" from a log).
    private static final java.util.concurrent.atomic.AtomicBoolean SEEN = new java.util.concurrent.atomic.AtomicBoolean(), OTHER = new java.util.concurrent.atomic.AtomicBoolean(),
        DONE = new java.util.concurrent.atomic.AtomicBoolean();

    private SnowOnLeaves() {
    }

    /** The model to mesh: wrapped only for a snow layer on leaves. */
    public static BlockStateModel wrap(final BlockStateModel model, final BlockState state, final BlockGetter level, final BlockPos pos) {
        if (!state.is(Blocks.SNOW) || !level.getBlockState(pos.below()).is(BlockTags.LEAVES)) {
            return model;
        }
        TextureAtlas atlas = atlas();
        if (atlas == null) {
            return model;
        }
        TextureAtlasSprite snow = atlas.getSprite(SNOW_TEXTURE);
        TextureAtlasSprite alias = atlas.getSprite(ALIAS);
        TextureAtlasSprite missing = atlas.missingSprite();
        if (!SEEN.getAndSet(true)) {
            LOGGER.info("Pure Metal: snow on leaves: first block at mesh time (snow sprite {}, alias sprite {})", snow == missing ? "missing" : "found",
                alias == missing ? "missing" : "found");
        }
        if (snow == missing || alias == missing || snow == alias) {
            return model;
        }
        return new Wrapped(model, snow, alias);
    }

    /** The alias sprite to paint as a leaf, or null when the atlas does not hold it. */
    public static @Nullable TextureAtlasSprite aliasSprite(final TextureAtlas atlas) {
        TextureAtlasSprite alias = atlas.getSprite(ALIAS);
        return alias == atlas.missingSprite() ? null : alias;
    }

    /** The block atlas (26.4: owned by the AtlasManager; TextureAtlas is no longer a texture in the TextureManager), or null before it exists. */
    public static @Nullable TextureAtlas atlas() {
        try {
            return Minecraft.getInstance().getAtlasManager().getAtlasOrThrow(net.minecraft.data.AtlasIds.BLOCKS);
        } catch (RuntimeException notYet) {
            return null;
        }
    }

    static BakedQuad remap(final BakedQuad quad, final TextureAtlasSprite snow, final TextureAtlasSprite alias) {
        if (quad.materialInfo().sprite() != snow) {
            if (!OTHER.getAndSet(true)) {
                LOGGER.info("Pure Metal: snow on leaves: a snow layer face uses sprite {}, not the atlas snow sprite; left unchanged",
                    quad.materialInfo().sprite().contents().name());
            }
            return quad;
        }
        if (!DONE.getAndSet(true)) {
            LOGGER.info("Pure Metal: snow on leaves: snow faces now mesh through the waving alias");
        }
        IdentityHashMap<BakedQuad, BakedQuad> cache = REMAPPED.get();
        BakedQuad done = cache.get(quad);
        if (done != null && done.materialInfo().sprite() == alias) {
            return done;
        }
        BakedQuad.MaterialInfo m = quad.materialInfo();
        done = new BakedQuad(quad.position0(), quad.position1(), quad.position2(), quad.position3(),
            uv(quad.packedUV0(), snow, alias), uv(quad.packedUV1(), snow, alias), uv(quad.packedUV2(), snow, alias), uv(quad.packedUV3(), snow, alias),
            quad.direction(), new BakedQuad.MaterialInfo(alias, m.layer(), m.itemRenderType(), m.itemGlintRenderType(), m.itemGlintSpecialRenderType(),
                m.tintIndex(), m.shadeDirectionOverride(), m.lightEmission()));
        // Resource reloads make new quads: keep worker memory bounded.
        if (cache.size() >= 64) {
            cache.clear();
        }
        cache.put(quad, done);
        return done;
    }

    private static long uv(final long packed, final TextureAtlasSprite from, final TextureAtlasSprite to) {
        float u = to.getU0() + (UVPair.unpackU(packed) - from.getU0()) * ((to.getU1() - to.getU0()) / (from.getU1() - from.getU0()));
        float v = to.getV0() + (UVPair.unpackV(packed) - from.getV0()) * ((to.getV1() - to.getV0()) / (from.getV1() - from.getV0()));
        return UVPair.pack(u, v);
    }

    private record Wrapped(BlockStateModel model, TextureAtlasSprite snow, TextureAtlasSprite alias) implements BlockStateModel {
        @Override
        public void collectParts(final RandomSource random, final List<BlockStateModelPart> parts) {
            int first = parts.size();
            this.model.collectParts(random, parts);
            for (int i = first; i < parts.size(); i++) {
                parts.set(i, new Part(parts.get(i), this.snow, this.alias));
            }
        }

        @Override
        public Material.Baked particleMaterial() {
            return this.model.particleMaterial();
        }

        @Override
        public int materialFlags() {
            return this.model.materialFlags();
        }
    }

    private record Part(BlockStateModelPart part, TextureAtlasSprite snow, TextureAtlasSprite alias) implements BlockStateModelPart {
        @Override
        public List<BakedQuad> getQuads(final @Nullable Direction direction) {
            List<BakedQuad> quads = this.part.getQuads(direction);
            if (quads.isEmpty()) {
                return quads;
            }
            List<BakedQuad> out = new ArrayList<>(quads.size());
            for (BakedQuad quad : quads) {
                out.add(remap(quad, this.snow, this.alias));
            }
            return out;
        }

        @Override
        public boolean useAmbientOcclusion() {
            return this.part.useAmbientOcclusion();
        }

        @Override
        public Material.Baked particleMaterial() {
            return this.part.particleMaterial();
        }

        @Override
        public int materialFlags() {
            return this.part.materialFlags();
        }
    }
}
