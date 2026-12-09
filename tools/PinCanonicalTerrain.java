import io.github.imcinq.puremetal.perf.CanonicalProgram;
import io.github.imcinq.puremetal.perf.CanonicalTerrainPins;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Path;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import java.util.TreeSet;
import java.util.regex.Matcher;
import java.util.regex.Pattern;
import java.util.zip.ZipFile;

/**
 * Generates the canonical program table of CanonicalTerrainPins (the second acceptance path of TerrainShaderProof) from a Minecraft client jar and one or more
 * Sodium jars. For every family it enumerates every define combination TerrainShaderProof.reject() can allow (any subset of the relaxed flags, ALPHA_CUTOUT absent
 * or one of the family's values, any subset of the integer value defines, each with the real vanilla value), compiles both stages exactly like the
 * canonical proof does (CanonicalProgram.canonicalHash, with the device macros of CanonicalTerrainPins.TABLE_MACROS) and prints the distinct hashes as Java source.
 *
 * <p>Combinations are not compiled one by one: a define that never appears in the main file or any include it can reach cannot change the preprocessed text, so
 * it is left out of the enumeration, and combinations are grouped by their preprocessed text (identical text is the identical compile input); one
 * representative per distinct text is compiled. The tool refuses sources that use token pasting (##), where a macro name could be built from pieces.
 *
 * Usage (see the class header of TestCanonicalTerrain for the classpath):
 *   java -cp OUT:LWJGL tools/PinCanonicalTerrain.java MINECRAFT_CLIENT_JAR DEPTH_BINS TRANSMITTANCE_TARGETS PER_FACE PER_BAKED_FACE PER_BAKED_FACE_VERTEX [SODIUM_JAR...]
 * The values are LevelRenderer.OIT_NUMBER_OF_DEPTH_BINS and OIT_TRANSMITTANCE_TARGET_COUNT (javap -c -constants), 8 and 2 in 26.4, and the terrain vertex
 * pulling strides of RenderPipelines.terrain (variant face sizes 32 and 128 bytes over the 16 byte RGBA32_UINT texel): 2, 8 and 2 in 26.4.
 * Output: the add(...) lines for the generated block of CanonicalTerrainPins, plus a summary on stderr.
 */
public final class PinCanonicalTerrain {
    /** Same sets as TerrainShaderProof: RELAXED_FLAGS (VULKAN is defined by shaderc itself, so a VULKAN flag can never compile and is not enumerated). */
    private static final List<String> FLAGS = List.of("MULTIDRAW_TERRAIN", "USE_FOG", "USE_VERTEX_COMPRESSION", "USE_SPHERICAL_FOG", "OIT", "OIT_ACCUMULATE",
        "OIT_ALPHA_ONLY", "OIT_DEPTH_BOUNDS", "OIT_TRANSMITTANCE", "IMPROVED_FOG", "CLOUDS_IN_FOG", "CHECK_WATER_MASK");
    /** Same as TerrainShaderProof.stockValue: the integer defines, in the order of the command line values. */
    private static final List<String> OIT_KEYS = List.of("OIT_NUMBER_OF_DEPTH_BINS", "OIT_TRANSMITTANCE_TARGET_COUNT", "PER_FACE_INCREMENT",
        "PER_BAKED_FACE_INCREMENT", "PER_BAKED_FACE_VERTEX_INCREMENT");
    private static final Pattern INCLUDE = Pattern.compile("^\\s*#\\s*include\\s*<([^>]+)>", Pattern.MULTILINE);

    private record Family(String id, String[] alphas, String mainPath, boolean sodium) {
    }

    private static final List<Family> VANILLA = List.of(
        new Family("minecraft:core/terrain", new String[] {"0.5", "0.1"}, "minecraft/shaders/core/terrain", false),
        new Family("minecraft:core/block", new String[] {"0.5", "0.1"}, "minecraft/shaders/core/block", false));
    private static final Family SODIUM = new Family("sodium:blocks/block_layer_opaque", new String[] {"0.5", "0.01"}, "sodium/shaders/blocks/block_layer_opaque", true);

