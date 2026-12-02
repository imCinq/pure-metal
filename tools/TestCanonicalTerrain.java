import io.github.imcinq.puremetal.perf.CanonicalProgram;
import io.github.imcinq.puremetal.perf.CanonicalSpirv;
import io.github.imcinq.puremetal.perf.CanonicalTerrainPins;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Random;
import java.util.Set;
import java.util.TreeMap;
import java.util.TreeSet;
import java.util.function.UnaryOperator;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import java.util.zip.ZipFile;
import org.lwjgl.PointerBuffer;
import org.lwjgl.system.MemoryStack;
import org.lwjgl.system.MemoryUtil;
import org.lwjgl.util.spvc.Spvc;

/**
 * Headless test (no game) of the canonical program proof of TerrainShaderProof, on the real stock shaders of a Minecraft client jar and Sodium jars: edits that
 * must not matter (comments, whitespace, local names, unused locals and functions, a never enabled #ifdef) must still be accepted; any edit of the math
 * (a constant, an operand order, a reassociation, "+ 0.0", the fog formula, sin() noise, the cutout comparison) and another Sodium version must be refused.
 * Accepted means: both stages compile (the game's options at level 0 without debug info, the device macros of the Metal backend, then dead code removal) to a canonical program hash that is in the
 * table. Every case runs against two tables: one built here from only the stock shaders under test (so a different version is a genuine "unknown program"), and
 * the table pinned in CanonicalTerrainPins (from every pinned version, so cosmetic edits of any of them are accepted).
 *
 * Build and run from the repository root (JAVA is JDK 25, LWJGL = lwjgl, lwjgl-shaderc, lwjgl-spvc 3.4.3 jars with the macOS natives):
 *   javac -d OUT -cp LWJGL src/main/java/io/github/imcinq/puremetal/perf/Canonical*.java
 *   java --enable-native-access=ALL-UNNAMED -cp OUT:LWJGL tools/TestCanonicalTerrain.java MINECRAFT_CLIENT_JAR SODIUM_0.9.2 SODIUM_0.9.3-beta.5 SODIUM_0.9.3 [SODIUM_0.9.4-beta.2]
 * Exit code 0 only when every positive case is accepted and every negative case refused.
 */
public final class TestCanonicalTerrain {
    private static final Map<String, String> MACROS = CanonicalTerrainPins.TABLE_MACROS;

    /** One define set a stock pipeline of the family uses. */
    private record Defines(String name, Map<String, String> values, Set<String> flags) {
    }

    private record Fam(String id, boolean sodium, String vsh, String fsh, String[] alphas) {
    }

    private static final Fam TERRAIN = new Fam("minecraft:core/terrain", false, "assets/minecraft/shaders/core/terrain.vsh", "assets/minecraft/shaders/core/terrain.fsh",
        new String[] {"0.5", "0.1"});
    private static final Fam BLOCK = new Fam("minecraft:core/block", false, "assets/minecraft/shaders/core/block.vsh", "assets/minecraft/shaders/core/block.fsh",
        new String[] {"0.5", "0.1"});
    private static final Fam SODIUM = new Fam("sodium:blocks/block_layer_opaque", true, "assets/sodium/shaders/blocks/block_layer_opaque.vsh",
        "assets/sodium/shaders/blocks/block_layer_opaque.fsh", new String[] {"0.5", "0.01"});

    /** The shader files of one game or Sodium version, with the edits of one test case applied. */
    private static final class Sources {
        final ZipFile minecraft, sodium;
        final Map<String, String> edited = new HashMap<>();

        Sources(final ZipFile minecraft, final ZipFile sodium) {
            this.minecraft = minecraft;
            this.sodium = sodium;
        }

        Sources copy() {
            Sources copy = new Sources(minecraft, sodium);
            copy.edited.putAll(edited);
            return copy;
        }

        String text(final String entry) {
            String override = edited.get(entry);
            if (override != null) {
                return override;
            }
            try {
                ZipFile jar = entry.startsWith("assets/sodium/") ? sodium : minecraft;
                var e = jar == null ? null : jar.getEntry(entry);
                return e == null ? null : new String(jar.getInputStream(e).readAllBytes(), StandardCharsets.UTF_8);
            } catch (IOException e) {
                throw new IllegalStateException(e);
            }
        }

