// Pure Metal's shortcut around the terrain supersampling in Sodium's shader: same pixels, fewer texture reads.
// It calls the functions of the installed Sodium where it can. Specialization constant 77 selects it (off = stock path).
layout(constant_id = 77) const bool PM_RGSS_EARLY_OUT = true;

vec4 pmSampleTap(sampler2D atlas, vec2 uv, vec2 texel, float lod, vec2 shift) {
    return textureLod(atlas, uv + shift * texel, lod);
}

vec4 pmSampleRGSS(sampler2D atlas, vec2 uv, vec2 texel) {
    if (!PM_RGSS_EARLY_OUT) return sampleRGSS(atlas, uv, texel);

    vec2 stepX = dFdx(uv), stepY = dFdy(uv);
    vec2 squareX = stepX * stepX, squareY = stepY * stepY;
    vec2 area = squareX + squareY; // squared size of one screen pixel on the atlas, per axis
    float widest = max(area.x, area.y);
    float side = min(texel.x, texel.y);
    float limit = side * side;

    // Close up (a pixel is no wider than a texel) only the sharp sample has any weight.
    if (widest <= limit) return sampleNearest(atlas, uv, texel, stepX, stepY, sqrt(area));

    float spanX = sqrt(squareX.x + squareX.y), spanY = sqrt(squareY.x + squareY.y);
    float lod = max(0.0, log2(sqrt(min(spanX, spanY) * max(spanX, spanY)) / side));
    // The order of the sum is fixed: another order could round differently.
    vec4 soft = pmSampleTap(atlas, uv, texel, lod, vec2(0.125, 0.375));
    soft += pmSampleTap(atlas, uv, texel, lod, vec2(-0.125, -0.375));
    soft += pmSampleTap(atlas, uv, texel, lod, vec2(0.375, -0.125));
    soft += pmSampleTap(atlas, uv, texel, lod, vec2(-0.375, 0.125));
    soft *= 0.25;

    // Far away (a pixel spans two texels or more) only the supersampled color has any weight.
    if (widest >= 4.0 * limit) return soft;

    vec2 size = sqrt(area);
    return mix(sampleNearest(atlas, uv, texel, stepX, stepY, size), soft, smoothstep(side, side * 2.0, max(size.x, size.y)));
}
