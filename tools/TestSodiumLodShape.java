
import io.github.imcinq.puremetal.lod.LodShaderPatch;
import io.github.imcinq.puremetal.lod.SodiumLodShape;
import io.github.imcinq.puremetal.perf.CanonicalProgram;

import java.nio.charset.StandardCharsets;
import java.util.Map;
import java.util.Set;
import java.util.function.UnaryOperator;
import java.util.zip.ZipFile;

/**
 * Offline test of SodiumLodShape (the targeted check that gates Pure Metal's Sodium LOD/early-out shader patch).
 * Every given Sodium jar must be accepted and its patched shaders must compile; targeted tampering must be refused; harmless edits must stay accepted.
 * Usage (after ./gradlew compileJava processResources):
 *   java --enable-native-access=ALL-UNNAMED -cp build/classes/java/main:build/resources/main:MC_JAR:LWJGL_JARS:LOGGING_JARS tools/TestSodiumLodShape.java MC_JAR SODIUM_JAR...
 */
public final class TestSodiumLodShape {
    static int passed, failed;

    record Shaders(String vsh, String fsh, String chunkVertex, String globals) {
        Shaders vsh(UnaryOperator<String> f) {return new Shaders(f.apply(vsh), fsh, chunkVertex, globals);}
        Shaders fsh(UnaryOperator<String> f) {return new Shaders(vsh, f.apply(fsh), chunkVertex, globals);}
        Shaders cv(UnaryOperator<String> f) {return new Shaders(vsh, fsh, f.apply(chunkVertex), globals);}
        Shaders gl(UnaryOperator<String> f) {return new Shaders(vsh, fsh, chunkVertex, f.apply(globals));}
        String refusal() {return SodiumLodShape.refusal(vsh, fsh, chunkVertex, globals);}
    }

    static String read(ZipFile zip, String entry) throws Exception {
        var e = zip.getEntry(entry);
        if (e == null) return null;
        try (var in = zip.getInputStream(e)) {return new String(in.readAllBytes(), StandardCharsets.UTF_8);}
    }

    static void expect(String name, boolean accept, Shaders s) {
        String refusal = s.refusal();
        boolean ok = accept == (refusal == null);
        if (ok) passed++; else failed++;
        System.out.println((ok ? "PASS " : "FAIL ") + name + " -> " + (refusal == null ? "accepted" : "refused: " + refusal));
    }

    static String once(String text, String from, String to) {
        if (!text.contains(from)) throw new IllegalStateException("mutation target missing: " + from);
        return text.replaceFirst(java.util.regex.Pattern.quote(from), java.util.regex.Matcher.quoteReplacement(to));
    }

