#ifndef VV_EXPOSURE
#define VV_EXPOSURE
// The eye's adaptation: colortex7 texel (0, 0).r holds the scene's metered luminance (exposure.fsh, adapted over time). A pass that reads it
// declares colortex7.
#include "/lib/common.glsl"
uniform sampler2D colortex7;

float sceneLuminance() {
    float a = texelFetch(colortex7, ivec2(0), 0).r;
    return frameCounter > 1 && a > 0.0 && a < 1.0e6 ? a : 1.0;
}

// the light that shows as 1 on screen at the current exposure: the deferred pass writes light / screenScale() into the game's world colour, so
// the game's translucent draws blend over it in their own screen terms, and the rescale pass multiplies it back
float screenScale() { return clamp(sceneLuminance(), 0.125, 16.0) / 0.18; }

// the luminance the picture is exposed for: the metered one within the eye's range (the Nether and the End a narrower, brighter one)
float exposureAverage() {
    #if defined DIM_NETHER || defined DIM_END
        return clamp(sceneLuminance(), 0.125, 16.0);
    #else
        return clamp(sceneLuminance(), 0.015625, 2.0);
    #endif
}

// light to display: mid grey for that luminance, a stop brighter in the Nether, the End and powder snow
float exposureFactor() {
    #if defined DIM_NETHER || defined DIM_END
        float ev = 1.0;
    #else
        float ev = isEyeInWater == 3 ? 1.0 : 0.0;
    #endif
    return 0.18 / exposureAverage() * exp2(ev);
}

#endif
