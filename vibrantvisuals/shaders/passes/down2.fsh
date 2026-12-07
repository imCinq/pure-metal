// Pure Metal Vibrant Visuals: bloom level 2 (colortex10) from level 1 (lib/bloom.glsl).
#include "/lib/bloom.glsl"
uniform sampler2D colortex9;
in vec2 vUv;
/* RENDERTARGETS: 10 */
layout(location = 0) out vec4 outBloom;
void main() { outBloom = bloomDown(colortex9, vUv); }
