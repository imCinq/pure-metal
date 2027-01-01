package io.github.imcinq.puremetal.visual;

import java.util.regex.Matcher;
import java.util.regex.Pattern;
import org.jspecify.annotations.Nullable;

/**
 * Patches the SPIRV-Cross MSL fragment stage of Distant Horizons' Blaze3D terrain shader
 * ({@code assets/distanthorizons/shaders/terrain/blaze/frag.fsh}) so DH LODs receive Pure Metal's
 * tilted sun relighting, hemisphere sky ambient, subtle water sheen, and BSL atmospheric haze.
 *
 * <p>Only used when Shaders is on (Medium/High/Ultra or Low); with Shaders Off the stock DH pipeline
 * draws untouched. Reads one 32-float constant block at fragment buffer {@link #PARAM_INDEX}.
 */
public final class DhShaderPatch {
    public static final int PARAM_INDEX = 27;
    public static final int PARAM_FLOATS = 32;

    private static final Pattern FRAG_SIG = Pattern.compile("(fragment\\s+[A-Za-z_][A-Za-z0-9_]*\\s+main0\\s*\\()");
    private static final Pattern RETURN_OUT = Pattern.compile("(\\n\\s*return\\s+([A-Za-z_][A-Za-z0-9_]*)\\s*;)");
    private static final Pattern COLOR_ASSIGN = Pattern.compile("\\b([A-Za-z_][A-Za-z0-9_]*)\\.([A-Za-z_][A-Za-z0-9_]*)\\s*=\\s*[A-Za-z_][A-Za-z0-9_]*\\.vertexColor\\b");

