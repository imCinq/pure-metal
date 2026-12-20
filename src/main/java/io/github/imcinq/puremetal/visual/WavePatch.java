package io.github.imcinq.puremetal.visual;

import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.jspecify.annotations.Nullable;

/**
 * Waving Leaves: the vertex variant of a terrain pipeline, as a text patch of the MSL that SPIRV-Cross produced for its vertex stage (no Minecraft
 * dependencies, so offline tools run it on real translations). The stock pipeline is never changed: the variant is a second vertex function built from the
 * patched text and drawn only while Waving Leaves is on (MetalPipeline.waveState). Off: this class is never called.
 *
 * <p>The patch adds two vertex buffers ({@link #GRID_INDEX}: the sprite class grid, {@link #PARAMS_INDEX}: the per frame wind block) and moves only the
 * clip position: {@code float4(pos, 1.0)} becomes {@code float4(pos + pm_wave_offset(...), 1.0)}. Every varying (fog distance, light, color, texture
 * coordinate) keeps the stock value, so the fragment stage (stock or light packing) is reused as is.
 *
 * <p>Which vertex waves comes from its atlas coordinate alone: the grid has one byte per atlas texel, 0 for everything that stays still, 0x80 for a leaf
 * sprite and 0x40 plus a 6 bit height for a plant sprite (63 at the top of the sprite, 0 at its base; the lower half of a tall plant covers 0..31, the
 * upper half 32..63). The atlas keeps at least one padding texel between sprites, so a vertex at the very edge of its sprite (the corners of a quad) still
 * reads its own sprite (WaveSprites rasterizes each rectangle inclusive of its far edge). The wind is a sum of travelling waves of world position with
 * integer wave numbers per 256 blocks, so it is periodic in 256 blocks: the camera position mod 256 (in the block, in double precision) is all the shader
 * needs, and the phases are computed on the CPU from the wrapped real time clock (seamless at the wrap, independent of the game time).
 */
public final class WavePatch {
    /** Vertex buffer index of the sprite class grid (one byte per atlas texel). */
    public static final int GRID_INDEX = 30;
    /** Buffer index of the per frame block (bytes; Metal buffer arguments end at 30, the vertex layouts use 16 to 23) ({@link #PARAMS_BYTES} bytes, PmWave). */
    public static final int PARAMS_INDEX = 27;
    /** Size of the per frame block: four float4. */
    public static final int PARAMS_BYTES = 64;
    /** Grid class bytes. */
    public static final int CLASS_LEAF = 0x80, CLASS_PLANT = 0x40;
    static final String MARKER = "pm_wave_offset";
    private static final Pattern POSITION = Pattern.compile("(out\\.gl_Position = [^;\\n]*\\* float4\\()([A-Za-z_][A-Za-z0-9_]*)(, 1\\.0\\);)");
    private static final Pattern LOCATION = Pattern.compile("\\[\\[buffer\\((?:27|30)\\)\\]\\]");

    /** The MSL helper (also compiled by the offline native test, which reads it through {@link #helperSource()}). */
    private static final String HELPER = """
        struct PmWave { float4 phase; float4 cfg; float4 cam; float4 motion; };
        // phase: the phases (radians) of the three travelling waves and the gust, from the real time clock. cfg: x strength (1 at rest, up to 1.8 in a storm),
        // y plants on (0 or 1), z and w atlas size in texels. cam.xz: camera mod 256, yw: eye and body heights (0 disables contact).
        // The offset in blocks of a vertex at camera relative position pos whose atlas coordinate is uv: zero unless its sprite is a leaf or a plant.
        static inline float3 pm_wave_offset(constant PmWave& w, device const uchar* grid, float2 uv, float3 pos) {
            float2 size = float2(w.cfg.z, w.cfg.w);
            float2 t = clamp(uv * size + 0.5, float2(0.0), size - 1.0);
            uint c = uint(grid[uint(t.y) * uint(w.cfg.z) + uint(t.x)]);
            if (c == 0u) return float3(0.0);
            bool leaf = c >= 128u;
            if (!leaf && w.cfg.y < 0.5) return float3(0.0);
            float fade = 1.0 - smoothstep(40.0, 72.0, length(pos));
            if (fade <= 0.0) return float3(0.0);
            float h = float(c & 63u) * (1.0 / 63.0);
            float weight = leaf ? 1.0 : h * h;
            float2 q = pos.xz + w.cam.xz;
            const float k = 6.2831853 / 256.0;
            float a1 = sin(dot(q, float2(5.0, 3.0)) * k + w.phase.x);
            float a2 = sin(dot(q, float2(11.0, -6.0)) * k + w.phase.y);
            float a3 = sin(dot(q, float2(-3.0, 17.0)) * k + w.phase.z);
            float g = 0.62 + 0.38 * sin(dot(q, float2(2.0, 1.0)) * k + w.phase.w);
            float s = 0.55 * a1 + 0.30 * a2 + 0.15 * a3;
            float amp = (leaf ? min(w.cfg.x, 1.5) : w.cfg.x) * fade * weight * g;
            const float2 wind = float2(0.9063, 0.4226);
            float2 dir = wind * (leaf ? s : s + 0.25) + float2(-wind.y, wind.x) * (0.14 * a3);
            float2 d = dir * ((leaf ? 0.045 : 0.09) * amp);
            // Bend through the swept contact area around the player and relax towards wind.
            float press = 0.0;
            float2 rel = pos.xz - w.motion.zw;
            if (!leaf && w.cam.w > 0.0 && dot(rel, rel) < 3.61) {
                float y = pos.y + w.cam.y;
                float body = smoothstep(0.0, 0.35, y) * (1.0 - smoothstep(w.cam.w, w.cam.w + 0.5, y));
                float2 trail = w.motion.xy;
                float along = saturate(-dot(rel, trail) / max(dot(trail, trail), 0.001));
                float2 nearPoint = rel + trail * along;
                float brush = body * (1.0 - smoothstep(0.36, 1.0, dot(nearPoint, nearPoint)));
                float flex = weight * min(1.0, w.cfg.x);
                // Crossed grass quads have their tips at the outer corners.
                // Lower them too, so the tuft folds even when viewed head-on.
                float2 push = nearPoint + 0.85 * trail;
                d = mix(d, push * rsqrt(max(dot(push, push), 0.09)) * (0.25 * flex), brush);
                press = 0.24 * flex * brush;
            }
            float dy = leaf ? 0.012 * amp * a2 : -0.6 * dot(d, d) - press;
            return float3(d.x, dy, d.y);
        }
        """;

