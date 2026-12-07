// Pure Metal Vibrant Visuals: the eye's adaptation. 16 x 12 samples of the picture go into a histogram of log luminance, weighted toward the middle
// of the screen; the mean of its brightest fifth is the target, which the stored value approaches over about a second (in log terms). Written to
// texel (0, 0).r of colortex7 (2 x 2, kept from frame to frame).
#include "/lib/common.glsl"
#include "/lib/exposure.glsl"
uniform sampler2D colortex0;
in vec2 vUv;
/* RENDERTARGETS: 7 */
layout(location = 0) out vec4 outExposure;

const float LOG_MIN = -3.0, LOG_RANGE = 20.0;
const int BINS = 64;

void main() {
    if (ivec2(gl_FragCoord.xy) != ivec2(0)) {
        outExposure = vec4(0.0);
        return;
    }
    #if defined DIM_NETHER || defined DIM_END
        const float CENTRE = 1.0;
    #else
        const float CENTRE = 25.0;
    #endif
    float bins[BINS];
    for (int i = 0; i < BINS; i++) bins[i] = 0.0;
    float total = 0.0;
    for (int y = 0; y < 12; y++) {
        // a row's 16 reads first, so they are in flight together (one thread does all of this: waiting on each read in turn was most of its time)
        vec3 row[16];
        for (int x = 0; x < 16; x++) row[x] = texture(colortex0, (vec2(x, y) + 0.5) / vec2(16.0, 12.0)).rgb;
        for (int x = 0; x < 16; x++) {
            vec2 uv = (vec2(x, y) + 0.5) / vec2(16.0, 12.0);
            float lum = luminance(finite(row[x]));
            if (lum < 0.00095) continue;
            int bin = min(int(saturate((log2(lum) - LOG_MIN) / LOG_RANGE) * float(BINS)), BINS - 1);
            vec2 o = uv - 0.5;
            float w = exp(-dot(o, o) * CENTRE);
            bins[bin] += w;
            total += w;
        }
    }
    // the mean bin of the brightest fifth
    float below = 0.0, sum = 0.0, weight = 0.0;
    for (int i = 0; i < BINS; i++) {
        float from = max(total * 0.8, below);
        below += bins[i];
        float part = max(0.0, min(total, below) - from);
        sum += part * (float(i) + 0.5);
        weight += part;
    }
    float previous = sceneLuminance();
    float result = previous;
    if (weight > 1e-6) {
        float target = LOG_MIN + sum / weight * (LOG_RANGE / float(BINS));
        float last = log2(max(previous, 0.00095));
        float blend = 1.0 - exp(-clamp(frameTime, 0.0, 1.0));
        result = exp2(frameCounter > 1 ? mix(last, target, blend) : target);
    }
    outExposure = vec4(result, 0.0, 0.0, 1.0);
}
