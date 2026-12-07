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

constant spvUnsafeArray<float3, 6> _713 = spvUnsafeArray<float3, 6>({ float3(0.0, 1.0, 0.0), float3(0.0, -1.0, 0.0), float3(1.0, 0.0, 0.0), float3(-1.0, 0.0, 0.0), float3(0.0, 0.0, 1.0), float3(0.0, 0.0, -1.0) });

struct vv_pm_unpack_fs_out
{
    float4 outAlbedo [[color(0)]];
    float4 outNormal [[color(1)]];
    float4 outColor [[color(2)]];
    float4 outSky [[color(3)]];
};

struct vv_pm_unpack_fs_in
{
    float2 vUv [[user(locn0)]];
};

static inline __attribute__((always_inline))
float3 saturate0(thread const float3& x)
{
    return fast::clamp(x, float3(0.0), float3(1.0));
}

static inline __attribute__((always_inline))
float3 toLinear(thread float3& c)
{
    c = fast::max(c, float3(0.0));
    return mix(c / float3(12.9200000762939453125), powr((c + float3(0.054999999701976776123046875)) / float3(1.05499994754791259765625), float3(2.400000095367431640625)), step(float3(0.040449999272823333740234375), c));
}

static inline __attribute__((always_inline))
float sceneLuminance(constant VVUniforms& _119, texture2d<float> colortex7, sampler colortex7Smplr)
{
    float a = colortex7.read(uint2(int2(0)), 0).x;
    return (((_119.frameCounter > 1) && (a > 0.0)) && (a < 1000000.0)) ? a : 1.0;
}

static inline __attribute__((always_inline))
float screenScale(constant VVUniforms& _119, texture2d<float> colortex7, sampler colortex7Smplr)
{
    return fast::clamp(sceneLuminance(_119, colortex7, colortex7Smplr), 0.125, 16.0) / 0.180000007152557373046875;
}

static inline __attribute__((always_inline))
float3 viewAt(thread const float2& uv, thread const float& d, constant VVUniforms& _119)
{
    float4 p = _119.gbufferProjectionInverse * float4((float3(uv, d) * 2.0) - float3(1.0), 1.0);
    return p.xyz / float3(p.w);
}

static inline __attribute__((always_inline))
float3 viewToPlayer(thread const float3& v, constant VVUniforms& _119)
{
    return (float3x3(_119.gbufferModelViewInverse[0].xyz, _119.gbufferModelViewInverse[1].xyz, _119.gbufferModelViewInverse[2].xyz) * v) + _119.gbufferModelViewInverse[3].xyz;
}

static inline __attribute__((always_inline))
float maxOf(thread const float3& c)
{
    return fast::max(c.x, fast::max(c.y, c.z));
}

static inline __attribute__((always_inline))
float3 sunDir(constant VVUniforms& _119)
{
    return fast::normalize(float3x3(_119.gbufferModelViewInverse[0].xyz, _119.gbufferModelViewInverse[1].xyz, _119.gbufferModelViewInverse[2].xyz) * _119.sunPosition);
}

static inline __attribute__((always_inline))
float3 moonDir(constant VVUniforms& _119)
{
    return fast::normalize(float3x3(_119.gbufferModelViewInverse[0].xyz, _119.gbufferModelViewInverse[1].xyz, _119.gbufferModelViewInverse[2].xyz) * _119.moonPosition);
}

static inline __attribute__((always_inline))
float3 skyObjects(thread const float3& added, thread const float3& dir, constant VVUniforms& _119)
{
    float3 param = added;
    float3 _425 = toLinear(param);
    float3 lin = _425;
    if (dot(dir, sunDir(_119)) > 0.939999997615814208984375)
    {
        float3 param_1 = added;
        float disc = step(0.5 * fast::max(1.0 - _119.rainStrength, 0.0500000007450580596923828125), maxOf(param_1));
        return (((lin * disc) * _119.vvSun.xyz) * _119.vvSun.w) * 26.0;
    }
    if (dot(dir, moonDir(_119)) > 0.939999997615814208984375)
    {
        return ((lin * _119.vvMoon.xyz) * fast::max(_119.vvMoon.w, 0.0500000007450580596923828125)) * 11.0;
    }
    return lin * 0.0500000007450580596923828125;
}

static inline __attribute__((always_inline))
int field(thread const float& v)
{
    int m = int(abs(v) + 0.5);
    return ((v < 0.0) ? 2048 : 0) | max((m - 1), 0);
}

static inline __attribute__((always_inline))
float2 screenSize(constant VVUniforms& _119)
{
    return float2(_119.viewWidth, _119.viewHeight);
}

static inline __attribute__((always_inline))
float3 viewOf(thread const int2& p, constant VVUniforms& _119, texture2d<float> depthtex1, sampler depthtex1Smplr)
{
    float2 param = (float2(p) + float2(0.5)) / screenSize(_119);
    float param_1 = depthtex1.read(uint2(p), 0).x;
    return viewAt(param, param_1, _119);
}

