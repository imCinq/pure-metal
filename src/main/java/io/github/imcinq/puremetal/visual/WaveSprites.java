package io.github.imcinq.puremetal.visual;

import io.github.imcinq.puremetal.backend.MetalShaders;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.util.HashMap;
import java.util.Map;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.texture.TextureAtlas;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.server.packs.resources.ReloadableResourceManager;
import net.minecraft.server.packs.resources.ResourceManager;
import net.minecraft.server.packs.resources.ResourceManagerReloadListener;
import net.minecraft.tags.BlockTags;
import net.minecraft.world.level.block.Block;
import net.minecraft.world.level.block.DoublePlantBlock;
import net.minecraft.world.level.block.VegetationBlock;
import net.minecraft.world.level.block.VineBlock;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.DoubleBlockHalf;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Waving Leaves, runtime side (render thread): finds the leaf and plant sprites of the block atlas, rasterizes their rectangles into the class grid the wave
 * vertex variants read (see {@link WavePatch}) and stages the per frame wind block. Nothing here runs while {@link Shaders#waveStrengthScale()} is zero.
 *
 * <p>Identification: every state of every registered block, through the model's particle sprite (the sprite the block is drawn with, found at runtime like the
 * water sprites; a resource pack that retextures a block just moves the rectangle). A leaf is a block in the {@code minecraft:leaves} tag, so modded leaves that
 * join the tag wave too. A plant is a vegetation block (flowers, saplings, crops, grass, ferns, dead bush, tall plants, berry bushes) without the water, fungus
 * and special cases listed in {@link #excluded}; the lower half of a tall plant gets the lower half of the height range, the upper half the upper half, so
 * the base stays anchored and the tops sway. Modded blocks that are neither tagged nor vegetation blocks stay still.
 */
public final class WaveSprites {
    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    /** True while the grid is current and this frame's block is staged: the wave variants may bind (read by MetalRenderPass.applyPipeline). */
    private static volatile boolean ready;
    private static boolean listening;
    private static volatile boolean dirty = true;
    private static boolean held;
    private static final float[] BLOCK = new float[WaveWind.FLOATS];
    private static ByteBuffer blockBuffer;
    private static double lastContact, followX, followZ;

    private WaveSprites() {
    }

    /** One volatile read: the wave variants may be bound this frame. */
    public static boolean ready() {
        return ready;
    }

    /** Names (registry path parts) of vegetation blocks that never wave: water plants, fungi, lily pads, dripleaves, flat petals and roots. */
    static boolean excluded(final String path) {
        return path.contains("seagrass") || path.contains("kelp") || path.contains("mushroom") || path.contains("fungus") || path.contains("roots")
            || path.contains("lily_pad") || path.contains("dripleaf") || path.contains("pink_petals") || path.contains("wildflowers") || path.contains("sprouts")
            || path.contains("coral") || path.contains("pickle") || path.contains("leaf_litter") || path.contains("bush_stem");
    }

    /**
     * Once per level frame while Shaders is on (ShaderPasses.captureFrame): refreshes the grid after a resource reload and stages the wind block.
     * Off: clears the flag and does nothing else.
     */
    public static void update(final double seconds, final double camX, final double camZ, final float rain, final float thunder) {
        float strength = Shaders.waveStrengthScale();
        if (strength == 0.0F) {
            clear();
            return;
        }
        if (!listening) {
            ResourceManager manager = Minecraft.getInstance().getResourceManager();
            if (manager instanceof ReloadableResourceManager reloadable) {
                listening = true;
                reloadable.registerReloadListener((ResourceManagerReloadListener) m -> dirty = true);
            }
        }
        if (dirty) {
            dirty = false;
            held = build();
        }
        if (!held) {
            ready = false;
            return;
        }
        WaveWind.fill(BLOCK, seconds, camX, camZ, rain, thunder, true, strength);
        // Only use camera-relative contact when the camera is inside the player.
        var client = Minecraft.getInstance();
        var player = client.player;
        if (player != null && client.getCameraEntity() == player && client.options.getCameraType().isFirstPerson()
                && !player.isSpectator() && !player.isSleeping() && !player.isPassenger()) {
            BLOCK[9] = player.getEyeHeight();
            BLOCK[11] = player.getBbHeight();
            // Track a point just behind the player. Its offset decays after
            // stopping, independent of frame rate. Reset on cuts and teleports.
            double dt = seconds - lastContact;
            double dx = camX - followX, dz = camZ - followZ;
            double distance = Math.hypot(dx, dz);
            double keep = dt > 0 && dt < 0.25 && distance < 2.0
                ? Math.min(Math.exp(-dt / 0.16), 0.85 / Math.max(distance, 0.01)) : 0.0;
            followX = camX - dx * keep;
            followZ = camZ - dz * keep;
            lastContact = seconds;
            BLOCK[6] = (float) (camX - followX);
            BLOCK[7] = (float) (camZ - followZ);
        } else {
            lastContact = 0;
        }
        if (blockBuffer == null) {
            blockBuffer = ByteBuffer.allocateDirect(WaveWind.FLOATS * 4).order(ByteOrder.nativeOrder());
        }
        blockBuffer.clear();
        blockBuffer.asFloatBuffer().put(BLOCK);
        ready = MetalShaders.waveParams(blockBuffer);
    }

    /** Drops the flag (the level is gone, Shaders turned off): no wave variant binds until the next update. */
    public static void clear() {
        ready = false;
        lastContact = 0;
    }

    private static boolean build() {
        try {
            Minecraft mc = Minecraft.getInstance();
            var atlasTexture = mc.getTextureManager().getTexture(TextureAtlas.LOCATION_BLOCKS);
            var set = mc.getModelManager().getBlockStateModelSet();
            if (atlasTexture == null || set == null) {
                dirty = true;
                return false;
            }
            int width = atlasTexture.textureView().texture().getWidth(0);
            int height = atlasTexture.textureView().texture().getHeight(0);
            if (width < 16 || height < 16 || width > 16384 || height > 16384) {
                return false;
            }
            byte[] grid = new byte[width * height];
            Map<TextureAtlasSprite, Integer> kinds = new HashMap<>();
            int leaves = 0, plants = 0;
            for (Block block : BuiltInRegistries.BLOCK) {
                String path = BuiltInRegistries.BLOCK.getKey(block).getPath();
                boolean vine = block instanceof VineBlock || (!excluded(path) && (path.contains("vine") || path.contains("hanging_moss") || path.contains("mangrove_propagule")));
                boolean plant = block instanceof VegetationBlock && !excluded(path);
                for (BlockState state : block.getStateDefinition().getPossibleStates()) {
                    boolean leaf = state.is(BlockTags.LEAVES) || vine;
                    if (!leaf && !plant) {
                        continue;
                    }
                    TextureAtlasSprite sprite = set.getParticleMaterial(state).sprite();
                    if (sprite == null || !TextureAtlas.LOCATION_BLOCKS.equals(sprite.atlasLocation())) {
                        continue;
                    }
                    int kind = leaf ? 0 : 1;
                    if (!leaf && block instanceof DoublePlantBlock && state.hasProperty(DoublePlantBlock.HALF)) {
                        kind = state.getValue(DoublePlantBlock.HALF) == DoubleBlockHalf.UPPER ? 3 : 2;
                    }
                    kinds.putIfAbsent(sprite, kind);
                }
            }
            for (Map.Entry<TextureAtlasSprite, Integer> e : kinds.entrySet()) {
                TextureAtlasSprite s = e.getKey();
                int kind = e.getValue();
                int lo = kind == 2 ? 0 : kind == 3 ? 32 : 0;
                int hi = kind == 2 ? 31 : kind == 3 ? 63 : 63;
                WavePatch.paintRect(grid, width, height, s.getU0(), s.getV0(), s.getU1(), s.getV1(), kind == 0, lo, hi);
                if (kind == 0) {
                    leaves++;
                } else {
                    plants++;
                }
            }
            // Snow resting on leaves draws through this alias of the snow texture (SnowOnLeaves): it sways with the leaves under it.
            boolean snowAlias = false;
            TextureAtlas atlas = SnowOnLeaves.atlas();
            if (atlas != null) {
                TextureAtlasSprite snow = SnowOnLeaves.aliasSprite(atlas);
                if (snow != null) {
                    snowAlias = true;
                    WavePatch.paintRect(grid, width, height, snow.getU0(), snow.getV0(), snow.getU1(), snow.getV1(), true, 0, 63);
                }
            }
            ByteBuffer direct = ByteBuffer.allocateDirect(grid.length);
            direct.put(grid).flip();
            boolean ok = MetalShaders.waveGrid(direct, width, height);
            LOGGER.info("Pure Metal: Waving Leaves grid {}x{}: {} leaf sprites, {} plant sprites, snow on leaves {}{}", width, height, leaves, plants,
                snowAlias ? "on" : "off (no alias sprite)", ok ? "" : " (not accepted)");
            return ok;
        } catch (RuntimeException | LinkageError error) {
            LOGGER.warn("Pure Metal: Waving Leaves could not read the block atlas ({}); leaves stay still", error.toString());
            return false;
        }
    }
}