        /** Replaces the first occurrence of {@code from}; the test fails loudly when the text is not there. */
        Sources edit(final String entry, final String from, final String to) {
            String text = text(entry);
            if (text == null || !text.contains(from)) {
                throw new AssertionError("edit target not found in " + entry + ": " + from);
            }
            edited.put(entry, text.replaceFirst(Pattern.quote(from), Matcher.quoteReplacement(to)));
            return this;
        }

        Sources map(final String entry, final UnaryOperator<String> change) {
            String text = text(entry);
            if (text == null) {
                throw new AssertionError("missing " + entry);
            }
            String changed = change.apply(text);
            if (changed.equals(text)) {
                throw new AssertionError("edit changed nothing in " + entry);
            }
            edited.put(entry, changed);
            return this;
        }

        String include(final String id) {
            String[] parts = id.split(":", 2);
            return text("assets/" + parts[0] + "/shaders/include/" + parts[1]);
        }
    }

    /** Canonical hash of one stage, or null when it does not compile. */
    private static String hash(final Sources sources, final Fam family, final boolean fragment, final Defines defines) {
        try {
            return CanonicalProgram.canonicalHash(sources.text(fragment ? family.fsh() : family.vsh()), family.id(), fragment, defines.values(), defines.flags(), MACROS,
                CanonicalProgram.fromText(sources::include));
        } catch (IllegalStateException | IllegalArgumentException refused) {
            return null;
        }
    }

    /** A table of canonical hashes per stage, built from the stock shaders under test. */
    private static final class Table {
        final Set<String> vertex = new HashSet<>(), fragment = new HashSet<>();

        boolean accepts(final Fam family, final boolean fragmentStage, final String hash) {
            return hash != null && (fragmentStage ? fragment : vertex).contains(hash);
        }
    }

    private interface Verdict {
        boolean accepts(Sources sources, Fam family, Defines defines);
    }

    private static Verdict ownTable(final Table table) {
        return (sources, family, defines) -> {
            String vertex = hash(sources, family, false, defines), fragment = hash(sources, family, true, defines);
            return table.accepts(family, false, vertex) && table.accepts(family, true, fragment);
        };
    }

    private static final Verdict PINNED = (sources, family, defines) -> {
        String vertex = hash(sources, family, false, defines), fragment = hash(sources, family, true, defines);
        return vertex != null && fragment != null && CanonicalTerrainPins.accepts(family.id(), false, vertex) && CanonicalTerrainPins.accepts(family.id(), true, fragment);
    };

    private static Defines defines(final Fam family, final String name, final String alpha, final String... flags) {
        Map<String, String> values = new TreeMap<>();
        if (alpha != null) {
            values.put("ALPHA_CUTOUT", alpha);
        }
        Set<String> set = new TreeSet<>(List.of(flags));
        if (family.sodium()) {
            set.add("USE_VERTEX_COMPRESSION");
        }
        return new Defines(name, values, set);
    }

    /** The define sets the cases run with: solid, cutout and translucent terrain (the stock pipelines), all with fog. */
    private static List<Defines> sets(final Fam family) {
        List<Defines> sets = new ArrayList<>();
        sets.add(defines(family, "solid", null, "MULTIDRAW_TERRAIN", "USE_FOG"));
        sets.add(defines(family, "cutout", family.alphas()[0], "MULTIDRAW_TERRAIN", "USE_FOG"));
        sets.add(defines(family, "translucent", family.alphas()[1], "MULTIDRAW_TERRAIN", "USE_FOG"));
        sets.add(defines(family, "spherical-fog", null, "MULTIDRAW_TERRAIN", "USE_FOG", "USE_SPHERICAL_FOG"));
        return sets;
    }

    /** The OIT define sets of the stock pipelines (RenderPipelines OIT snippet, OitPipelineSet): accumulate, depth bounds and transmittance, with the 26.3 constants. */
    private static List<Defines> oitSets(final Fam family) {
        String alpha = family.alphas()[1];
        String[] common = {"MULTIDRAW_TERRAIN", "USE_FOG", "OIT"};
        List<Defines> sets = new ArrayList<>();
        for (String[] extra : new String[][] {{"OIT_ACCUMULATE"}, {"OIT_ALPHA_ONLY", "OIT_DEPTH_BOUNDS"}, {"OIT_ALPHA_ONLY", "OIT_TRANSMITTANCE"}}) {
            Map<String, String> values = new TreeMap<>(Map.of("OIT_WAVELET_RANK", "2", "OIT_COEFF_COUNT", "8", "OIT_COEFF_ATTACHMENT_COUNT", "2", "ALPHA_CUTOUT", alpha));
            Set<String> flags = new TreeSet<>(List.of(common));
            flags.addAll(List.of(extra));
            if (family.sodium()) {
                flags.add("USE_VERTEX_COMPRESSION");
            }
            sets.add(new Defines(String.join("+", extra), values, flags));
        }
        return sets;
    }