static inline __attribute__((always_inline))
float3 depthNormal(thread const int2& p, thread const float3& c, constant VVUniforms& _119, texture2d<float> depthtex1, sampler depthtex1Smplr)
{
    int2 param = p - int2(1, 0);
    float3 l = viewOf(param, _119, depthtex1, depthtex1Smplr);
    int2 param_1 = p + int2(1, 0);
    float3 r = viewOf(param_1, _119, depthtex1, depthtex1Smplr);
    int2 param_2 = p - int2(0, 1);
    float3 d = viewOf(param_2, _119, depthtex1, depthtex1Smplr);
    int2 param_3 = p + int2(0, 1);
    float3 u = viewOf(param_3, _119, depthtex1, depthtex1Smplr);
    float3 _359;
    if (abs(r.z - c.z) < abs(c.z - l.z))
    {
        _359 = r - c;
    }
    else
    {
        _359 = c - l;
    }
    float3 dx = _359;
    float3 _384;
    if (abs(u.z - c.z) < abs(c.z - d.z))
    {
        _384 = u - c;
    }
    else
    {
        _384 = c - d;
    }
    float3 dy = _384;
    float3 n = fast::normalize(cross(dx, dy));
    if (dot(n, c) > 0.0)
    {
        n = -n;
    }
    return fast::normalize(float3x3(_119.gbufferModelViewInverse[0].xyz, _119.gbufferModelViewInverse[1].xyz, _119.gbufferModelViewInverse[2].xyz) * n);
}

static inline __attribute__((always_inline))
float2 octEncode(thread float3& n)
{
    n /= float3((abs(n.x) + abs(n.y)) + abs(n.z));
    float2 p = n.xy;
    if (n.z < 0.0)
    {
        p = (float2(1.0) - abs(p.yx)) * float2((p.x >= 0.0) ? 1.0 : (-1.0), (p.y >= 0.0) ? 1.0 : (-1.0));
    }
    return p;
}

fragment vv_pm_unpack_fs_out vv_pm_unpack_fs(vv_pm_unpack_fs_in in [[stage_in]], constant VVUniforms& _119 [[buffer(0)]], texture2d<float> colortex7 [[texture(0)]], texture2d<float> depthtex1 [[texture(1)]], texture2d<float> pmWorld [[texture(2)]], sampler colortex7Smplr [[sampler(0)]], sampler depthtex1Smplr [[sampler(1)]], sampler pmWorldSmplr [[sampler(2)]], float4 gl_FragCoord [[position]])
{
    vv_pm_unpack_fs_out out = {};
    int2 p = int2(gl_FragCoord.xy);
    float4 w = pmWorld.read(uint2(p), 0);
    float depth = depthtex1.read(uint2(p), 0).x;
    out.outNormal = float4(0.0);
    out.outSky = float4(0.0);
    if (!(w.w < (-0.5)))
    {
        out.outAlbedo = float4(0.0, 0.0, 0.0, float(depth < 1.0));
        float3 param = w.xyz;
        float3 param_1 = saturate0(param);
        float3 _522 = toLinear(param_1);
        out.outColor = float4(_522 * screenScale(_119, colortex7, colortex7Smplr), 1.0);
        if (depth >= 1.0)
        {
            float3 added = fast::max(w.xyz - _119.pmSkyClear.xyz, float3(0.0));
            float2 param_2 = in.vUv;
            float param_3 = 1.0;
            float3 param_4 = viewAt(param_2, param_3, _119);
            float3 param_5 = float3(0.0);
            float3 dir = fast::normalize(viewToPlayer(param_4, _119) - viewToPlayer(param_5, _119));
            float3 param_6 = added;
            if (maxOf(param_6) > 0.0040000001899898052215576171875)
            {
                float3 param_7 = added;
                float3 param_8 = dir;
                out.outSky = float4(skyObjects(param_7, param_8, _119), 1.0);
            }
        }
        return out;
    }
    float param_9 = w.x;
    int r = field(param_9);
    float param_10 = w.y;
    int g = field(param_10);
    float param_11 = w.z;
    int b = field(param_11);
    int a = int((-w.w) + 0.5) - 1;
    float3 albedo = float3(float(r & 255), float(g & 255), float(b & 255)) / float3(255.0);
    int face = (r >> 8) & 7;
    if (face < 6)
    {
        float _624;
        if (face == 0)
        {
            _624 = _119.pmFaceShade.x;
        }
        else
        {
            float _632;
            if (face == 1)
            {
                _632 = _119.pmFaceShade.y;
            }
            else
            {
                float _641;
                if (face >= 4)
                {
                    _641 = _119.pmFaceShade.z;
                }
                else
                {
                    _641 = _119.pmFaceShade.w;
                }
                _632 = _641;
            }
            _624 = _632;
        }
        albedo = fast::min(albedo / float3(fast::max(_624, 0.100000001490116119384765625)), float3(1.0));
    }
    int cls = ((((r >> 11) & 1) | (((g >> 8) & 7) << 1)) | (((b >> 8) & 7) << 4)) | ((a & 1) << 7);
    int sky = (((g >> 11) & 1) | (((b >> 11) & 1) << 1)) | (((a >> 1) & 15) << 2);
    int blk = (a >> 5) & 63;
    float3 _702;
    if (face < 6)
    {
        _702 = _713[face];
    }
    else
    {
        int2 param_12 = p;
        int2 param_13 = p;
        float3 param_14 = viewOf(param_12, _119, depthtex1, depthtex1Smplr);
        _702 = depthNormal(param_13, param_14, _119, depthtex1, depthtex1Smplr);
    }
    float3 normal = _702;
    out.outAlbedo = float4(albedo, 2.0 + float(cls));
    float3 param_15 = normal;
    float2 _738 = octEncode(param_15);
    out.outNormal = float4(_738, float(blk) / 63.0, float(sky) / 63.0);
    out.outColor = float4(0.0, 0.0, 0.0, 1.0);
    return out;
}

