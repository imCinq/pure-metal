// Pure Metal Vibrant Visuals: bloom level 5 (colortex13) from level 4 (lib/bloom.glsl).
#include "/lib/bloom.glsl"
uniform sampler2D colortex12;
in vec2 vUv;
/* RENDERTARGETS: 13 */
layout(location = 0) out vec4 outBloom;
void main() { outBloom = bloomDown(colortex12, vUv); }
