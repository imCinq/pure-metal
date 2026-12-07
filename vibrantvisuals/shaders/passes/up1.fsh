// Pure Metal Vibrant Visuals: bloom level 1 (colortex9) on the way up: its own light plus level 2 (lib/bloom.glsl).
#include "/lib/bloom.glsl"
uniform sampler2D colortex9;
uniform sampler2D colortex10;
in vec2 vUv;
/* RENDERTARGETS: 9 */
layout(location = 0) out vec4 outBloom;
void main() {
    vec4 own = texture(colortex9, vUv);
    outBloom = vec4(own.rgb + bloomUp(colortex10, vUv), own.a);
}
