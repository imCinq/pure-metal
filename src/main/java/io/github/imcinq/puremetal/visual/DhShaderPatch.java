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
 * draws untouched. Reads one 28-float constant block at fragment buffer {@link #PARAM_INDEX}.
 */
public final class DhShaderPatch {
    public static final int PARAM_INDEX = 27;
    public static final int PARAM_FLOATS = 28;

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
        };
        static inline float3 pm_dh_knee(float3 xs) {
            return select(xs, 1.0 + (xs - 1.0) / (1.0 + (xs - 1.0)), xs > 1.0);
        }
        static inline float4 pm_dh_shade(float4 frag, float3 wpos, uint nIdx, constant PmDhParams& p) {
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
            if (p.skyCol.w > 0.5 && alpha < 0.98 && nIdx == 1u && col.b > col.r * 1.05) {
                // Lightweight far-LOD version of Pure Metal water: 3 animated wave octaves + Schlick Fresnel + sky reflection + sun sparkle.
                float2 wxz = wpos.xz + p.cam.xy;
                float t = p.cam.z;
                float waveFade = saturate(1.0 - (dist - 120.0) / 420.0) * 0.075;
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
                // Deep teal water body matching WaterModel absorption at steeper viewing angles.
                float3 body = col * float3(0.32, 0.64, 0.74) + float3(0.01, 0.05, 0.08) * day;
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
                col = mix(col, col * R, day);
            }
            // Subtle warm sun forward-scatter at long distance (DH's own fog pass handles base distance fog).
            float farT = saturate((dist - p.cam.w * 0.85) * p.glowCol.w * 0.45);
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

    /** Patches DH's terrain fragment MSL, or returns null if the shader doesn't match the expected DH terrain structure. */
    public static @Nullable String fragment(final String msl) {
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
            + ", in.vertexWorldPos, in.vNormalIndex, pmDh);";
        StringBuilder out = new StringBuilder(msl.length() + HELPER.length() + param.length() + call.length() + 16);
        out.append(msl, 0, sigStart);
        out.append(HELPER);
        out.append(msl, sigStart, parenClose);
        out.append(param);
        out.append(msl, parenClose, retPos);
        out.append(call);
        out.append(msl, retPos, msl.length());
        return out.toString();
    }
}
