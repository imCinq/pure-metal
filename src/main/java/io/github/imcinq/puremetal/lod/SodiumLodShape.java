package io.github.imcinq.puremetal.lod;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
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
        "uvec3 _deinterleave_u20x3(uvec2 data) {\n"
            + "    uvec3 hi = (uvec3(data.x) >> uvec3(0u, 10u, 20u)) & 0x3FFu;\n"
            + "    uvec3 lo = (uvec3(data.y) >> uvec3(0u, 10u, 20u)) & 0x3FFu;\n"
            + "\n"
            + "    return (hi << 10u) | lo;\n"
            + "}",
        "void _vert_init() {\n    _vert_position = (_deinterleave_u20x3(a_Position) * VERTEX_SCALE) + VERTEX_OFFSET;",
        "    _material_params = a_LightAndData[2];",
    };
    private static final Pattern LOCATION_4_5 = Pattern.compile("location\\s*=\\s*(4|5)(?![0-9])");
    private static final Pattern ASSIGN_POSITION = Pattern.compile("_vert_position\\s*([-+*/%&|^]|<<|>>)?=(?!=)");
    private static final Pattern ASSIGN_MATERIAL = Pattern.compile("_material_params\\s*([-+*/%&|^]|<<|>>)?=(?!=)");
    private static volatile String sampling;

    private SodiumLodShape() {}

    /** The stock sampleNearest (both overloads) and sampleRGSS definitions the early-out copies; identical in Sodium 0.9.2 to 0.9.4. */
    static String stockSampling() {
        String text = sampling;
        if (text == null) {
            try (var in = SodiumLodShape.class.getResourceAsStream("/assets/puremetal/shaders/sodium_sampling_stock.glsl")) {
                if (in == null) throw new IllegalStateException("Missing shader resource sodium_sampling_stock.glsl");
                sampling = text = new String(in.readAllBytes(), StandardCharsets.UTF_8);
            } catch (IOException e) { throw new IllegalStateException(e); }
        }
        return text;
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
            if (text.contains("#define") || text.contains("#undef")) return "a macro is defined";
            if (text.contains("\r")) return "unexpected line endings";
            if (text.contains("pmLocalPos") || text.contains("pmRepeatFace") || text.contains("pmSample") || text.contains("PM_RGSS")) return "a Pure Metal name is already used";
            // The patch adds varyings at locations 4 and 5.
            if (LOCATION_4_5.matcher(text).find()) return "varying location 4 or 5 is already used";
        }
        String vc = code(vertex), fc = code(fragment), cc = code(chunkVertex), gc = code(globals);
        if (!vc.contains("#include <sodium:chunk_vertex.glsl>")) return "the vertex shader does not include chunk_vertex.glsl";
        if (!fc.contains("#include <sodium:globals.glsl>")) return "the fragment shader does not include globals.glsl";
        // Vertex: one main, Sodium's vertex init inside it (never in a comment or a preprocessor branch), and the vertex format the LOD varyings read.
        if (!once(vertex, vc, MAIN) || !once(vertex, vc, INIT) || vc.indexOf(INIT) < vc.indexOf(MAIN)) return "vertex main or _vert_init call changed";
        for (String line : VERTEX_FORMAT) if (count(cc, line) != 1) return "vertex format changed";
        if (matches(ASSIGN_POSITION, vc) + matches(ASSIGN_POSITION, cc) != 1) return "_vert_position is assigned elsewhere";
        if (matches(ASSIGN_MATERIAL, vc) + matches(ASSIGN_MATERIAL, cc) != 1) return "_material_params is assigned elsewhere";
        // Material bit 7 marks LOD repeat faces; the stock shaders must not read the material byte themselves.
        if (vertex.contains("_material_params") || fragment.contains("_material_params")) return "the shader reads the material bits";
        // Fragment: one main, the exact sample expression the patch replaces, and the stock sampling functions the early-out is bit-identical to.
        if (!once(fragment, fc, MAIN) || !once(fragment, fc, SAMPLE) || fc.indexOf(SAMPLE) < fc.indexOf(MAIN)) return "fragment main or sample expression changed";
        String stock = stockSampling();
        int at = fragment.indexOf(stock);
        if (count(fragment, stock) != 1 || !fc.startsWith("vec4 sampleNearest(", at) || depth(fc, at) != 0 || at > fc.indexOf(MAIN)) return "sampleRGSS or sampleNearest changed";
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
            String t = line.strip();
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

    private static int matches(Pattern pattern, String text) {
        int n = 0;
        var m = pattern.matcher(text);
        while (m.find()) n++;
        return n;
    }
}
