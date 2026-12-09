// Pure Metal Vibrant Visuals: light to screen. Bloom; local exposure (dark parts of the picture a little brighter, bright ones a little darker,
// from the bloom chain's local mean luminance); contrast and saturation around the adapted luminance; exposure (mid grey for the adapted
// luminance); the tone curve; display gamma; a dither against banding.
//  tone curve  on the brightest channel, peak / (0.99726 peak + 1.36752) with the hue kept and bright colours drawn to white (overworld); the
//              Nether and the End take a gentler filmic curve with a contrast of 1.25 and a white point of 16
#include "/lib/common.glsl"
#include "/lib/exposure.glsl"
uniform sampler2D colortex0;
uniform sampler2D colortex9;
uniform sampler2D colortex12;
uniform sampler2D colortex14;
in vec2 vUv;
layout(location = 0) out vec4 outColor;

vec3 toneOverworld(vec3 x) {
    float peak = max(maxOf(x), 1e-6);
    vec3 ratio = max(x, 0.0) / peak;
    float mapped = peak / (0.99726 * peak + 1.36752);
    ratio = pow(max(ratio, 1e-6), vec3(1.0 / 8.0));
    ratio = mix(ratio, vec3(1.0), pow(max(mapped, 0.0), 25.0));
    return mapped * pow(ratio, vec3(8.0));
}

// a curve through mid grey 0.18 -> 0.18 with contrast a and white point W: peak^a / (b peak^a + c), the same hue handling with a softer pull
vec3 toneOther(vec3 x) {
    const float a = 1.25, W = 16.0, mid = 0.18;
    float m = pow(mid, a), H = pow(W, a);
    float b = (H * mid - m) / ((H - m) * mid);
    float c = (H * m - H * m * mid) / ((H - m) * mid);
    float peak = max(maxOf(x), 1e-6);
    vec3 ratio = max(x, 0.0) / peak;
    float pa = pow(peak, a);
    float mapped = pa / (b * pa + c);
    const float s = 20.0;
    ratio = pow(max(ratio, 1e-6), vec3(1.0 / s));
    ratio = mix(ratio, vec3(1.0), pow(saturate(mapped), 4.0));
    return mapped * pow(ratio, vec3(s));
}

void main() {
    vec3 col = finite(texelFetch(colortex0, ivec2(gl_FragCoord.xy), 0).rgb);
    vec2 tap = 1.5 / vec2(textureSize(colortex9, 0));
    vec3 bloom = texture(colortex9, vUv + tap).rgb + texture(colortex9, vUv - tap).rgb + texture(colortex9, vUv + vec2(tap.x, -tap.y)).rgb
               + texture(colortex9, vUv + vec2(-tap.x, tap.y)).rgb;
    col += bloom * (0.25 * 0.02);

    float raw = sceneLuminance(), avg = exposureAverage();
    #if defined DIM_NETHER || defined DIM_END
        const float localKeep = 0.5;
    #else
        const float localKeep = 0.75;
    #endif
    // local exposure against the metered level: a quarter (Nether, End: half) of the difference evened out
    float local = mix(texture(colortex14, vUv).a, texture(colortex12, vUv).a, 0.4);
    col *= exp2((log2(clamp(raw, 0.0009765625, 1048576.0)) - local) * (1.0 - localKeep));

    col = pow(max(col, 0.0) / avg, vec3(1.15)) * avg;
    col = max(mix(vec3(luminance(col)), col, 1.05), 0.0);
    vec3 x = col * exposureFactor();
    #if defined DIM_NETHER || defined DIM_END
        vec3 display = pow(max(toneOther(x), 0.0), vec3(1.0 / 2.2));
    #else
        vec3 display = pow(max(toneOverworld(x), 0.0), vec3(1.0 / (2.2 * 0.88)));
    #endif
    // a triangular dither of one level before the 8 bit output
    vec2 q = gl_FragCoord.xy + float(frameCounter % 64) * vec2(5.588238, 3.15);
    display += (pixelNoise(q) + pixelNoise(q + vec2(17.0, 31.0)) - 1.0) / 255.0;
    outColor = vec4(saturate(display), 1.0);
}
