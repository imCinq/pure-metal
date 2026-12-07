// Pure Metal Vibrant Visuals: bloom level 3 (colortex11) from level 2 (lib/bloom.glsl).
#include "/lib/bloom.glsl"
uniform sampler2D colortex10;
in vec2 vUv;
/* RENDERTARGETS: 11 */
layout(location = 0) out vec4 outBloom;
void main() { outBloom = bloomDown(colortex10, vUv); }
