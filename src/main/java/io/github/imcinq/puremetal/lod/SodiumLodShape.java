package io.github.imcinq.puremetal.lod;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.util.HashSet;
import java.util.HexFormat;
import java.util.Set;
import java.util.function.Function;
import java.util.regex.Pattern;

/**
 * Decides whether Pure Metal's Sodium terrain patch (LodTextureRepeat.patch: 2x2 LOD face repetition and the bit-identical RGSS early-out) may be applied
 * to a Sodium version's shader text. Instead of pinning whole files, it checks exactly what the patch edits and relies on; anything else in Sodium's
 * shaders may change. Any doubt is a refusal (the patch is then skipped and Sodium's shaders run unmodified).
 * No Minecraft dependencies, so it is testable offline (tools/TestSodiumLodShape.java).
 */
public final class SodiumLodShape {
    static final String MAIN = "void main() {";
    static final String INIT = "_vert_init();";
    static final String SAMPLE = "u_UseRGSS ? sampleRGSS(u_BlockTex, v_TexCoord, u_TexelSize) : sampleNearest(u_BlockTex, v_TexCoord, u_TexelSize)";
    /** Every line of the vertex format the LOD varyings derive from (_vert_position in blocks around the section origin; material byte). */
    private static final String[] VERTEX_FORMAT = {
        "vec3 _vert_position;",
        "uint _material_params;",
        "const uint POSITION_BITS        = 20u;",
        "const uint POSITION_MAX_COORD   = 1u << POSITION_BITS;",
        "const float VERTEX_SCALE = 32.0 / float(POSITION_MAX_COORD);",
        "const float VERTEX_OFFSET = -8.0;",
        "layout(location = 0) in uvec2 a_Position;",
        "layout(location = 3) in uvec4 a_LightAndData;",
        "    _material_params = a_LightAndData[2];",
    };
    private static final Pattern LOCATION = Pattern.compile("location\\s*=\\s*([0-9]+)(?![0-9])");
    private static final Pattern INCLUDE = Pattern.compile("^\\s*#\\s*include\\s*[<\"]([^>\"]+)[>\"]", Pattern.MULTILINE);
    private static final Pattern ASSIGN_POSITION = Pattern.compile("_vert_position\\s*([-+*/%&|^]|<<|>>)?=(?!=)");
    private static final Pattern ASSIGN_MATERIAL = Pattern.compile("_material_params\\s*([-+*/%&|^]|<<|>>)?=(?!=)");
    /** A preprocessor line that could rename what the checks read literally; spaces around the hash sign are allowed there. */
    private static final Pattern MACRO = Pattern.compile("^\\s*#\\s*(define|undef)\\b", Pattern.MULTILINE);
    /** How the position is unpacked (function) and assigned (start of _vert_init), by length and SHA-256: Sodium's code is never shipped. */
    private static final String UNPACK_START = "uvec3 _deinterleave_u20x3(", INIT_START = "void _vert_init() {";
    private static final int UNPACK_LENGTH = 199, INIT_LENGTH = 106;
    private static final String UNPACK_HASH = "e6bd8c9bf807d4c614056dce1e677de38713cfa9cc6431bf699a369c1085301c";
    private static final String INIT_HASH = "10614609a03bc2dbeba61ea002a5198716966c5551df9e14b78139120622c28d";
    private static final String SAMPLING_START = "vec4 sampleNearest(";
    /** Length and SHA-256 of the sampling functions the early-out relies on; the same in Sodium 0.9.2 to 0.9.4. */
    private static final int SAMPLING_LENGTH = 2226;
    private static final String SAMPLING_HASH = "4e9debb2567b7208c31fa91430a64236966da452f1b5ae0fc722b18fccf7f879";

    private SodiumLodShape() {}

    /** Where the text that begins with {@code start} and has this length and SHA-256 is, or -1 unless exactly one unchanged copy is present. */
    private static int find(String text, String start, int length, String hash) {
        int found = -1;
        for (int i = text.indexOf(start); i >= 0; i = text.indexOf(start, i + 1)) {
            if (i + length > text.length() || !sha256(text.substring(i, i + length)).equals(hash)) continue;
            if (found >= 0) return -1;
            found = i;
        }
        return found;
    }

