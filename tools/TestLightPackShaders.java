import io.github.imcinq.puremetal.lod.LightPackShaderPatch;
import io.github.imcinq.puremetal.lod.LodShaderPatch;
import io.github.imcinq.puremetal.lod.SodiumLodShape;
import io.github.imcinq.puremetal.perf.CanonicalProgram;

import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.util.Map;
import java.util.Set;
import java.util.zip.ZipFile;

/**
 * Offline test of LightPackShaderPatch (Shaders phase 2, opaque terrain light packing) on the real 26.3 vanilla and real Sodium shader sources:
 * the patch applies, is idempotent, composes with the LOD patch (the Sodium program carries both), compiles with shaderc for every define set the
 * game uses, declares specialization constant 78, and refuses unknown shapes. The Fast Terrain proof needs no change: the light patch is applied inside
 * LodTextureRepeat's wrapper, and both proof paths of TerrainShaderProof prove the ORIGINAL text (LodTextureRepeat.originalSource) and accept the
 * wrapper's text through LodTextureRepeat.ownPatch (the canonical path then re-derives the SPIR-V from that very text).
 * Usage (after ./gradlew compileJava processResources):
 *   java --enable-native-access=ALL-UNNAMED -cp build/classes/java/main:build/resources/main:MC_JAR:LWJGL_JARS:LOGGING_JARS tools/TestLightPackShaders.java MC_JAR SODIUM_JAR...
 */
public final class TestLightPackShaders {
    static int passed, failed;

    static void check(String name, boolean ok) {
        if (ok) passed++; else failed++;
        System.out.println((ok ? "PASS " : "FAIL ") + name);
    }

    static String read(ZipFile zip, String entry) throws Exception {
        var e = zip.getEntry(entry);
        if (e == null) return null;
        try (var in = zip.getInputStream(e)) {return new String(in.readAllBytes(), StandardCharsets.UTF_8);}
    }

    static boolean refused(Runnable r) {
        try {r.run(); return false;} catch (IllegalArgumentException e) {return true;}
    }

    /** True when the SPIR-V has OpDecorate %x SpecId 78. */
    static boolean hasSpecId78(java.nio.ByteBuffer spv) {
        var b = spv.duplicate().order(ByteOrder.LITTLE_ENDIAN);
        int[] w = new int[b.remaining() / 4];
        b.asIntBuffer().get(w);
        for (int i = 5; i < w.length; ) {
            int op = w[i] & 0xFFFF, len = w[i] >>> 16;
            if (len == 0) return false;
            if (op == 71 && len >= 4 && w[i + 2] == 1 && w[i + 3] == LightPackShaderPatch.CONSTANT_ID) return true;
            i += len;
        }
        return false;
    }

    static Map<String, String> values(Set<String> flags) {
        var m = new java.util.HashMap<String, String>();
        if (flags.contains("ALPHA_CUTOUT")) m.put("ALPHA_CUTOUT", "0.1");
        if (flags.contains("OIT")) {m.put("OIT_NUMBER_OF_DEPTH_BINS", "8"); m.put("OIT_TRANSMITTANCE_TARGET_COUNT", "2");}
        // 26.4 vanilla terrain vertex pulling strides (RenderPipelines.terrain); unused by the other shaders
        m.put("PER_FACE_INCREMENT", "2"); m.put("PER_BAKED_FACE_INCREMENT", "8"); m.put("PER_BAKED_FACE_VERTEX_INCREMENT", "2");
        return m;
    }

    static Set<String> plain(Set<String> flags) {
        var m = new java.util.HashSet<>(flags);
        m.remove("ALPHA_CUTOUT");
        return m;
    }

    static boolean compiles(String text, String name, boolean fragment, Set<String> flags, CanonicalProgram.Includes includes, boolean expectSpec) {
        try {
            var spv = CanonicalProgram.compile(text, name, fragment, values(flags), plain(flags), Map.of("RENDERPEARL_DEPTH_IS_ZERO_TO_ONE", ""), includes, true);
            return spv != null && hasSpecId78(spv) == expectSpec;
        } catch (Throwable t) {
            System.out.println("  " + t);
            return false;
        }
    }

