#pragma clang diagnostic ignored "-Wmissing-prototypes"
#pragma clang diagnostic ignored "-Wmissing-braces"

#include <metal_stdlib>
#include <simd/simd.h>

using namespace metal;

template<typename T, size_t Num>
struct spvUnsafeArray
{
    T elements[Num ? Num : 1];
    
    thread T& operator [] (size_t pos) thread
    {
        return elements[pos];
    }
    constexpr const thread T& operator [] (size_t pos) const thread
    {
        return elements[pos];
    }
    
    device T& operator [] (size_t pos) device
    {
        return elements[pos];
    }
    constexpr const device T& operator [] (size_t pos) const device
    {
        return elements[pos];
    }
    
    constexpr const constant T& operator [] (size_t pos) const constant
    {
        return elements[pos];
    }
    
    threadgroup T& operator [] (size_t pos) threadgroup
    {
        return elements[pos];
    }
    constexpr const threadgroup T& operator [] (size_t pos) const threadgroup
    {
        return elements[pos];
    }
};

// Implementation of the GLSL mod() function, which is slightly different than Metal fmod()
template<typename Tx, typename Ty>
inline Tx mod(Tx x, Ty y)
{
    return x - y * floor(x / y);
}

struct VVUniforms
{
    float4x4 gbufferModelView;
    float4x4 gbufferModelViewInverse;
    float4x4 gbufferProjection;
    float4x4 gbufferProjectionInverse;
    float4 pmDepthParams;
    float4 pmDhDepthParams;
    float4 pmFaceShade;
    float4 pmSkyClear;
    float4 vvAmbient;
    float4 vvFog;
    float4 vvHalo;
    float4 vvHorizon;
    float4 vvKey;
    float4 vvMoon;
    float4 vvShadowOrigin;
    float4 vvShadowParams;
    float4 vvShadowX;
    float4 vvShadowY;
    float4 vvShadowZ;
    float4 vvSun;
    float4 vvWeather;
    float4 vvZenith;
    float3 cameraPosition;
    float3 fogColor;
    float3 moonPosition;
    float3 shadowLightPosition;
    float3 sunPosition;
    int2 eyeBrightnessSmooth;
    float cloudHeight;
    float cloudTime;
    float far;
    int frameCounter;
    float frameTime;
    float frameTimeCounter;
    int heldBlockLightValue;
    int heldBlockLightValue2;
    int isEyeInWater;
    float near;
    float nightVision;
    float rainStrength;
    float thunderStrength;
    float viewHeight;
    float viewWidth;
    int worldTime;
};

constant spvUnsafeArray<float3, 6> _1071 = spvUnsafeArray<float3, 6>({ float3(0.0, 1.0, 0.0), float3(0.0, -1.0, 0.0), float3(1.0, 0.0, 0.0), float3(-1.0, 0.0, 0.0), float3(0.0, 0.0, 1.0), float3(0.0, 0.0, -1.0) });

struct vv_vv_volume_fs_out
{
    float4 outVolume [[color(0)]];
};

struct vv_vv_volume_fs_in
{
    float2 vUv [[user(locn0)]];
};

static inline __attribute__((always_inline))
float2 screenSize(constant VVUniforms& _149)
{
    return float2(_149.viewWidth, _149.viewHeight);
}

static inline __attribute__((always_inline))
float3 viewAt(thread const float2& uv, thread const float& d, constant VVUniforms& _149)
{
    float4 p = _149.gbufferProjectionInverse * float4((float3(uv, d) * 2.0) - float3(1.0), 1.0);
    return p.xyz / float3(p.w);
}

static inline __attribute__((always_inline))
float3 viewToPlayer(thread const float3& v, constant VVUniforms& _149)
{
    return (float3x3(_149.gbufferModelViewInverse[0].xyz, _149.gbufferModelViewInverse[1].xyz, _149.gbufferModelViewInverse[2].xyz) * v) + _149.gbufferModelViewInverse[3].xyz;
}

static inline __attribute__((always_inline))
float3 sunDir(constant VVUniforms& _149)
{
    return fast::normalize(float3x3(_149.gbufferModelViewInverse[0].xyz, _149.gbufferModelViewInverse[1].xyz, _149.gbufferModelViewInverse[2].xyz) * _149.sunPosition);
}

static inline __attribute__((always_inline))
float3 moonDir(constant VVUniforms& _149)
{
    return fast::normalize(float3x3(_149.gbufferModelViewInverse[0].xyz, _149.gbufferModelViewInverse[1].xyz, _149.gbufferModelViewInverse[2].xyz) * _149.moonPosition);
}

