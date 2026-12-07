#ifndef VV_SHADOW
#define VV_SHADOW
// Sun and moon shadows from Pure Metal's voxel world (VibrantVisualsShadow, pm_vv_shadow): shadowtex0 holds, per texel of a light-space plane
// (rows vvShadowX / vvShadowY across the light, vvShadowZ toward it, origin vvShadowOrigin in player space, +-vvShadowParams.x blocks wide), the
// light-space z of the first block the light meets, or -1e30 where nothing casts. A point is in shadow when a block lies above it along the light.
// "Pixel" shadows: a surface is tested at the centre of its 1/16 block texel, so a shadow's edge steps texel by texel like the textures.
#include "/lib/common.glsl"
uniform sampler2D shadowtex0;

// off: no plan this frame, or the map not traced yet (shadowtex0 is then a 1 x 1 placeholder)
bool shadowsOn() { return vvShadowOrigin.w > 0.5 && textureSize(shadowtex0, 0).x > 1; }

// the point at the centre of the 1/16 block texel of a face (normal n) that holds player position p
vec3 texelCentre(vec3 p, vec3 n) {
    const float T = 1.0 / 16.0;
    vec3 toCentre = vec3(T * 0.5) - mod(p + mod(cameraPosition, T), T);
    return p + toCentre - n * dot(toCentre, n);
}

vec3 shadowSpace(vec3 p) {
    vec3 q = p - vvShadowOrigin.xyz;
    return vec3(dot(vvShadowX.xyz, q), dot(vvShadowY.xyz, q), dot(vvShadowZ.xyz, q));
}

// the light's visibility (1 lit, 0 shadow) at player position p of a surface with face normal n (zero: a point in the air); thickness: how
// much of the blocking matter lies above the point (for the light through leaves)
float shadowAt(vec3 p, vec3 n, out float thickness) {
    thickness = 0.0;
    if (!shadowsOn()) return 1.0;
    vec3 L = vvShadowZ.xyz;
    bool surface = dot(n, n) > 0.0;
    float NdotL = surface ? saturate(dot(n, L)) : 1.0;
    if (surface) p = texelCentre(p, n) + n * (0.02 + 0.06 * (1.0 - NdotL));
    vec3 ls = shadowSpace(p);
    float extent = vvShadowParams.x, texel = vvShadowParams.y, res = vvShadowParams.z;
    float edge = max(abs(ls.x), abs(ls.y));
    if (edge >= extent) return 1.0;
    float ndl = max(NdotL, 0.1);
    float bias = 0.02 + texel * 0.5 * min(sqrt(1.0 - ndl * ndl) / ndl, 4.0);
    vec2 P = (ls.xy / extent * 0.5 + 0.5) * res;
    // the texel's footprint on the map (a little over one map texel): the majority of four reads, so a shadow edge does not shimmer
    float r = surface ? 0.25 * (1.0 / 16.0) / texel : 0.0;
    float lit = 0.0, deepest = -1e30;
    for (int i = 0; i < 4; i++) {
        vec2 o = vec2(i == 0 || i == 2 ? -r : r, i < 2 ? -r : r);
        ivec2 t = clamp(ivec2(floor(P + o)), ivec2(0), ivec2(res) - 1);
        float z = texelFetch(shadowtex0, t, 0).r;
        lit += z > ls.z + bias ? 0.0 : 1.0;
        deepest = max(deepest, z);
    }
    thickness = max(deepest - ls.z, 0.0);
    float v = surface ? step(1.5, lit) : lit * 0.25;
    // faded out over the last 8 blocks of the map
    return mix(v, 1.0, smoothstep(extent - 8.0, extent, edge));
}

#endif
