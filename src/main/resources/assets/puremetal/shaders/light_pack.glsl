// Shaders phase 2 (P0): packs the interpolated light coordinate into the alpha of an opaque terrain fragment.
// light.x = block light, light.y = sky light, both 0..15 (fractional between the corners of a smoothly lit face).
// Result: alpha = packed / 255 with packed = (sky4 << 3) | block3, bit 7 = 0, so a packed alpha is always below 128/255.
//   block3 = 7 for block light 14 and 15, otherwise round(block * 6 / 13) = 0..6. With 7 the sky bits hold round(sky * 7 / 15) and, lowest, 1 for block
//   light 15: only a light source itself has that on its whole face, the ground next to one averages its corners to 14 (two sources side by side: 14.5).
// Every fragment that reaches this call (the opaque terrain stage, after the cutout discard) is packed whatever its own alpha is: mipmapped cutout
// textures (leaves, grass, flowers) have averaged alpha in [cutoff, 1) for texels that survive the discard, and those pixels need light data too.
// The fragment's own alpha is dropped; P1 restores alpha 1.0, which is what stock holds for nearly every opaque pixel (partial alpha in the solid
// layer is a documented limitation, see docs/SHADERS.md). The alpha argument stays so the call site and the shape of the patch do not change.
// Only types and operators common to GLSL and MSL are used, so tools/test_shaders_light.m runs this exact text.
float pmPackLightAlpha(float alpha, vec2 light) {
    uint block = uint(clamp(light.x + 0.5, 0.0, 15.0));
    uint sky = uint(clamp(light.y + 0.5, 0.0, 15.0));
    uint block3 = block >= 14u ? 7u : (block * 6u + 6u) / 13u;
    if (block3 == 7u) sky = ((sky * 7u + 7u) / 15u) * 2u + (light.x > 14.75 ? 1u : 0u);
    return float((sky << 3u) | block3) / 255.0;
}