static inline __attribute__((always_inline))
float3 keyDir(constant VVUniforms& _149)
{
    float3 _258;
    if (_149.vvKey.w > 0.5)
    {
        _258 = sunDir(_149);
    }
    else
    {
        _258 = moonDir(_149);
    }
    return _258;
}

static inline __attribute__((always_inline))
float phaseHG(thread const float& g, thread const float& c)
{
    float d = fast::max((1.0 + (g * g)) - ((2.0 * g) * c), 0.001000000047497451305389404296875);
    return ((1.0 - (g * g)) * 0.079577468335628509521484375) / (d * sqrt(d));
}

static inline __attribute__((always_inline))
float maxOf(thread const float3& c)
{
    return fast::max(c.x, fast::max(c.y, c.z));
}

static inline __attribute__((always_inline))
float saturate0(thread const float& x)
{
    return fast::clamp(x, 0.0, 1.0);
}

static inline __attribute__((always_inline))
float eyeSky(constant VVUniforms& _149)
{
    float param = float(_149.eyeBrightnessSmooth.y) / 240.0;
    return saturate0(param);
}

static inline __attribute__((always_inline))
float pixelNoise(thread const float2& p)
{
    return fract(52.98291778564453125 * fract(dot(p, float2(0.067110560834407806396484375, 0.005837149918079376220703125))));
}

static inline __attribute__((always_inline))
float fogAmount(thread const float& dist, constant VVUniforms& _149)
{
    float param = (dist - _149.vvFog.x) * _149.vvFog.y;
    return fast::max(saturate0(param), 1.0 - exp((-dist) * _149.vvFog.z));
}

static inline __attribute__((always_inline))
bool shadowsOn(constant VVUniforms& _149, texture2d<float> shadowtex0, sampler shadowtex0Smplr)
{
    bool _445 = _149.vvShadowOrigin.w > 0.5;
    bool _454;
    if (_445)
    {
        _454 = int2(shadowtex0.get_width(), shadowtex0.get_height()).x > 1;
    }
    else
    {
        _454 = _445;
    }
    return _454;
}

static inline __attribute__((always_inline))
float3 texelCentre(thread const float3& p, thread const float3& n, constant VVUniforms& _149)
{
    float3 toCentre = float3(0.03125) - mod(p + mod(_149.cameraPosition, float3(0.0625)), float3(0.0625));
    return (p + toCentre) - (n * dot(toCentre, n));
}

static inline __attribute__((always_inline))
float3 shadowSpace(thread const float3& p, constant VVUniforms& _149)
{
    float3 q = p - _149.vvShadowOrigin.xyz;
    return float3(dot(_149.vvShadowX.xyz, q), dot(_149.vvShadowY.xyz, q), dot(_149.vvShadowZ.xyz, q));
}

static inline __attribute__((always_inline))
float shadowAt(thread float3& p, thread const float3& n, thread float& thickness, constant VVUniforms& _149, texture2d<float> shadowtex0, sampler shadowtex0Smplr)
{
    thickness = 0.0;
    if (!shadowsOn(_149, shadowtex0, shadowtex0Smplr))
    {
        return 1.0;
    }
    float3 L = _149.vvShadowZ.xyz;
    bool surface = dot(n, n) > 0.0;
    float _525;
    if (surface)
    {
        float param = dot(n, L);
        _525 = saturate0(param);
    }
    else
    {
        _525 = 1.0;
    }
    float NdotL = _525;
    if (surface)
    {
        float3 param_1 = p;
        float3 param_2 = n;
        p = texelCentre(param_1, param_2, _149) + (n * (0.0199999995529651641845703125 + (0.0599999986588954925537109375 * (1.0 - NdotL))));
    }
    float3 param_3 = p;
    float3 ls = shadowSpace(param_3, _149);
    float extent = _149.vvShadowParams.x;
    float texel = _149.vvShadowParams.y;
    float res = _149.vvShadowParams.z;
    float edge = fast::max(abs(ls.x), abs(ls.y));
    if (edge >= extent)
    {
        return 1.0;
    }
    float ndl = fast::max(NdotL, 0.100000001490116119384765625);
    float bias0 = 0.0199999995529651641845703125 + ((texel * 0.5) * fast::min(sqrt(1.0 - (ndl * ndl)) / ndl, 4.0));
    float2 P = (((ls.xy / float2(extent)) * 0.5) + float2(0.5)) * res;
    float _610;
    if (surface)
    {
        _610 = 0.015625 / texel;
    }
    else
    {
        _610 = 0.0;
    }
    float r = _610;
    float lit = 0.0;
    float deepest = -1000000015047466219876688855040.0;
    float _638;
    float _648;
    for (int i = 0; i < 4; i++)
    {
        if ((i == 0) || (i == 2))
        {
            _638 = -r;
        }
        else
        {
            _638 = r;
        }
        if (i < 2)
        {
            _648 = -r;
        }
        else
        {
            _648 = r;
        }
        float2 o = float2(_638, _648);
        int2 t = clamp(int2(floor(P + o)), int2(0), int2(int(res)) - int2(1));
        float z = shadowtex0.read(uint2(t), 0).x;
        lit += ((z > (ls.z + bias0)) ? 0.0 : 1.0);
        deepest = fast::max(deepest, z);
    }
    thickness = fast::max(deepest - ls.z, 0.0);
    float _696;
    if (surface)
    {
        _696 = step(1.5, lit);
    }
    else
    {
        _696 = lit * 0.25;
    }
    float v = _696;
    return mix(v, 1.0, smoothstep(extent - 8.0, extent, edge));
}

