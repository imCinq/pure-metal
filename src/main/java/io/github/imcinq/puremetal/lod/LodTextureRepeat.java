package io.github.imcinq.puremetal.lod;

import com.mojang.blaze3d.pipeline.ShaderSource;
import com.mojang.renderpearl.api.pipeline.ShaderType;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.HexFormat;
import net.minecraft.client.model.geom.builders.UVPair;
import net.minecraft.client.resources.model.geometry.BakedQuad;
import net.minecraft.resources.Identifier;
import org.lwjgl.system.MemoryUtil;
import org.lwjgl.util.shaderc.ShadercIncludeResult;

/** Atlas-aware texture repetition for eligible merged terrain faces. */
public final class LodTextureRepeat {
    public static final boolean ENABLED = Boolean.parseBoolean(System.getProperty("puremetal.experimentalLodTextures", "true"));
    /** Bit-identical RGSS early-outs (see rgss_early_out_*.glsl); -Dpuremetal.rgssEarlyOut=false removes them. */
    public static final boolean EARLY_OUT = Boolean.parseBoolean(System.getProperty("puremetal.rgssEarlyOut", "true"));
    /** Specialization constant id of PM_RGSS_EARLY_OUT in the injected shader text. */
    public static final int EARLY_OUT_CONSTANT_ID = 77;
    /** Shaders phase 2: the P0 light packing patch of the opaque terrain programs (LightPackShaderPatch); -Dpuremetal.shadersLight=false removes it. It does nothing until a pipeline state sets PM_LIGHT_PACK. */
    public static final boolean LIGHT_PACK = Boolean.parseBoolean(System.getProperty("puremetal.shadersLight", "true"));
    private static final String VANILLA_SAMPLING_INCLUDE = "ffd52a2ed71dc43f83295c71ba7648e20b5b81d3ae43b8d64b027b1881c55c7b";
    /** The sky occluder's fully transparent part above the horizon is clipped before shading (same pixels); -Dpuremetal.skyClip=false removes it. */
    public static final boolean SKY_CLIP = Boolean.parseBoolean(System.getProperty("puremetal.skyClip", "true"));
    private static final Identifier SKY_OCCLUDER = Identifier.fromNamespaceAndPath("minecraft", "core/sky_occluder");
    public static final int SODIUM_FLAG = 128; // Sodium's shaders never read the material byte (checked by SodiumLodShape); its Java side uses bits 0..2.
    private static final Identifier VANILLA = Identifier.fromNamespaceAndPath("minecraft", "core/terrain");
    private static final Identifier SODIUM = Identifier.fromNamespaceAndPath("sodium", "blocks/block_layer_opaque");
    private static final Identifier BLOCK = Identifier.fromNamespaceAndPath("minecraft", "core/block");
    private static final Identifier DH_VANILLA_FADE = Identifier.fromNamespaceAndPath("distanthorizons", "fade/blaze/vanilla_fade");
    private static volatile boolean DH_FADE_LOGGED;
    private static volatile Source current;

    private LodTextureRepeat() {}

    public static synchronized ShaderSource wrap(ShaderSource original) {
        if (!ENABLED && !EARLY_OUT && !LIGHT_PACK && !SKY_CLIP) return original;
        Source old = current;
        if (old != null && old.original == original) return old;
        Source next = new Source(original);
        current = next;
        return next;
    }

    public static boolean ready(boolean sodium) {
        Source source = current;
        return ENABLED && source != null && (sodium ? source.sodium() : source.vanilla);
    }

    /** Only our known position-preserving patch may be unwrapped for diagnostic shader validation. */
    public static ShaderSource originalSource(ShaderSource source) {
        return source instanceof Source wrapped ? wrapped.original : source;
    }

    /** Reject skewed/non-affine/sub-sprite UVs; rotated and mirrored full rectangles are supported. */
    public static boolean eligible(BakedQuad q) {
        var sprite = q.materialInfo().sprite();
        if (sprite == null) return false;
        return rectangle(q, sprite.getU0(), sprite.getV0(), sprite.getU1(), sprite.getV1());
    }

