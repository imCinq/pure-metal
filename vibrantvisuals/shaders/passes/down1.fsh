// Pure Metal Vibrant Visuals: the first bloom level from the picture. Glowing surfaces (colortex15) send 8 times more of their light into the bloom, so
// lamps and torches get a halo of their own; that share is evened out against the exposure (to the power 0.75, the same at an exposure factor
// of 2), so a lamp's halo looks alike by day and by night instead of 128 times stronger in the dark.
// shortcut: the local exposure is not divided out (its mean comes from this bloom chain); add it if halos differ between bright and dark spots
#include "/lib/common.glsl"
#include "/lib/exposure.glsl"
uniform sampler2D colortex0;
uniform sampler2D colortex15;
in vec2 vUv;
/* RENDERTARGETS: 9 */
layout(location = 0) out vec4 outBloom;

vec4 tap(vec2 uv, float glowShare) {
    vec3 c = finite(texture(colortex0, uv).rgb);
    float glow = texture(colortex15, uv).r;
    return vec4(c * (1.0 + glowShare * glow), log2(clamp(luminance(c), 0.0009765625, 1048576.0)));
}

void main() {
    float share = 8.0 * pow(2.0 / exposureFactor(), 0.75);
    vec2 h = 3.0 / screenSize();
    outBloom = tap(vUv, share) * 0.5 + (tap(vUv + h, share) + tap(vUv - h, share) + tap(vUv + vec2(h.x, -h.y), share) + tap(vUv + vec2(-h.x, h.y), share)) * 0.125;
}