static inline __attribute__((always_inline))
float3 cloudCamera(constant VVUniforms& _149, texture2d<float> cloudTex, sampler cloudTexSmplr)
{
    float2 period = float2(int2(cloudTex.get_width(), cloudTex.get_height())) * 12.0;
    return float3(mod(_149.cameraPosition.x, period.x), _149.cameraPosition.y, mod(_149.cameraPosition.z, period.y));
}

static inline __attribute__((always_inline))
bool cloudsKnown(constant VVUniforms& _149)
{
    return _149.cloudHeight > 1.0;
}

static inline __attribute__((always_inline))
float cloudBottom(constant VVUniforms& _149)
{
    return _149.cloudHeight;
}

static inline __attribute__((always_inline))
float2 cloudGrid(thread const float2& xz, constant VVUniforms& _149)
{
    return xz + float2(_149.cloudTime, 3.96000003814697265625);
}

static inline __attribute__((always_inline))
int2 cloudCellAt(thread const float2& xz, constant VVUniforms& _149)
{
    float2 param = xz;
    return int2(floor(cloudGrid(param, _149) / float2(12.0)));
}

static inline __attribute__((always_inline))
bool cloudCell(thread const int2& c, texture2d<float> cloudTex, sampler cloudTexSmplr)
{
    int2 n = int2(cloudTex.get_width(), cloudTex.get_height());
    int2 m = c - (n * int2(floor(float2(c) / float2(n))));
    m += (n * int2(m < int2(0)));
    m -= (n * int2(m >= n));
    return cloudTex.read(uint2(m), 0).w >= 0.5;
}

static inline __attribute__((always_inline))
float cloudShadow(thread const float3& world, thread const float3& light, constant VVUniforms& _149, texture2d<float> cloudTex, sampler cloudTexSmplr)
{
    bool _397 = !cloudsKnown(_149);
    bool _405;
    if (!_397)
    {
        _405 = light.y < 0.0199999995529651641845703125;
    }
    else
    {
        _405 = _397;
    }
    if (_405)
    {
        return 1.0;
    }
    float layer = cloudBottom(_149) + 2.0;
    if (world.y > layer)
    {
        return 1.0;
    }
    float2 hit = world.xz + (light.xz * ((layer - world.y) / light.y));
    float2 param = hit;
    int2 param_1 = cloudCellAt(param, _149);
    return cloudCell(param_1, cloudTex, cloudTexSmplr) ? 0.60000002384185791015625 : 1.0;
}

static inline __attribute__((always_inline))
float3 finite(thread const float3& c)
{
    bool _124 = any(isnan(c));
    bool _131;
    if (!_124)
    {
        _131 = any(isinf(c));
    }
    else
    {
        _131 = _124;
    }
    float3 _132;
    if (_131)
    {
        _132 = float3(0.0);
    }
    else
    {
        _132 = fast::clamp(c, float3(0.0), float3(65000.0));
    }
    return _132;
}