    private static String sha256(String text) {
        try {
            return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(text.getBytes(StandardCharsets.UTF_8)));
        } catch (NoSuchAlgorithmException e) { throw new AssertionError(e); }
    }

    /**
     * Null when the patch may be applied, otherwise the reason it is refused.
     * {@code vertex}/{@code fragment}: sodium:blocks/block_layer_opaque; {@code chunkVertex}: sodium:chunk_vertex.glsl; {@code globals}: sodium:globals.glsl.
     */
    public static String refusal(String vertex, String fragment, String chunkVertex, String globals) {
        if (vertex == null || fragment == null || chunkVertex == null || globals == null) return "a shader or include is missing";
        String[] all = {vertex, fragment, chunkVertex, globals};
        for (String text : all) {
            // A macro could rename anything the checks below read literally.
            if (text.contains("#define") || text.contains("#undef") || MACRO.matcher(code(text)).find()) return "a macro is defined";
            if (text.contains("\r")) return "unexpected line endings";
            if (text.contains("pmLocalPos") || text.contains("pmRepeatFace") || text.contains("pmSample") || text.contains("PM_RGSS")) return "a Pure Metal name is already used";
            // The patch adds two varyings; pick two free locations dynamically (e.g. 4, 5 for stock Sodium; 6, 8 when Sodium Extra uses 4, 5).
        }
        int used = usedLocationMask(vertex) | usedLocationMask(fragment) | usedLocationMask(chunkVertex) | usedLocationMask(globals);
        if (pickLocations(used, 2, 4, 1 << LightPackShaderPatch.LOCATION) == null) return "no two free varying locations";
        String vc = code(vertex), fc = code(fragment), cc = code(chunkVertex), gc = code(globals);
        if (!vc.contains("#include <sodium:chunk_vertex.glsl>")) return "the vertex shader does not include chunk_vertex.glsl";
        if (!fc.contains("#include <sodium:globals.glsl>")) return "the fragment shader does not include globals.glsl";
        // Vertex: one main, Sodium's vertex init inside it (never in a comment or a preprocessor branch), and the vertex format the LOD varyings read.
        if (!once(vertex, vc, MAIN) || !once(vertex, vc, INIT) || vc.indexOf(INIT) < vc.indexOf(MAIN)) return "vertex main or _vert_init call changed";
        for (String line : VERTEX_FORMAT) if (count(cc, line) != 1) return "vertex format changed";
        if (find(cc, UNPACK_START, UNPACK_LENGTH, UNPACK_HASH) < 0 || find(cc, INIT_START, INIT_LENGTH, INIT_HASH) < 0) return "vertex format changed";
        if (matches(ASSIGN_POSITION, vc) + matches(ASSIGN_POSITION, cc) != 1) return "_vert_position is assigned elsewhere";
        if (matches(ASSIGN_MATERIAL, vc) + matches(ASSIGN_MATERIAL, cc) != 1) return "_material_params is assigned elsewhere";
        // Material bit 7 marks LOD repeat faces; the stock shaders must not read the material byte themselves.
        if (vertex.contains("_material_params") || fragment.contains("_material_params")) return "the shader reads the material bits";
        // Fragment: one main, the exact sample expression the patch replaces, and the stock sampling functions the early-out is bit-identical to.
        if (!once(fragment, fc, MAIN) || !once(fragment, fc, SAMPLE) || fc.indexOf(SAMPLE) < fc.indexOf(MAIN)) return "fragment main or sample expression changed";
        int at = find(fragment, SAMPLING_START, SAMPLING_LENGTH, SAMPLING_HASH);
        if (at < 0 || !fc.startsWith(SAMPLING_START, at) || depth(fc, at) != 0 || at > fc.indexOf(MAIN)) return "sampleRGSS or sampleNearest changed";
        if (count(fc, "uniform sampler2D u_BlockTex;") != 1 || count(fc, "in vec2 v_TexCoord;") != 1) return "block texture or texture coordinate declaration changed";
        if (count(gc, "vec2 u_TexelSize;") != 1 || count(gc, "bool u_UseRGSS;") != 1) return "u_TexelSize or u_UseRGSS declaration changed";
        return null;
    }

    /** Exactly one occurrence in the raw text (the patch replaces raw text), it is code (not a comment) and outside any preprocessor conditional. */
    private static boolean once(String raw, String code, String part) {
        return count(raw, part) == 1 && count(code, part) == 1 && depth(code, code.indexOf(part)) == 0;
    }

    /** The text with every comment replaced by spaces (newlines kept), so positions match the raw text. GLSL has no string literals. */
    static String code(String text) {
        char[] out = text.toCharArray();
        int i = 0, n = out.length;
        while (i < n) {
            if (i + 1 < n && out[i] == '/' && out[i + 1] == '/') {
                while (i < n && out[i] != '\n') out[i++] = ' ';
            } else if (i + 1 < n && out[i] == '/' && out[i + 1] == '*') {
                out[i++] = ' '; out[i++] = ' ';
                while (i < n && !(out[i] == '*' && i + 1 < n && out[i + 1] == '/')) { if (out[i] != '\n') out[i] = ' '; i++; }
                if (i < n) { out[i++] = ' '; if (i < n) out[i++] = ' '; }
            } else i++;
        }
        return new String(out);
    }

    /** Preprocessor conditional nesting depth at {@code position} (lines before it). Unbalanced text counts as nested. */
    static int depth(String code, int position) {
        if (position < 0) return -1;
        int depth = 0;
        for (String line : code.substring(0, position).split("\n", -1)) {
            String t = line.strip().replaceFirst("^#\\s+", "#");
            if (t.startsWith("#if")) depth++;
            else if (t.startsWith("#endif")) depth--;
            else if (depth == 0 && (t.startsWith("#else") || t.startsWith("#elif"))) return -1;
        }
        return depth;
    }

    static int count(String text, String part) {
        int n = 0;
        for (int i = text.indexOf(part); i >= 0; i = text.indexOf(part, i + 1)) n++;
        return n;
    }

    /** Bitmask of varying/attribute {@code location = N} declarations (0..30) in {@code text}. */
    static int usedLocationMask(String text) {
        int mask = 0;
        var m = LOCATION.matcher(text);
        while (m.find()) {
            try {
                int loc = Integer.parseInt(m.group(1));
                if (loc >= 0 && loc < 31) mask |= 1 << loc;
            } catch (NumberFormatException ignored) {}
        }
        return mask;
    }

    /** Bitmask of {@code location = N} declarations across {@code source} and every transitive include, or -1 if an include is unreadable. */
    static int expandedUsedLocations(String source, Function<String, String> includes) {
        return expandedUsedLocations(source, includes, new HashSet<>());
    }

    private static int expandedUsedLocations(String text, Function<String, String> includes, Set<String> seen) {
        int mask = usedLocationMask(text);
        var m = INCLUDE.matcher(text);
        while (m.find()) {
            String id = m.group(1);
            if (seen.add(id)) {
                String included = includes.apply(id);
                if (included == null) return -1;
                int sub = expandedUsedLocations(included, includes, seen);
                if (sub < 0) return -1;
                mask |= sub;
            }
        }
        return mask;
    }

    /** Picks {@code count} free varying locations in {@code preferredStart..15} avoiding {@code usedMask | reservedMask}, or null if not enough are free. */
    static int[] pickLocations(int usedMask, int count, int preferredStart, int reservedMask) {
        int blocked = usedMask | reservedMask;
        int[] out = new int[count];
        int found = 0;
        for (int loc = preferredStart; loc < 16 && found < count; loc++) {
            if ((blocked & (1 << loc)) == 0) out[found++] = loc;
        }
        return found == count ? out : null;
    }

    /**
     * Picks two free varying locations (in 4..15, avoiding {@link LightPackShaderPatch#LOCATION}) for the Sodium LOD patch with all transitive
     * includes expanded, or null when fewer than two locations are free or an include cannot be read.
     */
    public static int[] freeLocations(String vertex, String fragment, Function<String, String> includes) {
        if (vertex == null || fragment == null) return null;
        int uv = expandedUsedLocations(vertex, includes);
        if (uv < 0) return null;
        int uf = expandedUsedLocations(fragment, includes);
        if (uf < 0) return null;
        return pickLocations(uv | uf, 2, 4, 1 << LightPackShaderPatch.LOCATION);
    }

    private static int matches(Pattern pattern, String text) {
        int n = 0;
        var m = pattern.matcher(text);
        while (m.find()) n++;
        return n;
    }
}