    private static String read(final ZipFile jar, final String entry) throws IOException {
        var e = jar.getEntry("assets/" + entry);
        return e == null ? null : new String(jar.getInputStream(e).readAllBytes(), StandardCharsets.UTF_8);
    }

    /** All text a stage can reach: the main file and every include named anywhere in it (inside #if branches too), transitively. */
    private static String reachable(final String main, final java.util.function.Function<String, String> includes) {
        StringBuilder all = new StringBuilder(main);
        TreeSet<String> seen = new TreeSet<>();
        ArrayList<String> queue = new ArrayList<>(List.of(main));
        while (!queue.isEmpty()) {
            Matcher m = INCLUDE.matcher(queue.remove(queue.size() - 1));
            while (m.find()) {
                if (seen.add(m.group(1))) {
                    String text = includes.apply(m.group(1));
                    if (text != null) {
                        all.append('\n').append(text);
                        queue.add(text);
                    }
                }
            }
        }
        return all.toString();
    }

    private static boolean mentions(final String text, final String name) {
        return Pattern.compile("\\b" + Pattern.quote(name) + "\\b").matcher(text).find();
    }

    public static void main(final String[] args) throws Exception {
        if (args.length < 1 + OIT_KEYS.size()) {
            System.err.println("usage: PinCanonicalTerrain MINECRAFT_CLIENT_JAR DEPTH_BINS TRANSMITTANCE_TARGETS PER_FACE PER_BAKED_FACE PER_BAKED_FACE_VERTEX [SODIUM_JAR...]");
            System.exit(2);
        }
        Map<String, String> oit = new TreeMap<>();
        for (int i = 0; i < OIT_KEYS.size(); i++) {
            oit.put(OIT_KEYS.get(i), args[1 + i]);
        }
        for (String value : oit.values()) {
            Integer.parseInt(value);
        }
        Map<String, TreeSet<String>[]> table = new TreeMap<>();
        try (ZipFile minecraft = new ZipFile(Path.of(args[0]).toFile())) {
            for (Family family : VANILLA) {
                collect(table, family, minecraft, null, oit, "minecraft client");
            }
            for (int i = 1 + OIT_KEYS.size(); i < args.length; i++) {
                try (ZipFile sodium = new ZipFile(Path.of(args[i]).toFile())) {
                    collect(table, SODIUM, minecraft, sodium, oit, Path.of(args[i]).getFileName().toString());
                }
            }
        }
        for (var family : table.entrySet()) {
            for (int stage = 0; stage < 2; stage++) {
                StringBuilder line = new StringBuilder("        add(" + (stage == 0 ? "VERTEX" : "FRAGMENT") + ", \"" + family.getKey() + "\"");
                for (String hash : family.getValue()[stage]) {
                    line.append(",\n            \"").append(hash).append('"');
                }
                System.out.println(line + ");");
            }
        }
    }

    private static final java.util.concurrent.ExecutorService POOL = java.util.concurrent.Executors.newFixedThreadPool(Runtime.getRuntime().availableProcessors(), r -> {
        Thread t = new Thread(r);
        t.setDaemon(true);
        return t;
    });

