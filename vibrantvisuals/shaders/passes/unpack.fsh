// Pure Metal Vibrant Visuals: the G-buffer from the world colour. The opaque terrain does not light itself: it leaves its albedo, face, material
// class and light levels packed into the RGBA16F world colour, every channel an exact integer, alpha negative (pmVibrantVisualsPack,
// shaders/vibrantvisuals_pack.glsl). Everything else drawn so far (entities, block entities) is the game's own picture, turned into light at the
// current exposure. Sky pixels hold the clear colour plus what the game added to it: the sun, the moon and the stars, which go to colortex4 as
// light (composite lays them on after the clouds). In the End that is its sky texture, which the deferred pass lights.
#include "/lib/common.glsl"
#include "/lib/exposure.glsl"
uniform sampler2D pmWorld;
uniform sampler2D depthtex1;
in vec2 vUv;
/* RENDERTARGETS: 1,2,0,4 */
layout(location = 0) out vec4 outAlbedo;
layout(location = 1) out vec4 outNormal;
layout(location = 2) out vec4 outColor;
layout(location = 3) out vec4 outSky;

// a 12 bit field of R, G or B: the sign is bit 11, |value| - 1 the low 11 bits
int field(float v) {
    int m = int(abs(v) + 0.5);
    return (v < 0.0 ? 2048 : 0) | max(m - 1, 0);
}

vec3 viewOf(ivec2 p) {
    return viewAt((vec2(p) + 0.5) / screenSize(), texelFetch(depthtex1, p, 0).r);
}

// the normal of a face the terrain pass could not name (not axis aligned), from the depth: on each axis the neighbour that continues the surface
vec3 depthNormal(ivec2 p, vec3 c) {
    vec3 l = viewOf(p - ivec2(1, 0)), r = viewOf(p + ivec2(1, 0));
    vec3 d = viewOf(p - ivec2(0, 1)), u = viewOf(p + ivec2(0, 1));
    vec3 dx = abs(r.z - c.z) < abs(c.z - l.z) ? r - c : c - l;
    vec3 dy = abs(u.z - c.z) < abs(c.z - d.z) ? u - c : c - d;
    vec3 n = normalize(cross(dx, dy));
    if (dot(n, c) > 0.0) n = -n;
    return normalize(mat3(gbufferModelViewInverse) * n);
}

// what the game added to a sky pixel, as light: the bright disc of the sun (not its faint ring), the moon, the stars
vec3 skyObjects(vec3 added, vec3 dir) {
    vec3 lin = toLinear(added);
    if (dot(dir, sunDir()) > 0.94) {
        float disc = step(0.5 * max(1.0 - rainStrength, 0.05), maxOf(added));
        return lin * disc * vvSun.rgb * vvSun.w * 26.0;
    }
    if (dot(dir, moonDir()) > 0.94) return lin * vvMoon.rgb * max(vvMoon.w, 0.05) * 11.0;
    return lin * 0.05;
}

void main() {
    ivec2 p = ivec2(gl_FragCoord.xy);
    vec4 w = texelFetch(pmWorld, p, 0);
    float depth = texelFetch(depthtex1, p, 0).r;
    outNormal = vec4(0.0);
    outSky = vec4(0.0);
    if (!(w.a < -0.5)) {
        // not packed terrain: the sky, or a surface the game shaded itself
        outAlbedo = vec4(0.0, 0.0, 0.0, depth < 1.0 ? KIND_FORWARD : KIND_SKY);
        outColor = vec4(toLinear(saturate(w.rgb)) * screenScale(), 1.0);
        if (depth >= 1.0) {
            #ifdef DIM_END
                outSky = vec4(toLinear(saturate(w.rgb)), 1.0);
            #else
                vec3 added = max(w.rgb - pmSkyClear.rgb, 0.0);
                vec3 dir = normalize(viewToPlayer(viewAt(vUv, 1.0)) - viewToPlayer(vec3(0.0)));
                if (maxOf(added) > 0.004) outSky = vec4(skyObjects(added, dir), 1.0);
            #endif
        }
        return;
    }
    int r = field(w.r), g = field(w.g), b = field(w.b);
    int a = int(-w.a + 0.5) - 1;
    vec3 albedo = vec3(r & 255, g & 255, b & 255) / 255.0;
    int face = (r >> 8) & 7;
    // the game's face shade (down 0.5, sides 0.6 / 0.8) is divided out: the lighting shades the faces itself, and the material tests read the
    // texel's own colour
    if (face < 6) albedo = min(albedo / max(face == 0 ? pmFaceShade.x : face == 1 ? pmFaceShade.y : face >= 4 ? pmFaceShade.z : pmFaceShade.w, 0.1), 1.0);
    int cls = ((r >> 11) & 1) | (((g >> 8) & 7) << 1) | (((b >> 8) & 7) << 4) | ((a & 1) << 7);
    int sky = ((g >> 11) & 1) | (((b >> 11) & 1) << 1) | (((a >> 1) & 15) << 2);
    int blk = (a >> 5) & 63;
    vec3 normal = face < 6 ? FACE_NORMALS[face] : depthNormal(p, viewOf(p));
    outAlbedo = vec4(albedo, 2.0 + float(cls));
    outNormal = vec4(octEncode(normal), float(blk) / 63.0, float(sky) / 63.0);
    outColor = vec4(0.0, 0.0, 0.0, 1.0);
}
