#ifndef VV_CLOUDS
#define VV_CLOUDS
// The game's cloud layer: cells of 12 x 12 blocks, 4 thick, one texel of the game's cloud texture each (cloudTex, repeating), scrolling along +x
// by cloudTime and shifted 3.96 blocks along z (Minecraft 26.3's cloud renderer). The game draws only the cloud's depth; the rescale pass lights
// it here, and the same cells cast the cloud shadows.
#include "/lib/common.glsl"
uniform sampler2D cloudTex;

const float CLOUD_CELL = 12.0, CLOUD_THICKNESS = 4.0, CLOUD_Z_SHIFT = 3.96;

bool cloudsKnown() { return cloudHeight > 1.0; }
float cloudBottom() { return cloudHeight; }

// the camera brought into one repeat of the pattern (keeps the cell positions exact in 32 bit far from the origin)
vec3 cloudCamera() {
    vec2 period = vec2(textureSize(cloudTex, 0)) * CLOUD_CELL;
    return vec3(mod(cameraPosition.x, period.x), cameraPosition.y, mod(cameraPosition.z, period.y));
}
vec2 cloudGrid(vec2 xz) { return xz + vec2(cloudTime, CLOUD_Z_SHIFT); }
ivec2 cloudCellAt(vec2 xz) { return ivec2(floor(cloudGrid(xz) / CLOUD_CELL)); }

bool cloudCell(ivec2 c) {
    ivec2 n = textureSize(cloudTex, 0);
    // c mod n without the integer division (many times slower on the GPU): the float quotient may be one off, the two corrections set it right
    ivec2 m = c - n * ivec2(floor(vec2(c) / vec2(n)));
    m += n * ivec2(lessThan(m, ivec2(0)));
    m -= n * ivec2(greaterThanEqual(m, n));
    return texelFetch(cloudTex, m, 0).a >= 0.5;
}

// how far a ray from p (inside the layer) runs through cloud cells along d before it leaves them (at most 96 blocks)
float cloudPath(vec3 p, vec3 d) {
    float bottom = cloudBottom(), top = bottom + CLOUD_THICKNESS;
    float exitY = d.y > 1e-4 ? (top - p.y) / d.y : d.y < -1e-4 ? (bottom - p.y) / d.y : 1e9;
    float limit = min(max(exitY, 0.0), 96.0);
    vec2 g = cloudGrid(p.xz) / CLOUD_CELL;
    ivec2 cell = ivec2(floor(g));
    vec2 dir = d.xz / CLOUD_CELL;
    vec2 stepSign = vec2(dir.x >= 0.0 ? 1.0 : -1.0, dir.y >= 0.0 ? 1.0 : -1.0);
    vec2 inv = 1.0 / max(abs(dir), vec2(1e-6));
    vec2 next = (stepSign * (vec2(cell) - g) + max(stepSign, 0.0)) * inv;
    float t = 0.0;
    for (int i = 0; i < 12; i++) {
        if (!cloudCell(cell)) return t;
        float edge = min(next.x, next.y);
        if (edge >= limit) return limit;
        t = edge;
        if (next.x < next.y) { cell.x += int(stepSign.x); next.x += inv.x; }
        else { cell.y += int(stepSign.y); next.y += inv.y; }
    }
    return min(t, limit);
}

// the clouds' shadow at a world point (cloud-camera based, see cloudCamera) along the light: 0.6 under a cell, 1 elsewhere; the receiver is
// read at one point, so the edge is as sharp as the other shadows
float cloudShadow(vec3 world, vec3 light) {
    if (!cloudsKnown() || light.y < 0.02) return 1.0;
    float layer = cloudBottom() + CLOUD_THICKNESS * 0.5;
    if (world.y > layer) return 1.0;
    vec2 hit = world.xz + light.xz * ((layer - world.y) / light.y);
    return cloudCell(cloudCellAt(hit)) ? 0.6 : 1.0;
}

#endif
