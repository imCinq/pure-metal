#ifndef VV_BLOOM
#define VV_BLOOM
// The bloom chain: six levels from half to a 64th of the screen. Going down each level averages five reads of the one above (the centre and four
// diagonal reads three texels out); coming back up each level adds a tent-filtered read of the one below to its own. rgb the light, a the mean
// log2 luminance (kept on the way up: the final pass reads it as the local brightness of the picture).
#include "/lib/common.glsl"

vec4 bloomDown(sampler2D src, vec2 uv) {
    vec2 h = 3.0 / vec2(textureSize(src, 0));
    vec4 acc = texture(src, uv) * 0.5;
    acc += texture(src, uv + vec2(h.x, h.y)) * 0.125;
    acc += texture(src, uv - vec2(h.x, h.y)) * 0.125;
    acc += texture(src, uv + vec2(h.x, -h.y)) * 0.125;
    acc += texture(src, uv + vec2(-h.x, h.y)) * 0.125;
    return acc;
}

vec3 bloomUp(sampler2D lower, vec2 uv) {
    vec2 h = 1.5 / vec2(textureSize(lower, 0));
    vec3 acc = texture(lower, uv).rgb * 4.0;
    acc += (texture(lower, uv + vec2(h.x, 0.0)).rgb + texture(lower, uv - vec2(h.x, 0.0)).rgb
          + texture(lower, uv + vec2(0.0, h.y)).rgb + texture(lower, uv - vec2(0.0, h.y)).rgb) * 2.0;
    acc += texture(lower, uv + h).rgb + texture(lower, uv - h).rgb + texture(lower, uv + vec2(h.x, -h.y)).rgb + texture(lower, uv + vec2(-h.x, h.y)).rgb;
    return acc / 16.0;
}

#endif
