// Pure Metal Vibrant Visuals: bloom level 5 (colortex13) on the way up: its own light plus level 6 (lib/bloom.glsl).
#include "/lib/bloom.glsl"
uniform sampler2D colortex13;
uniform sampler2D colortex14;
in vec2 vUv;
/* RENDERTARGETS: 13 */
layout(location = 0) out vec4 outBloom;
void main() {
    vec4 own = texture(colortex13, vUv);
    outBloom = vec4(own.rgb + bloomUp(colortex14, vUv), own.a);
}
