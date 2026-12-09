// Pure Metal Vibrant Visuals: lights the opaque G-buffer and draws the sky behind it, into the game's world colour as screen values (light /
// screenScale(), sRGB encoded, alpha 0): the game's own translucent draws (water, glass, particles, the clouds' depth) come next and blend over
// it as they would without the shader; the rescale pass turns the picture back into light.
//  key light   the sun or the moon: Lambert diffuse (wrapped, and through the surface from behind, for plants, snow and cloth) and a GGX
//              highlight; visibility = the voxel shadows x the cloud shadows
//  ambient     the sky's light by the sky light level, the warm block light, never below a floor
//  reflection  the sky in the reflected direction where the sky light reaches, scaled by an analytic split-sum BRDF
//  fog         the far part of the render distance fades into the sky's colour
#include "/lib/common.glsl"
#include "/lib/exposure.glsl"
#include "/lib/sky.glsl"
#include "/lib/clouds.glsl"
#include "/lib/shadow.glsl"
#include "/lib/material.glsl"
#include "/lib/water.glsl"
uniform sampler2D colortex0;
uniform sampler2D colortex1;
uniform sampler2D colortex2;
uniform sampler2D colortex4;
uniform sampler2D depthtex1;
in vec2 vUv;
/* RENDERTARGETS: 0,5,15 */
layout(location = 0) out vec4 outColor;
layout(location = 1) out vec4 outDirect;   // the key light that reached the surface (the caustics of a floor seen through water)
layout(location = 2) out vec4 outGlow;     // r: emission, for the bloom

float ggx(float NdotH, float a2) {
    float t = NdotH * NdotH * (a2 - 1.0) + 1.0;
    return a2 / (t * t * PI);
}
float smithG1(float NdotX, float k) { return NdotX / (NdotX * (1.0 - k) + k + 1e-4); }

// split-sum environment BRDF (scale, bias) by Karis' analytic fit
vec2 envBrdf(float NdotV, float roughness) {
    vec4 r = roughness * vec4(-1.0, -0.0275, -0.572, 0.022) + vec4(1.0, 0.0425, 1.04, -0.04);
    float a = min(r.x * r.x, exp2(-9.28 * NdotV)) * r.x + r.y;
    return vec2(-1.04, 1.04) * a + r.zw;
}

void present(vec3 light) {
    outColor = vec4(toSrgb(finite(light) / screenScale()), 0.0);
}