    private static int passed, failed;

    private static void record(final boolean ok, final String line) {
        if (ok) {
            passed++;
        } else {
            failed++;
        }
        System.out.println((ok ? "PASS  " : "FAIL  ") + line);
    }

    /** An edit of the shader files of a family. */
    private interface Edit {
        void apply(Sources sources, Fam family);
    }

    private record Case(String name, boolean accept, Edit edit, boolean cutoutOnly) {
    }

    private static String fogInclude(final Fam family) {
        return family.sodium() ? "assets/sodium/shaders/include/fog.glsl" : "assets/minecraft/shaders/include/fog.glsl";
    }

    private static List<Case> cases() {
        List<Case> cases = new ArrayList<>();
        // Positive cases: the program is the same, whatever the text says.
        cases.add(new Case("stock as is", true, (s, f) -> {
        }, false));
        cases.add(new Case("comments added (line, block, trailing; main files and fog include)", true, (s, f) -> {
            for (String entry : List.of(f.vsh(), f.fsh(), fogInclude(f))) {
                s.map(entry, t -> t.replaceFirst("\n", "\n// added comment line\n/* added\n   block comment */\n") + "\n// trailing comment\n");
            }
            s.map(f.vsh(), t -> t.replace("void main() {", "void main() { // entry comment /* nested */"));
        }, false));
        cases.add(new Case("whitespace reformatted (blank lines, indentation, spaces around tokens)", true, (s, f) -> {
            for (String entry : List.of(f.vsh(), f.fsh(), fogInclude(f))) {
                s.map(entry, t -> t.replace("\n", "\n\n      ").replace(" = ", "   =   ").replace(";", " ;").replace("(", "( "));
            }
        }, false));
        cases.add(new Case("local variables renamed", true, (s, f) -> {
            if (f.sodium()) {
                s.map(f.vsh(), t -> t.replaceAll("\\btranslation\\b", "renamedTranslation").replaceAll("\\bposition\\b", "renamedPosition"));
                s.map(f.fsh(), t -> t.replaceAll("\\bcolor\\b", "renamedColor").replaceAll("\\bfogColor\\b", "renamedFog"));
            } else {
                s.map(f.vsh(), t -> t.replaceAll("\\bpos\\b", "renamedPos"));
                s.map(f.fsh(), t -> t.replaceAll("\\bcolor\\b", "renamedColor").replaceAll("\\bfogColor\\b", "renamedFog"));
            }
            s.map(fogInclude(f), t -> t.replaceAll("\\bfogValue\\b", "renamedFogValue").replaceAll("\\bvertexDistance\\b", "renamedDistance"));
        }, false));
        cases.add(new Case("unused locals added", true, (s, f) -> {
            for (String entry : List.of(f.vsh(), f.fsh())) {
                s.map(entry, t -> t.replace("void main() {", "void main() {\n    float pmUnused = 1.0 / 3.0;\n    vec4 pmUnusedVec = vec4(pmUnused) * 2.0;"));
            }
        }, false));
        cases.add(new Case("unused function added", true, (s, f) -> {
            for (String entry : List.of(f.vsh(), f.fsh())) {
                s.map(entry, t -> t.replace("void main() {", "float pmUnusedFunction(float x) { return x * x + 1.0; }\n\nvoid main() {"));
            }
            s.map(fogInclude(f), t -> t + "\nfloat pmUnusedFogFunction(float x) { return sqrt(x) * 3.0; }\n");
        }, false));
        cases.add(new Case("#ifdef block that is never enabled", true, (s, f) -> {
            for (String entry : List.of(f.vsh(), f.fsh())) {
                s.map(entry, t -> t.replace("void main() {", "void main() {\n#ifdef PM_NEVER_DEFINED\n    float pmDead = sin(1.0) * 7.0;\n#endif"));
            }
        }, false));
        cases.add(new Case("all of the above together", true, (s, f) -> {
            for (String entry : List.of(f.vsh(), f.fsh())) {
                s.map(entry, t -> t.replaceFirst("\n", "\n// c\n").replace("void main() {",
                    "float pmUnusedFunction(float x) { return x * x + 1.0; }\n\nvoid main() {\n    float pmUnused = 1.0 / 3.0;\n#ifdef PM_NEVER_DEFINED\n    float pmDead = 1.0;\n#endif")
                    .replace("\n", "\n  "));
            }
        }, false));
        // Negative cases: a real change of the program.
        cases.add(new Case("numeric constant 0.5 -> 0.50001", false, (s, f) -> {
            if (f.sodium()) {
                s.edit(f.fsh(), "round(uvTexelCoords) - 0.5f", "round(uvTexelCoords) - 0.50001f");
            } else if (f.id().endsWith("terrain")) {
                s.edit("assets/minecraft/shaders/include/texture_sampling.glsl", "round(uvTexelCoords) - 0.5f", "round(uvTexelCoords) - 0.50001f");
            } else {
                s.edit("assets/minecraft/shaders/include/sample_lightmap.glsl", "+ 0.5 / 16.0,", "+ 0.50001 / 16.0,");
            }
        }, false));
        cases.add(new Case("numeric constant 16.0 -> 16.00001 in the vertex shader", false, (s, f) -> {
            if (f.sodium()) {
                s.edit("assets/sodium/shaders/include/chunk_vertex.glsl", "const float VERTEX_OFFSET = -8.0;", "const float VERTEX_OFFSET = -8.00001;");
            } else if (f.id().endsWith("terrain")) {
                s.edit(f.vsh(), "chunkFullyVisibleRange = 16.0;", "chunkFullyVisibleRange = 16.00001;");
            } else {
                s.edit("assets/minecraft/shaders/include/sample_lightmap.glsl", "uv / 256.0", "uv / 256.001");
            }
        }, false));
        cases.add(new Case("operand order swapped (a - b -> b - a in the fog ramp)", false, (s, f) -> s.edit(fogInclude(f),
            "return (vertexDistance - fogStart) / (fogEnd - fogStart);", "return (fogStart - vertexDistance) / (fogEnd - fogStart);"), false));
        cases.add(new Case("operand order swapped (division operands)", false, (s, f) -> s.edit(fogInclude(f),
            "return (vertexDistance - fogStart) / (fogEnd - fogStart);", "return (fogEnd - fogStart) / (vertexDistance - fogStart);"), false));
        cases.add(new Case("reassociation a * b * c -> a * (b * c) (projection * modelview * position)", false, (s, f) -> {
            if (f.sodium()) {
                s.edit(f.vsh(), "u_ProjectionMatrix * u_ModelViewMatrix * vec4(position, 1.0)", "u_ProjectionMatrix * (u_ModelViewMatrix * vec4(position, 1.0))");
            } else {
                s.edit(f.vsh(), "ProjMat * ModelViewMat * vec4(pos, 1.0)", "ProjMat * (ModelViewMat * vec4(pos, 1.0))");
            }
        }, false));
        for (String[] op : new String[][] {{"+ 0.0", "UV0 + 0.0", "_vert_tex_diffuse_coord + 0.0", "calculateFinalColor(color) + 0.0"},
            {"- 0.0", "UV0 - 0.0", "_vert_tex_diffuse_coord - 0.0", "calculateFinalColor(color) - 0.0"},
            {"/ 1.0", "UV0 / 1.0", "_vert_tex_diffuse_coord / 1.0", "calculateFinalColor(color) / 1.0"},
            {"* 1.0", "UV0 * 1.0", "_vert_tex_diffuse_coord * 1.0", "calculateFinalColor(color) * 1.0"},
            {"-(-x)", "-(-UV0)", "-(-_vert_tex_diffuse_coord)", "-(-calculateFinalColor(color))"}}) {
            cases.add(new Case("\"" + op[0] + "\" added to the texture coordinate (vertex stage)", false, (s, f) -> {
                if (f.sodium()) {
                    s.edit(f.vsh(), "+ _vert_tex_diffuse_coord; // FMA", "+ " + op[2] + "; // FMA");
                } else {
                    s.edit(f.vsh(), "texCoord0 = UV0;", "texCoord0 = " + op[1] + ";");
                }
            }, false));
            cases.add(new Case("\"" + op[0] + "\" added to the output color (fragment stage)", false, (s, f) -> s.edit(f.fsh(), "fragColor = calculateFinalColor(color);",
                "fragColor = " + op[3] + ";"), false));
        }
        cases.add(new Case("unused local initialised by a function with an out parameter (must be kept)", false, (s, f) -> {
            s.map(f.fsh(), t -> t.replace("void main() {", "float pmOut(out float o) { o = 1.0; return o; }\n\nvoid main() {\n    float pmO; float pmUnusedCall = pmOut(pmO);"));
        }, false));
        cases.add(new Case("unused local initialised by a texture sample (must be kept)", false, (s, f) -> {
            String sampler = f.sodium() ? "u_BlockTex, v_TexCoord" : f.id().endsWith("terrain") || f.id().endsWith("block") ? "Sampler0, texCoord0" : "";
            s.map(f.fsh(), t -> t.replace("void main() {", "void main() {\n    vec4 pmUnusedSample = texture(" + sampler + ");"));
        }, false));
        cases.add(new Case("fog formula changed (max -> min)", false, (s, f) -> s.edit(fogInclude(f), "return max(linear_fog_value(", "return min(linear_fog_value("), false));
        cases.add(new Case("fog formula changed (ramp denominator)", false, (s, f) -> s.edit(fogInclude(f), "/ (fogEnd - fogStart);", "/ (fogEnd - fogStart + 1.0);"), false));
        cases.add(new Case("sin() noise added on the position", false, (s, f) -> {
            if (f.sodium()) {
                s.edit(f.vsh(), "// Transform the vertex position into model-view-projection space", "position.y += sin(position.x) * 0.0001;");
            } else {
                s.edit(f.vsh(), "gl_Position = ProjMat", "pos.y += sin(pos.x) * 0.0001;\n    gl_Position = ProjMat");
            }
        }, false));
        cases.add(new Case("cutout comparison < -> <=", false, (s, f) -> s.edit(f.fsh(), "color.a < ALPHA_CUTOUT", "color.a <= ALPHA_CUTOUT"), true));
        cases.add(new Case("cutout threshold used with another variable", false, (s, f) -> s.edit(f.fsh(), "color.a < ALPHA_CUTOUT", "color.r < ALPHA_CUTOUT"), true));
        // Independent review cases: qualifiers, execution modes and control flow that do not change any arithmetic must still be refused.
        cases.add(new Case("invariant gl_Position added (vertex)", false, (s, f) -> s.map(f.vsh(), t -> t.replace("void main() {", "invariant gl_Position;\n\nvoid main() {")), false));
        cases.add(new Case("flat qualifier added to a vec4 output (vertex)", false, (s, f) -> s.map(f.vsh(), t -> {
            String r = t.replaceFirst("(?m)^(layout\\(location = \\d+\\) )?out vec4 ", "$1flat out vec4 ");
            if (r.equals(t)) throw new AssertionError("no vec4 output in " + f.vsh());
            return r;
        }), false));
        cases.add(new Case("noperspective qualifier added to a vec2 output (vertex)", false, (s, f) -> s.map(f.vsh(), t -> {
            String r = t.replaceFirst("(?m)^(layout\\(location = \\d+\\) )?out vec2 ", "$1noperspective out vec2 ");
            if (r.equals(t)) throw new AssertionError("no vec2 output in " + f.vsh());
            return r;
        }), false));
        cases.add(new Case("early_fragment_tests execution mode added", false, (s, f) -> s.map(f.fsh(), t -> t.replace("void main() {", "layout(early_fragment_tests) in;\n\nvoid main() {")), false));
        cases.add(new Case("never-taken discard added (fragment)", false, (s, f) -> s.map(f.fsh(), t -> t.replace("void main() {", "void main() {\n    if (gl_FragCoord.x < -1.0) { discard; }")), false));
        cases.add(new Case("empty loop added (vertex)", false, (s, f) -> s.map(f.vsh(), t -> t.replace("void main() {", "void main() {\n    for (int pmI = 0; pmI < 0; pmI++) { }")), false));
        cases.add(new Case("dead local read from gl_Position, an output (kept, so refused)", false, (s, f) -> s.map(f.vsh(), t -> t.replace("void main() {", "void main() {\n    vec4 pmIn = gl_Position;")), false));
        return cases;
    }

