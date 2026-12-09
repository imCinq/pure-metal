// Pure Metal Vibrant Visuals: the water surface seen in each pixel. The game's water draws mark their water (WaterMarkPatch: depth, sky light,
// block light, face, flowing, and the vanilla water texture's brightness and relief at that texel) and leave the world colour as it is;
// pm_vv_water_resolve puts the nearest mark of each pixel into pmWater (x the game's reverse Z depth, 0 = none; y sky light 0..1; z face + 8 x
// flowing + 16 x block light; w texture brightness 0..31 + 32 x slope a + 2048 x slope b). This writes colortex3 (32 bit): xy the surface normal
// (octahedral, with the texture's relief), x + 4 x (texture brightness + 32 x block light); z the sky light + 2 when a translucent lies in front of
// the water (glass, ice, portals) + 4 x its coverage in 255ths; w the surface's distance from the camera; all 0 without water.
#include "/lib/common.glsl"
#include "/lib/water.glsl"
uniform sampler2D pmWater;
uniform sampler2D pmDepth;
uniform sampler2D pmWorld;
uniform sampler2D depthtex1;
in vec2 vUv;
/* RENDERTARGETS: 3 */
layout(location = 0) out vec4 outWater;

void main() {
    ivec2 p = ivec2(gl_FragCoord.xy);
    vec4 mark = texelFetch(pmWater, p, 0);
    float finalDepth = texelFetch(pmDepth, p, 0).r;
    float coverage = saturate(texelFetch(pmWorld, p, 0).a);
    outWater = vec4(0.0);
    if (mark.x <= 0.0) return;
    // marked before the depth test, so a water fragment behind a wall marks too: it must lie in front of the opaque world, and be the nearest
    // surface or lie behind a translucent one
    float markZ = viewZOfGameDepth(mark.x);
    if (glDepthOfViewZ(markZ) > texelFetch(depthtex1, p, 0).r) return;
    float tolerance = max(finalDepth * 1.0e-5, 1.0e-9);
    bool covered = mark.x < finalDepth - tolerance;
    if (covered && coverage >= 0.99) return;

    vec3 view = viewAt(vUv, glDepthOfViewZ(markZ));
    vec3 pos = viewToPlayer(view);
    int zi = int(mark.z + 0.5), wi = int(mark.w + 0.5);
    int face = zi & 7, blk = zi >> 4, tex = wi & 31;
    vec3 N = face < 6 ? FACE_NORMALS[face] : vec3(0.0, 1.0, 0.0);
    // the vanilla texture's relief along the face's two axes (x, z on tops and bottoms; z, y on x faces; x, y on z faces), faded out while a texel
    // shrinks from one to two pixels on screen, sooner at a grazing view (it would only sparkle there; the far water is a calm mirror)
    vec2 s = (vec2((wi >> 5) & 63, (wi >> 11) & 63) - 32.0) * (0.3 / 31.0);
    float dist = length(pos);
    float pixel = 2.0 * dist / (gbufferProjection[1][1] * viewHeight);
    float texels = pixel * 16.0 / max(abs(dot(N, pos)) / max(dist, 1e-3), 0.2);
    float lod = max(log2(max(texels, 1e-6)), 0.0);
    s *= 1.0 - min(lod * lod, 1.0);
    vec3 slope = abs(N.y) > 0.5 || face == 6 ? vec3(s.x, 0.0, s.y) : abs(N.x) > 0.5 ? vec3(0.0, s.y, s.x) : vec3(s.x, s.y, 0.0);
    N = normalize(N - slope);
    float cover = covered ? floor(coverage * 255.0 + 0.5) : 0.0;
    vec2 oct = octEncode(N);
    outWater = vec4(oct.x + 4.0 * float(tex + 32 * blk), oct.y, saturate(mark.y) + (covered ? 2.0 : 0.0) + 4.0 * cover, max(length(view), 1e-3));
}
