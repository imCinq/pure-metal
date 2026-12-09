// Pure Metal Vibrant Visuals: between the deferred and the composite step the world colour holds screen values (deferred.fsh) with the game's
// translucent draws blended over them; this turns the picture back into light. The world alpha says how much of a pixel the translucents cover
// (the deferred pass left 0): the sun, the moon and the stars (colortex4) are dimmed by it.
//
// Clouds: the game draws only their depth. Where that depth lies in the cloud layer, in front of the opaque world and on a cloud cell, the cloud is
// lit here: the sky's light on its faces, and the key light scattered through the cells (a Henyey-Greenstein lobe, dimmed by the cloud the light
// crossed to get there, bright at thin edges), fading into the sky with distance. A cloud hides the sun, the moon and the stars behind it.
#include "/lib/common.glsl"
#include "/lib/exposure.glsl"
#include "/lib/sky.glsl"
#include "/lib/clouds.glsl"
uniform sampler2D colortex0;
uniform sampler2D colortex4;
uniform sampler2D depthtex0;
uniform sampler2D depthtex1;
uniform sampler2D pmDepth;
in vec2 vUv;
/* RENDERTARGETS: 0,4 */
layout(location = 0) out vec4 outColor;
layout(location = 1) out vec4 outSky;

// the cloud face at pixel p: player position (from the game's reverse Z depth, exact at any distance) and normal (the nearest face of the cell,
// turned to the camera); false when the pixel shows no cloud
bool cloudAt(ivec2 p, out vec3 pos, out vec3 normal) {
    float d = texelFetch(pmDepth, p, 0).r;
    if (d <= 0.0 || !cloudsKnown() || texelFetch(depthtex0, p, 0).r >= texelFetch(depthtex1, p, 0).r) return false;
    vec3 ray = viewAt(vUv, 0.5);
    pos = viewToPlayer(ray * (viewZOfGameDepth(d) / ray.z));
    vec3 world = pos + cloudCamera();
    float h = world.y - cloudBottom();
    if (h < -0.25 || h > CLOUD_THICKNESS + 0.25) return false;
    vec2 f = fract(cloudGrid(world.xz) / CLOUD_CELL);
    float dy = min(abs(h), abs(h - CLOUD_THICKNESS));
    vec2 dxz = min(f, 1.0 - f) * CLOUD_CELL;
    vec3 away = vec3(pos.x > 0.0 ? -1.0 : 1.0, pos.y > 0.0 ? -1.0 : 1.0, pos.z > 0.0 ? -1.0 : 1.0);
    normal = dy <= min(dxz.x, dxz.y) ? vec3(0.0, away.y, 0.0) : dxz.x <= dxz.y ? vec3(away.x, 0.0, 0.0) : vec3(0.0, 0.0, away.z);
    // a cell on either side of the face (from inside a cloud the game draws the inner faces)
    return cloudCell(cloudCellAt((world - normal * 0.05).xz)) || cloudCell(cloudCellAt((world + normal * 0.05).xz));
}

vec3 cloudShade(vec3 pos, vec3 normal) {
    float dist = max(length(pos), 1e-5);
    vec3 ray = pos / dist;
    // the faces' shades (top and north / south full, east / west 235, the underside 191 of 255), greyer under rain, dark under thunder
    float face = abs(normal.y) > 0.5 ? (normal.y > 0.0 ? 1.0 : 191.0 / 255.0) : (abs(normal.x) > 0.5 ? 235.0 / 255.0 : 1.0);
    vec3 weather = mix(vec3(1.0), vec3(191.0 / 255.0), rainStrength * 0.95);
    weather = mix(weather, vec3(30.0 / 255.0), thunderStrength * 0.95 * (1.0 - saturate(vvWeather.x)));
    vec3 albedo = toLinear(weather) * face;
    vec3 col = vvAmbient.rgb * albedo;

    vec3 L = keyDir();
    if (maxOf(vvKey.rgb) > 0.0) {
        vec3 inside = pos + cloudCamera() - normal * 0.02;
        float through = cloudPath(inside, ray);
        // the light's way out of the cloud from three points along the view's path through it
        float escape = 0.0;
        for (int i = 0; i < 3; i++) escape += exp(-0.0625 * cloudPath(inside + ray * (through * (float(i) + 0.5) / 3.0), L));
        escape /= 3.0;
        const float G = 0.5, WRAP = 0.307, THIN = 16.0;
        float x = max(1.0 + G * G - 2.0 * G * dot(ray, L), 1e-3);
        float phase = INV_4PI * (1.0 - G * G) / (x * sqrt(x));
        float t1 = saturate(through * 0.5 / THIN), t2 = saturate(through / THIN);
        float rimThin = 1.0 - t1 * t1 * (3.0 - 2.0 * t1);
        float backThin = 1.0 - t2 * t2 * (3.0 - 2.0 * t2);
        float c = dot(normal, L);
        float wrapNorm = 1.0 / ((1.0 + WRAP) * (1.0 + WRAP));
        float front = max(c + WRAP, 0.0) * wrapNorm, back = max(WRAP - c, 0.0) * wrapNorm;
        col += vvKey.rgb * (albedo * INV_PI * (front + back * backThin) + vec3(phase * escape * rimThin));
    }
    // into the sky towards three times the render distance, and in falling snow
    float fade = max(saturate(dist / max(far * 3.0, 256.0) - 0.9), 1.0 - exp(-dist * vvFog.z));
    return mix(col, skyRadiance(ray), fade);
}

void main() {
    ivec2 p = ivec2(gl_FragCoord.xy);
    vec4 c = texelFetch(colortex0, p, 0);
    vec4 s = texelFetch(colortex4, p, 0);
    float cover = saturate(c.a);
    vec3 color = toLinear(finite(c.rgb)) * screenScale();
    vec3 pos, normal;
    bool cloud = cloudAt(p, pos, normal);
    if (cloud) color = mix(color, finite(cloudShade(pos, normal)), 0.9 * (1.0 - cover));
    outColor = vec4(color, 1.0);
    #ifdef DIM_END
        outSky = vec4(0.0);
    #else
        outSky = cloud ? vec4(0.0) : vec4(s.rgb * (1.0 - cover), s.a);
    #endif
}
