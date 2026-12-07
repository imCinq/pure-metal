package io.github.imcinq.puremetal.visual;

import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.jspecify.annotations.Nullable;

/**
 * Shaders phase 8 (T): the water mark variant of a terrain pipeline, as a text patch of the MSL that SPIRV-Cross produced for it (no Minecraft
 * dependencies, so offline tools run it on real translations). The stock pipeline is never changed: the variant is a second pair of functions built from
 * the patched text and drawn only between the P1 water prep and the P1.5 water pass (MetalPipeline.waterState, ShaderPasses.waterWindowOpen).
 *
 * <p>Vertex: three extra outputs (locations 21 to 23): the vertex color before light (the biome water tint), the light coordinate (block, sky as 0..1 of
 * 16) and the camera relative position (the face normal comes from its screen derivatives). Fragment: the same three inputs, the sideband buffer
 * ({@link #MARK_INDEX}, two words per pixel) and the info block ({@link #INFO_INDEX}: the still, flow and overlay atlas rectangles and the buffer size).
 * A fragment whose texture coordinate lies in one of the water sprites writes, at its pixel, the atomic max of its depth bits (reverse Z: the nearest
 * water) and, when it holds the max, the packed info word (tint, light, face, flow). With {@code discard} (the OIT stage pipelines) a water fragment is
 * then discarded: the P1.5 pass draws the water before the OIT composite instead.
 *
 * <p>The sideband buffer is in raster order group 0 (as is the P1.5 read): the accesses of overlapping fragments at one pixel run in draw order, across draws
 * and with the P1.5 read in the same pass, so the info word always belongs to the fragment that holds the depth max (no two fragments interleave between
 * the max and the info store) and P1.5 sees every mark drawn before it. With {@code earlyTests} (OIT stages without depth writes) the depth test runs
 * before the shader, so a water fragment the stage's depth hides (the boat water mask lives only in the OIT stages' depth, not in the depth P1.5 tests
 * against) never marks.
 *
 * <p>Info word: bits 0..5 tint red (x63), 6..12 green (x127), 13..18 blue (x63), 19..22 sky light, 23..26 block light, 27..29 face (0 up, 1 down,
 * 2 +x, 3 -x, 4 +z, 5 -z, 6 other), 30 flowing (flow or overlay sprite), 31 always set (a written info word is never 0).
 */
public final class WaterMarkPatch {
    /** Fragment buffer index of the sideband buffer (vertex buffers use 16..23; the Metal 4 argument table is shared by both stages). */
    public static final int MARK_INDEX = 28;
    /** Fragment buffer index of the info block (PmWaterInfo, 64 bytes). */
    public static final int INFO_INDEX = 29;
    static final String MARKER = "pmWaterTint";
    private static final Pattern POSITION = Pattern.compile("out\\.gl_Position = [^;\\n]*\\* float4\\(([A-Za-z_][A-Za-z0-9_]*), 1\\.0\\);");
    private static final Pattern FRAG_COORD = Pattern.compile("float4 ([A-Za-z_][A-Za-z0-9_]*) \\[\\[position\\]\\]");
    private static final Pattern DEPTH_OUT = Pattern.compile("\n    float ([A-Za-z_][A-Za-z0-9_]*) \\[\\[depth\\((?:any|greater|less)\\)\\]\\];");
    private static final Pattern LOCATION = Pattern.compile("\\[\\[user\\(locn2[123]\\)\\]\\]|\\[\\[buffer\\(2[89]\\)\\]\\]");

