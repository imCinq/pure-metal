// Pure Metal Vibrant Visuals: the air between the camera and what it sees (at half resolution): a thin clear air that scatters the sky's light and
// the key light, the latter shadowed by the voxel shadows and the clouds (light shafts). rgb the light scattered toward the camera, a the share
// of the scene behind that comes through. It ends at the water surface; the water's own volume is the scene pass's.
#include "/lib/common.glsl"
#include "/lib/sky.glsl"
#include "/lib/clouds.glsl"
#include "/lib/shadow.glsl"
uniform sampler2D colortex2;
uniform sampler2D colortex3;
uniform sampler2D depthtex0;
uniform sampler2D depthtex1;
in vec2 vUv;
/* RENDERTARGETS: 8 */
layout(location = 0) out vec4 outVolume;

const float AIR = 0.001, AIR_G = 0.75, REACH = 250.0;
const int STEPS = 10;

float phaseHG(float g, float c) {
    float d = max(1.0 + g * g - 2.0 * g * c, 1e-3);
    return (1.0 - g * g) * INV_4PI / (d * sqrt(d));
}

void main() {
    outVolume = vec4(0.0, 0.0, 0.0, 1.0);
    #ifdef DIM_NETHER
        return;
    #endif
    if (isEyeInWater != 0) return;
    ivec2 p = ivec2(vUv * screenSize());
    float opaqueDepth = texelFetch(depthtex1, p, 0).r;
    bool sky = opaqueDepth >= 1.0;
    float limit = sky ? REACH : min(length(viewAt(vUv, opaqueDepth)), REACH);
    if (texelFetch(colortex3, p, 0).a > 0.5) limit = min(limit, length(viewAt(vUv, texelFetch(depthtex0, p, 0).r)));
    float behindSky = sky ? 1.0 : texelFetch(colortex2, p, 0).w;

    vec3 dir = normalize(viewToPlayer(viewAt(vUv, 1.0)) - viewToPlayer(vec3(0.0)));
    vec3 origin = viewToPlayer(vec3(0.0));
    vec3 L = keyDir();
    float keyPhase = phaseHG(AIR_G, dot(dir, L));
    bool keyOn = maxOf(vvKey.rgb) > 0.0;
    float eye = eyeSky();
    // the shadowed steps cover the shadow map's reach, two plain ones the rest
    float near = min(limit, vvShadowParams.x > 0.0 ? vvShadowParams.x : 96.0);
    int tail = limit > near ? 2 : 0;
    float jitter = pixelNoise(gl_FragCoord.xy);
    vec4 acc = vec4(0.0, 0.0, 0.0, 1.0);
    float start = 0.0;
    for (int i = 0; i < STEPS + tail; i++) {
        bool shadowed = i < STEPS;
        float t = float(i + 1) / float(STEPS);
        float end = shadowed ? near * t * (0.55 + 0.45 * t) : mix(near, limit, 0.5 * float(i + 1 - STEPS));
        float len = end - start;
        float mid = 0.5 * (start + end);
        // the distance fog hides the air beyond it too
        float sigma = AIR * (1.0 - fogAmount(mid));
        if (sigma > 0.0 && len > 0.0) {
            float skyVis = mix(eye, behindSky, saturate(mid / max(limit, 1e-3)));
            vec3 light = max(skyVis * vvAmbient.rgb, vec3(vvAmbient.w)) * INV_4PI;
            if (keyOn && skyVis > 1e-4) {
                float visible = 1.0;
                if (shadowed) {
                    vec3 probe = origin + dir * mix(start, end, fract(jitter + float(i) * 0.618034));
                    float thickness;
                    visible = min(shadowAt(probe, vec3(0.0), thickness), cloudShadow(probe + cloudCamera(), L));
                }
                light += visible * keyPhase * vvKey.rgb;
            }
            float T = exp(-len * sigma);
            acc.rgb += acc.a * (1.0 - T) * light;
            acc.a *= T;
        }
        start = end;
    }
    outVolume = vec4(finite(acc.rgb), saturate(acc.a));
}