    private static final String HELPER = """
        struct PmDhParams {
            float4 sunDir;   // xyz: tilted sun/moon dir, w: dayness (0..1)
            float4 sunCol;   // xyz: direct light color * intensity (sRGB scale), w: shadowFloor
            float4 ambCol;   // xyz: sky ambient color (sRGB scale), w: bounce strength
            float4 hazeCol;  // xyz: horizon sky/fog color (sRGB), w: clearness (1 - 0.7*rain)
            float4 glowCol;  // xyz: sun forward glow color, w: invFogEnd
            float4 cam;      // x: camX (wrapped), y: camZ (wrapped), z: animated time (s), w: fogEnd
            float4 skyCol;   // xyz: zenith sky color (sRGB) for DH water reflection, w: exposureMax
            float4 haze;     // x: haze rate (per block), y: haze cap, z: desaturation (all by Shaders preset), w: 1 = the same haze as nearby chunks (x from the camera, y a plain limit, glow in the haze color)
        };
        static inline float3 pm_dh_knee(float3 xs) {
            return select(xs, 1.0 + (xs - 1.0) / (1.0 + (xs - 1.0)), xs > 1.0);
        }
        static inline float4 pm_dh_shade(float4 frag, float3 wpos, uint nIdx, int water, constant PmDhParams& p) {
            float3 col = frag.rgb;
            float alpha = frag.a;
            // EDhDirection: 0 down, 1 up, 2 north (-z), 3 south (+z), 4 west (-x), 5 east (+x)
            float3 N = nIdx == 0u ? float3(0.0, -1.0, 0.0)
                     : nIdx == 1u ? float3(0.0,  1.0, 0.0)
                     : nIdx == 2u ? float3(0.0,  0.0, -1.0)
                     : nIdx == 3u ? float3(0.0,  0.0,  1.0)
                     : nIdx == 4u ? float3(-1.0, 0.0, 0.0)
                                  : float3( 1.0, 0.0, 0.0);
            float vShade = nIdx == 1u ? 1.0 : (nIdx == 0u ? 0.5 : (nIdx <= 3u ? 0.8 : 0.6));
            float day = p.sunDir.w;
            float dist = length(wpos);
            float3 dir = wpos * rsqrt(max(dist * dist, 1e-6));
            // water: 1 or 0 from DH's block material (WATER) when the vertex patch carries it, -1 unknown (translucent blue top faces).
            bool isWater = water > 0 || (water < 0 && alpha < 0.98 && col.b > col.r * 1.05);
            if (p.skyCol.w > 0.5 && nIdx == 1u && isWater) {
                // Lightweight far-LOD version of Pure Metal water: 3 animated wave octaves + Schlick Fresnel + sky reflection + sun sparkle.
                float2 wxz = wpos.xz + p.cam.xy;
                float t = p.cam.z;
                float waveFade = saturate(1.0 - (dist - 120.0) / 300.0) * 0.045;
                float2 grad = float2(0.0);
                if (waveFade > 0.001) {
                    float ph1 = dot(wxz, float2(0.85, 0.35)) + t * 1.45;
                    float ph2 = dot(wxz, float2(-0.52, 1.18)) - t * 1.85;
                    float ph3 = dot(wxz, float2(1.42, -1.05)) + t * 2.35;
                    grad += float2(0.85, 0.35) * (cos(ph1) * 0.50);
                    grad += float2(-0.52, 1.18) * (cos(ph2) * 0.32);
                    grad += float2(1.42, -1.05) * (cos(ph3) * 0.18);
                    grad *= waveFade;
                }
                float3 Nw = normalize(float3(-grad.x, 1.0, -grad.y));
                float ndv = saturate(dot(Nw, -dir));
                float graz = pow(1.0 - ndv, 3.0);
                float F = 0.02 + 0.98 * pow(1.0 - ndv, 5.0);
                float3 R = reflect(dir, Nw);
                float3 reflSky = mix(p.hazeCol.rgb, p.skyCol.rgb, saturate(max(R.y, 0.0) * 1.45));
                // Deep water body like near Pure Metal water (WaterModel scatter: pow(tint, (0.80, 0.48, 0.45)) hue at 0.48 albedo): a dark navy-teal, not DH's bright biome blue.
                float3 wt = max(col, float3(1e-3));
                float wm = max(wt.b, max(wt.r, wt.g));
                float3 body = pow(wt / wm, float3(0.80, 0.48, 0.45)) * (wm * 0.42);
                col = mix(body, reflSky, F * 0.88);
                float3 hv = p.sunDir.xyz - dir;
                float3 H = hv * rsqrt(max(dot(hv, hv), 1e-6));
                float glint = pow(saturate(dot(Nw, H)), 140.0) * 0.70 * day * p.hazeCol.w;
                col += p.sunCol.rgb * glint;
                // Keep steeper angles translucent like Pure Metal water, rising to solid reflection only at grazing angles.
                alpha = mix(alpha, 0.95, graz * 0.80);
            } else if (day > 0.001) {
                // Exact sRGB relight formula from pm_sh_sun_relight_fs (no gamma corruption, no double-fogging on top of DH's own fog pass).
                bool isFoliage = col.g > col.r * 1.12 && col.g > col.b * 1.12;
                float hemi = (N.y > 0.5 ? 1.0 : (N.y < -0.5 ? 0.60 : 0.85)) * (isFoliage ? 1.18 : 1.0);
                float bwt = N.y > 0.5 ? 0.0 : (N.y < -0.5 ? 1.0 : 0.6);
                float3 amb = p.ambCol.rgb * hemi + float3(1.0, 0.9, 0.7) * (p.ambCol.w * bwt);
                float ndl = max(dot(N, p.sunDir.xyz), 0.0);
                float vis = mix(p.sunCol.w, 1.0, smoothstep(-0.05, 0.15, dot(N, p.sunDir.xyz)));
                float3 direct = p.sunCol.rgb * (ndl * vis);
                float3 xk = pm_dh_knee(amb + direct);
                float fsh = max(mix(1.0, vShade, day), 0.25);
                float3 R = clamp(xk / fsh, 0.05, 4.0);
                // Far faces are about a pixel wide: the sun's extra contrast between them sparkles as the camera moves. Fade to one
                // ratio for every face (the top face's), which keeps the sun's color and leaves only DH's own, milder face shading.
                float3 topAmb = p.ambCol.rgb * (isFoliage ? 1.18 : 1.0);
                float topNdl = max(p.sunDir.y, 0.0);
                float topVis = mix(p.sunCol.w, 1.0, smoothstep(-0.05, 0.15, p.sunDir.y));
                float3 Rtop = clamp(pm_dh_knee(topAmb + p.sunCol.rgb * (topNdl * topVis)), 0.05, 4.0);
                R = mix(R, Rtop, smoothstep(96.0, 384.0, dist));
                col = mix(col, col * R, day);
            }
            // Aerial perspective: LODs fade toward the horizon color and lose some saturation with distance, so they
            // blend with the near terrain and the sky instead of looking flat and sharp. Measured in blocks from the camera.
            bool linked = p.haze.w > 0.5;
            if (linked) {
                // The atmosphere pass's own Overworld haze, so the border to Minecraft's chunks does not show.
                float ln = 0.28 * rsqrt(max(1.0 + 0.72 * 0.72 - 2.0 * 0.72 * dot(dir, p.sunDir.xyz), 1e-6));
                col = mix(col, p.hazeCol.rgb + p.glowCol.rgb * (ln * ln * ln), min(1.0 - exp(-dist * p.haze.x), p.haze.y));
            }
            float hzD = linked ? 0.0 : max(dist - 96.0, 0.0); // blocks, not the fog end: with DH the fog end can sit at the LOD edge
            float hz = (1.0 - exp(-hzD * p.haze.x)) * min(p.haze.y * mix(1.25, 1.0, p.hazeCol.w), 0.85);
            if (hz > 0.001) {
                float lum = dot(col, float3(0.2126, 0.7152, 0.0722));
                col = mix(col, float3(lum), hz * p.haze.z);
                col = mix(col, p.hazeCol.rgb, hz);
            }
            // Subtle warm sun forward-scatter at long distance (DH's own fog pass handles base distance fog).
            float farT = linked ? 0.0 : saturate((dist - 96.0) * p.haze.x * 0.45);
            if (farT > 0.001) {
                float cosS = dot(dir, p.sunDir.xyz);
                float g = 0.72;
                float q = max(1.0 + g * g - 2.0 * g * cosS, 1e-4);
                float lobe = min((1.0 - g * g) / (4.0 * 3.14159265 * q * sqrt(q)), 3.0);
                col += p.glowCol.rgb * (lobe * farT * 0.25);
            }
            return float4(clamp(col, 0.0, 4.0), alpha);
        }
        """;