    private static final String HELPER = """
        struct PmWaterInfo { float4 still; float4 flow; float4 over; uint4 size; };
        static inline bool pm_wm_in(float2 uv, float4 r) { return uv.x >= r.x && uv.y >= r.y && uv.x <= r.z && uv.y <= r.w; }
        static inline uint pm_wm_pack_oct(float3 n) {
            float s = abs(n.x) + abs(n.y) + abs(n.z);
            float2 o = s > 1e-12 ? n.xz / s : float2(0.0);
            if (n.y < 0.0) o = (1.0 - abs(o.yx)) * select(float2(-1.0), float2(1.0), o >= 0.0);
            uint2 u = uint2(clamp(o * 0.5 + 0.5, 0.0, 1.0) * 65535.0 + 0.5);
            return u.x | (u.y << 16);
        }
        // Marks a water fragment (see WaterMarkPatch): true when the fragment is water.
        static inline bool pm_wm_mark(device atomic_uint* m, constant PmWaterInfo& w, float4 fc, float2 uv, float4 tint, float2 light, float3 p, float3 dx, float3 dy) {
            bool still = pm_wm_in(uv, w.still);
            bool flow = pm_wm_in(uv, w.flow) || pm_wm_in(uv, w.over);
            if (!(still || flow)) return false;
            uint2 q = uint2(max(fc.xy, float2(0.0)));
            if (q.x >= w.size.x || q.y >= w.size.y) return true;
            float3 n = cross(dx, dy);
            if (dot(n, p) > 0.0) n = -n;
            float ln = length(n);
            uint face = 6u;
            uint npack = 0u;
            if (ln > 1e-20) {
                n = n / ln;
                face = n.y > 0.97 ? 0u : n.y < -0.97 ? 1u : n.x > 0.97 ? 2u : n.x < -0.97 ? 3u : n.z > 0.97 ? 4u : n.z < -0.97 ? 5u : 6u;
                npack = pm_wm_pack_oct(n);
            }
            float3 t = clamp(tint.rgb, float3(0.0), float3(1.0));
            uint sky = min(uint(clamp(light.y, 0.0, 1.0) * 16.0 + 0.5), 15u);
            uint blk = min(uint(clamp(light.x, 0.0, 1.0) * 16.0 + 0.5), 15u);
            uint info = uint(t.r * 63.0 + 0.5) | (uint(t.g * 127.0 + 0.5) << 6) | (uint(t.b * 63.0 + 0.5) << 13) | (sky << 19) | (blk << 23) | (face << 27)
                | (flow ? (1u << 30) : 0u) | (1u << 31);
            float z = clamp(fc.z, 1e-30, 1.0);
            uint key = as_type<uint>(z);
            uint idx = (q.y * w.size.x + q.x) * 3u;
            uint old = atomic_fetch_max_explicit(m + idx, key, memory_order_relaxed);
            if (key >= old) {
                atomic_store_explicit(m + idx + 1u, info, memory_order_relaxed);
                atomic_store_explicit(m + idx + 2u, npack, memory_order_relaxed);
            }
            return true;
        }
        """;

    private WaterMarkPatch() {
    }

    /** The patched vertex stage, or null when the text is not the expected shape (the pipeline then has no water variant). */
    public static @Nullable String vertex(final String msl) {
        if (msl.contains(MARKER) || LOCATION.matcher(msl).find()) {
            return null;
        }
        int fn = msl.indexOf("vertex main0_out main0(");
        if (fn < 0 || msl.indexOf("vertex main0_out main0(", fn + 1) >= 0) {
            return null;
        }
        int out = structBodyEnd(msl, "struct main0_out\n{\n");
        int in = msl.indexOf("struct main0_in\n{\n");
        if (out < 0 || out > fn || in < 0 || in > fn) {
            return null;
        }
        String inStruct = msl.substring(in, msl.indexOf("};", in));
        String body = msl.substring(fn);
        Matcher pos = POSITION.matcher(body);
        if (!pos.find()) {
            return null;
        }
        String color = body.contains("_vert_color") ? "_vert_color" : inStruct.contains("float4 Color [[attribute(") ? "in.Color" : null;
        if (color == null) {
            return null;
        }
        String light = body.contains("_vert_tex_light_coord") ? "_vert_tex_light_coord"
            : inStruct.contains(" UV2 [[attribute(") ? "float2(in.UV2) * (1.0 / 256.0)" : "float2(0.0)";
        int ret = msl.lastIndexOf("    return out;\n");
        if (ret < fn) {
            return null;
        }
        String members = "    float4 pmWaterTint [[user(locn21)]];\n    float2 pmWaterLight [[user(locn22)]];\n    float3 pmWaterPos [[user(locn23)]];\n";
        String writes = "    out.pmWaterTint = " + color + ";\n    out.pmWaterLight = " + light + ";\n    out.pmWaterPos = " + pos.group(1) + ";\n";
        return msl.substring(0, out) + members + msl.substring(out, ret) + writes + msl.substring(ret);
    }

    /** The patched fragment stage, or null when the text is not the expected shape. {@code discard}: water fragments are discarded after marking (OIT). */
    public static @Nullable String fragment(final String msl, final boolean discard) {
        return fragment(msl, discard, false);
    }

    /**
     * As {@link #fragment(String, boolean)}; {@code earlyTests}: the depth test before the shader (only for a pipeline that writes no depth). Metal refuses a
     * depth output with early fragment tests, and the OIT stages have one under the game's explicit depth invariance (gl_FragDepth = gl_FragCoord.z): with
     * depth writes off that output only feeds the depth test the fragment's own depth, which the early test uses anyway, so it becomes a local. Any other
     * depth write (or more than one depth output) refuses the patch (null: the pipeline keeps no water variant, so the OIT water never arms).
     */
    public static @Nullable String fragment(final String msl, final boolean discard, final boolean earlyTests) {
        if (msl.contains(MARKER) || LOCATION.matcher(msl).find()) {
            return null;
        }
        if (earlyTests) {
            String demoted = demoteDepthOutput(msl);
            if (demoted == null) {
                return null;
            }
            return patchFragment(demoted, discard, true);
        }
        return patchFragment(msl, discard, false);
    }

