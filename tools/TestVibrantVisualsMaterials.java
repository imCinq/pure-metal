import io.github.imcinq.puremetal.visual.vibrantvisuals.VibrantVisualsMaterials;

import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.util.List;
import java.util.Map;
import java.util.stream.Stream;

/**
 * Offline test of Vibrant Visuals' block materials (visual/vibrantvisuals/VibrantVisualsMaterials): the materials.txt parser on the real file (globs, the minecraft:
 * namespace, property values, the first matching line wins, glowing classes only where meant), and the G-buffer fragment patch on real SPIRV-Cross
 * translations of the light packed terrain (tools/DumpTerrainMsl.java with -Dpm.lightpack=true): it applies to every stage that reads pmVvMat, reads the
 * grid at the atlas coordinate, and refuses a patched text. The patched texts are written next to the input as *-fragment-mat.metal (compile them with
 * xcrun metal).
 *   java -cp build/classes/java/main:build/resources/main:JSPECIFY:MC_JAR:SLF4J tools/TestVibrantVisualsMaterials.java vibrantvisuals/shaders/materials.txt DUMPS
 */
public final class TestVibrantVisualsMaterials {
    static int failed;

    static void check(String name, boolean ok) {
        if (!ok) failed++;
        System.out.println((ok ? "PASS " : "FAIL ") + name);
    }

    static List<VibrantVisualsMaterials.Rule> rules;

    /** The class of a block with the given property values (key, value, key, value ...). */
    static int cls(String block, String... props) {
        Map<String, String> m = new java.util.HashMap<>();
        for (int i = 0; i + 1 < props.length; i += 2) m.put(props[i], props[i + 1]);
        return VibrantVisualsMaterials.classOf(VibrantVisualsMaterials.rulesFor(rules, block), m::get);
    }

    static boolean refused(String line) {
        try {
            VibrantVisualsMaterials.parse(List.of(line));
            return false;
        } catch (IllegalArgumentException e) {
            return true;
        }
    }

    public static void main(String[] args) throws Exception {
        rules = VibrantVisualsMaterials.parse(Files.readAllLines(Path.of(args[0]), StandardCharsets.UTF_8));
        check("materials.txt parses (" + rules.size() + " patterns)", rules.size() > 300);
        check("torch and wall torch are flames (24)", cls("minecraft:torch") == 24 && cls("minecraft:wall_torch") == 24);
        check("lanterns, hanging or not (25)", cls("minecraft:lantern", "hanging", "true") == 25 && cls("minecraft:lantern", "hanging", "false") == 25
            && cls("minecraft:waxed_oxidized_copper_lantern") == 25);
        check("glow berries glow only with berries=true (32, else plant 1)", cls("minecraft:cave_vines", "berries", "true") == 32
            && cls("minecraft:cave_vines", "berries", "false") == 1 && cls("minecraft:cave_vines_plant", "berries", "false") == 1);
        check("lit candles and candle cakes are candles (31), unlit ones plain", cls("minecraft:red_candle", "lit", "true") == 31 && cls("minecraft:candle", "lit", "true") == 31
            && cls("minecraft:white_candle_cake", "lit", "true") == 31 && cls("minecraft:red_candle", "lit", "false") == 0);
        check("a lit redstone lamp is a lamp (22), an unlit one plain (0)", cls("minecraft:redstone_lamp", "lit", "true") == 22
            && cls("minecraft:redstone_lamp", "lit", "false") == 0);
        check("rails are metal and never glow (15)", cls("minecraft:powered_rail", "powered", "true") == 15 && cls("minecraft:rail") == 15
            && cls("minecraft:activator_rail", "powered", "true") == 15);
        check("copper bulbs: lit 26, weathered lit 30 (first line wins), waxed oxidized lit 30", cls("minecraft:copper_bulb", "lit", "true") == 26
            && cls("minecraft:weathered_copper_bulb", "lit", "true") == 30 && cls("minecraft:waxed_oxidized_copper_bulb", "lit", "true") == 30);
        check("redstone ore: lit a flame (24), unlit a gem ore (14)", cls("minecraft:redstone_ore", "lit", "true") == 24 && cls("minecraft:redstone_ore", "lit", "false") == 14);
        check("leaves before wood (oak_leaves 2, oak_log 11), saplings plants (1)", cls("minecraft:oak_leaves") == 2 && cls("minecraft:oak_log", "axis", "y") == 11
            && cls("minecraft:oak_sapling") == 1);
        check("concrete powder is sand (10), concrete polished (8)", cls("minecraft:red_concrete_powder") == 10 && cls("minecraft:red_concrete") == 8);
        check("polished deepslate polished (8), deepslate stone (7)", cls("minecraft:polished_deepslate") == 8 && cls("minecraft:deepslate") == 7);
        check("unknown blocks and other namespaces keep 0", cls("minecraft:no_such_block") == 0 && cls("othermod:torch") == 0);
        check("glob * runs over any characters, names are whole (torch_x not a torch)", cls("minecraft:white_wool") == 6 && cls("minecraft:torch_x") == 0);
        var mod = VibrantVisualsMaterials.parse(List.of("# comment", "", "21 light: othermod:glow*[on=true,yes;mode=a]"));
        check("namespaced patterns with ; and , in properties", mod.size() == 1 && VibrantVisualsMaterials.classOf(VibrantVisualsMaterials.rulesFor(mod, "othermod:glowing"),
            k -> k.equals("on") ? "yes" : k.equals("mode") ? "a" : null) == 21
            && VibrantVisualsMaterials.classOf(VibrantVisualsMaterials.rulesFor(mod, "othermod:glowing"), k -> k.equals("on") ? "yes" : null) == 0);
        check("bad lines are refused", refused("x torch") && refused("0 none: stone") && refused("256 big: stone") && refused("3 snow: snow[layers") && refused("3 a b: c"));

        int patched = 0;
        for (String sub : List.of("v", "s")) {
            List<Path> files;
            try (Stream<Path> list = Files.list(Path.of(args[1]).resolve(sub))) {
                files = list.filter(f -> f.getFileName().toString().endsWith("-fragment.metal")).sorted().toList();
            }
            for (Path f : files) {
                String stock = Files.readString(f);
                String text = VibrantVisualsMaterials.fragment(stock);
                if (!stock.contains("in.pmVvMat")) {
                    check(f.getFileName() + " without the varying is refused", text == null);
                    continue;
                }
                check(f.getFileName() + " takes the patch", text != null && !text.contains("in.pmVvMat") && text.contains("[[buffer(26)]]")
                    && text.contains("pm_vv_material(pmMatGrid, pmMatInfo, in." + (sub.equals("v") ? "texCoord0" : "v_TexCoord") + ")"));
                check(f.getFileName() + " patched twice is refused", text == null || VibrantVisualsMaterials.fragment(text) == null);
                if (text != null) {
                    Files.writeString(f.resolveSibling(f.getFileName().toString().replace("-fragment.metal", "-fragment-mat.metal")), text);
                    patched++;
                }
            }
        }
        check("patched the vanilla and Sodium opaque and cutout stages (" + patched + ")", patched >= 6);
        System.out.println(failed == 0 ? "ALL PASS" : failed + " FAILED");
        System.exit(failed == 0 ? 0 : 1);
    }
}
