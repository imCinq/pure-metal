// Pure Metal Vibrant Visuals: the picture after the translucents. The sun, the moon and the stars go onto the sky; water seen from above gets its
// surface (the key light's highlight, the sky and the screen reflected (reflect.fsh), Fresnel) over what lies under it (absorbed and scattered by the water,
// with caustics on the floor); the sides of water show the vanilla water texture, see-through; the air's volume goes over everything. With the
// camera inside water, lava or powder snow, that medium's fog.
#include "/lib/common.glsl"
#include "/lib/sky.glsl"
#include "/lib/clouds.glsl"
#include "/lib/shadow.glsl"
#include "/lib/water.glsl"
uniform sampler2D colortex0;
uniform sampler2D colortex2;
uniform sampler2D colortex3;
uniform sampler2D colortex4;
uniform sampler2D colortex5;
uniform sampler2D colortex6;
uniform sampler2D colortex8;
uniform sampler2D depthtex0;
uniform sampler2D depthtex1;
in vec2 vUv;
/* RENDERTARGETS: 0 */
layout(location = 0) out vec4 outColor;

float phaseHG(float g, float c) {
    float d = max(1.0 + g * g - 2.0 * g * c, 1e-3);
    return (1.0 - g * g) * INV_4PI / (d * sqrt(d));
}
float ggx(float NdotH, float a2) {
    float t = NdotH * NdotH * (a2 - 1.0) + 1.0;
    return a2 / (t * t * PI);
}
float smithG1(float NdotX, float k) { return NdotX / (NdotX * (1.0 - k) + k + 1e-4); }
vec2 envBrdf(float NdotV, float roughness) {
    vec4 r = roughness * vec4(-1.0, -0.0275, -0.572, 0.022) + vec4(1.0, 0.0425, 1.04, -0.04);
    float a = min(r.x * r.x, exp2(-9.28 * NdotV)) * r.x + r.y;
    return vec2(-1.04, 1.04) * a + r.zw;
}

// the colour of a fog the camera is inside: its tint lit by the sky's and the block light at the camera
vec3 mediumColour(vec3 tint, vec3 skyAtEye) {
    vec3 blockAtEye = blockLight(saturate(float(eyeBrightnessSmooth.x) / 240.0)) * 2.0;
    return max(skyAtEye + blockAtEye, vec3(vvAmbient.w * 6.0)) * tint;
}
vec3 underwaterFog() {
    vec3 tint = vec3(17.0, 101.0, 176.0) / 255.0;
    vec3 fog = mediumColour(tint, tint * maxOf(vvAmbient.rgb));
    // the water's colour by day and at dusk, at that brightness
    vec3 target = vec3(mix(vec2(0.007, 0.21), vec2(0.03, 0.39), smoothstep(-0.05, 0.15, sunDir().y)), 1.0);
    return target * (luminance(fog) / luminance(target));
}

