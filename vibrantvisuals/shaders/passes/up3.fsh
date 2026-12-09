// Pure Metal Vibrant Visuals: bloom level 3 (colortex11) on the way up: its own light plus level 4 (lib/bloom.glsl).
#include "/lib/bloom.glsl"
uniform sampler2D colortex11;
uniform sampler2D colortex12;
in vec2 vUv;
/* RENDERTARGETS: 11 */
layout(location = 0) out vec4 outBloom;
void main() {
    vec4 own = texture(colortex11, vUv);
    outBloom = vec4(own.rgb + bloomUp(colortex12, vUv), own.a);
}