    /** The text with its pass-through depth output turned into a local (pmWaterDepthOut), the text itself without one, or null when not provably a pass-through. */
    public static @Nullable String demoteDepthOutput(final String msl) {
        Matcher dm = DEPTH_OUT.matcher(msl);
        if (!dm.find()) {
            return msl;
        }
        String name = dm.group(1);
        int start = dm.start(), end = dm.end();
        if (dm.find()) {
            return null;
        }
        // every write of the depth (in main or in a helper it is passed to by reference) is exactly the fragment's own depth
        Matcher w = Pattern.compile("\\b" + Pattern.quote(name) + "\\s*([-+*/%&|^]?=)(?!=)\\s*([^;]*);").matcher(msl);
        int writes = 0;
        while (w.find()) {
            if (!w.group(1).equals("=") || !w.group(2).equals("gl_FragCoord.z")) {
                return null;
            }
            writes++;
        }
        if (writes == 0) {
            return null;
        }
        String out = msl.substring(0, start) + msl.substring(end);
        return out.replace("out." + name, "pmWaterDepthOut");
    }

    private static @Nullable String patchFragment(final String msl, final boolean discard, final boolean earlyTests) {
        String sig = "fragment main0_out main0(";
        int fn = msl.indexOf(sig);
        if (fn < 0 || msl.indexOf(sig, fn + 1) >= 0) {
            return null;
        }
        int inEnd = structBodyEnd(msl, "struct main0_in\n{\n");
        if (inEnd < 0 || inEnd > fn) {
            return null;
        }
        int in = msl.indexOf("struct main0_in\n{\n");
        String inStruct = msl.substring(in, inEnd);
        String uv = inStruct.contains(" texCoord0 [[user(") ? "in.texCoord0" : inStruct.contains(" v_TexCoord [[user(") ? "in.v_TexCoord" : null;
        if (uv == null) {
            return null;
        }
        int open = msl.indexOf(")\n{\n", fn);
        if (open < 0) {
            return null;
        }
        String params = msl.substring(fn, open);
        Matcher fc = FRAG_COORD.matcher(params);
        String coord;
        String extra = ", device atomic_uint* pmWaterMark [[buffer(" + MARK_INDEX + "), raster_order_group(0)]], constant PmWaterInfo& pmWaterInfo [[buffer(" + INFO_INDEX + ")]]";
        if (fc.find()) {
            coord = fc.group(1);
        } else {
            coord = "pmFragCoord";
            extra += ", float4 pmFragCoord [[position]]";
        }
        int ret = msl.lastIndexOf("    return out;\n");
        if (ret < open) {
            return null;
        }
        String members = "    float4 pmWaterTint [[user(locn21)]];\n    float2 pmWaterLight [[user(locn22)]];\n    float3 pmWaterPos [[user(locn23)]];\n";
        String prologue = (msl.contains("pmWaterDepthOut") ? "    float pmWaterDepthOut = 0.0;\n" : "")
            + "    float3 pmWaterDx = dfdx(in.pmWaterPos);\n    float3 pmWaterDy = dfdy(in.pmWaterPos);\n";
        String epilogue = "    bool pmWater = pm_wm_mark(pmWaterMark, pmWaterInfo, " + coord + ", " + uv
            + ", in.pmWaterTint, in.pmWaterLight, in.pmWaterPos, pmWaterDx, pmWaterDy);\n"
            + (discard ? "    if (pmWater) discard_fragment();\n" : "    (void)pmWater;\n");
        int bodyStart = open + ")\n{\n".length();
        return msl.substring(0, inEnd) + members + msl.substring(inEnd, fn) + HELPER + "\n" + (earlyTests ? "[[early_fragment_tests]] " : "")
            + msl.substring(fn, open) + extra + ")\n{\n" + prologue
            + msl.substring(bodyStart, ret) + epilogue + msl.substring(ret);
    }

    /** Index of the closing "};" of the struct that starts with {@code head}, or -1. */
    private static int structBodyEnd(final String msl, final String head) {
        int s = msl.indexOf(head);
        if (s < 0) {
            return -1;
        }
        return msl.indexOf("};", s);
    }
}
