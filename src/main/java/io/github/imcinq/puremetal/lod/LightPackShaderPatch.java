package io.github.imcinq.puremetal.lod;

import java.io.IOException;
import java.nio.charset.StandardCharsets;

/**
 * The text patch of Shaders phase 2 (P0 light packing), without Minecraft dependencies so offline tools can run it.
 *
 * <p>Opaque terrain programs (vanilla minecraft:core/terrain and minecraft:core/block, Sodium's block_layer_opaque) get a varying that
 * carries the vertex light coordinate and, in the fragment stage after the cutout discard, the statement that writes the packed light
 * into alpha (see light_pack.glsl). Both are behind {@code PM_LIGHT_PACK}, a specialization constant (id {@link #CONSTANT_ID}) that is
 * false unless a pipeline state is built with it set, so every program that does not ask for it compiles to exactly what the stock
 * program compiles to (apart from the unread varying). The Metal pipeline sets it only for no-blend terrain pipelines, only while the
 * Shaders switch is on and only in the opaque window of the world pass (MetalPipeline.packState, ShaderPasses.packOpen).
 *
 * <p>The varying is smooth (perspective correct), not flat: smooth lighting gives every corner of a face its own light value and the
 * baked vertex color is interpolated across the face, so the light the relight pass needs at a pixel is the interpolated one. A flat
 * varying would hand every pixel of a face the light of one corner.
 */
public final class LightPackShaderPatch {
    /** Specialization constant id of PM_LIGHT_PACK (77 is the RGSS early-out). */
    public static final int CONSTANT_ID = 78;
    /** Varying location: free in vanilla terrain (0..4, LOD 5..6), vanilla block (0..3) and Sodium (0..3, LOD 4..5). */
    static final int LOCATION = 7;
    static final String MARKER = "PM_LIGHT_PACK";
    /**
     * Specialization constant id of PM_VIBRANT_VISUALS: the Vibrant Visuals variant (Shader Style Vibrant Visuals) writes the whole G-buffer of the fragment into the
     * RGBA16F world color instead of its lit color (vibrantvisuals_pack.glsl). It needs the camera-relative position at {@link #VIBRANT_VISUALS_LOCATION} (its screen
     * derivatives give the face) and the vertex color without the lightmap, which the vertex stage hands over in place of the lit one.
     */
    public static final int VIBRANT_VISUALS_CONSTANT_ID = 79;
    static final int VIBRANT_VISUALS_LOCATION = 8;
    /**
     * Varying location of Vibrant Visuals' block material: the vertex stage writes 0 and the fragment stage hands {@code pmVvMat} to pmVibrantVisualsPack; the Vibrant Visuals
     * fragment function reads the material from the atlas instead (VibrantVisualsMaterials.fragment replaces {@code in.pmVvMat} in its MSL).
     */
    static final int MATERIAL_LOCATION = 9;
    static final String VIBRANT_VISUALS_MARKER = "PM_VIBRANT_VISUALS";
    private static final String VANILLA_POSITION = "gl_Position = ProjMat * ModelViewMat * vec4(pos, 1.0);";
    private static final String VANILLA_COLOR = "vertexColor = Color * sample_lightmap(Sampler2, UV2);";
    private static final String SODIUM_POSITION = "gl_Position = u_ProjectionMatrix * u_ModelViewMatrix * vec4(position, 1.0);";
    private static final String SODIUM_COLOR = "v_Color = _vert_color * texture(u_LightTex, _vert_tex_light_coord);";
    private static final String MAIN = "void main() {";
    private static final String FINAL_COLOR = "fragColor = calculateFinalColor(color);";
    private static volatile String helper;

    private LightPackShaderPatch() {}

    public static String helper() {
        String text = helper;
        if (text == null) {
            try (var in = LightPackShaderPatch.class.getResourceAsStream("/assets/puremetal/shaders/light_pack.glsl")) {
                if (in == null) throw new IllegalStateException("Missing shader resource light_pack.glsl");
                text = new String(in.readAllBytes(), StandardCharsets.UTF_8);
            } catch (IOException e) { throw new IllegalStateException(e); }
            try (var in = LightPackShaderPatch.class.getResourceAsStream("/assets/puremetal/shaders/vibrantvisuals_pack.glsl")) {
                if (in == null) throw new IllegalStateException("Missing shader resource vibrantvisuals_pack.glsl");
                helper = text = text + "\n" + new String(in.readAllBytes(), StandardCharsets.UTF_8);
            } catch (IOException e) { throw new IllegalStateException(e); }
        }
        return text;
    }

    /**
     * True when Sodium's chunk_vertex include has the light coordinate the vertex patch reads: the global and its unchanged derivation from the
     * vertex's light bytes (x = block, y = sky, 0..240 in steps of 16, divided by 256).
     */
    public static boolean sodiumIncludeOk(final String chunkVertex) {
        return chunkVertex != null && chunkVertex.contains("vec2 _vert_tex_light_coord;")
            && chunkVertex.contains("_vert_tex_light_coord = vec2(a_LightAndData.xy) / vec2(256.0);");
    }

    private static final java.util.regex.Pattern CONFLICT = java.util.regex.Pattern.compile(
        "location\\s*=\\s*(" + LOCATION + "|" + VIBRANT_VISUALS_LOCATION + "|" + MATERIAL_LOCATION + ")\\b|pmLightCoord|pmPackLightAlpha|\\bPM_LIGHT_PACK\\b|pmVv|pmVibrantVisuals|\\bPM_VIBRANT_VISUALS\\b");
    private static final java.util.regex.Pattern INCLUDE = java.util.regex.Pattern.compile(
        "^\\s*#\\s*include\\s*[<\"]([^>\"]+)[>\"]", java.util.regex.Pattern.MULTILINE);