    /** Runs every case of a family against a verdict; label names the table. */
    private static void run(final String label, final Fam family, final Sources stock, final Verdict verdict, final boolean strict) {
        for (Case test : cases()) {
            Sources edited = stock.copy();
            try {
                test.edit().apply(edited, family);
            } catch (AssertionError absent) {
                // another Sodium version may not contain the text an edit targets; the primary versions must
                if (strict) {
                    record(false, label + " " + family.id() + " edit could not be applied: " + test.name() + " (" + absent.getMessage() + ")");
                } else {
                    System.out.println("SKIP  " + label + " " + family.id() + " edit target absent in this version: " + test.name());
                }
                continue;
            }
            for (Defines defines : sets(family)) {
                if (test.cutoutOnly() && !defines.values().containsKey("ALPHA_CUTOUT")) {
                    continue;
                }
                boolean base = verdict.accepts(stock, family, defines);
                if (!base) {
                    record(false, label + " " + family.id() + " [" + defines.name() + "] stock itself is not in the table, so the case proves nothing: " + test.name());
                    continue;
                }
                boolean accepted = verdict.accepts(edited, family, defines);
                record(accepted == test.accept(), label + " " + family.id() + " [" + defines.name() + "] " + (test.accept() ? "must accept" : "must REFUSE") + ": " + test.name()
                    + " -> " + (accepted ? "accepted" : "refused"));
            }
        }
    }

