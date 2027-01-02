import io.github.imcinq.puremetal.visual.WaterMarkPatch;

import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.stream.Stream;

/**
 * Offline test of the Shaders phase 8 water mark patch (visual/WaterMarkPatch) on real SPIRV-Cross translations of the vanilla and Sodium terrain shaders
 * (tools/DumpTerrainMsl.java output: the translucent, OIT depth bounds, OIT transmittance and OIT accumulate variants). Every vertex and fragment stage must take
 * the patch, the patch must be idempotent-safe (a patched text is refused) and keep the stock text intact around its insertions. The patched texts are written
 * next to the input as *-water.metal (*-water-discard.metal for the fragment with discard) for tools/test_shaders_water.m, which compiles them with Metal and draws
 * through them.
 * <pre>
 *   javac -d /path/to/scratch src/main/java/io/github/imcinq/puremetal/visual/WaterMarkPatch.java tools/TestWaterMarkPatch.java  (jspecify on the class path)
 *   java -cp /path/to/scratch:jspecify.jar TestWaterMarkPatch /path/to/dumps
 * </pre>
 */
public final class TestWaterMarkPatch {
    private static int checks;

    private static void check(final boolean ok, final String message) {
        checks++;
        if (!ok) {
            throw new AssertionError(message);
        }
    }

    public static void main(final String[] args) throws Exception {
        Path dir = Path.of(args[0]);
        List<Path> files;
        try (Stream<Path> s = Files.walk(dir)) {
            files = s.filter(p -> p.toString().endsWith(".metal") && !p.toString().contains("-water")).sorted().toList();
        }
        int vertex = 0;
        int fragment = 0;
        for (Path p : files) {
            String text = Files.readString(p);
            String base = p.toString().substring(0, p.toString().length() - ".metal".length());
            if (p.getFileName().toString().endsWith("-vertex.metal")) {
                String out = WaterMarkPatch.vertex(text);
                check(out != null, "vertex patch refused: " + p);
                check(out.contains("out.pmWaterTint = ") && out.contains("out.pmWaterPos = ") && out.contains("[[user(locn23)]]"), "vertex outputs: " + p);
                check(WaterMarkPatch.vertex(out) == null, "a patched vertex text must be refused: " + p);
                check(stripped(out).equals(text), "vertex patch changed stock text: " + p);
                Files.writeString(Path.of(base + "-water.metal"), out);
                vertex++;
            } else if (p.getFileName().toString().endsWith("-fragment.metal")) {
                for (boolean discard : new boolean[] {false, true}) {
                    // the discarding (OIT stage) variant with the depth test before the shader, as a stage pipeline without depth writes gets it
                    String out = WaterMarkPatch.fragment(text, discard, discard);
                    check(out != null && out.contains("[[early_fragment_tests]] fragment main0_out main0(") == discard, "early tests: " + p);
                    check(out.contains("[[buffer(" + WaterMarkPatch.MARK_INDEX + "), raster_order_group(0)]]") && out.contains("pm_wm_mark("), "fragment mark: " + p);
                    check(out.contains("if (pmWater) discard_fragment();\n") == discard || text.contains("discard_fragment();\n    return out;"), "discard: " + p);
                    // a fragment the stock body discards (the boat water mask) never marks: not every GPU drops buffer writes after a discard
                    if (p.getFileName().toString().contains("-mask")) {
                        int gone = out.indexOf("pmWaterGone = true; discard_fragment();"), guard = out.indexOf("if (!pmWaterGone)"), mark = out.indexOf("bool pmWater = pm_wm_mark(");
                        check(gone > 0 && guard > gone && mark > guard, "a discarded fragment marks: " + p);
                    }
                    check(WaterMarkPatch.fragment(out, discard) == null, "a patched fragment text must be refused: " + p);
                    Files.writeString(Path.of(base + (discard ? "-water-discard.metal" : "-water.metal")), out);
                }
                fragment++;
            }
        }
        check(vertex >= 4 && fragment >= 4, "expected the vanilla and Sodium dumps, found " + vertex + " vertex and " + fragment + " fragment stages");
        // Shapes that must be refused: no main0, two entry points, no texture coordinate.
        check(WaterMarkPatch.vertex("vertex float4 main1() {}") == null, "no main0 vertex");
        // the OIT stages' explicit depth invariance: a pass-through depth output is demoted to a local under early tests, anything else refuses the patch
        String depthOut = "struct main0_out\n{\n    float4 c [[color(0)]];\n    float gl_FragDepth [[depth(any)]];\n};\n";
        String passThrough = depthOut + "void h(thread float& gl_FragDepth, thread float4& gl_FragCoord)\n{\n    gl_FragDepth = gl_FragCoord.z;\n}\n";
        check(WaterMarkPatch.demoteDepthOutput(passThrough + "    h(out.gl_FragDepth, gl_FragCoord);\n") != null
            && !WaterMarkPatch.demoteDepthOutput(passThrough + "    h(out.gl_FragDepth, gl_FragCoord);\n").contains("[[depth("), "pass-through depth demoted");
        check(WaterMarkPatch.demoteDepthOutput(depthOut + "    out.gl_FragDepth = 0.5;\n") == null, "a real depth write refuses early tests");
        check(WaterMarkPatch.demoteDepthOutput(passThrough + "    out.gl_FragDepth += 0.1;\n") == null, "a compound depth write refuses early tests");
        // 26.4 OIT: the depth is written from a helper parameter (gl_FragDepth = deviceDepth;) that the callers fill with gl_FragCoord.z
        String helper = depthOut + "void h(thread const float& deviceDepth, thread float& gl_FragDepth)\n{\n    gl_FragDepth = deviceDepth;\n}\n\n"
            + "void g(thread const float& d, thread float& gl_FragDepth)\n{\n    float param = d;\n    h(param, gl_FragDepth);\n}\n\n"
            + "fragment main0_out main0(float4 gl_FragCoord [[position]])\n{\n    main0_out out = {};\n    float param_1 = %s;\n%s    g(param_1, out.gl_FragDepth);\n    return out;\n}\n";
        check(WaterMarkPatch.demoteDepthOutput(String.format(helper, "gl_FragCoord.z", "")) != null, "parameter chain of gl_FragCoord.z demoted");
        check(WaterMarkPatch.demoteDepthOutput(String.format(helper, "gl_FragCoord.z * 0.5", "")) == null, "parameter chain of another depth refuses early tests");
        check(WaterMarkPatch.demoteDepthOutput(String.format(helper, "gl_FragCoord.z", "    param_1 = 0.5;\n")) == null, "a reassigned parameter local refuses early tests");
        check(WaterMarkPatch.demoteDepthOutput(String.format(helper, "gl_FragCoord.w", "")) == null, "gl_FragCoord.w refuses early tests");
        check(WaterMarkPatch.fragment("struct main0_in\n{\n    float4 c [[user(locn0)]];\n};\nfragment main0_out main0(main0_in in [[stage_in]])\n{\n    return out;\n}\n",
            false) == null, "no texture coordinate");
        System.out.println("TestWaterMarkPatch: " + checks + " checks passed (" + vertex + " vertex, " + fragment + " fragment stages)");
    }

    /** The text with the patch's insertions removed (line based: every inserted line mentions pmWater/pm_wm/PmWater or is part of the helper block). */
    private static String stripped(final String patched) {
        StringBuilder sb = new StringBuilder();
        for (String line : patched.split("\n", -1)) {
            if (!line.contains("pmWater")) {
                sb.append(line).append('\n');
            }
        }
        return sb.substring(0, sb.length() - 1);
    }
}