    /** True when the text uses the varying location or a name this patch adds. */
    static boolean conflicts(final String text) {
        return CONFLICT.matcher(text).find();
    }

    /**
     * True when the stage, with every (transitive) include expanded through {@code includes} (id as written in the #include, null = unreadable),
     * is free of {@link #conflicts}. An include that cannot be read counts as a conflict: the program then simply never packs.
     */
    public static boolean expandedFree(final String source, final java.util.function.Function<String, String> includes) {
        return expandedFree(source, includes, new java.util.HashSet<>());
    }

    private static boolean expandedFree(final String text, final java.util.function.Function<String, String> includes, final java.util.Set<String> seen) {
        if (conflicts(text)) {
            return false;
        }
        var matcher = INCLUDE.matcher(text);
        while (matcher.find()) {
            String id = matcher.group(1);
            if (seen.add(id)) {
                String included = includes.apply(id);
                if (included == null || !expandedFree(included, includes, seen)) {
                    return false;
                }
            }
        }
        return true;
    }

    private static boolean once(final String text, final String anchor) {
        return text.contains(anchor) && text.indexOf(anchor) == text.lastIndexOf(anchor);
    }

    /**
     * Patches one stage. {@code sodium}: Sodium's block_layer_opaque (the light comes from {@code _vert_tex_light_coord}), otherwise a vanilla program
     * whose vertex stage has the {@code ivec2 UV2} light input. The source must be a proven stock text (optionally already LOD patched). Idempotent:
     * a text that already carries the patch is returned unchanged. Throws IllegalArgumentException when an anchor is missing or the location is taken.
     */
    public static String patch(final String source, final boolean sodium, final boolean vertex) {
        if (source.contains(MARKER)) {
            return source;
        }
        if (!source.contains(MAIN) || source.indexOf(MAIN) != source.lastIndexOf(MAIN) || conflicts(source)) {
            throw new IllegalArgumentException("Unsupported light packing shader shape");
        }
        String constant = "layout(constant_id = " + CONSTANT_ID + ") const bool " + MARKER + " = false;\n"
            + "layout(constant_id = " + VIBRANT_VISUALS_CONSTANT_ID + ") const bool " + VIBRANT_VISUALS_MARKER + " = false;\n";
        if (vertex) {
            String init = sodium ? "_vert_init();" : null;
            if (sodium && (!source.contains(init) || source.indexOf(init) != source.lastIndexOf(init))) {
                throw new IllegalArgumentException("Unsupported Sodium vertex init");
            }
            if (!sodium && !source.contains("layout(location = 3) in ivec2 UV2;")) {
                throw new IllegalArgumentException("Unsupported vanilla light input");
            }
            String position = sodium ? SODIUM_POSITION : VANILLA_POSITION, color = sodium ? SODIUM_COLOR : VANILLA_COLOR;
            if (!once(source, position) || !once(source, color)) {
                throw new IllegalArgumentException("Unsupported Vibrant Visuals vertex anchors");
            }
            String either = "(" + MARKER + " || " + VIBRANT_VISUALS_MARKER + ")";
            String write = sodium ? "pmLightCoord = " + either + " ? _vert_tex_light_coord * 16.0 : vec2(0.0);"
                : "pmLightCoord = " + either + " ? vec2(UV2) * (1.0 / 16.0) : vec2(0.0);";
            String declarations = "\n" + constant + "layout(location = " + LOCATION + ") out vec2 pmLightCoord;\n"
                + "layout(location = " + VIBRANT_VISUALS_LOCATION + ") out vec3 pmVvPos;\n"
                + "layout(location = " + MATERIAL_LOCATION + ") flat out uint pmVvMat;\n";
            String patched = source.replace(MAIN, declarations + MAIN + "\n    pmVvMat = 0u;" + (sodium ? "" : "\n    " + write));
            patched = patched.replace(position, position + "\n    pmVvPos = " + VIBRANT_VISUALS_MARKER + " ? " + (sodium ? "position" : "pos") + " : vec3(0.0);");
            patched = patched.replace(color, color + "\n    if (" + VIBRANT_VISUALS_MARKER + ") " + (sodium ? "v_Color = _vert_color;" : "vertexColor = Color;"));
            return sodium ? patched.replace(init, init + "\n    " + write) : patched;
        }
        if (!source.contains(FINAL_COLOR) || source.indexOf(FINAL_COLOR) != source.lastIndexOf(FINAL_COLOR)) {
            throw new IllegalArgumentException("Unsupported fragment output");
        }
        String declarations = "\n" + constant + "layout(location = " + LOCATION + ") in vec2 pmLightCoord;\n"
            + "layout(location = " + VIBRANT_VISUALS_LOCATION + ") in vec3 pmVvPos;\n"
            + "layout(location = " + MATERIAL_LOCATION + ") flat in uint pmVvMat;\n" + helper() + "\n";
        // the face normal before the cutout discard: derivatives after it are undefined
        String patched = source.replace(MAIN, declarations + MAIN + "\n    vec3 pmVvNormal = " + VIBRANT_VISUALS_MARKER
            + " ? cross(dFdx(pmVvPos), dFdy(pmVvPos)) : vec3(0.0);");
        return patched.replace(FINAL_COLOR, FINAL_COLOR + "\n    if (" + MARKER + ") {\n        fragColor.a = pmPackLightAlpha(fragColor.a, pmLightCoord);\n    }"
            + "\n    if (" + VIBRANT_VISUALS_MARKER + ") {\n        fragColor = pmVibrantVisualsPack(color.rgb, pmLightCoord, pmVvNormal, pmVvPos, pmVvMat);\n    }");
    }
}