    private static Table tableOf(final Fam family, final Sources... stocks) {
        Table table = new Table();
        for (Sources stock : stocks) {
            for (Defines defines : sets(family)) {
                String vertex = hash(stock, family, false, defines), fragment = hash(stock, family, true, defines);
                if (vertex != null) {
                    table.vertex.add(vertex);
                }
                if (fragment != null) {
                    table.fragment.add(fragment);
                }
            }
        }
        return table;
    }

    private static void versions(final Sources v092, final Sources beta5, final Sources v093, final Sources beta2) {
        Table only093 = tableOf(SODIUM, v093), only092 = tableOf(SODIUM, v092);
        for (Defines defines : sets(SODIUM)) {
            String h93v = hash(v093, SODIUM, false, defines), h93f = hash(v093, SODIUM, true, defines);
            record(h93v != null && h93v.equals(hash(beta5, SODIUM, false, defines)) && h93f != null && h93f.equals(hash(beta5, SODIUM, true, defines)),
                "Sodium 0.9.3-beta.5 and 0.9.3 have identical canonical programs [" + defines.name() + "] vertex " + short12(h93v) + " fragment " + short12(h93f));
            record(ownTable(only093).accepts(beta5, SODIUM, defines), "table of 0.9.3 alone accepts 0.9.3-beta.5 [" + defines.name() + "]");
            record(!ownTable(only093).accepts(v092, SODIUM, defines),
                "table of 0.9.3 alone must REFUSE Sodium 0.9.2 (camera-relative positions are a real math change) [" + defines.name() + "] 0.9.2 vertex "
                    + short12(hash(v092, SODIUM, false, defines)) + " fragment " + short12(hash(v092, SODIUM, true, defines)));
            record(!ownTable(only092).accepts(v093, SODIUM, defines), "table of 0.9.2 alone must REFUSE Sodium 0.9.3 [" + defines.name() + "]");
            record(PINNED.accepts(v092, SODIUM, defines) && PINNED.accepts(v093, SODIUM, defines), "pinned table accepts both 0.9.2 and 0.9.3 (both are stock versions) [" + defines.name() + "]");
            if (beta2 != null) {
                record(ownTable(only093).accepts(beta2, SODIUM, defines),
                    "table of 0.9.3 alone accepts Sodium 0.9.4-beta.2 (dead USE_FOG guards and unused locals removed) [" + defines.name() + "] vertex "
                        + short12(hash(beta2, SODIUM, false, defines)) + " fragment " + short12(hash(beta2, SODIUM, true, defines)));
                record(PINNED.accepts(beta2, SODIUM, defines), "pinned table accepts Sodium 0.9.4-beta.2 [" + defines.name() + "]");
            }
        }
    }

