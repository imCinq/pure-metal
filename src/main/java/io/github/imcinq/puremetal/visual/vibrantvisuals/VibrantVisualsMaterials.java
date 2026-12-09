package io.github.imcinq.puremetal.visual.vibrantvisuals;

import io.github.imcinq.puremetal.backend.MetalShaders;
import java.io.InputStream;
import java.nio.ByteBuffer;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.IdentityHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.function.Function;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import net.minecraft.client.Minecraft;
import net.minecraft.client.renderer.block.dispatch.BlockStateModelPart;
import net.minecraft.client.renderer.texture.TextureAtlas;
import net.minecraft.client.renderer.texture.TextureAtlasSprite;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.core.Direction;
import net.minecraft.core.registries.BuiltInRegistries;
import net.minecraft.server.packs.resources.ReloadableResourceManager;
import net.minecraft.server.packs.resources.ResourceManagerReloadListener;
import net.minecraft.util.RandomSource;
import net.minecraft.world.level.block.Block;
import net.minecraft.world.level.block.state.BlockState;
import net.minecraft.world.level.block.state.properties.Property;
import org.jspecify.annotations.Nullable;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Vibrant Visuals block materials: the material class (materials.txt, Pure Metal's own list) of every block atlas texel, so the G-buffer terrain knows
 * its material without a block id attribute. The game draws terrain with the atlas coordinate only, so the class comes from the sprite: every quad of
 * every block state's model votes for its sprite with the state's class. A sprite keeps a glowing class (20 and up) only when every state drawing it
 * glows (a furnace's top is shared by the lit and the unlit furnace and must not glow); otherwise the first plain class. lib/material.glsl then picks
 * the glowing texels of a glowing sprite by their colour, so a torch glows at its flame, not its stick.
 */
public final class VibrantVisualsMaterials {
    private static final Logger LOGGER = LoggerFactory.getLogger("Pure Metal");
    /** Fragment buffer index of the grid (one byte per atlas texel) and of its size (uint4 width, height, 0, 0); the water marks use 28 and 29. */
    public static final int GRID_INDEX = 26, INFO_INDEX = 25;
    static final String MARKER = "pm_vv_material";
    /** The first class that may glow. */
    static final int GLOWING = 20;
    private static final Pattern IN_UV = Pattern.compile("float2 (texCoord0|v_TexCoord) \\[\\[user\\(locn\\d+\\)");
    private static final String HELPER = """
        // Vibrant Visuals: the material class of the atlas texel under uv (0 without a grid)
        static inline uint pm_vv_material(device const uchar* grid, constant uint4& info, float2 uv) {
            if (info.x == 0u) return 0u;
            float2 size = float2(info.xy);
            uint2 t = uint2(clamp(uv * size, float2(0.0), size - 1.0));
            return uint(grid[t.y * info.x + t.x]);
        }
        """;

    /** One pattern of materials.txt: its class, the block ids it names ({@code namespace:path}, * any run) and the property values it needs. */
    public record Rule(int id, Pattern name, Map<String, Set<String>> properties) {
        public boolean matches(final Function<String, @Nullable String> value) {
            for (Map.Entry<String, Set<String>> p : this.properties.entrySet()) {
                String v = value.apply(p.getKey());
                if (v == null || !p.getValue().contains(v)) {
                    return false;
                }
            }
            return true;
        }
    }

    private static volatile boolean dirty = true;
    private static boolean listening;
    private static @Nullable List<Rule> rules;

    private VibrantVisualsMaterials() {
    }

    /**
     * Parses materials.txt: lines {@code <id> <name>: <pattern> ...}, # comments. A pattern is a block id (namespace minecraft: when none is given)
     * with * for any run of characters, optionally followed by {@code [property=value,value;property=value]}. The rules keep the file's order (the
     * first that matches a state wins).
     */
    public static List<Rule> parse(final List<String> lines) {
        List<Rule> out = new ArrayList<>();
        for (String raw : lines) {
            String line = raw.strip();
            if (line.isEmpty() || line.startsWith("#")) {
                continue;
            }
            int colon = line.indexOf(':');
            String[] head = colon < 0 ? new String[0] : line.substring(0, colon).trim().split("\\s+");
            if (head.length != 2) {
                throw new IllegalArgumentException("materials.txt: cannot read " + line);
            }
            int id = Integer.parseInt(head[0]);
            if (id <= 0 || id > 255) {
                throw new IllegalArgumentException("materials.txt: class out of range in " + line);
            }
            for (String token : line.substring(colon + 1).trim().split("\\s+")) {
                if (token.isEmpty()) {
                    continue;
                }
                String name = token;
                Map<String, Set<String>> props = new HashMap<>();
                int open = token.indexOf('[');
                if (open >= 0) {
                    if (!token.endsWith("]")) {
                        throw new IllegalArgumentException("materials.txt: unclosed [ in " + token);
                    }
                    name = token.substring(0, open);
                    for (String p : token.substring(open + 1, token.length() - 1).split(";")) {
                        int eq = p.indexOf('=');
                        if (eq <= 0) {
                            throw new IllegalArgumentException("materials.txt: cannot read " + p + " in " + token);
                        }
                        props.put(p.substring(0, eq), Set.of(p.substring(eq + 1).split(",")));
                    }
                }
                if (!name.contains(":")) {
                    name = "minecraft:" + name;
                }
                out.add(new Rule(id, Pattern.compile(globRegex(name)), props));
            }
        }
        return out;
    }

    /** The regex of a glob: * any run of characters, everything else literal. */
    static String globRegex(final String glob) {
        StringBuilder regex = new StringBuilder();
        String[] parts = glob.split("\\*", -1);
        for (int i = 0; i < parts.length; i++) {
            if (i > 0) {
                regex.append(".*");
            }
            if (!parts[i].isEmpty()) {
                regex.append(Pattern.quote(parts[i]));
            }
        }
        return regex.toString();
    }

    /** The class of a block state: the first rule naming the block whose properties match; 0 when none does. */
    public static int classOf(final List<Rule> forBlock, final Function<String, @Nullable String> value) {
        for (Rule r : forBlock) {
            if (r.matches(value)) {
                return r.id();
            }
        }
        return 0;
    }

    /** The rules that name a block id ({@code namespace:path}), in file order. */
    public static List<Rule> rulesFor(final List<Rule> all, final String block) {
        List<Rule> out = new ArrayList<>();
        for (Rule r : all) {
            if (r.name().matcher(block).matches()) {
                out.add(r);
            }
        }
        return out;
    }

    /** The material a sprite keeps from its votes: {first emissive id, first plain id, 1 when any use was plain (or had no id)}. */
    static int resolve(final int[] votes) {
        return votes[2] == 0 && votes[0] != 0 ? votes[0] : votes[1];
    }

    static void vote(final int[] votes, final int id) {
        if (id >= GLOWING) {
            if (votes[0] == 0) {
                votes[0] = id;
            }
            return;
        }
        votes[2] = 1;
        if (votes[1] == 0 && id != 0) {
            votes[1] = id;
        }
    }

    /** Once per frame while Vibrant Visuals draws (render thread): rebuilds the grid after a resource reload. */
    public static void update() {
        if (!listening && Minecraft.getInstance().getResourceManager() instanceof ReloadableResourceManager reloadable) {
            listening = true;
            reloadable.registerReloadListener((ResourceManagerReloadListener) m -> dirty = true);
        }
        if (dirty) {
            dirty = false;
            if (!build()) {
                MetalShaders.materialGrid(null, 0, 0);
            }
        }
    }

    private static boolean build() {
        try {
            if (rules == null) {
                try (InputStream in = VibrantVisualsMaterials.class.getResourceAsStream("/assets/puremetal/vibrantvisuals/materials.txt")) {
                    if (in == null) {
                        LOGGER.warn("Pure Metal: Vibrant Visuals has no materials.txt; blocks draw without their materials");
                        return false;
                    }
                    rules = parse(new String(in.readAllBytes(), java.nio.charset.StandardCharsets.UTF_8).lines().toList());
                }
            }
            Minecraft mc = Minecraft.getInstance();
            var atlasTexture = mc.getTextureManager().getTexture(TextureAtlas.LOCATION_BLOCKS);
            var set = mc.getModelManager().getBlockStateModelSet();
            if (atlasTexture == null || set == null) {
                dirty = true;
                return false;
            }
            int width = atlasTexture.getTexture().getWidth(0);
            int height = atlasTexture.getTexture().getHeight(0);
            if (width < 16 || height < 16 || width > 16384 || height > 16384) {
                return false;
            }
            Map<TextureAtlasSprite, int[]> votes = new IdentityHashMap<>();
            List<BlockStateModelPart> parts = new ArrayList<>();
            RandomSource random = RandomSource.create(0L);
            Direction[] faces = {Direction.DOWN, Direction.UP, Direction.NORTH, Direction.SOUTH, Direction.WEST, Direction.EAST, null};
            for (Block block : BuiltInRegistries.BLOCK) {
                List<Rule> list = rulesFor(rules, BuiltInRegistries.BLOCK.getKey(block).toString());
                for (BlockState state : block.getStateDefinition().getPossibleStates()) {
                    int cls = list.isEmpty() ? 0 : classOf(list, name -> valueName(state, name));
                    parts.clear();
                    random.setSeed(42L);
                    set.get(state).collectParts(random, parts);
                    for (BlockStateModelPart part : parts) {
                        for (Direction face : faces) {
                            for (BakedQuad q : part.getQuads(face)) {
                                TextureAtlasSprite sprite = q.materialInfo().sprite();
                                if (sprite != null && TextureAtlas.LOCATION_BLOCKS.equals(sprite.atlasLocation())) {
                                    vote(votes.computeIfAbsent(sprite, s -> new int[3]), cls);
                                }
                            }
                        }
                    }
                }
            }
            byte[] grid = new byte[width * height];
            int painted = 0, glowing = 0;
            for (Map.Entry<TextureAtlasSprite, int[]> e : votes.entrySet()) {
                int id = resolve(e.getValue());
                if (id <= 0 || id > 255) {
                    continue;
                }
                TextureAtlasSprite s = e.getKey();
                int x0 = Math.max(0, Math.round(s.getU0() * width)), x1 = Math.min(width, Math.round(s.getU1() * width));
                int y0 = Math.max(0, Math.round(s.getV0() * height)), y1 = Math.min(height, Math.round(s.getV1() * height));
                for (int y = y0; y < y1; y++) {
                    java.util.Arrays.fill(grid, y * width + x0, y * width + Math.max(x0, x1), (byte)id);
                }
                painted++;
                if (id >= GLOWING) {
                    glowing++;
                }
            }
            ByteBuffer direct = ByteBuffer.allocateDirect(grid.length);
            direct.put(grid).flip();
            boolean ok = MetalShaders.materialGrid(direct, width, height);
            LOGGER.info("Pure Metal: Vibrant Visuals materials {}x{}: {} sprites, {} glowing{}", width, height, painted, glowing, ok ? "" : " (not accepted)");
            return ok;
        } catch (RuntimeException | java.io.IOException e) {
            LOGGER.error("Pure Metal couldn't build the Vibrant Visuals materials; blocks draw without them", e);
            return false;
        }
    }

    private static @Nullable String valueName(final BlockState state, final String name) {
        Property<?> property = state.getBlock().getStateDefinition().getProperty(name);
        return property == null ? null : name(state, property);
    }

    private static <T extends Comparable<T>> String name(final BlockState state, final Property<T> property) {
        return property.getName(state.getValue(property));
    }

    /**
     * The Vibrant Visuals G-buffer fragment stage reading its material from the grid: {@code in.pmVvMat} (LightPackShaderPatch's material varying, 0 from the vertex
     * stage) becomes the grid's class at the fragment's atlas coordinate (vanilla {@code texCoord0}, Sodium {@code v_TexCoord}). Null when the text is not that
     * shape (the stage then draws with material 0).
     */
    public static @Nullable String fragment(final String msl) {
        if (msl.contains(MARKER) || msl.contains("[[buffer(" + GRID_INDEX + ")]]") || msl.contains("[[buffer(" + INFO_INDEX + ")]]")) {
            return null;
        }
        String sig = "fragment main0_out main0(";
        int fn = msl.indexOf(sig);
        if (fn < 0 || msl.indexOf(sig, fn + 1) >= 0) {
            return null;
        }
        int in = msl.indexOf("struct main0_in\n{\n");
        int inEnd = in < 0 ? -1 : msl.indexOf("};", in);
        Matcher uv = in < 0 || inEnd < 0 || inEnd > fn ? null : IN_UV.matcher(msl.substring(in, inEnd));
        int open = msl.indexOf(")\n{\n", fn);
        if (uv == null || !uv.find() || open < 0 || !msl.substring(open).contains("in.pmVvMat")) {
            return null;
        }
        String params = ", device const uchar* pmMatGrid [[buffer(" + GRID_INDEX + ")]], constant uint4& pmMatInfo [[buffer(" + INFO_INDEX + ")]]";
        String body = msl.substring(open).replace("in.pmVvMat", "pm_vv_material(pmMatGrid, pmMatInfo, in." + uv.group(1) + ")");
        return msl.substring(0, fn) + HELPER + "\n" + msl.substring(fn, open) + params + body;
    }
}