void main() {
    ivec2 p = ivec2(gl_FragCoord.xy);
    vec3 col = texelFetch(colortex0, p, 0).rgb;
    vec4 objects = texelFetch(colortex4, p, 0);
    vec4 vol = texture(colortex8, vUv);
    vec4 water = texelFetch(colortex3, p, 0);
    float opaqueDepth = texelFetch(depthtex1, p, 0).r;
    bool sky = opaqueDepth >= 1.0;
    bool hasWater = water.a > 0.0;
    vec3 eye = viewToPlayer(vec3(0.0));
    vec3 dir = normalize(viewToPlayer(viewAt(vUv, 1.0)) - eye);
    float renderDist = max(far, 16.0);
    float floorDist = sky ? renderDist : length(viewAt(vUv, opaqueDepth));
    #ifndef DIM_END
        if (sky && !hasWater) col += objects.rgb;
    #endif
    bool underwater = isEyeInWater == 1;
    vec3 L = keyDir();

    if (hasWater) {
        float z = water.z;
        float cover = floor(z / 4.0);
        float rest = z - cover * 4.0;
        bool covered = rest >= 2.0;
        float skyLevel = rest - (covered ? 2.0 : 0.0);
        float coverage = cover / 255.0;
        float surfaceDist = water.a;
        vec3 pos = eye + dir * surfaceDist;
        vec3 V = dir;
        int texBlk = waterTexBlk(water);
        vec3 N = waterNormal(water);
        vec3 before = col;
        float NdotV = saturate(dot(N, -V));

        // the key light's visibility at the surface (shared by the light scattered below it and its highlight)
        float thickness;
        float surfaceLit = !underwater && maxOf(vvKey.rgb) > 0.0 ? shadowAt(pos, vec3(0.0, 1.0, 0.0), thickness) : 0.0;
        if (!underwater) {
            // the floor: caustics, then the water between the surface and it absorbs and scatters
            float path = max(min(floorDist, renderDist) - min(surfaceDist, renderDist), 0.0);
            if (!sky) {
                vec3 floorPos = eye + dir * floorDist;
                vec3 floorN = octDecode(texelFetch(colortex2, p, 0).xy);
                col = max(col + texelFetch(colortex5, p, 0).rgb * exp(-path * WATER_MEDIUM) * (causticFactor(floorPos + cameraPosition, floorN) - 1.0), 0.0);
            }
            vec3 inLight = max(eyeSky() * vvAmbient.rgb, vec3(vvAmbient.w)) * INV_4PI + surfaceLit * phaseHG(WATER_G, dot(V, L)) * vvKey.rgb;
            float colourPath = path + WATER_MIN_DEPTH * exp(-path / WATER_MIN_DEPTH);
            float T = exp(-colourPath * WATER_MEDIUM);
            col = (col * T + WATER_ALBEDO * (1.0 - T) * inLight) * exp(-colourPath * WATER_ABSORPTION);
        }

        // the surface: the key light's highlight, the sky (or what the screen shows) reflected
        vec3 spec = vec3(0.0);
        if (!underwater && skyLevel >= 0.5 / 255.0 && maxOf(vvKey.rgb) > 0.0 && L.y > 0.0 && dot(N, L) > 0.0) {
            float vis = min(surfaceLit, cloudShadow(texelCentre(pos, vec3(0.0, 1.0, 0.0)) + cloudCamera(), L));
            vec3 H = normalize(L - V);
            float alpha = WATER_ROUGHNESS * WATER_ROUGHNESS, k = alpha * 0.5;
            float NdotL = dot(N, L);
            float D = ggx(max(dot(N, H), 0.0), alpha * alpha);
            float G = smithG1(NdotV, k) * smithG1(NdotL, k);
            spec = vec3(D * G * waterFresnel(max(dot(-V, H), 0.0)) / (NdotL * NdotV * 4.0 + 1e-4) * NdotL) * vis * vvKey.rgb;
        }
        float skyFade = smoothstep(12.0 / 15.0, 1.0, skyLevel);
        skyFade *= skyFade;
        vec3 ambient = max(skyResponse(skyLevel) * vvAmbient.rgb, vec3(vvAmbient.w));
        spec += (1.0 - skyFade) * waterFresnel(NdotV) * ambient;
        vec3 env;
        if (underwater) {
            env = underwaterFog();
        } else {
            vec3 R = reflect(V, N);
            env = skyRadiance(R) * (skyFade * 0.5);
            // what the screen shows there, weighted, at half resolution (reflect.fsh): four filtered reads, a tent over 3 x 3 of its texels that
            // smooths the march's noise
            vec2 o = 1.0 / screenSize();
            vec4 hit = 0.25 * (texture(colortex6, vUv - o) + texture(colortex6, vUv + o) + texture(colortex6, vUv + vec2(o.x, -o.y))
                + texture(colortex6, vUv + vec2(-o.x, o.y)));
            env = env * (1.0 - hit.a) + hit.rgb;
        }
        vec2 brdf = envBrdf(NdotV, WATER_ROUGHNESS);
        env *= WATER_F0 * brdf.x + brdf.y;
        float fogT = underwater ? 0.0 : fogAmount(surfaceDist);
        vec3 surface = mix(spec, fogColour(V, skyLevel), fogT) + env * (1.0 - fogT);
        if (abs(N.y) < 0.5) {
            // a side (a waterfall, the edge of a flowing stream): the vanilla water texture over what lies behind it, lit like a block face
            vec3 albedo = toLinear(float(texBlk & 31) / 31.0 * WATER_TEXTURE_TINT);
            float lit = maxOf(vvKey.rgb) > 0.0 ? min(shadowAt(pos, N, thickness), cloudShadow(pos + cloudCamera(), L)) : 0.0;
            vec3 light = max(blockLight(float(texBlk >> 5) / 15.0) + skyResponse(skyLevel) * surfaceSkyLight(), vec3(vvAmbient.w))
                       + vvKey.rgb * (max(dot(N, L), 0.0) * lit * INV_PI);
            col = mix(col, albedo * light, WATER_TEXTURE_OPACITY);
        }
        col = surface + col * (1.0 - waterReflectance(NdotV, underwater)) * (1.0 - fogT);
        // the glass, ice or portal in front of the water back on top (its colour is not kept apart: the picture before stands in for it)
        if (covered) col = mix(col, before, coverage);
        floorDist = surfaceDist;
    }

    if (underwater) {
        // the water's own volume (grey extinction, its blue scattered in) and its fog
        float thickness;
        float lit = maxOf(vvKey.rgb) > 0.0 ? shadowAt(eye, vec3(0.0), thickness) : 0.0;
        vec3 inLight = max(eyeSky() * vvAmbient.rgb, vec3(vvAmbient.w)) * INV_4PI + lit * phaseHG(WATER_G, dot(dir, L)) * vvKey.rgb;
        float T = exp(-floorDist * WATER_MEDIUM);
        col = col * T + WATER_ALBEDO * (1.0 - T) * inLight;
        col = mix(col, underwaterFog(), saturate(floorDist / (60.0 * mix(0.25, 1.0, saturate(vvWeather.z)))));
    } else if (isEyeInWater == 2) {
        col = mix(col, toLinear(vec3(153.0, 26.0, 0.0) / 255.0) * 4.0, saturate(floorDist / 0.64 * 1.5));
    } else if (isEyeInWater == 3) {
        col = mix(col, mediumColour(toLinear(vec3(159.0, 187.0, 200.0) / 255.0), vvAmbient.rgb * skyResponse(eyeSky())), saturate(floorDist / 2.0));
    } else {
        col = col * vol.a + vol.rgb;
    }
    outColor = vec4(finite(col), 1.0);
}