    public static void main(String[] args) throws Exception {
        try (ZipFile mc = new ZipFile(args[0])) {
            // Vanilla: core/terrain and core/block.
            for (String id : new String[] {"core/terrain", "core/block"}) {
                String vsh = read(mc, "assets/minecraft/shaders/" + id + ".vsh"), fsh = read(mc, "assets/minecraft/shaders/" + id + ".fsh");
                var includes = CanonicalProgram.fromText(name -> {
                    try {
                        String[] p = name.split(":", 2);
                        return read(mc, "assets/" + p[0] + "/shaders/include/" + p[1]);
                    } catch (Exception e) {return null;}
                });
                String pv = LightPackShaderPatch.patch(vsh, false, true), pf = LightPackShaderPatch.patch(fsh, false, false);
                check("vanilla " + id + " patch changes both stages", !pv.equals(vsh) && !pf.equals(fsh));
                check("vanilla " + id + " idempotent", LightPackShaderPatch.patch(pv, false, true).equals(pv) && LightPackShaderPatch.patch(pf, false, false).equals(pf));
                check("vanilla " + id + " RGB untouched (only alpha written)", pf.contains("fragColor.a = pmPackLightAlpha(fragColor.a, pmLightCoord);") && !pf.contains("fragColor.rgb ="));
                for (var flags : new Set[] {Set.of(), Set.of("ALPHA_CUTOUT"), Set.of("MULTIDRAW_TERRAIN"), Set.of("ALPHA_CUTOUT", "MULTIDRAW_TERRAIN"), Set.of("OIT_ALPHA_ONLY"), Set.of("OIT", "OIT_ACCUMULATE"),
                    Set.of("MULTIDRAW_TERRAIN", "IMPROVED_FOG", "CLOUDS_IN_FOG"), Set.of("ALPHA_CUTOUT", "MULTIDRAW_TERRAIN", "IMPROVED_FOG", "CHECK_WATER_MASK"),
                    Set.of("OIT", "OIT_ACCUMULATE", "MULTIDRAW_TERRAIN", "IMPROVED_FOG", "CLOUDS_IN_FOG", "CHECK_WATER_MASK")}) {
                    @SuppressWarnings("unchecked") Set<String> f = flags;
                    check("vanilla " + id + " " + f + " vertex compiles with SpecId 78", compiles(pv, "minecraft:" + id, false, f, includes, true));
                    check("vanilla " + id + " " + f + " fragment compiles with SpecId 78", compiles(pf, "minecraft:" + id, true, f, includes, true));
                }
                java.util.function.Function<String, String> lookup = name -> {
                    try { String[] p = name.split(":", 2); return read(mc, "assets/" + p[0] + "/shaders/include/" + p[1]); } catch (Exception e) { return null; }
                };
                check("vanilla " + id + " stock expanded source is free of location 7", LightPackShaderPatch.expandedFree(vsh, lookup) && LightPackShaderPatch.expandedFree(fsh, lookup));
                check("vanilla " + id + " include declaring location 7 is detected", !LightPackShaderPatch.expandedFree(vsh, n -> n.endsWith("projection.glsl") ? "layout(location = 7) out vec4 modVarying;\n" : lookup.apply(n))
                    || !vsh.contains("projection.glsl"));
                check("vanilla " + id + " include declaring location 7 (no spaces) is detected", !LightPackShaderPatch.expandedFree("#include <minecraft:x.glsl>\nvoid main() {}", n -> "layout(location=7) in vec2 m;"));
                check("vanilla " + id + " unreadable include counts as a conflict", !LightPackShaderPatch.expandedFree("#include <minecraft:nothing.glsl>\nvoid main() {}", n -> null));
                check("vanilla " + id + " missing anchor refused", refused(() -> LightPackShaderPatch.patch(fsh.replace("fragColor = calculateFinalColor(color);", ""), false, false)));
                check("vanilla " + id + " second main refused", refused(() -> LightPackShaderPatch.patch(fsh + "\nvoid main() {}\n", false, false)));
                check("vanilla " + id + " location 7 taken refused", refused(() -> LightPackShaderPatch.patch(vsh.replace("void main() {", "layout(location = 7) out vec4 x;\nvoid main() {"), false, true)));
            }
            for (int j = 1; j < args.length; j++) {
                try (ZipFile sodium = new ZipFile(args[j])) {
                    String tag = new java.io.File(args[j]).getName().replace("sodium-", "").replace(".jar", "");
                    String base = "assets/sodium/shaders/";
                    String vsh = read(sodium, base + "blocks/block_layer_opaque.vsh"), fsh = read(sodium, base + "blocks/block_layer_opaque.fsh");
                    String cv = read(sodium, base + "include/chunk_vertex.glsl");
                    var includes = CanonicalProgram.fromText(name -> {
                        try {
                            String[] p = name.split(":", 2);
                            return read(p[0].equals("sodium") ? sodium : mc, "assets/" + p[0] + "/shaders/include/" + p[1]);
                        } catch (Exception e) {return null;}
                    });
                    check(tag + " chunk_vertex include has the light coordinate", LightPackShaderPatch.sodiumIncludeOk(cv));
                    String pv = LightPackShaderPatch.patch(vsh, true, true), pf = LightPackShaderPatch.patch(fsh, true, false);
                    check(tag + " removes the lightmap texel-center offset", pv.contains("_vert_tex_light_coord * 16.0 - vec2(0.5)"));
                    check(tag + " idempotent", LightPackShaderPatch.patch(pv, true, true).equals(pv) && LightPackShaderPatch.patch(pf, true, false).equals(pf));
                    // The game applies the LOD patch first, then the light patch.
                    String lodV = LodShaderPatch.patch(vsh, true, true, true, true), lodF = LodShaderPatch.patch(fsh, true, false, true, true);
                    String bothV = LightPackShaderPatch.patch(lodV, true, true), bothF = LightPackShaderPatch.patch(lodF, true, false);
                    check(tag + " LOD then light: idempotent", LightPackShaderPatch.patch(bothV, true, true).equals(bothV) && LightPackShaderPatch.patch(bothF, true, false).equals(bothF));
                    for (var flags : new Set[] {Set.of("USE_FOG", "USE_VERTEX_COMPRESSION"), Set.of("USE_FOG", "USE_VERTEX_COMPRESSION", "ALPHA_CUTOUT"), Set.of("USE_FOG", "USE_VERTEX_COMPRESSION", "OIT_ALPHA_ONLY"),
                        Set.of("IMPROVED_FOG", "CLOUDS_IN_FOG"), Set.of("ALPHA_CUTOUT", "IMPROVED_FOG", "CHECK_WATER_MASK"), Set.of("OIT", "OIT_ACCUMULATE", "IMPROVED_FOG", "CHECK_WATER_MASK")}) {
                        @SuppressWarnings("unchecked") Set<String> f = flags;
                        check(tag + " " + f + " light only: vertex compiles", compiles(pv, "sodium:blocks/block_layer_opaque", false, f, includes, true));
                        check(tag + " " + f + " light only: fragment compiles", compiles(pf, "sodium:blocks/block_layer_opaque", true, f, includes, true));
                        check(tag + " " + f + " LOD + light: vertex compiles", compiles(bothV, "sodium:blocks/block_layer_opaque", false, f, includes, true));
                        check(tag + " " + f + " LOD + light: fragment compiles", compiles(bothF, "sodium:blocks/block_layer_opaque", true, f, includes, true));
                    }
                    java.util.function.Function<String, String> sodiumLookup = name -> {
                        try { String[] p = name.split(":", 2); return read(p[0].equals("sodium") ? sodium : mc, "assets/" + p[0] + "/shaders/include/" + p[1]); } catch (Exception e) { return null; }
                    };
                    check(tag + " stock expanded source is free of location 7", LightPackShaderPatch.expandedFree(vsh, sodiumLookup) && LightPackShaderPatch.expandedFree(fsh, sodiumLookup));
                    check(tag + " a mod include declaring location 7 is detected", !LightPackShaderPatch.expandedFree(fsh, n -> n.equals("sodium:fog.glsl") ? "layout(location = 7) in float modVarying;\n" : sodiumLookup.apply(n)));
                    check(tag + " missing _vert_init refused", refused(() -> LightPackShaderPatch.patch(vsh.replace("_vert_init();", ""), true, true)));
                    check(tag + " missing chunk_vertex include refused", refused(() -> LightPackShaderPatch.patch(vsh.replace("#include <sodium:chunk_vertex.glsl>", ""), true, true)));
                    check(tag + " changed include refused by the shape check", !LightPackShaderPatch.sodiumIncludeOk(cv.replace("/ vec2(256.0)", "/ vec2(128.0)")));
                    // Issue #9 + full Sodium Extra support: Sodium Extra adds fog varyings at locations 4 and 5.
                    // Dynamic varying allocation must accept BOTH LOD/RGSS (at 6, 8) and light packing (at 7), and compile with SpecId 78.
                    String extraVsh = vsh.replace("void main() {",
                        "layout(location = 4) out float v_PlanarDistance;\nlayout(location = 5) out vec2 v_SodiumExtraCylindricalDistance;\nvoid main() {");
                    String extraFsh = fsh.replace("void main() {",
                        "layout(location = 4) in float v_PlanarDistance;\nlayout(location = 5) in vec2 v_SodiumExtraCylindricalDistance;\nvoid main() {");
                    String globals = read(sodium, base + "include/globals.glsl");
                    check(tag + " Sodium Extra (loc 4/5) accepted by SodiumLodShape", SodiumLodShape.refusal(extraVsh, extraFsh, cv, globals) == null);
                    int[] extraLodLocs = SodiumLodShape.freeLocations(extraVsh, extraFsh, sodiumLookup);
                    check(tag + " Sodium Extra (loc 4/5) picks LOD locations 6 and 8", extraLodLocs != null && extraLodLocs[0] == 6 && extraLodLocs[1] == 8);
                    int extraLightLoc = LightPackShaderPatch.pickLocation(extraVsh, extraFsh, sodiumLookup, (1 << extraLodLocs[0]) | (1 << extraLodLocs[1]));
                    check(tag + " Sodium Extra (loc 4/5) picks light location 7", extraLightLoc == 7);
                    String extraBothV = LightPackShaderPatch.patch(LodShaderPatch.patch(extraVsh, true, true, true, true, extraLodLocs[0], extraLodLocs[1]), true, true, extraLightLoc);
                    String extraBothF = LightPackShaderPatch.patch(LodShaderPatch.patch(extraFsh, true, false, true, true, extraLodLocs[0], extraLodLocs[1]), true, false, extraLightLoc);
                    for (var flags : new Set[] {Set.of("USE_FOG", "USE_VERTEX_COMPRESSION"), Set.of("USE_FOG", "USE_VERTEX_COMPRESSION", "ALPHA_CUTOUT")}) {
                        @SuppressWarnings("unchecked") Set<String> f = flags;
                        check(tag + " Sodium Extra " + f + " LOD + light vertex compiles with SpecId 78", compiles(extraBothV, "sodium:blocks/block_layer_opaque", false, f, includes, true));
                        check(tag + " Sodium Extra " + f + " LOD + light fragment compiles with SpecId 78", compiles(extraBothF, "sodium:blocks/block_layer_opaque", true, f, includes, true));
                    }
                    // Future mod taking locations 4, 5, 6, 7: light packing falls back to next free location (8).
                    String loc7Vsh = extraVsh.replace("void main() {", "layout(location = 6) out float v_m6;\nlayout(location = 7) out float v_m7;\nvoid main() {");
                    String loc7Fsh = extraFsh.replace("void main() {", "layout(location = 6) in float v_m6;\nlayout(location = 7) in float v_m7;\nvoid main() {");
                    int fallbackLightLoc = LightPackShaderPatch.pickLocation(loc7Vsh, loc7Fsh, sodiumLookup, 0);
                    check(tag + " loc 4..7 taken picks fallback light location 8", fallbackLightLoc == 8);
                    check(tag + " loc 4..7 taken light-packed vertex compiles with SpecId 78",
                        compiles(LightPackShaderPatch.patch(loc7Vsh, true, true, fallbackLightLoc), "sodium:blocks/block_layer_opaque", false, Set.of("USE_FOG", "USE_VERTEX_COMPRESSION"), includes, true));
                    check(tag + " loc 4..7 taken light-packed fragment compiles with SpecId 78",
                        compiles(LightPackShaderPatch.patch(loc7Fsh, true, false, fallbackLightLoc), "sodium:blocks/block_layer_opaque", true, Set.of("USE_FOG", "USE_VERTEX_COMPRESSION"), includes, true));
                }
            }
        }
        System.out.println("TOTAL " + passed + " passed, " + failed + " failed");
        if (failed != 0) System.exit(1);
    }
}
