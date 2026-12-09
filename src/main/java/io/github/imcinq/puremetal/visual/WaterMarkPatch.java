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
 * <p>Info block size.z: 0 for Pure Metal's water; Vibrant Visuals sets it, and a water fragment of a variant that does not discard then writes color 0 (alpha 0, so
 * the blend leaves the world color as it is) and only its depth, as the pack's gbuffers_water does.
 *
 * <p>Info word: bits 0..5 tint red (x63), 6..12 green (x127), 13..18 blue (x63), 19..22 sky light, 23..26 block light, 27..29 face (0 up, 1 down,
 * 2 +x, 3 -x, 4 +z, 5 -z, 6 other), 30 flowing (flow or overlay sprite), 31 always set (a written info word is never 0).
 *
 * <p>Vibrant Visuals (size.z set) reads no tint and packs bits 0..26 itself: 0..5 the sky light (0..1 of 15, x63), 6..9 block light, 10..14 the
 * brightness of the vanilla water texel (x31), 15..20 and 21..26 the slope of the texture's relief along the face's two axes (x, z on tops and
 * bottoms; z, y on x faces; x, y on z faces), each (slope / 0.3 x 31) + 32. The relief takes the texel brightness of the water sprite in the atlas
 * (the frame the game animates) as a height of {@link #RELIEF} blocks per unit, its slope across neighbouring texels of the sprite, carried into
 * world space through the screen derivatives of position and atlas coordinate.
 */
public final class WaterMarkPatch {
    /** Fragment buffer index of the sideband buffer (vertex buffers use 16..23; the Metal 4 argument table is shared by both stages). */
    public static final int MARK_INDEX = 28;
    /** Fragment buffer index of the info block (PmWaterInfo, 64 bytes). */
    public static final int INFO_INDEX = 29;
    static final String MARKER = "pmWaterTint";
    /** Blocks of height per unit of texel brightness: the vanilla still water's relief then has slopes of about 0.05. */
    static final float RELIEF = 0.05F;
    private static final Pattern ATLAS = Pattern.compile("texture2d<float> (Sampler0|u_BlockTex) \\[\\[texture\\(\\d+\\)\\]\\]");
    private static final Pattern POSITION = Pattern.compile("out\\.gl_Position = [^;\\n]*\\* float4\\(([A-Za-z_][A-Za-z0-9_]*), 1\\.0\\);");
    private static final Pattern FRAG_COORD = Pattern.compile("float4 ([A-Za-z_][A-Za-z0-9_]*) \\[\\[position\\]\\]");
    private static final Pattern DEPTH_OUT = Pattern.compile("\n    float ([A-Za-z_][A-Za-z0-9_]*) \\[\\[depth\\((?:any|greater|less)\\)\\]\\];");
    private static final Pattern COLOR_OUT = Pattern.compile("\n    float4 ([A-Za-z_][A-Za-z0-9_]*) \\[\\[color\\(0\\)\\]\\];");
    private static final Pattern LOCATION = Pattern.compile("\\[\\[user\\(locn2[123]\\)\\]\\]|\\[\\[buffer\\(2[89]\\)\\]\\]");

    private static final String HELPER = """
        struct PmWaterInfo { float4 still; float4 flow; float4 over; uint4 size; };
        constant float pm_wm_relief_scale = %RELIEF%;
        static inline bool pm_wm_in(float2 uv, float4 r) { return uv.x >= r.x && uv.y >= r.y && uv.x <= r.z && uv.y <= r.w; }
        static inline uint pm_wm_pack_oct(float3 n) {
            float s = abs(n.x) + abs(n.y) + abs(n.z);
            float2 o = s > 1e-12 ? n.xz / s : float2(0.0);
            if (n.y < 0.0) o = (1.0 - abs(o.yx)) * select(float2(-1.0), float2(1.0), o >= 0.0);
            uint2 u = uint2(clamp(o * 0.5 + 0.5, 0.0, 1.0) * 65535.0 + 0.5);
            return u.x | (u.y << 16);
        }
        // The face normal from the screen derivatives of the camera relative position (towards the camera), or 0.
        static inline float3 pm_wm_normal(float3 p, float3 dx, float3 dy) {
            float3 n = cross(dx, dy);
            if (dot(n, p) > 0.0) n = -n;
            float ln = length(n);
            return ln > 1e-20 ? n / ln : float3(0.0);
        }
        static inline float pm_wm_lum(texture2d<float> t, int2 o, int2 size, int2 q) {
            int2 k = ((q % size) + size) % size;
            return dot(t.read(uint2(o + k), 0).rgb, float3(0.2126, 0.7152, 0.0722));
        }
        // Vibrant Visuals (size.z set): the vanilla water texture's relief at uv (see WaterMarkPatch): xy its slope along the face's two axes, z the
        // texel's brightness. No slope outside the water sprites or with degenerate derivatives.
        static inline float3 pm_wm_relief(texture2d<float> t, constant PmWaterInfo& w, float2 uv, float2 uvDx, float2 uvDy, float3 p, float3 dx, float3 dy) {
            if (w.size.z == 0u) return float3(0.0, 0.0, 0.7);
            float4 r = pm_wm_in(uv, w.still) ? w.still : pm_wm_in(uv, w.flow) ? w.flow : pm_wm_in(uv, w.over) ? w.over : float4(-1.0);
            if (r.x < 0.0) return float3(0.0, 0.0, 0.7);
            float2 atlas = float2(t.get_width(), t.get_height());
            int2 o = int2(rint(r.xy * atlas)), size = max(int2(rint((r.zw - r.xy) * atlas)), int2(1));
            int2 q = clamp(int2(floor((uv - r.xy) * atlas)), int2(0), size - 1);
            float lum = pm_wm_lum(t, o, size, q);
            float gu = (pm_wm_lum(t, o, size, q + int2(1, 0)) - pm_wm_lum(t, o, size, q - int2(1, 0))) * 0.5;
            float gv = (pm_wm_lum(t, o, size, q + int2(0, 1)) - pm_wm_lum(t, o, size, q - int2(0, 1))) * 0.5;
            // the world gradients of the texel coordinates in the surface (from their screen derivatives), then of the height
            float a = dot(dx, dx), b = dot(dx, dy), c = dot(dy, dy), det = a * c - b * b;
            if (!(det > 1e-6 * a * c) || !(a * c > 0.0)) return float3(0.0, 0.0, lum);
            float2 ux = float2(uvDx.x, uvDy.x) * atlas.x, vx = float2(uvDx.y, uvDy.y) * atlas.y;
            float3 gU = ((c * ux.x - b * ux.y) * dx + (a * ux.y - b * ux.x) * dy) / det;
            float3 gV = ((c * vx.x - b * vx.y) * dx + (a * vx.y - b * vx.x) * dy) / det;
            float3 g = (gu * gU + gv * gV) * pm_wm_relief_scale;
            float3 n = pm_wm_normal(p, dx, dy);
            float2 s = abs(n.y) >= 0.5 ? g.xz : abs(n.x) > abs(n.z) ? g.zy : g.xy;
            return float3(clamp(s, float2(-0.3), float2(0.3)), lum);
        }
        // Marks a water fragment (see WaterMarkPatch): true when the fragment is water.
        static inline bool pm_wm_mark(device atomic_uint* m, constant PmWaterInfo& w, float4 fc, float2 uv, float4 tint, float2 light, float3 p, float3 dx, float3 dy,
                                      float3 relief) {
            bool still = pm_wm_in(uv, w.still);
            bool flow = pm_wm_in(uv, w.flow) || pm_wm_in(uv, w.over);
            if (!(still || flow)) return false;
            uint2 q = uint2(max(fc.xy, float2(0.0)));
            if (q.x >= w.size.x || q.y >= w.size.y) return true;
            float3 n = pm_wm_normal(p, dx, dy);
            uint face = n.y > 0.97 ? 0u : n.y < -0.97 ? 1u : n.x > 0.97 ? 2u : n.x < -0.97 ? 3u : n.z > 0.97 ? 4u : n.z < -0.97 ? 5u : 6u;
            uint npack = any(n != 0.0) ? pm_wm_pack_oct(n) : 0u;
            float3 t = clamp(tint.rgb, float3(0.0), float3(1.0));
            uint sky = min(uint(clamp(light.y, 0.0, 1.0) * 16.0 + 0.5), 15u);
            uint blk = min(uint(clamp(light.x, 0.0, 1.0) * 16.0 + 0.5), 15u);
            uint info;
            if (w.size.z != 0u) {
                // Vibrant Visuals: sky light in 6 bits (4 show as hard steps in the water's light), block light, the texture's brightness and relief
                uint sky6 = uint(clamp(light.y * (16.0 / 15.0), 0.0, 1.0) * 63.0 + 0.5);
                uint tex = uint(clamp(relief.z, 0.0, 1.0) * 31.0 + 0.5);
                uint2 sl = uint2(clamp(rint(relief.xy * (31.0 / 0.3)), float2(-31.0), float2(31.0)) + 32.0);
                info = sky6 | (blk << 6) | (tex << 10) | (sl.x << 15) | (sl.y << 21);
            } else {
                info = uint(t.r * 63.0 + 0.5) | (uint(t.g * 127.0 + 0.5) << 6) | (uint(t.b * 63.0 + 0.5) << 13) | (sky << 19) | (blk << 23);
            }
            info |= (face << 27) | (flow ? (1u << 30) : 0u) | (1u << 31);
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
            + "    float3 pmWaterDx = dfdx(in.pmWaterPos);\n    float3 pmWaterDy = dfdy(in.pmWaterPos);\n"
            + "    float2 pmWaterUvDx = dfdx(" + uv + ");\n    float2 pmWaterUvDy = dfdy(" + uv + ");\n";
        // the block atlas, for Vibrant Visuals' relief of the water texture (without it the water is flat)
        Matcher atlas = ATLAS.matcher(params);
        String relief = atlas.find() ? "pm_wm_relief(" + atlas.group(1) + ", pmWaterInfo, " + uv + ", pmWaterUvDx, pmWaterUvDy, in.pmWaterPos, pmWaterDx, pmWaterDy)"
            : "float3(0.0, 0.0, 0.7)";
        // Vibrant Visuals (info size.z set): the water leaves the color as it is (alpha 0) and only writes its depth, as the pack's gbuffers_water does
        int outStruct = msl.indexOf("struct main0_out\n{\n");
        Matcher color = outStruct < 0 || outStruct > fn ? null : COLOR_OUT.matcher(msl.substring(outStruct, structBodyEnd(msl, "struct main0_out\n{\n")));
        String clear = color != null && color.find() ? "    if (pmWater && pmWaterInfo.size.z != 0u) out." + color.group(1) + " = float4(0.0);\n" : "    (void)pmWater;\n";
        String epilogue = "    bool pmWater = pm_wm_mark(pmWaterMark, pmWaterInfo, " + coord + ", " + uv
            + ", in.pmWaterTint, in.pmWaterLight, in.pmWaterPos, pmWaterDx, pmWaterDy, " + relief + ");\n"
            + (discard ? "    if (pmWater) discard_fragment();\n" : clear);
        int bodyStart = open + ")\n{\n".length();
        return msl.substring(0, inEnd) + members + msl.substring(inEnd, fn) + HELPER.replace("%RELIEF%", Float.toString(RELIEF)) + "\n" + (earlyTests ? "[[early_fragment_tests]] " : "")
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