    public static void main(String[] args) throws Exception {
        try (ZipFile mc = new ZipFile(args[0])) {
            for (int j = 1; j < args.length; j++) {
                try (ZipFile sodium = new ZipFile(args[j])) {
                    String tag = new java.io.File(args[j]).getName();
                    String base = "assets/sodium/shaders/";
                    Shaders s = new Shaders(read(sodium, base + "blocks/block_layer_opaque.vsh"), read(sodium, base + "blocks/block_layer_opaque.fsh"),
                        read(sodium, base + "include/chunk_vertex.glsl"), read(sodium, base + "include/globals.glsl"));
                    expect(tag + " stock", true, s);
                    compilePatched(tag, s, sodium, mc);
                    if (j != 1) continue;
                    // Harmless edits a future Sodium might make: still accepted.
                    expect("comment added at top of both stages", true, s.vsh(t -> "// hello\n" + t).fsh(t -> "/* hi */\n" + t));
                    expect("unrelated varying renamed", true, s.fsh(t -> t.replace("v_fadeFactor", "v_fade")).vsh(t -> t.replace("v_fadeFactor", "v_fade")));
                    expect("unrelated code added in main", true, s.vsh(t -> once(t, "_vert_init();", "_vert_init();\n    float unused = 1.0;")));
                    expect("unrelated globals field added", true, s.gl(t -> once(t, "vec2 u_TexelSize;", "vec2 u_TexelSize;\n    vec4 u_Extra;")));
                    // Targeted tampering: refused.
                    expect("sample expression arguments swapped", false, s.fsh(t -> once(t, "sampleRGSS(u_BlockTex, v_TexCoord, u_TexelSize) :", "sampleRGSS(u_BlockTex, v_TexCoord * 2.0, u_TexelSize) :")));
                    expect("sampleRGSS offset changed", false, s.fsh(t -> once(t, "vec2(0.125, 0.375),", "vec2(0.126, 0.375),")));
                    expect("sampleNearest changed", false, s.fsh(t -> once(t, "texelOffset = clamp(texelOffset, 0.0f, 1.0f);", "texelOffset = clamp(texelOffset, 0.01f, 1.0f);")));
                    expect("stock sampling only in a comment, real one differs", false,
                        s.fsh(t -> once(t, "vec4 sampleNearest(sampler2D source, vec2 uv, vec2 pixelSize, vec2 du", "/*\nvec4 sampleNearest(sampler2D source, vec2 uv, vec2 pixelSize, vec2 du")
                            .replace("    return mix(nearestColor, rgssColor, blendFactor);\n}\n", "    return mix(nearestColor, rgssColor, blendFactor);\n}\n*/\nvec4 sampleNearest(sampler2D s, vec2 u, vec2 p) {return texture(s, u);}\nvec4 sampleRGSS(sampler2D s, vec2 u, vec2 p) {return texture(s, u);}\n")));
                    expect("sample expression copy in a comment", false, s.fsh(t -> "// u_UseRGSS ? sampleRGSS(u_BlockTex, v_TexCoord, u_TexelSize) : sampleNearest(u_BlockTex, v_TexCoord, u_TexelSize)\n" + t));
                    expect("sample expression inside #ifdef", false, s.fsh(t -> once(t, "    vec4 color = u_UseRGSS", "#ifdef FOO\n    vec4 color = u_UseRGSS").replace("color *= v_Color;", "\n#else\n    vec4 color = vec4(1.0);\n#endif\n    color *= v_Color;")));
                    expect("macro defined", false, s.fsh(t -> "#define textureLod textureGrad\n" + t));
                    expect("macro defined with a space after the hash sign", false, s.fsh(t -> once(t, "void main() {", "# define sampleRGSS sampleNearest\nvoid main() {")));
                    expect("macro defined with a tab and indent", false, s.cv(t -> "  #\tdefine VERTEX_SCALE 1.0\n" + t));
                    expect("main inside # ifdef", false, s.fsh(t -> once(t, "void main() {", "# ifdef FOO\nvoid main() {") + "\n# endif\n"));
                    expect("position unpacking changed", false, s.cv(t -> once(t, "(hi << 10u) | lo", "(lo << 10u) | hi")));
                    expect("position assignment changed", false, s.cv(t -> once(t, "* VERTEX_SCALE) + VERTEX_OFFSET;", "* VERTEX_SCALE) - VERTEX_OFFSET;")));
                    expect("CRLF line endings", false, s.fsh(t -> t.replace("\n", "\r\n")));
                    expect("varying location 4 and 5 used (Sodium Extra) accepted", true, s.vsh(t -> once(t, "void main() {",
                        "layout(location = 4) out float v_PlanarDistance;\nlayout(location = 5) out vec2 v_SodiumExtraCylindricalDistance;\nvoid main() {")));
                    expect("all varying locations 4..15 taken", false, s.vsh(t -> {
                        StringBuilder sb = new StringBuilder();
                        for (int loc = 4; loc < 16; loc++) sb.append("layout(location = ").append(loc).append(") out float v_used").append(loc).append(";\n");
                        return once(t, "void main() {", sb + "void main() {");
                    }));
                    expect("second main", false, s.fsh(t -> t + "\nvoid main() {}\n"));
                    expect("_vert_init call removed", false, s.vsh(t -> once(t, "_vert_init();", "")));
                    expect("_vert_init call before main", false, s.vsh(t -> once(t, "_vert_init();", "").replace("void main() {", "void pre() {_vert_init();}\nvoid main() {")));
                    expect("_vert_position reassigned in main", false, s.vsh(t -> once(t, "_vert_init();", "_vert_init();\n    _vert_position *= 2.0;")));
                    expect("VERTEX_OFFSET changed", false, s.cv(t -> once(t, "const float VERTEX_OFFSET = -8.0;", "const float VERTEX_OFFSET = -16.0;")));
                    expect("position decode changed", false, s.cv(t -> once(t, "return (hi << 10u) | lo;", "return (hi << 11u) | lo;")));
                    expect("material byte moved", false, s.cv(t -> once(t, "_material_params = a_LightAndData[2];", "_material_params = a_LightAndData[1];")));
                    expect("shader reads material bits", false, s.vsh(t -> once(t, "_vert_init();", "_vert_init();\n    uint m = _material_params;")));
                    expect("u_UseRGSS type changed", false, s.gl(t -> once(t, "bool u_UseRGSS;", "int u_UseRGSS;")));
                    expect("block texture renamed", false, s.fsh(t -> t.replace("u_BlockTex", "u_Atlas")));
                    expect("Pure Metal name already used", false, s.fsh(t -> "float pmLocalPos;\n" + t));
                    expect("chunk_vertex missing", false, new Shaders(s.vsh(), s.fsh(), null, s.globals()));
                }
            }
        }
        System.out.println("TOTAL " + passed + " passed, " + failed + " failed");
        if (failed != 0) System.exit(1);
    }

    /** Applies the real patch (LOD + early-out) and compiles both stages with shaderc and Sodium's stock defines: the patch must produce valid shaders. */
    static void compilePatched(String tag, Shaders s, ZipFile sodium, ZipFile mc) throws Exception {
        if (s.refusal() != null) return;
        var includes = CanonicalProgram.fromText(name -> {
            try {
                String[] parts = name.split(":", 2);
                ZipFile zip = parts[0].equals("sodium") ? sodium : mc;
                return read(zip, "assets/" + parts[0] + "/shaders/include/" + parts[1]);
            } catch (Exception e) {return null;}
        });
        Set<String> flags = Set.of("USE_FOG", "USE_VERTEX_COMPRESSION");
        Map<String, String> macros = Map.of("RENDERPEARL_DEPTH_IS_ZERO_TO_ONE", "");
        for (boolean fragment : new boolean[] {false, true}) {
            String patched = LodShaderPatch.patch(fragment ? s.fsh() : s.vsh(), true, !fragment, true, true);
            boolean ok;
            String why = "";
            try {ok = CanonicalProgram.compile(patched, "sodium:blocks/block_layer_opaque", fragment, Map.of(), flags, macros, includes, true) != null;}
            catch (Throwable t) {ok = false; why = t.toString();}
            if (ok) passed++; else failed++;
            System.out.println((ok ? "PASS " : "FAIL ") + tag + " patched " + (fragment ? "fragment" : "vertex") + " compiles " + why);
        }
    }
}
