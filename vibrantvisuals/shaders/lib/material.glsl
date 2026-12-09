#ifndef VV_MATERIAL
#define VV_MATERIAL
// The surface of each material class of materials.txt, from the texel's own colour: roughness, subsurface (light through the surface: plants,
// snow, cloth) and emission. Nothing is metallic. A glowing class glows only at the texels that look lit (a torch's flame, not its stick): bright,
// warm or strongly coloured texels, each class with its own test and strength.
#include "/lib/common.glsl"

struct Surface {
    float roughness;
    float sss;
    float emissive;
};

Surface surfaceOf(int cls, vec3 srgb, vec3 normal, vec3 world) {
    float lum = luminance(srgb);
    float mx = maxOf(srgb), mn = min(srgb.r, min(srgb.g, srgb.b));
    float sat = mx > 0.0 ? (mx - mn) / mx : 0.0;
    Surface s = Surface(1.0, 0.0, 0.0);
    // the warm, bright texels of a flame
    float flame = smoothstep(0.55, 0.92, mx) * smoothstep(0.15, 0.4, sat + lum * 0.5);
    // the near-white (or bright and fully saturated) texels of a lamp
    float core = max(smoothstep(0.9, 0.97, mx), smoothstep(0.55, 0.65, mx) * smoothstep(0.9, 0.95, sat));
    float bright = smoothstep(0.25, 0.85, mx);
    switch (cls) {
        case 1: s = Surface(0.8, 1.0, 0.0); break;
        case 2: {
            // cherry and poplar leaves (their own colour, not the biome's green) let less light through
            float own = sat > 0.25 ? (srgb.r > srgb.g && srgb.b > srgb.g ? 0.83 : (srgb.r > srgb.b && srgb.r >= srgb.g ? 0.39 : 1.0)) : 1.0;
            s = Surface(mix(0.85, 0.45, saturate(lum * 1.6)), own, 0.0);
            break;
        }
        case 3: s = Surface(0.72, 0.87, 0.0); break;
        case 4: s = Surface(mix(0.6, 0.22, saturate(lum)), 1.0, 0.0); break;
        case 5: s = Surface(0.05, 0.0, 0.0); break;
        case 6: s = Surface(mix(0.99, 0.71, lum), 1.0, 0.0); break;
        case 7: s.roughness = mix(0.92, 0.72, lum); break;
        case 8: s.roughness = mix(0.62, 0.42, lum); break;
        case 9: s.roughness = 0.95; break;
        case 10: s.roughness = mix(0.95, 0.8, lum); break;
        case 11: s.roughness = mix(0.99, 0.7, lum); break;
        case 12: s.roughness = mix(0.55, 0.22, lum); break;
        case 13: s.roughness = mix(0.88, 0.3, smoothstep(0.25, 0.5, sat) * smoothstep(0.25, 0.45, lum)); break;
        case 14: s.roughness = mix(0.88, 0.15, smoothstep(0.2, 0.45, sat) * smoothstep(0.2, 0.4, lum)); break;
        case 15: s.roughness = mix(0.5, 0.25, lum); break;
        case 16: s = Surface(clamp(0.216 + 0.823 * lum, 0.44, 0.94), 0.5, 0.0); break;
        case 17: s.roughness = normal.y > 0.5 ? mix(0.99, 0.81, lum) : mix(0.86, 0.75, lum); break;
        // glowing classes
        case 20: s = Surface(0.4, 0.0, 1.0); break;
        case 21: s = Surface(0.6, 0.0, bright); break;
        case 22: s = Surface(0.6, 0.0, bright * saturate(0.058 + 0.103 * lum)); break;
        case 23: s = Surface(0.6, 0.0, bright * saturate(0.014 + 0.047 * lum)); break;
        case 24: s = Surface(0.7, 0.0, flame * 0.15); break;
        case 25: s = Surface(0.7, 0.0, flame * saturate(0.49 - 0.385 * lum) * 0.75); break;
        // a lit candle: only its brightest texels (the lit wick and the wax around it), the flame itself is a particle
        case 31: s = Surface(0.7, 0.0, smoothstep(0.85, 0.98, mx) * 0.05); break;
        case 32: s = Surface(0.7, 0.0, flame * 0.15); break;
        case 26: s = Surface(0.6, 0.0, core * 0.23); break;
        case 30: s = Surface(0.6, 0.0, max(core, smoothstep(0.6, 0.7, mx) * smoothstep(0.35, 0.45, srgb.r - srgb.b)) * 0.23); break;
        case 27:
            // lit redstone parts and sculk: the coloured texels only, and the dark teal of a shrieker's swirl
            s.emissive = max(smoothstep(0.45, 0.75, mx) * smoothstep(0.3, 0.55, sat),
                smoothstep(0.18, 0.22, mx) * smoothstep(0.93, 0.97, sat) * smoothstep(-0.04, 0.0, srgb.g - srgb.b) * smoothstep(0.15, 0.2, srgb.g - srgb.r));
            break;
        case 28:
            // the eye of ender in a frame: green over red, and only on the raised eye (the frame's own top has the same greens)
            s.emissive = smoothstep(0.08, 0.16, srgb.g - srgb.r) * smoothstep(0.25, 0.38, mx);
            if (fract(world.y - normal.y * 0.004) < 13.0 / 16.0) s.emissive = 0.0;
            break;
        case 29:
            // the spawner's two magenta eye texels
            s = Surface(mix(0.5, 0.25, lum), 0.0, smoothstep(0.7, 0.85, sat) * smoothstep(0.1, 0.22, min(srgb.r, srgb.b)));
            break;
        default: break;
    }
    return s;
}

// how far a class's glow goes from its texture colour toward white: lanterns and glow berries less orange
float glowWhite(int cls) {
    return cls == 32 ? 0.55 : (cls == 25 ? 0.35 : 0.1);
}

// light a glowing surface gives off (linear), from its albedo and emission
vec3 emission(vec3 albedo, float emissive, float white) {
    return mix(albedo, vec3(luminance(albedo)), white) * (emissive * 321.7);
}

#endif