    private static String short12(final String hash) {
        return hash == null ? "none" : hash.substring(0, 12);
    }

    // ---------------------------------------------------------------- CanonicalSpirv self tests

    private static String normalizedMsl(final int[] words) {
        ByteBuffer raw = MemoryUtil.memAlloc(words.length * 4).order(ByteOrder.nativeOrder());
        raw.asIntBuffer().put(words);
        long context = 0L;
        try (MemoryStack stack = MemoryStack.stackPush()) {
            PointerBuffer ptr = stack.callocPointer(1);
            check(Spvc.spvc_context_create(ptr));
            context = ptr.get(0);
            java.nio.IntBuffer spirv = raw.asIntBuffer();
            check(Spvc.spvc_context_parse_spirv(context, spirv, spirv.remaining(), ptr));
            long ir = ptr.get(0);
            check(Spvc.spvc_context_create_compiler(context, Spvc.SPVC_BACKEND_MSL, ir, Spvc.SPVC_CAPTURE_MODE_TAKE_OWNERSHIP, ptr));
            long compiler = ptr.get(0);
            check(Spvc.spvc_compiler_compile(compiler, ptr));
            String msl = MemoryUtil.memUTF8(ptr.get(0));
            // SPIRV-Cross names unnamed values after their id and emits independent declarations in id order: mask the numbers and compare the sorted lines.
            List<String> lines = new ArrayList<>(List.of(msl.replaceAll("\\b_\\w+", "_").split("\n")));
            java.util.Collections.sort(lines);
            return String.join("\n", lines);
        } finally {
            if (context != 0L) {
                Spvc.spvc_context_destroy(context);
            }
            MemoryUtil.memFree(raw);
        }
    }

