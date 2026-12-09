// Pure Metal Vibrant Visuals: bloom level 4 (colortex12) from level 3 (lib/bloom.glsl).
#include "/lib/bloom.glsl"
uniform sampler2D colortex11;
in vec2 vUv;
/* RENDERTARGETS: 12 */
layout(location = 0) out vec4 outBloom;
void main() { outBloom = bloomDown(colortex11, vUv); }
