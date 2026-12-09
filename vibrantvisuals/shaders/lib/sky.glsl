#ifndef VV_SKY
#define VV_SKY
// The sky and the light that does not come straight from the sun: the colours and strengths are this frame's daylight (VibrantVisualsSky.java).
// Sky: a zenith-to-horizon gradient lit by both bodies through the Rayleigh phase 3/4 (1 + cos^2), plus a forward glow around the low sun
// (a Henyey-Greenstein lobe, g 0.9, on a sharpened cosine) in the horizon's colour. The fog takes the colour of the sky behind it.
#include "/lib/common.glsl"

// 1 at the bottom of a band, 0 at its top, eased and cubed
float bandFade(float h, float span) {
    float t = saturate(h / max(span, 1e-4));
    float f = 1.0 - t * t * (3.0 - 2.0 * t);
    return f * f * f;
}

float rayleigh(float c) { return 0.75 * (1.0 + c * c); }

// Henyey-Greenstein with g 0.9, times 4 pi / (1 - g^2)
float glowLobe(float c) {
    float x = 1.81 - 1.8 * c;
    return 0.0361 / (x * sqrt(x));
}

vec3 skyRadiance(vec3 dir) {
    float h = dir.y + 0.25;
    vec3 gradient = mix(vvZenith.rgb, vvHorizon.rgb, bandFade(h, vvHorizon.w)) * (vvZenith.w * INV_4PI);
    #if defined DIM_NETHER
        // no bodies: the biome's colour, lit evenly
        return gradient * 225.0;
    #elif defined DIM_END
        // lit as by a light above and one below
        return gradient * (150.0 * (1.0 + dir.y * dir.y));
    #else
        float cs = dot(dir, sunDir()), cm = dot(dir, moonDir());
        vec3 sky = gradient * (rayleigh(cs) * vvSun.w + rayleigh(cm) * vvMoon.w);
        if (vvHalo.x > 0.0 && cs > 0.0) {
            float lobe = pow(cs, vvHalo.y);
            sky += vvSun.rgb * (vvSun.w * vvHalo.x * lobe * glowLobe(lobe)) * bandFade(h, vvHalo.z) * vvHorizon.rgb * INV_4PI;
        }
        return sky;
    #endif
}

// share of a surface hidden by the distance fog at dist blocks: a ramp over the far part of the render distance, and the exponential fog of
// falling snow
float fogAmount(float dist) {
    return max(saturate((dist - vvFog.x) * vvFog.y), 1.0 - exp(-dist * vvFog.z));
}

// the fog's colour: the sky's where the sky is seen (at the surface or at the camera), black in caves
vec3 fogColour(vec3 dir, float skyLight) {
    vec3 sky = skyRadiance(dir);
    #ifdef DIM_END
        sky *= 0.00314;   // the End sky as it is seen: its dark texture
    #endif
    return sky * max(skyLight, eyeSky());
}

// block light (torches, lamps) of a light level 0..1: warm, whiter as it gets brighter
vec3 blockLight(float level) {
    float x = level * level;
    return vec3(x, x * mix(0.64, 1.0, x), x * mix(0.4, 1.0, x * x)) * 5.625;
}

// the sky's light on blocks, dimmed while the sun shines so shadows stand out against the sunlit parts: times SUN_SHADOW_SKY in full sun,
// unchanged at night, under rain and toward dusk (the sun's key light fades with them, so there is no step when the moon takes over)
const float SUN_SHADOW_SKY = 0.5;
vec3 surfaceSkyLight() {
    float sun = vvKey.w > 0.5 ? saturate(maxOf(vvKey.rgb) / max(maxOf(vvSun.rgb) * vvSun.w, 1e-6)) : 0.0;
    return vvAmbient.rgb * mix(1.0, SUN_SHADOW_SKY, sun);
}

// the sun's direct light on blocks (deferred.fsh), half again as bright as the sky model's; the day's exposure
// sits at its upper limit (the sky alone meters far above it), so it shows on screen. The sky, clouds, the air and the moon keep the model's
const float SUN_SURFACE_GAIN = 1.5;

// how a surface takes the sky's light by its sky light level: s^5, towards s^3 the more the camera itself sees the sky
float skyResponse(float s) {
    float s3 = s * s * s, s5 = s3 * s * s;
    return mix(s5, s3, eyeSky());
}

#endif