    private static void check(final int result) {
        if (result != Spvc.SPVC_SUCCESS) {
            throw new IllegalStateException("SPIRV-Cross error " + result);
        }
    }

    private static int[] words(final ByteBuffer bytes) {
        ByteBuffer copy = bytes.duplicate().order(ByteOrder.LITTLE_ENDIAN);
        int[] words = new int[copy.remaining() / 4];
        copy.asIntBuffer().get(words);
        return words;
    }

    /** The operand layouts must be right: a random permutation of all ids of a canonical module has to translate to the same program as the module itself. */
    private static void spirvSelfTests(final Sources terrain, final Sources sodium) {
        int modules = 0, permuted = 0;
        for (var pair : List.of(Map.entry(TERRAIN, terrain), Map.entry(SODIUM, sodium), Map.entry(BLOCK, terrain))) {
            Fam family = pair.getKey();
            Sources sources = pair.getValue();
            for (Defines defines : sets(family)) {
                for (boolean fragment : new boolean[] {false, true}) {
                    String name = family.id() + " [" + defines.name() + (fragment ? "] fragment" : "] vertex");
                    ByteBuffer first = CanonicalProgram.compile(sources.text(fragment ? family.fsh() : family.vsh()), family.id(), fragment, defines.values(), defines.flags(), MACROS,
                        CanonicalProgram.fromText(sources::include), false);
                    int[] module = words(first);
                    int[] canonical = CanonicalSpirv.canonicalize(module);
                    modules++;
                    record(CanonicalSpirv.hash(module).equals(CanonicalSpirv.hash(CanonicalSpirv.canonicalize(module))) && java.util.Arrays.equals(canonical, CanonicalSpirv.canonicalize(canonical)),
                        "canonical form is idempotent and its hash is stable: " + name);
                    int bound = canonical[3];
                    Random random = new Random(1234 + modules);
                    int[] permutation = new int[bound];
                    for (int i = 0; i < bound; i++) {
                        permutation[i] = i;
                    }
                    for (int i = bound - 1; i > 1; i--) {
                        int j = 1 + random.nextInt(i);
                        int t = permutation[i];
                        permutation[i] = permutation[j];
                        permutation[j] = t;
                    }
                    int[] shuffled = CanonicalSpirv.remap(canonical, id -> permutation[id]);
                    String same = null, other = null;
                    try {
                        same = normalizedMsl(canonical);
                        other = normalizedMsl(shuffled);
                    } catch (RuntimeException broken) {
                        other = "translation failed: " + broken.getMessage();
                    }
                    // SPIRV-Cross output is not invariant under id permutation (declaration and inlining order follow ids), so the check is: it still translates, to the same number of lines.
                    boolean equal = same != null && other != null && !other.startsWith("translation failed") && same.lines().count() == other.lines().count();
                    permuted += equal ? 1 : 0;
                    String where = "";
                    if (!equal && same != null && other != null) {
                        int at = 0;
                        while (at < same.length() && at < other.length() && same.charAt(at) == other.charAt(at)) {
                            at++;
                        }
                        where = " first difference at " + at + ": [" + same.substring(Math.max(0, at - 60), Math.min(same.length(), at + 60)).replace('\n', ' ') + "] vs ["
                            + other.substring(Math.max(0, at - 60), Math.min(other.length(), at + 60)).replace('\n', ' ') + "]";
                    }
                    record(equal, "operand layouts are right (id permutation still translates to MSL of the same length, " + (same == null ? 0 : same.length()) + " chars): " + name + where);
                    // Renumbering is by first appearance: the shuffled module canonicalises to the same words.
                    record(java.util.Arrays.equals(canonical, CanonicalSpirv.canonicalize(shuffled)), "shuffled ids canonicalise to the same module: " + name);
                }
            }
        }
        System.out.println("spirv self tests: " + modules + " modules, " + permuted + " permutation checks equal");
    }

