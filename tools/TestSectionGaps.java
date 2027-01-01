package io.github.imcinq.puremetal.backend;

import io.github.imcinq.puremetal.visual.WaterMarkPatch;
import io.github.imcinq.puremetal.visual.WavePatch;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.stream.Stream;

/**
 * Applies MetalShaderTranslator.closeSectionGaps to real translations of the terrain vertex shaders (tools/DumpTerrainMsl.java output in DIR/s for Sodium and DIR/v
 * for vanilla). Every one must take it, and the waving leaves and water patches must still fit. Writes *-vertex-closed.metal and *-vertex-wave-closed.metal for
 * tools/test_section_gaps.m.
 */
public final class TestSectionGaps {
    public static void main(final String[] args) throws Exception {
        int count = 0;
        for (String sub : List.of("s", "v")) {
            List<Path> files;
            try (Stream<Path> list = Files.list(Path.of(args[0], sub))) {
                files = list.filter(p -> p.getFileName().toString().endsWith("-vertex.metal")).sorted().toList();
            }
            if (files.isEmpty()) {
                throw new AssertionError("no vertex shaders in " + sub);
            }
            for (Path file : files) {
                String stock = Files.readString(file);
                String closed = MetalShaderTranslator.closeSectionGaps(new MetalShaderTranslator.Result(stock, "main0")).source();
                String wave = WavePatch.vertex(closed);
                if (closed.equals(stock) || !closed.contains("int3(rint(") || wave == null) {
                    throw new AssertionError(file + " does not take the patch");
                }
                if ((WaterMarkPatch.vertex(stock) == null) != (WaterMarkPatch.vertex(closed) == null)) {
                    throw new AssertionError(file + ": the water patch no longer fits");
                }
                String name = file.getFileName().toString();
                Files.writeString(file.resolveSibling(name.replace("-vertex.metal", "-vertex-closed.metal")), closed);
                Files.writeString(file.resolveSibling(name.replace("-vertex.metal", "-vertex-wave-closed.metal")), wave);
                count++;
            }
        }
        System.out.println("Section gaps: " + count + " vertex shaders patched");
    }
}