    public static boolean rectangle(BakedQuad q, float u0, float v0, float u1, float v1) {
        int axis = q.direction().getAxis().ordinal();
        int t1 = axis == 0 ? 1 : 0, t2 = axis == 2 ? 1 : 2;
        long c00 = 0, c01 = 0, c10 = 0, c11 = 0;
        int seen = 0;
        for (int i = 0; i < 4; i++) {
            float a = q.position(i).get(t1), b = q.position(i).get(t2);
            if ((a != 0 && a != 1) || (b != 0 && b != 1)) return false;
            int corner = (a == 1 ? 2 : 0) | (b == 1 ? 1 : 0);
            if ((seen & (1 << corner)) != 0) return false;
            seen |= 1 << corner;
            long uv = q.packedUV(i);
            if (!Float.isFinite(UVPair.unpackU(uv)) || !Float.isFinite(UVPair.unpackV(uv))) return false;
            switch (corner) { case 0 -> c00 = uv; case 1 -> c01 = uv; case 2 -> c10 = uv; case 3 -> c11 = uv; }
        }
        if (seen != 15 || !(u1 > u0 && v1 > v0) || u0 < 0 || v0 < 0 || u1 > 1 || v1 > 1) return false;
        float u00=UVPair.unpackU(c00),v00=UVPair.unpackV(c00),u01=UVPair.unpackU(c01),v01=UVPair.unpackV(c01);
        float u10=UVPair.unpackU(c10),v10=UVPair.unpackV(c10),u11=UVPair.unpackU(c11),v11=UVPair.unpackV(c11);
        float eu = (u1 - u0) * 0.02f, ev = (v1 - v0) * 0.02f;
        for (int i = 0; i < 4; i++) {
            float u=UVPair.unpackU(q.packedUV(i)),v=UVPair.unpackV(q.packedUV(i));
            if (Math.min(Math.abs(u-u0),Math.abs(u-u1)) > eu
                || Math.min(Math.abs(v-v0),Math.abs(v-v1)) > ev) return false;
        }
        float au = u10-u00, av = v10-v00, bu = u01-u00, bv = v01-v00;
        if (Math.abs(u11-u10-u01+u00) > eu * 0.01f
            || Math.abs(v11-v10-v01+v00) > ev * 0.01f) return false;
        return (Math.abs(au) > eu && Math.abs(av) < ev && Math.abs(bu) < eu && Math.abs(bv) > ev)
            || (Math.abs(au) < eu && Math.abs(av) > ev && Math.abs(bu) > eu && Math.abs(bv) < ev);
    }

    /** Vanilla UV0 is RG32_FLOAT. Values in [2,3] identify only our marked atlas UVs. */
    public static long mark(long uv) {
        // Through UVPair, not by bit position: 26.4 swapped the halves (V high, U low; 26.3 had U high).
        return UVPair.pack(UVPair.unpackU(uv) + 2.0f, UVPair.unpackV(uv));
    }

    /** Marks a face of {@code w} by {@code h} blocks (1 to 16) along the two axes of its plane, in x, y, z order: U + 2w, V + 2h. Vanilla terrain only. */
    public static long mark(long uv, int w, int h) {
        return UVPair.pack(UVPair.unpackU(uv) + 2.0f * w, UVPair.unpackV(uv) + 2.0f * h);
    }