    private DhShaderPatch() {
    }

    /** DH 3.4 passes the material as an attribute. 3.5 decodes it from the quad record. */
    private static final int DH_WATER_MATERIAL = 12;
    private static final Pattern NORMAL_ASSIGN = Pattern.compile(
        "(\\bout\\.vNormalIndex\\s*=\\s*)(in\\.materialNormalTile\\.y|(vertex\\d*)\\.normalIndex)(\\s*;)");

    /**
     * Patches DH's terrain vertex MSL so the flat normal index also carries "this face is water" (bit 3, from DH's block material), or returns null when the
     * stock assignment is not found exactly once. Only ever used together with {@code fragment(msl, true)}, which strips the bit again.
     */
    public static @Nullable String vertex(final String msl) {
        if (msl == null || msl.contains("pmDhWater")) {
            return null;
        }
        Matcher m = NORMAL_ASSIGN.matcher(msl);
        if (!m.find()) {
            return null;
        }
        int start = m.start(), end = m.end();
        String decoded = m.group(3);
        if (decoded != null && !msl.contains("DhVertex " + decoded + " = dh_decodeVertex(")) {
            return null;
        }
        String material = decoded == null ? "in.materialNormalTile.x" : decoded + ".material";
        String replaced = m.group(1) + "(" + m.group(2) + " | (" + material + " == " + DH_WATER_MATERIAL + "u ? 8u : 0u))" + m.group(4) + " // pmDhWater";
        if (m.find()) {
            return null;
        }
        return msl.substring(0, start) + replaced + msl.substring(end);
    }

    /**
     * Patches DH's terrain fragment MSL, or returns null if the shader doesn't match the expected DH terrain structure. With {@code waterBit} the vertex stage
     * was patched by {@link #vertex}: water is told by DH's block material (works with LOD transparency off too); without it, by the translucent blue heuristic.
     */
    public static @Nullable String fragment(final String msl, final boolean waterBit) {
        if (msl == null || msl.contains("pm_dh_shade") || msl.contains("[[buffer(" + PARAM_INDEX + ")]]")) {
            return null;
        }
        if (!msl.contains("vertexWorldPos") || !msl.contains("vNormalIndex")) {
            return null;
        }
        Matcher sig = FRAG_SIG.matcher(msl);
        if (!sig.find()) {
            return null;
        }
        Matcher ret = RETURN_OUT.matcher(msl);
        int retPos = -1;
        String outVar = null;
        while (ret.find()) {
            retPos = ret.start();
            outVar = ret.group(2);
        }
        if (retPos < 0 || outVar == null) {
            return null;
        }
        // Detect output color field name (usually fragColor) from `out.fragColor = in.vertexColor;`
        String colField = "fragColor";
        Matcher ca = COLOR_ASSIGN.matcher(msl);
        if (ca.find() && ca.group(1).equals(outVar)) {
            colField = ca.group(2);
        }
        int sigStart = sig.start();
        int parenOpen = sig.end();
        int parenClose = -1;
        for (int i = parenOpen, depth = 1; i < msl.length(); i++) {
            char ch = msl.charAt(i);
            if (ch == '(') {
                depth++;
            } else if (ch == ')') {
                if (--depth == 0) {
                    parenClose = i;
                    break;
                }
            }
        }
        if (parenClose < 0) {
            return null;
        }
        String param = ", constant PmDhParams& pmDh [[buffer(" + PARAM_INDEX + ")]]";
        String call = "\n    " + outVar + "." + colField + " = pm_dh_shade(" + outVar + "." + colField
            + ", in.vertexWorldPos, in.vNormalIndex, " + (waterBit ? "int(pmDhWater)" : "-1") + ", pmDh);";
        String decode = "";
        int body = -1;
        if (waterBit) {
            // The patched vertex stage carries the water material in bit 3 of the flat normal index; strip it before DH's own code reads the index.
            body = msl.indexOf('{', parenClose);
            if (body < 0 || body > retPos || !msl.contains("in.vNormalIndex")) {
                return null;
            }
            decode = "\n    uint pmDhWater = (in.vNormalIndex >> 3u) & 1u;\n    in.vNormalIndex &= 7u;";
        }
        StringBuilder out = new StringBuilder(msl.length() + HELPER.length() + param.length() + call.length() + decode.length() + 16);
        out.append(msl, 0, sigStart);
        out.append(HELPER);
        out.append(msl, sigStart, parenClose);
        out.append(param);
        if (waterBit) {
            out.append(msl, parenClose, body + 1);
            out.append(decode);
            out.append(msl, body + 1, retPos);
        } else {
            out.append(msl, parenClose, retPos);
        }
        out.append(call);
        out.append(msl, retPos, msl.length());
        return out.toString();
    }
}
