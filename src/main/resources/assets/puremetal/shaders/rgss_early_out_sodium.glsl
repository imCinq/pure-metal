// Bit-identical two-sided early-out for Sodium's sampleRGSS. Specialization constant 77 selects it (off = stock path).
layout(constant_id = 77) const bool PM_RGSS_EARLY_OUT = true;
vec4 pmSampleRGSS(sampler2D source, vec2 uv, vec2 pixelSize) {
    if (!PM_RGSS_EARLY_OUT) return sampleRGSS(source, uv, pixelSize);
    vec2 du = dFdx(uv);
    vec2 dv = dFdy(uv);
    vec2 du2 = du * du;
    vec2 dv2 = dv * dv;
    vec2 texelScreenSize2 = du2 + dv2;
    float maxTexelSize2 = max(texelScreenSize2.x, texelScreenSize2.y);
    float minPixelSize = min(pixelSize.x, pixelSize.y);
    float minPixelSize2 = minPixelSize * minPixelSize;
    // mix(a, b, 0.0) == a exactly, so the four supersampling taps are skipped when maxTexelSize <= minPixelSize.
    if (maxTexelSize2 <= minPixelSize2) {
        return sampleNearest(source, uv, pixelSize, du, dv, sqrt(texelScreenSize2));
    }
    float duLength = sqrt(du2.x + du2.y);
    float dvLength = sqrt(dv2.x + dv2.y);
    float minDerivative = min(duLength, dvLength);
    float maxDerivative = max(duLength, dvLength);
    float effectiveDerivative = sqrt(minDerivative * maxDerivative);
    float mipLevelExact = max(0.0, log2(effectiveDerivative / minPixelSize));
    const vec2 offsets[4] = vec2[](
    vec2(0.125, 0.375),
    vec2(-0.125, -0.375),
    vec2(0.375, -0.125),
    vec2(-0.375, 0.125)
    );
    vec4 rgssColor = vec4(0.0);
    for (int i = 0; i < 4; ++i) {
        vec2 sampleUV = uv + offsets[i] * pixelSize;
        rgssColor += textureLod(source, sampleUV, mipLevelExact);
    }
    rgssColor *= 0.25;
    // mix(a, b, 1.0) == b exactly, so sampleNearest and smoothstep are skipped when maxTexelSize >= 2 * minPixelSize.
    if (maxTexelSize2 >= 4.0 * minPixelSize2) return rgssColor;
    vec2 texelScreenSize = sqrt(texelScreenSize2);
    float maxTexelSize = max(texelScreenSize.x, texelScreenSize.y);
    float transitionStart = minPixelSize * 1.0;
    float transitionEnd = minPixelSize * 2.0;
    float blendFactor = smoothstep(transitionStart, transitionEnd, maxTexelSize);
    vec4 nearestColor = sampleNearest(source, uv, pixelSize, du, dv, texelScreenSize);
    return mix(nearestColor, rgssColor, blendFactor);
}