    @SuppressWarnings("unchecked")
    private static void collect(final Map<String, TreeSet<String>[]> table, final Family family, final ZipFile minecraft, final ZipFile sodium,
        final Map<String, String> oit, final String label) throws Exception {
        // lookups are shared by the worker threads: cache the include texts
        java.util.concurrent.ConcurrentHashMap<String, java.util.Optional<String>> cache = new java.util.concurrent.ConcurrentHashMap<>();
        ZipFile owner = family.sodium() ? sodium : minecraft;
        java.util.function.Function<String, String> lookup = id -> cache.computeIfAbsent(id, key -> {
            try {
                String[] parts = id.split(":", 2);
                return java.util.Optional.ofNullable(read(parts[0].equals("sodium") ? sodium : minecraft, parts[0] + "/shaders/include/" + parts[1]));
            } catch (IOException e) {
                throw new IllegalStateException(e);
            }
        }).orElse(null);
        TreeSet<String>[] sets = table.computeIfAbsent(family.id(), id -> new TreeSet[] {new TreeSet<String>(), new TreeSet<String>()});
        for (int stage = 0; stage < 2; stage++) {
            boolean fragment = stage == 1;
            String main = read(owner, family.mainPath() + (fragment ? ".fsh" : ".vsh"));
            if (main == null) {
                throw new IllegalStateException("missing shader " + family.mainPath() + " in " + label);
            }
            String all = reachable(main, lookup);
            if (all.contains("##")) {
                throw new IllegalStateException("token pasting in " + family.id() + ": the define reduction would not be sound");
            }
            List<String> flags = new ArrayList<>(FLAGS.stream().filter(f -> mentions(all, f)).toList());
            List<String> keys = new ArrayList<>(OIT_KEYS.stream().filter(k -> mentions(all, k)).toList());
            List<String> alphas = new ArrayList<>();
            alphas.add(null);
            if (mentions(all, "ALPHA_CUTOUT")) {
                alphas.addAll(List.of(family.alphas()));
            }
            // Every combination in a fixed order; each shaderc call makes its own compiler and options, so the calls run in parallel on all cores.
            List<Object[]> combinations = new ArrayList<>();
            for (int f = 0; f < 1 << flags.size(); f++) {
                java.util.Set<String> flagSet = new TreeSet<>();
                for (int b = 0; b < flags.size(); b++) {
                    if ((f >> b & 1) != 0) {
                        flagSet.add(flags.get(b));
                    }
                }
                for (String alpha : alphas) {
                    for (int k = 0; k < 1 << keys.size(); k++) {
                        Map<String, String> values = new TreeMap<>();
                        if (alpha != null) {
                            values.put("ALPHA_CUTOUT", alpha);
                        }
                        for (int b = 0; b < keys.size(); b++) {
                            if ((k >> b & 1) != 0) {
                                values.put(keys.get(b), oit.get(keys.get(b)));
                            }
                        }
                        combinations.add(new Object[] {values, flagSet});
                    }
                }
            }
            long combos = combinations.size();
            List<java.util.concurrent.Future<String>> preprocessed = new ArrayList<>();
            for (Object[] combination : combinations) {
                preprocessed.add(POOL.submit(() -> {
                    try {
                        return CanonicalProgram.preprocess(main, family.id(), fragment, (Map<String, String>) combination[0], (java.util.Set<String>) combination[1],
                            CanonicalTerrainPins.TABLE_MACROS, CanonicalProgram.fromText(lookup));
                    } catch (IllegalStateException doesNotPreprocess) {
                        return null; // an impossible combination (for example an include only the OIT variants have): nothing to accept
                    }
                }));
            }
            // Text -> representative define set (the first combination in order); one compile per distinct preprocessed text.
            Map<String, Object[]> texts = new LinkedHashMap<>();
            for (int i = 0; i < combinations.size(); i++) {
                String text = preprocessed.get(i).get();
                if (text != null) {
                    texts.putIfAbsent(text, combinations.get(i));
                }
            }
            List<java.util.concurrent.Future<String>> compiled = new ArrayList<>();
            for (Object[] representative : texts.values()) {
                compiled.add(POOL.submit(() -> {
                    try {
                        return CanonicalProgram.canonicalHash(main, family.id(), fragment, (Map<String, String>) representative[0], (java.util.Set<String>) representative[1],
                            CanonicalTerrainPins.TABLE_MACROS, CanonicalProgram.fromText(lookup));
                    } catch (IllegalStateException doesNotCompile) {
                        return null; // preprocesses but is not a valid program (for example a define combination the stock pipelines never set)
                    }
                }));
            }
            int hashed = 0;
            for (var hash : compiled) {
                String value = hash.get();
                if (value != null) {
                    sets[stage].add(value);
                    hashed++;
                }
            }
            System.err.println(label + " " + family.id() + (fragment ? " fragment" : " vertex") + ": " + combos + " define combinations (" + flags.size()
                + " relevant flags, " + keys.size() + " OIT values, ALPHA_CUTOUT " + (alphas.size() > 1) + "), " + texts.size() + " distinct preprocessed texts, "
                + hashed + " compiled, table now " + sets[stage].size());
        }
    }
}
