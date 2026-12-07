#ifndef VV_WATER
#define VV_WATER
// Water: its surface (the vanilla water texture's relief, see WaterMarkPatch), what it does to light (absorption, scattering, reflection) and
// the caustics it throws on the floor.
#include "/lib/common.glsl"

const vec3 WATER_ABSORPTION = vec3(0.309, 0.0611, 0.0411);   // per block, seen through the surface from above
const float WATER_MEDIUM = 0.112;                           // extinction of the water's own volume (per block)
const vec3 WATER_ALBEDO = vec3(0.0229, 0.254, 0.927);        // its single scattering albedo
const float WATER_G = 0.6;
// shallow water (streams, pools, flowing water) is coloured as if this many blocks deep; deeper water barely changes (a soft max, see scene.fsh)
const float WATER_MIN_DEPTH = 1.5;   // deeper water starts bluer; 3 looked a little too blue
const float WATER_F0 = 0.0629;                              // reflectance of the sky in the surface (head-on)
const float WATER_ROUGHNESS = 0.08;
// the vanilla water texture drawn over the sides of water: its default biome colour (0x3F76E4) and opacity (vanilla's 0.706 x 0.6)
const vec3 WATER_TEXTURE_TINT = vec3(63.0, 118.0, 228.0) / 255.0;
const float WATER_TEXTURE_OPACITY = 0.42;

// colortex3 (water.fsh): x the normal's octahedral x + 4 x (vanilla texture brightness 0..31 + 32 x block light 0..15), y its octahedral y
int waterTexBlk(vec4 water) { return int(floor((water.x + 1.0) / 4.0) + 0.5); }
vec3 waterNormal(vec4 water) { return octDecode(vec2(water.x - 4.0 * floor((water.x + 1.0) / 4.0), water.y)); }

// Schlick with F0 0.02 (n = 1.33)
float waterFresnel(float c) { return 0.02 + 0.98 * pow5(saturate(1.0 - c)); }

// reflected share at the surface; from below past the critical angle everything is reflected
float waterReflectance(float cosView, bool fromBelow) {
    if (!fromBelow) return waterFresnel(cosView);
    float sin2 = 1.0 - cosView * cosView;
    return sin2 > 0.5653 ? 1.0 : waterFresnel(sqrt(1.0 - sin2 * 1.7689));
}

// ---- caustics: thin bright lines, one texel (1/16 block) wide, where the cells of a slowly moving net meet, brightest at the cells' corners;
// stepped in frames like a block texture's animation -------------------------------------------------------------------------------------------
const float CAUSTIC_CELL = 0.375;      // blocks between cell centres (6 texels); 256 cells repeat after 96 blocks
const float CAUSTIC_FRAME = 0.09;      // seconds per frame, 64 frames until the net repeats
const float CAUSTIC_GAIN = 3.1;       // the net's mean is 0.113: the floor keeps about 0.35 of the direct light on average, up to 3.1 on the lines

uint cellHash(vec2 cell) {
    uvec2 q = uvec2(ivec2(mod(cell, 256.0)));
    uint h = (q.x * 1597334677u) ^ (q.y * 3812015801u);
    h *= 0x9E3779B9u;
    h ^= h >> 16u;
    h *= 0x85EBCA6Bu;
    h ^= h >> 13u;
    return h;
}

// the net at p (in cells) in frame f: 1 on a line, more at a corner, 0 inside a cell
float causticNet(vec2 p, float f) {
    vec2 i = floor(p);
    float d1 = 9.0, d2 = 9.0, d3 = 9.0;
    for (int y = -1; y <= 1; y++) {
        for (int x = -1; x <= 1; x++) {
            vec2 c = i + vec2(x, y);
            uint h = cellHash(c), g = h * 0x27D4EB2Du ^ (h >> 15u);
            // a point that circles in its cell (once or twice per 64 frames), so the net stays a net
            vec2 base = vec2(float(h & 255u), float((h >> 8u) & 255u)) * (0.7 / 255.0) + 0.15;
            float a = float((h >> 16u) & 1023u) * (6.2831853 / 1024.0) + f * (6.2831853 / 64.0) * (1.0 + float(g & 1u));
            float r = 0.06 + 0.08 * float((g >> 1u) & 255u) / 255.0;
            float d = length(c + base + r * vec2(cos(a), sin(a)) - p);
            if (d < d1) { d3 = d2; d2 = d1; d1 = d; }
            else if (d < d2) { d3 = d2; d2 = d; }
            else if (d < d3) { d3 = d; }
        }
    }
    float line = 1.0 - smoothstep(0.0, 0.26, d2 - d1);
    float corner = 1.0 - smoothstep(0.0, 0.4, d3 - d1);
    return line * line * (0.3 + 0.7 * corner);
}

// how the floor's direct light changes under the surface at a world point with face normal n: about a third on average (the light is gathered
// into the lines), several times over on the lines, 0 on the sides
float causticFactor(vec3 world, vec3 n) {
    vec2 w = mod(cameraPosition.xz, 96.0) + (world.xz - cameraPosition.xz);
    vec2 texel = (floor(w * 16.0) + 0.5) / 16.0;
    float f = mod(floor(frameTimeCounter / CAUSTIC_FRAME), 64.0);
    return causticNet(texel / CAUSTIC_CELL, f) * CAUSTIC_GAIN * saturate(n.y);
}

#endif