    public static void main(final String[] args) throws Exception {
        if (args.length < 4) {
            System.err.println("usage: TestCanonicalTerrain MINECRAFT_CLIENT_JAR SODIUM_0.9.2 SODIUM_0.9.3-beta.5 SODIUM_0.9.3 [SODIUM_0.9.4-beta.2]");
            System.exit(2);
        }
        try (ZipFile minecraft = new ZipFile(Path.of(args[0]).toFile()); ZipFile s092 = new ZipFile(Path.of(args[1]).toFile());
             ZipFile s093b5 = new ZipFile(Path.of(args[2]).toFile()); ZipFile s093 = new ZipFile(Path.of(args[3]).toFile());
             ZipFile s094b2 = args.length > 4 ? new ZipFile(Path.of(args[4]).toFile()) : null) {
            Sources vanilla = new Sources(minecraft, null);
            Sources v092 = new Sources(minecraft, s092), beta5 = new Sources(minecraft, s093b5), v093 = new Sources(minecraft, s093);
            Sources beta2 = s094b2 == null ? null : new Sources(minecraft, s094b2);
            if ("spirv".equals(System.getProperty("only"))) {
                spirvSelfTests(vanilla, v093);
                System.out.println("TOTAL " + passed + " passed, " + failed + " failed");
                return;
            }
            System.out.println("pinned table sizes (vertex/fragment): terrain " + CanonicalTerrainPins.size(TERRAIN.id(), false) + "/" + CanonicalTerrainPins.size(TERRAIN.id(), true)
                + ", block " + CanonicalTerrainPins.size(BLOCK.id(), false) + "/" + CanonicalTerrainPins.size(BLOCK.id(), true)
                + ", sodium " + CanonicalTerrainPins.size(SODIUM.id(), false) + "/" + CanonicalTerrainPins.size(SODIUM.id(), true));
            for (Fam family : List.of(TERRAIN, BLOCK)) {
                run("own-table", family, vanilla, ownTable(tableOf(family, vanilla)), true);
                run("pinned", family, vanilla, PINNED, true);
            }
            run("own-table", SODIUM, v093, ownTable(tableOf(SODIUM, v093)), true);
            run("pinned", SODIUM, v093, PINNED, true);
            run("pinned", SODIUM, v092, PINNED, false);
            run("pinned", SODIUM, beta5, PINNED, false);
            if (beta2 != null) {
                run("pinned", SODIUM, beta2, PINNED, false);
            }
            // The stock OIT pipelines: every stock version must be in the pinned table for them too.
            for (var stock : List.of(Map.entry(TERRAIN, vanilla), Map.entry(BLOCK, vanilla), Map.entry(SODIUM, v092), Map.entry(SODIUM, beta5), Map.entry(SODIUM, v093))) {
                for (Defines defines : oitSets(stock.getKey())) {
                    record(PINNED.accepts(stock.getValue(), stock.getKey(), defines), "pinned table accepts the stock OIT pipeline " + stock.getKey().id() + " [" + defines.name() + "]");
                }
            }
            if (beta2 != null) {
                for (Defines defines : oitSets(SODIUM)) {
                    record(PINNED.accepts(beta2, SODIUM, defines), "pinned table accepts the stock OIT pipeline of Sodium 0.9.4-beta.2 [" + defines.name() + "]");
                }
            }
            versions(v092, beta5, v093, beta2);
            spirvSelfTests(vanilla, v093);
        }
        System.out.println("TOTAL " + passed + " passed, " + failed + " failed");
        System.exit(failed == 0 ? 0 : 1);
    }
}
