// Pure Metal Vibrant Visuals: bloom level 2 (colortex10) on the way up: its own light plus level 3 (lib/bloom.glsl).
#include "/lib/bloom.glsl"
uniform sampler2D colortex10;
uniform sampler2D colortex11;
in vec2 vUv;
/* RENDERTARGETS: 10 */
layout(location = 0) out vec4 outBloom;
void main() {
    vec4 own = texture(colortex10, vUv);
    outBloom = vec4(own.rgb + bloomUp(colortex11, vUv), own.a);
}
