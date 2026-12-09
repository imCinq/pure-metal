#ifndef VV_COMMON
#define VV_COMMON
// Pure Metal Vibrant Visuals: what every pass shares. The uniforms are filled by name in VibrantVisuals.fill (Java); the translator gathers them
// into one block. Spaces: view (the camera's, -z forward), player (world axes, origin at the camera), world (player + cameraPosition).

uniform mat4 gbufferModelView, gbufferModelViewInverse, gbufferProjection, gbufferProjectionInverse;
uniform vec3 cameraPosition, sunPosition, moonPosition, shadowLightPosition, fogColor;
uniform vec4 pmDepthParams, pmDhDepthParams, pmFaceShade, pmSkyClear;
uniform vec4 vvSun, vvMoon, vvKey, vvZenith, vvHorizon, vvHalo, vvAmbient, vvFog, vvWeather;
uniform vec4 vvShadowX, vvShadowY, vvShadowZ, vvShadowOrigin, vvShadowParams;
uniform ivec2 eyeBrightnessSmooth;
uniform float viewWidth, viewHeight, far, near, frameTime, frameTimeCounter, rainStrength, thunderStrength, nightVision, cloudHeight, cloudTime;
uniform int frameCounter, isEyeInWater, heldBlockLightValue, heldBlockLightValue2, worldTime;

const float PI = 3.14159265;
const float INV_PI = 0.31830989;
const float INV_4PI = 0.07957747;

float saturate(float x) { return clamp(x, 0.0, 1.0); }
vec2 saturate(vec2 x) { return clamp(x, 0.0, 1.0); }
vec3 saturate(vec3 x) { return clamp(x, 0.0, 1.0); }
float luminance(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }
float maxOf(vec3 c) { return max(c.r, max(c.g, c.b)); }
float pow5(float x) { float x2 = x * x; return x2 * x2 * x; }
// NaN and infinity out (a single one spreads through the blur chain and the exposure)
vec3 finite(vec3 c) { return any(isnan(c)) || any(isinf(c)) ? vec3(0.0) : clamp(c, 0.0, 65000.0); }

vec3 toLinear(vec3 c) {
    c = max(c, 0.0);
    return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(vec3(0.04045), c));
}
vec3 toSrgb(vec3 c) {
    c = max(c, 0.0);
    return mix(c * 12.92, 1.055 * pow(c, vec3(1.0 / 2.4)) - 0.055, step(vec3(0.0031308), c));
}

vec2 screenSize() { return vec2(viewWidth, viewHeight); }

// view position of a screen point (uv 0..1) at the OpenGL depth d (depth.fsh writes that depth)
vec3 viewAt(vec2 uv, float d) {
    vec4 p = gbufferProjectionInverse * vec4(vec3(uv, d) * 2.0 - 1.0, 1.0);
    return p.xyz / p.w;
}
vec3 viewToPlayer(vec3 v) { return mat3(gbufferModelViewInverse) * v + gbufferModelViewInverse[3].xyz; }
vec3 playerToView(vec3 p) { return mat3(gbufferModelView) * (p - gbufferModelViewInverse[3].xyz); }
vec2 viewToUv(vec3 v) {
    vec4 c = gbufferProjection * vec4(v, 1.0);
    return c.xy / c.w * 0.5 + 0.5;
}
// view z (negative) of the game's reverse Z depth d (d = (m22 z + m32) / -z)
float viewZOfGameDepth(float d) { return -pmDepthParams.y / (d + pmDepthParams.x); }
float glDepthOfViewZ(float z) {
    float n = pmDepthParams.z, f = pmDepthParams.w;
    return clamp(((f + n) * z + 2.0 * f * n) / ((f - n) * z) * 0.5 + 0.5, 0.0, 0.99999994);
}

// unit normal <-> two numbers in -1..1 (octahedral map)
vec2 octEncode(vec3 n) {
    n /= abs(n.x) + abs(n.y) + abs(n.z);
    vec2 p = n.xy;
    if (n.z < 0.0) p = (1.0 - abs(p.yx)) * vec2(p.x >= 0.0 ? 1.0 : -1.0, p.y >= 0.0 ? 1.0 : -1.0);
    return p;
}
vec3 octDecode(vec2 p) {
    vec3 n = vec3(p, 1.0 - abs(p.x) - abs(p.y));
    float t = max(-n.z, 0.0);
    n.xy -= t * vec2(n.x >= 0.0 ? 1.0 : -1.0, n.y >= 0.0 ? 1.0 : -1.0);
    return normalize(n);
}

// a blue-ish noise per pixel (Jimenez' interleaved gradient noise)
float pixelNoise(vec2 p) { return fract(52.9829189 * fract(dot(p, vec2(0.06711056, 0.00583715)))); }

const vec3 FACE_NORMALS[6] = vec3[6](vec3(0.0, 1.0, 0.0), vec3(0.0, -1.0, 0.0), vec3(1.0, 0.0, 0.0), vec3(-1.0, 0.0, 0.0), vec3(0.0, 0.0, 1.0),
    vec3(0.0, 0.0, -1.0));

// the bodies and the key light (the one that casts shadows: the sun by day, the moon by night)
vec3 sunDir() { return normalize(mat3(gbufferModelViewInverse) * sunPosition); }
vec3 moonDir() { return normalize(mat3(gbufferModelViewInverse) * moonPosition); }
vec3 keyDir() {
    #ifdef DIM_END
        return dot(shadowLightPosition, shadowLightPosition) > 1.0 ? normalize(mat3(gbufferModelViewInverse) * shadowLightPosition) : vec3(0.0, 1.0, 0.0);
    #else
        return vvKey.w > 0.5 ? sunDir() : moonDir();
    #endif
}
// sky light at the camera, 0..1
float eyeSky() {
    #if defined DIM_NETHER || defined DIM_END
        return 1.0;
    #else
        return saturate(float(eyeBrightnessSmooth.y) / 240.0);
    #endif
}

// ---- the G-buffer of the unpack pass ---------------------------------------------------------------------------------------------------------------
// colortex1: albedo (sRGB, face shade divided out), a = kind: 0 sky, 1 a surface the game shaded itself (entities, block entities), 2 + class
//            for terrain (materials.txt).
// colortex2: xy the face normal (octahedral), z block light, w sky light (both 0..1).
const float KIND_SKY = 0.0, KIND_FORWARD = 1.0;
int materialClass(float kind) { return int(kind + 0.5) - 2; }

#endif