    private static boolean stock(String source, String hash) {
        if (source == null) return false;
        try {
            return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256")
                .digest(source.getBytes(StandardCharsets.UTF_8))).equals(hash);
        } catch (NoSuchAlgorithmException e) { throw new AssertionError(e); }
    }

    public static String helper() {
        return LodShaderPatch.helper();
    }

    private static final org.slf4j.Logger LOGGER = com.mojang.logging.LogUtils.getLogger();

    /** The ShaderSource's include text, or null when it is missing or malformed. */
    private static String includeText(ShaderSource source, String id) {
        var include = source.getInclude(Identifier.parse(id));
        if (include == null || include.includeResultPtr() == 0) return null;
        var result = ShadercIncludeResult.create(include.includeResultPtr());
        long length = result.content_length();
        long address = MemoryUtil.memGetAddress(result.address() + ShadercIncludeResult.CONTENT);
        if (address == 0 || length <= 0 || length > 1048576) return null;
        // shaderc includes have an explicit byte length; they need not be NUL terminated.
        return StandardCharsets.UTF_8.decode(MemoryUtil.memByteBuffer(address, (int) length)).toString();
    }

    /** True when {@code borrowed} is this patch's wrapper of {@code original} (its text is LodTextureRepeat.patch of the original). */
    public static boolean ownPatch(ShaderSource borrowed, ShaderSource original) {
        return borrowed instanceof Source wrapped && wrapped.original == original;
    }

    /** True when the stock vanilla texture_sampling.glsl include (which our early-out copy replaces) is unmodified. */
    private static boolean stockSamplingInclude(ShaderSource source) {
        try {
            var include = source.getInclude(Identifier.parse("minecraft:texture_sampling.glsl"));
            if (include == null || include.includeResultPtr() == 0) return false;
            var result = ShadercIncludeResult.create(include.includeResultPtr());
            long length = result.content_length();
            long address = MemoryUtil.memGetAddress(result.address() + ShadercIncludeResult.CONTENT);
            if (address == 0 || length <= 0 || length > 1048576) return false;
            var content = MemoryUtil.memByteBuffer(address, (int) length);
            return stock(StandardCharsets.UTF_8.decode(content).toString(), VANILLA_SAMPLING_INCLUDE);
        } catch (RuntimeException unsupported) { return false; }
    }

    /** lod: 2x2 face repetition; earlyOut: bit-identical RGSS early-outs. The caller has proven the source stock (see LodShaderPatch). */
    public static String patch(String source, boolean sodium, ShaderType type, boolean lod, boolean earlyOut) {
        return LodShaderPatch.patch(source, sodium, type == ShaderType.VERTEX, lod, earlyOut);
    }

    private static final class Source implements ShaderSource {
        final ShaderSource original;
        final boolean vanilla, vanillaLight, vanillaEarlyOut, blockStock;
        private Boolean sodiumStock, sodiumLightInclude, skyOccluderStock;
        private int[] sodiumLodLocs;
        /** Per shader id: chosen varying location for light packing, or -1 when light packing cannot apply (decided once for both stages). */
        private final java.util.Map<Identifier, Integer> lightLocations = new java.util.HashMap<>();
        Source(ShaderSource original) {
            this.original = original;
            String vanillaVertex = original.getShader(VANILLA, ShaderType.VERTEX);
            // Second hash: NeoForge 26.4's terrain.vsh (baked vertex color multiply in decodeVertex; main(), where the patches anchor, is identical).
            // Third hash: Fabric API's (fabric-renderer-api-v1, in use without Sodium), the same change. Keep in step with TerrainShaderProof.
            boolean stockFragment = stock(original.getShader(VANILLA, ShaderType.FRAGMENT), "30f40044910a77cbe364db9c46dd8660ecfbc1a7cbbceddb7308fbec014bf82e");
            vanilla = stockFragment
                && (stock(vanillaVertex, "ed7a8fc19bf72cb672eac4a1c0c8ab54a15261045e385e73758fc14ab69f6ed4")
                    || stock(vanillaVertex, "4dff85f9c8a41a6446a9e121badccb0303ceb7fc43970ae758c462ff41a85fe1")
                    || stock(vanillaVertex, "7970377a00b9c4f702117a2345f24c208765301dd970f7d4b4e58e9249e87940"));
            // The light packing checks the shape of the vertex text itself (as for Sodium), so an unknown loader version keeps it: without light data the
            // relight takes the terrain for entities, and the shadows of distant block sides flicker with every movement of the camera.
            vanillaLight = stockFragment;
            if (!vanilla) LOGGER.info("Pure Metal: unknown terrain shader (mod, loader version or resource pack): LOD texture repeat and RGSS early-out stay off");
            vanillaEarlyOut = EARLY_OUT && vanilla && stockSamplingInclude(original);
            // minecraft:core/block (moving blocks and other block models drawn in the opaque stage): only the light packing patch applies to it.
            blockStock = stock(original.getShader(BLOCK, ShaderType.VERTEX), "3c2508a469916fa10c37d1e368b7de8e7505e289bb87c2134aaaf5fed992a9ea")
                && stock(original.getShader(BLOCK, ShaderType.FRAGMENT), "56f546f1f37ba25e8b8eed97e751c139e400b28db9d1800bb6ded8f17d2283ea");
        }
        private String safeInclude(String name) {
            try { return includeText(original, name); } catch (RuntimeException e) { return null; }
        }
        /** Varying location for the light packing patch of both stages, or -1 when it cannot be applied. */
        private synchronized int lightLocation(Identifier id, boolean isSodium) {
            Integer known = lightLocations.get(id);
            if (known == null) {
                int loc = -1;
                boolean ok = LIGHT_PACK;
                if (ok && isSodium) {
                    if (sodiumLightInclude == null) {
                        sodiumLightInclude = LightPackShaderPatch.sodiumIncludeOk(safeInclude("sodium:chunk_vertex.glsl"));
                    }
                    ok = sodiumLightInclude;
                }
                if (ok) {
                    try {
                        String vertex = original.getShader(id, ShaderType.VERTEX), fragment = original.getShader(id, ShaderType.FRAGMENT);
                        int reserved = 0;
                        if (isSodium && sodium() && sodiumLodLocs != null) {
                            reserved = (1 << sodiumLodLocs[0]) | (1 << sodiumLodLocs[1]);
                        }
                        // The vanilla LOD patch always takes 5 and 6.
                        if (!isSodium && id.equals(VANILLA) && vanilla) reserved = (1 << 5) | (1 << 6);
                        if (vertex != null && fragment != null) {
                            loc = LightPackShaderPatch.pickLocation(vertex, fragment, this::safeInclude, reserved);
                        }
                        if (loc >= 0) {
                            LightPackShaderPatch.patch(vertex, isSodium, true, loc);
                            LightPackShaderPatch.patch(fragment, isSodium, false, loc);
                        }
                    } catch (RuntimeException unsupported) {
                        loc = -1;
                    }
                }
                if (LIGHT_PACK && loc < 0) LOGGER.info("Pure Metal: light packing patch not applied to {} (the shader text or an include is not the shape it expects, or no free varying location); Shaders light data stays off for it", id);
                lightLocations.put(id, known = loc);
            }
            return known;
        }
        /** The clip is only right while the fragment stage is the stock one (alpha 0 above the start angle). */
        private synchronized boolean skyOccluder() {
            if (skyOccluderStock == null) {
                skyOccluderStock = stock(original.getShader(SKY_OCCLUDER, ShaderType.VERTEX), "0bd4cdfd32cc04117d6f979e7aaf903fa4e146699ad23cc636a465322ce736d5")
                    && stock(original.getShader(SKY_OCCLUDER, ShaderType.FRAGMENT), "e1d70b4694a62cbee3acc5d49668397c21bb1334cf1b3a1974c30a411724ecf1");
            }
            return skyOccluderStock;
        }
        /** Lazy: vanilla's early preload source cannot see Sodium's shader resources yet. */
        synchronized boolean sodium() {
            if (sodiumStock == null) {
                String refusal;
                int[] locs = null;
                try {
                    String vertex = original.getShader(SODIUM, ShaderType.VERTEX);
                    String fragment = original.getShader(SODIUM, ShaderType.FRAGMENT);
                    refusal = SodiumLodShape.refusal(vertex, fragment,
                        includeText(original, "sodium:chunk_vertex.glsl"), includeText(original, "sodium:globals.glsl"));
                    if (refusal == null) {
                        locs = SodiumLodShape.freeLocations(vertex, fragment, this::safeInclude);
                        if (locs == null) refusal = "no two free varying locations (or an include could not be read)";
                    }
                } catch (RuntimeException | LinkageError failed) {
                    refusal = "check failed: " + failed;
                }
                sodiumStock = refusal == null;
                sodiumLodLocs = locs;
                if (refusal == null) {
                    if (locs[0] == 4 && locs[1] == 5) LOGGER.info("Pure Metal: Sodium terrain shader patch (LOD texture repeat, RGSS early-out) applied");
                    else LOGGER.info("Pure Metal: Sodium terrain shader patch (LOD texture repeat, RGSS early-out) applied (varying locations {}, {})", locs[0], locs[1]);
                } else {
                    LOGGER.info("Pure Metal: Sodium terrain LOD/RGSS shader patch skipped (LOD texture repeat and RGSS early-out off): {}", refusal);
                }
            }
            return sodiumStock;
        }
        private static boolean once(String text, String anchor) {
            int at = text.indexOf(anchor);
            return at >= 0 && at == text.lastIndexOf(anchor);
        }
        @Override public String getShader(Identifier id, ShaderType type) {
            String source = original.getShader(id, type);
            if (source == null) return null;
            if (type == ShaderType.FRAGMENT && id.equals(DH_VANILLA_FADE)
                && once(source, "float mcFragmentDistance = length(mcVertexWorldPos.xzy);")
                && once(source, "fragColor.a = 1.0;") && once(source, "if (dhVertexWorldPos.y > uMaxLevelHeight)")) {
                // All three anchors or none: a partial patch would use pmPackedA without declaring it.
                if (!DH_FADE_LOGGED) { DH_FADE_LOGGED = true; LOGGER.info("Pure Metal: Distant Horizons fade shader patch applied (terrain light data kept)"); }
                // Loaded chunks span the full build height. A tower overhead can be hundreds of blocks away
                // vertically while its chunk is still directly beside the player.
                return source.replace("float mcFragmentDistance = length(mcVertexWorldPos.xzy);",
                    "float mcFragmentDistance = length(mcVertexWorldPos.xz);")
                    // The opaque DH fade copies its result back before the terrain light decode on OIT.
                    // Preserve the original light byte for covered terrain, including the high-altitude branch.
                    // Unfiltered read: a filtered alpha between two packed neighbours is a different light code.
                    .replace("fragColor.a = 1.0;", "fragColor.a = pmPackedA;")
                    .replace("if (dhVertexWorldPos.y > uMaxLevelHeight)",
                        "float pmPackedA = texelFetch(uCombinedMcDhColorTexture, ivec2(texCoord * vec2(textureSize(uCombinedMcDhColorTexture, 0))), 0).a;\n"
                        + "    if (isGround && dhVertexWorldPos.y > uMaxLevelHeight) { fragColor = vec4(combinedMcDhColor.rgb, pmPackedA); return; }\n"
                        + "    if (dhVertexWorldPos.y > uMaxLevelHeight)");
            }
            if (SKY_CLIP && type == ShaderType.VERTEX && id.equals(SKY_OCCLUDER) && skyOccluder()) return SkyOccluderClip.patch(source);
            boolean isVanilla = id.equals(VANILLA), isSodium = id.equals(SODIUM), isBlock = id.equals(BLOCK);
            if (!isVanilla && !isSodium && !isBlock) return source;
            String patched = source;
            if ((isVanilla && vanilla) || (isSodium && sodium())) {
                boolean lod = ENABLED, earlyOut = EARLY_OUT && (isSodium || vanillaEarlyOut);
                if (lod || earlyOut) {
                    patched = isSodium
                        ? LodShaderPatch.patch(source, true, type == ShaderType.VERTEX, lod, earlyOut, sodiumLodLocs[0], sodiumLodLocs[1])
                        : patch(source, false, type, lod, earlyOut);
                }
            }
            // After the LOD patch: its anchors are not touched by this one and the other way round.
            // For Sodium, light packing uses its own shape/include checks and free varying location, so it stays active even if the LOD/RGSS patch is skipped.
            if (LIGHT_PACK && ((isVanilla && vanillaLight) || isSodium || (isBlock && blockStock))) {
                int lightLoc = lightLocation(id, isSodium);
                if (lightLoc >= 0) patched = LightPackShaderPatch.patch(patched, isSodium, type == ShaderType.VERTEX, lightLoc);
            }
            return patched;
        }
        @Override public CachedIncludeSource getInclude(Identifier id) { return original.getInclude(id); }
        @Override public void close() {} // Borrowed source is owned and closed by ShaderManager.
    }
}
