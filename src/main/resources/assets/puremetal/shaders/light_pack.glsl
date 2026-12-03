// Shaders phase 2 (P0): packs the interpolated light coordinate into the alpha of an opaque terrain fragment.
// light.x = block light, light.y = sky light, both 0..15 (fractional between the corners of a smoothly lit face).
// Result: alpha = packed / 255 with packed = (sky4 << 3) | block3, bit 7 = 0, so a packed alpha is always below 128/255.
//   block3 = 7 for block light 14 and 15 (emissive), otherwise round(block * 6 / 13) = 0..6.
// A fragment whose alpha is not 1 (resource pack textures with partial alpha in the solid layer) keeps its own alpha, raised to 128/255 when
// it is lower, so it can never be mistaken for packed data: alpha >= 128/255 always means "no light data".
// Only types and operators common to GLSL and MSL are used, so tools/test_shaders_light.m runs this exact text.
float pmPackLightAlpha(float alpha, vec2 light) {
    if (!(alpha >= 0.999)) {
        return max(alpha, 128.0 / 255.0);
    }
    uint block = uint(clamp(light.x + 0.5, 0.0, 15.0));
    uint sky = uint(clamp(light.y + 0.5, 0.0, 15.0));
    uint block3 = block >= 14u ? 7u : (block * 6u + 6u) / 13u;
    return float((sky << 3u) | block3) / 255.0;
}