void main() {
    ivec2 p = ivec2(gl_FragCoord.xy);
    vec4 g1 = texelFetch(colortex1, p, 0);
    vec3 viewPos = viewAt(vUv, texelFetch(depthtex1, p, 0).r);
    vec3 pos = viewToPlayer(viewPos);
    float dist = length(pos);
    vec3 V = pos / max(dist, 1e-5);
    outDirect = vec4(0.0);
    outGlow = vec4(0.0);
    if (g1.a < 0.5) {
        vec3 sky = skyRadiance(normalize(viewToPlayer(viewAt(vUv, 1.0)) - viewToPlayer(vec3(0.0))));
        #ifdef DIM_END
            sky *= texelFetch(colortex4, p, 0).rgb * 0.1;   // the End's sky texture, lit by its atmosphere
        #endif
        present(sky);
        return;
    }
    if (g1.a < 1.5) {
        // shaded by the game (entities, block entities): kept as the game drew it
        present(texelFetch(colortex0, p, 0).rgb);
        return;
    }
    vec4 g2 = texelFetch(colortex2, p, 0);
    int cls = materialClass(g1.a);
    vec3 N = octDecode(g2.xy);
    float blockLevel = g2.z, skyLevel = g2.w;
    vec3 albedo = toLinear(g1.rgb);
    vec3 world = pos + cameraPosition;
    Surface s = surfaceOf(cls, g1.rgb, N, world);
    bool underwater = isEyeInWater == 1;

    // ---- key light
    vec3 L = keyDir();
    float NdL = dot(N, L);
    vec3 diffuse = vec3(0.0), specular = vec3(0.0);
    bool lightOn = maxOf(vvKey.rgb) > 0.0 && (skyLevel >= 0.5 / 255.0 || underwater);
    if (lightOn && (NdL > 0.0 || s.sss > 0.0)) {
        float thickness;
        float shadow = shadowAt(pos, N, thickness);
        float visibility = min(shadow, cloudShadow(texelCentre(pos, N) + cloudCamera(), L));
        float NdotL = max(NdL, 0.0), NdotV = max(dot(N, -V), 0.0);
        // wrap lighting (N.L + w) / (1 + w)^2 by the subsurface amount, and the light that comes through from behind (dimmed by the matter it
        // crossed)
        const float WRAP = 0.5, WRAP_NORM = 2.25;
        float front = mix(NdotL, max((NdL + WRAP) / WRAP_NORM, 0.0), s.sss);
        float back = max((WRAP - NdL) / WRAP_NORM, 0.0) * s.sss * exp(-thickness * 1.5);
        vec3 H = normalize(L - V);
        float alpha = max(s.roughness, 0.05);
        alpha *= alpha;
        float k = alpha * 0.5;
        float F = 0.04 + 0.96 * pow5(saturate(1.0 - dot(-V, H)));
        float D = ggx(max(dot(N, H), 0.0), alpha * alpha);
        float G = smithG1(NdotV, k) * smithG1(NdotL, k);
        vec3 lambert = albedo * INV_PI;
        vec3 radiance = vvKey.rgb * (vvKey.w > 0.5 ? SUN_SURFACE_GAIN : 1.0);
        if (underwater) radiance *= causticFactor(world, N);
        diffuse = (back * lambert + (1.0 - F) * front * lambert * visibility) * radiance;
        specular = vec3(F * D * G / (NdotL * NdotV * 4.0 + 1e-4) * NdotL) * visibility * radiance;
    }

    // ---- ambient: the sky's light and the block light. Under water the sky reaches what the camera sees through the water above (the sky light
    // loses a level per block there, so the floor of a deep sea read as a sealed cave)
    float share = skyResponse(skyLevel);
    vec3 skyLight = surfaceSkyLight();
    float floorLight = vvAmbient.w;
    if (underwater) {
        float depth = skyLevel > 0.0 ? (1.0 - skyLevel) * 15.0 : max(15.0, 63.0 - world.y);
        share = max(share, exp(-depth * 0.02) * 2.5);
        skyLight = vec3(17.0, 101.0, 176.0) / 255.0 * maxOf(vvAmbient.rgb);
        floorLight *= 4.0;
    }
    // a light in the hand lights the surroundings like a placed one
    float held = float(max(heldBlockLightValue, heldBlockLightValue2));
    float level = max(blockLevel, saturate((held - dist) / 15.0));
    vec3 ambient = max(blockLight(level) + share * skyLight, vec3(floorLight));
    vec3 col = diffuse + specular + albedo * ambient + emission(albedo, s.emissive, glowWhite(cls));
    col *= 1.0 + nightVision * 4.0 * (1.0 - skyLevel);

    // ---- fog, then the reflected sky over what the fog leaves
    float fogT = fogAmount(dist);
    col = mix(col, fogColour(V, skyLevel), fogT);
    float NdotV = saturate(dot(N, -V));
    vec3 R = reflect(V, N);
    vec3 envDir = normalize(mix(R, N, s.roughness * s.roughness));
    float skyFade = smoothstep(12.0 / 15.0, 1.0, skyLevel);
    vec2 brdf = envBrdf(NdotV, s.roughness);
    vec3 env = skyRadiance(envDir) * (0.5 * skyFade * skyFade);
    col += env * (0.04 * brdf.x + brdf.y) * (1.0 - fogT);

    present(col);
    outDirect = vec4((diffuse + specular) * (1.0 - fogT), 1.0);
    outGlow = vec4(saturate(s.emissive) * (1.0 - fogT), 0.0, 0.0, 1.0);
}
