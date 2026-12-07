// Pure Metal Vibrant Visuals: bloom level 6 (colortex14) from level 5 (lib/bloom.glsl).
#include "/lib/bloom.glsl"
uniform sampler2D colortex13;
in vec2 vUv;
/* RENDERTARGETS: 14 */
layout(location = 0) out vec4 outBloom;
void main() { outBloom = bloomDown(colortex13, vUv); }
