// Pure Metal Vibrant Visuals: the world depth (reverse Z, 0 = sky, as Minecraft 26.3 draws it) as the OpenGL depth the passes read from depthtex0
// and depthtex1: the depth gbufferProjection (the level projection with OpenGL's depth row, near and far from pmDepthParams.zw) gives the same
// view point.
// Distant Horizons (pmDhDepthParams.z = 1): where the game drew nothing, DH's LOD depth (its own projection, same shape of depth row) goes in,
// so its LODs are surfaces at their distance (the far plane then reaches them, VibrantVisuals.fill), not sky.
#include "/lib/common.glsl"
uniform sampler2D pmDepth;
uniform sampler2D pmDhDepth;
in vec2 vUv;
/* RENDERTARGETS: 0 */
layout(location = 0) out vec4 outDepth;

void main() {
    float d = texelFetch(pmDepth, ivec2(gl_FragCoord.xy), 0).r;
    if (d <= 0.0) {
        if (pmDhDepthParams.z > 0.5) {
            // DH's textures may differ in size from the world's: the same place by pixel, without any change of orientation
            ivec2 q = ivec2(gl_FragCoord.xy * vec2(textureSize(pmDhDepth, 0)) / vec2(textureSize(pmDepth, 0)));
            float lod = texelFetch(pmDhDepth, q, 0).r;
            if (lod != pmDhDepthParams.w) {
                outDepth = vec4(glDepthOfViewZ(-pmDhDepthParams.y / (lod + pmDhDepthParams.x)));
                return;
            }
        }
        outDepth = vec4(1.0);
        return;
    }
    // reverse Z: d = (m22 z + m32) / -z, so the view z is -m32 / (d + m22)
    outDepth = vec4(glDepthOfViewZ(viewZOfGameDepth(d)));
}