    private WavePatch() {
    }

    /** 26.4 vanilla terrain: the vertex function decodes its vertex once, as {@code vertexData}, before anything else reads it. */
    static boolean vanillaDecoded(final String body) {
        String decode = "VertexData vertexData = decodeVertex(";
        int at = body.indexOf(decode);
        return at >= 0 && body.indexOf(decode, at + 1) < 0;
    }

    /**
     * Paints one sprite rectangle (atlas coordinates u0, v0 to u1, v1) into {@code grid} (width x height bytes), inclusive of the far edge texel, because a
     * quad's far corner vertex lies exactly on it (the atlas padding keeps that texel free of any other sprite). {@code leaf}: every texel is {@link #CLASS_LEAF};
     * else a plant: {@code CLASS_PLANT | height}, the height running from {@code hi} at the top row of the sprite down to {@code lo} at its base (a whole plant
     * 0 to 63, the lower half of a tall one 0 to 31, the upper half 32 to 63).
     */
    public static void paintRect(final byte[] grid, final int width, final int height, final float u0, final float v0, final float u1, final float v1,
                                 final boolean leaf, final int lo, final int hi) {
        int x0 = Math.max(0, Math.round(u0 * width));
        int x1 = Math.min(width - 1, Math.round(u1 * width));
        int y0 = Math.max(0, Math.round(v0 * height));
        int y1 = Math.min(height - 1, Math.round(v1 * height));
        for (int y = y0; y <= y1; y++) {
            int value = CLASS_LEAF;
            if (!leaf) {
                float fraction = y1 == y0 ? 1.0F : (float) (y1 - y) / (float) (y1 - y0);
                value = CLASS_PLANT | (lo + Math.round((hi - lo) * fraction));
            }
            for (int x = x0; x <= x1; x++) {
                grid[y * width + x] = (byte) value;
            }
        }
    }

    /** The helper text (struct and function), for offline tests that run the same code in a compute kernel. */
    public static String helperSource() {
        return HELPER;
    }

    /**
     * The patched vertex stage, or null when the text is not the expected shape (the pipeline then has no wave variant): one {@code main0}, a position
     * statement of the stock form, and an atlas coordinate (vanilla {@code in.UV0}, Sodium {@code _vert_tex_diffuse_coord}).
     */
    public static @Nullable String vertex(final String msl) {
        if (msl.contains(MARKER) || LOCATION.matcher(msl).find()) {
            return null;
        }
        String sig = "vertex main0_out main0(";
        int fn = msl.indexOf(sig);
        if (fn < 0 || msl.indexOf(sig, fn + 1) >= 0) {
            return null;
        }
        int in = msl.indexOf("struct main0_in\n{\n");
        int inEnd = in < 0 ? -1 : msl.indexOf("};", in);
        if (in < 0 || inEnd < 0 || inEnd > fn) {
            return null;
        }
        String inStruct = msl.substring(in, inEnd);
        int open = msl.indexOf(")\n{\n", fn);
        if (open < 0) {
            return null;
        }
        String body = msl.substring(open);
        String uv = body.contains("float2 _vert_tex_diffuse_coord;") && body.contains("_vert_init(") ? "_vert_tex_diffuse_coord"
            : inStruct.contains("float2 UV0 [[attribute(") ? "in.UV0"
            // 26.4 vanilla terrain pulls its vertices from TerrainVertexBuffer: the atlas coordinate is the decoded vertex's UV0. With LOD
            // textures on, texCoord0 subtracts the repeat marker after it (the wave grid sees the marked UV, as the 26.3 attribute did).
            : vanillaDecoded(body) && body.contains("out.texCoord0 = vertexData.UV0") ? "vertexData.UV0" : null;
        if (uv == null) {
            return null;
        }
        Matcher pos = POSITION.matcher(body);
        if (!pos.find()) {
            return null;
        }
        int start = open + pos.start();
        int end = open + pos.end();
        if (pos.find()) {
            return null;
        }
        Matcher match = POSITION.matcher(msl.substring(start, end));
        if (!match.matches()) {
            return null;
        }
        String statement = match.group(1) + match.group(2) + " + pm_wave_offset(pmWave, pmWaveGrid, " + uv + ", " + match.group(2) + ")" + match.group(3);
        String params = ", device const uchar* pmWaveGrid [[buffer(" + GRID_INDEX + ")]], constant PmWave& pmWave [[buffer(" + PARAMS_INDEX + ")]]";
        return msl.substring(0, fn) + HELPER + "\n" + msl.substring(fn, open) + params + msl.substring(open, start) + statement + msl.substring(end);
    }
}
