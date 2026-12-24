// Shaders phase 2 (P0): packs the interpolated light coordinate into the alpha of an opaque terrain fragment.
// light.x = block light, light.y = sky light, both 0..15 (fractional between the corners of a smoothly lit face).
// Result: alpha = packed / 255 with packed = (sky4 << 3) | block3, bit 7 = 0, so a packed alpha is always below 128/255.
//   block3 = 7 (emissive) from PM_EMISSIVE_MIN, otherwise round(block * 6 / 13) capped at 6. With 7 the sky bits hold round(sky * 7 / 15) and, lowest,
//   1 for block light 15 (bloom checks the position of the 14s: cutout plants beside a fire are no source).
// Emissive is a guess from the light level. Torches emit 14, but the ground around fire or a lantern also reaches 14: torches are cutout and ground is
// not, so only cutout programs count 14; solid ones need 15 (lava, glowstone and the other full-block lights).
// Every fragment that reaches this call (the opaque terrain stage, after the cutout discard) is packed whatever its own alpha is: mipmapped cutout
// textures (leaves, grass, flowers) have averaged alpha in [cutoff, 1) for texels that survive the discard, and those pixels need light data too.
// The fragment's own alpha is dropped; P1 restores alpha 1.0, which is what stock holds for nearly every opaque pixel (partial alpha in the solid
// layer is a documented limitation, see docs/SHADERS.md). The alpha argument stays so the call site and the shape of the patch do not change.
// Only types and operators common to GLSL and MSL are used, so tools/test_shaders_light.m runs this exact text.
#ifdef ALPHA_CUTOUT
#define PM_EMISSIVE_MIN 13.5
#else
#define PM_EMISSIVE_MIN 14.5
#endif
float pmPackLightAlpha(float alpha, vec2 light) {
    uint block = uint(clamp(light.x + 0.5, 0.0, 15.0));
    uint sky = uint(clamp(light.y + 0.5, 0.0, 15.0));
    uint block3 = light.x >= PM_EMISSIVE_MIN ? 7u : min((block * 6u + 6u) / 13u, 6u);
    if (block3 == 7u) sky = ((sky * 7u + 7u) / 15u) * 2u + (light.x > 14.75 ? 1u : 0u);
    return float((sky << 3u) | block3) / 255.0;
}
