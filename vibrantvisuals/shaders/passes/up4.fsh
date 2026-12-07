// Pure Metal Vibrant Visuals: bloom level 4 (colortex12) on the way up: its own light plus level 5 (lib/bloom.glsl).
#include "/lib/bloom.glsl"
uniform sampler2D colortex12;
uniform sampler2D colortex13;
in vec2 vUv;
/* RENDERTARGETS: 12 */
layout(location = 0) out vec4 outBloom;
void main() {
    vec4 own = texture(colortex12, vUv);
    outBloom = vec4(own.rgb + bloomUp(colortex13, vUv), own.a);
}
