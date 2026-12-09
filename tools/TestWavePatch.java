import io.github.imcinq.puremetal.visual.WavePatch;

import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.stream.Stream;

/**
 * Offline test of the Waving Leaves vertex patch (visual/WavePatch) on real SPIRV-Cross translations of the vanilla and Sodium terrain shaders
 * (tools/DumpTerrainMsl.java output, the game's device macros included). Every vertex stage must take the patch, the patched text must only add the helper,
 * the two buffers and the offset in the clip position (the rest of the stock text is intact), a patched text is refused a second time, and shapes that do not
 * fit are refused. The patched texts are written next to the input as *-vertex-wave.metal, and the helper as wave-helper.metal, for tools/test_shaders_wave.m,
 * which compiles them with Metal.
 * <pre>
 *   javac -d /path/to/scratch src/main/java/io/github/imcinq/puremetal/visual/WavePatch.java tools/TestWavePatch.java  (jspecify on the class path)
 *   java -cp /path/to/scratch:jspecify.jar TestWavePatch /path/to/dumps
 * </pre>
 */
public final class TestWavePatch {
    private static int checks;

    private static void check(final boolean ok, final String message) {
        checks++;
        if (!ok) {
            throw new AssertionError(message);
        }
    }

    public static void main(final String[] args) throws Exception {
        Path dir = Path.of(args[0]);
        int patched = 0;
        for (String sub : List.of("v", "s")) {
            List<Path> files;
            try (Stream<Path> list = Files.list(dir.resolve(sub))) {
                files = list.filter(p -> p.getFileName().toString().endsWith("-vertex.metal")).sorted().toList();
            }
            check(!files.isEmpty(), "no vertex dumps in " + sub);
            for (Path file : files) {
                String stock = Files.readString(file);
                String text = WavePatch.vertex(stock);
                check(text != null, file + ": the patch must take every terrain vertex stage");
                check(WavePatch.vertex(text) == null, file + ": a patched text must be refused");
                check(text.contains("pm_wave_offset(pmWave, pmWaveGrid, "), file + ": no call");
                check(text.contains("[[buffer(30)]]") && text.contains("[[buffer(27)]]"), file + ": buffers");
                // removing the insertions gives the stock text back
                int fn = stock.indexOf("vertex main0_out main0(");
                String head = text.substring(0, fn);
                check(head.equals(stock.substring(0, fn)), file + ": text before the helper is stock");
                String rest = text.substring(fn + WavePatch.helperSource().length() + 1);
                String back = rest.replace(", device const uchar* pmWaveGrid [[buffer(30)]], constant PmWave& pmWave [[buffer(27)]]", "")
                    .replaceAll(" \\+ pm_wave_offset\\(pmWave, pmWaveGrid, [A-Za-z_.0-9]+, [A-Za-z_0-9]+\\)", "");
                check(back.equals(stock.substring(fn)), file + ": the patch changes only the signature and the clip position");
                // every other statement that reads the position (fog, light, varyings) keeps the stock value
                check(!text.substring(text.indexOf("vertex main0_out main0(")).replace("out.gl_Position = ", "").contains("pm_wave_offset(pmWave, pmWaveGrid, in.UV0, pos)")
                    || stock.contains("in.UV0"), file + ": one use");
                Files.writeString(file.resolveSibling(file.getFileName().toString().replace("-vertex.metal", "-vertex-wave.metal")), text);
                patched++;
            }
        }
        Files.writeString(dir.resolve("wave-helper.metal"), WavePatch.helperSource());
        // refusals
        check(WavePatch.vertex("fragment main0_out main0() {}") == null, "not a vertex stage");
        check(WavePatch.vertex("") == null, "empty text");
        String stock = Files.readString(dir.resolve("v").resolve("vsolid-vertex.metal"));
        check(WavePatch.vertex(stock.replace("float4(pos, 1.0)", "float4(pos, 2.0)")) == null, "unknown position statement");
        // 26.4 vanilla terrain pulls its vertices (vertexData.UV0 from decodeVertex), 26.3 had a UV0 attribute
        check(WavePatch.vertex(stock.replace("out.texCoord0 = vertexData.UV0;", "out.texCoord0 = float2(0.0);").replace("float2 UV0 [[attribute(2)]]", "float2 UVX [[attribute(2)]]"))
            == null, "no atlas coordinate");
        check(WavePatch.vertex(stock + "\nvertex main0_out main0(") == null, "two entry points");
        System.out.println("Wave patch: " + patched + " vertex stages patched, " + checks + " checks passed");
    }
}