fragment vv_vv_volume_fs_out vv_vv_volume_fs(vv_vv_volume_fs_in in [[stage_in]], constant VVUniforms& _149 [[buffer(0)]], texture2d<float> colortex2 [[texture(0)]], texture2d<float> colortex3 [[texture(1)]], texture2d<float> depthtex0 [[texture(2)]], texture2d<float> depthtex1 [[texture(3)]], texture2d<float> shadowtex0 [[texture(4)]], texture2d<float> cloudTex [[texture(5)]], sampler colortex2Smplr [[sampler(0)]], sampler colortex3Smplr [[sampler(1)]], sampler depthtex0Smplr [[sampler(2)]], sampler depthtex1Smplr [[sampler(3)]], sampler shadowtex0Smplr [[sampler(4)]], sampler cloudTexSmplr [[sampler(5)]], float4 gl_FragCoord [[position]])
{
    vv_vv_volume_fs_out out = {};
    out.outVolume = float4(0.0, 0.0, 0.0, 1.0);
    if (_149.isEyeInWater != 0)
    {
        return out;
    }
    int2 p = int2(in.vUv * screenSize(_149));
    float opaqueDepth = depthtex1.read(uint2(p), 0).x;
    bool sky = opaqueDepth >= 1.0;
    float _771;
    if (sky)
    {
        _771 = 250.0;
    }
    else
    {
        float2 param = in.vUv;
        float param_1 = opaqueDepth;
        _771 = fast::min(length(viewAt(param, param_1, _149)), 250.0);
    }
    float limit = _771;
    if (colortex3.read(uint2(p), 0).w > 0.5)
    {
        float2 param_2 = in.vUv;
        float param_3 = depthtex0.read(uint2(p), 0).x;
        limit = fast::min(limit, length(viewAt(param_2, param_3, _149)));
    }
    float _808;
    if (sky)
    {
        _808 = 1.0;
    }
    else
    {
        _808 = colortex2.read(uint2(p), 0).w;
    }
    float behindSky = _808;
    float2 param_4 = in.vUv;
    float param_5 = 1.0;
    float3 param_6 = viewAt(param_4, param_5, _149);
    float3 param_7 = float3(0.0);
    float3 dir = fast::normalize(viewToPlayer(param_6, _149) - viewToPlayer(param_7, _149));
    float3 param_8 = float3(0.0);
    float3 origin = viewToPlayer(param_8, _149);
    float3 L = keyDir(_149);
    float param_9 = 0.75;
    float param_10 = dot(dir, L);
    float keyPhase = phaseHG(param_9, param_10);
    float3 param_11 = _149.vvKey.xyz;
    bool keyOn = maxOf(param_11) > 0.0;
    float eye = eyeSky(_149);
    float _857;
    if (_149.vvShadowParams.x > 0.0)
    {
        _857 = _149.vvShadowParams.x;
    }
    else
    {
        _857 = 96.0;
    }
    float near = fast::min(limit, _857);
    int tail = (limit > near) ? 2 : 0;
    float2 param_12 = gl_FragCoord.xy;
    float jitter = pixelNoise(param_12);
    float4 acc = float4(0.0, 0.0, 0.0, 1.0);
    float start = 0.0;
    float _902;
    float param_17;
    for (int i = 0; i < (10 + tail); i++)
    {
        bool shadowed = i < 10;
        float t = float(i + 1) / 10.0;
        if (shadowed)
        {
            _902 = (near * t) * (0.550000011920928955078125 + (0.449999988079071044921875 * t));
        }
        else
        {
            _902 = mix(near, limit, 0.5 * float((i + 1) - 10));
        }
        float end = _902;
        float len = end - start;
        float mid = 0.5 * (start + end);
        float param_13 = mid;
        float sigma = 0.001000000047497451305389404296875 * (1.0 - fogAmount(param_13, _149));
        if ((sigma > 0.0) && (len > 0.0))
        {
            float param_14 = mid / fast::max(limit, 0.001000000047497451305389404296875);
            float skyVis = mix(eye, behindSky, saturate0(param_14));
            float3 light = fast::max(_149.vvAmbient.xyz * skyVis, float3(_149.vvAmbient.w)) * 0.079577468335628509521484375;
            if (keyOn && (skyVis > 9.9999997473787516355514526367188e-05))
            {
                float visible = 1.0;
                if (shadowed)
                {
                    float3 probe = origin + (dir * mix(start, end, fract(jitter + (float(i) * 0.61803400516510009765625))));
                    float3 param_15 = probe;
                    float3 param_16 = float3(0.0);
                    float _999 = shadowAt(param_15, param_16, param_17, _149, shadowtex0, shadowtex0Smplr);
                    float thickness = param_17;
                    float3 param_18 = probe + cloudCamera(_149, cloudTex, cloudTexSmplr);
                    float3 param_19 = L;
                    visible = fast::min(_999, cloudShadow(param_18, param_19, _149, cloudTex, cloudTexSmplr));
                }
                light += (_149.vvKey.xyz * (visible * keyPhase));
            }
            float T = exp((-len) * sigma);
            float _1025 = acc.w;
            float4 _1031 = acc;
            float3 _1033 = _1031.xyz + (light * (_1025 * (1.0 - T)));
            acc.x = _1033.x;
            acc.y = _1033.y;
            acc.z = _1033.z;
            acc.w *= T;
        }
        start = end;
    }
    float3 param_20 = acc.xyz;
    float param_21 = acc.w;
    out.outVolume = float4(finite(param_20), saturate0(param_21));
    return out;
}

