// Pure Metal Vibrant Visuals: what the water surface reflects where the screen shows it (the scene pass mixes it over the reflected sky). A pass of
// its own: outside the large scene pass the march runs faster. rgb the picture the reflected ray meets times its weight, a the weight (0: no
// water, the camera under water, or the ray left the screen or met nothing). At half resolution: a quarter of the rays, the scene pass reads it
// with a tent filter (about 0.5 ms at 2560 x 1440).
#include "/lib/common.glsl"
#include "/lib/water.glsl"
uniform sampler2D colortex0;
uniform sampler2D colortex3;
uniform sampler2D depthtex0;
in vec2 vUv;
/* RENDERTARGETS: 6 */
layout(location = 0) out vec4 outReflection;

// the scene the reflected ray meets on screen: uv and weight (0: it left the screen or met nothing). Marched in screen space with the view depth
// interpolated in perspective, against the depth that holds the water surface; hits on water do not count (the sky stands in for them)
vec3 screenReflection(vec3 vp, vec3 vr) {
    float reach = 160.0;
    if (vr.z > 1e-4) reach = min(reach, max((-0.2 - vp.z) / vr.z, 0.0));
    vec3 ve = vp + vr * reach;
    vec2 u0 = viewToUv(vp), u1 = viewToUv(ve);
    float k0 = 1.0 / vp.z, k1 = 1.0 / ve.z;
    float jitter = pixelNoise(gl_FragCoord.xy);
    const int STEPS = 24;   // more steps: smoother where the reflection fades out, but slower
    float before = 0.0;
    for (int i = 0; i < STEPS; i++) {
        float f = (float(i) + jitter) / float(STEPS);
        f *= f;
        vec2 uv = mix(u0, u1, f);
        if (uv.x < 0.0 || uv.y < 0.0 || uv.x > 1.0 || uv.y > 1.0) break;
        float rayZ = 1.0 / mix(k0, k1, f);
        float sceneZ = viewAt(uv, texture(depthtex0, uv).r).z;
        float behind = sceneZ - rayZ;
        if (behind > 0.0 && behind < max(1.0, -rayZ * 0.1)) {
            // refine between the last step in front and this one
            float a = before, b = f;
            for (int j = 0; j < 5; j++) {
                float m = 0.5 * (a + b);
                vec2 q = mix(u0, u1, m);
                if (viewAt(q, texture(depthtex0, q).r).z - 1.0 / mix(k0, k1, m) > 0.0) b = m; else a = m;
            }
            uv = mix(u0, u1, b);
            if (texelFetch(colortex3, ivec2(uv * screenSize()), 0).a > 0.0) return vec3(0.0);
            vec2 edge = min(uv, 1.0 - uv);
            return vec3(uv, saturate(min(edge.x, edge.y) * 12.0));
        }
        before = f;
    }
    return vec3(0.0);
}

void main() {
    outReflection = vec4(0.0);
    if (isEyeInWater == 1) return;
    // half resolution: the first water pixel of this texel's 2 x 2, so the water's edges keep their reflection
    ivec2 base = ivec2(gl_FragCoord.xy) * 2, last = ivec2(screenSize()) - 1, p = base;
    vec4 water = vec4(0.0);
    for (int i = 0; i < 4 && water.a <= 0.0; i++) {
        p = min(base + ivec2(i & 1, i >> 1), last);
        water = texelFetch(colortex3, p, 0);
    }
    if (water.a <= 0.0) return;
    // the surface point and its reflected ray, as the scene pass has them
    vec3 eye = viewToPlayer(vec3(0.0));
    vec3 dir = normalize(viewToPlayer(viewAt((vec2(p) + 0.5) / screenSize(), 1.0)) - eye);
    vec3 R = reflect(dir, waterNormal(water));
    vec3 hit = screenReflection(playerToView(eye + dir * water.a), mat3(gbufferModelView) * R);
    // weighted, so the scene pass's bilinear read fades into the sky where texels missed or hold no water
    if (hit.z > 0.0) outReflection = vec4(texture(colortex0, hit.xy).rgb * hit.z, hit.z);
}
