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

constant spvUnsafeArray<float3, 6> _317 = spvUnsafeArray<float3, 6>({ float3(0.0, 1.0, 0.0), float3(0.0, -1.0, 0.0), float3(1.0, 0.0, 0.0), float3(-1.0, 0.0, 0.0), float3(0.0, 0.0, 1.0), float3(0.0, 0.0, -1.0) });

struct vv_pm_water_fs_out
{
    float4 outWater [[color(0)]];
};

struct vv_pm_water_fs_in
{
    float2 vUv [[user(locn0)]];
};

static inline __attribute__((always_inline))
float saturate0(thread const float& x)
{
    return fast::clamp(x, 0.0, 1.0);
}

static inline __attribute__((always_inline))
float viewZOfGameDepth(thread const float& d, constant VVUniforms& _49)
{
    return (-_49.pmDepthParams.y) / (d + _49.pmDepthParams.x);
}

static inline __attribute__((always_inline))
float glDepthOfViewZ(thread const float& z, constant VVUniforms& _49)
{
    float n = _49.pmDepthParams.z;
    float f = _49.pmDepthParams.w;
    return fast::clamp((((((f + n) * z) + ((2.0 * f) * n)) / ((f - n) * z)) * 0.5) + 0.5, 0.0, 0.999999940395355224609375);
}

static inline __attribute__((always_inline))
float3 viewAt(thread const float2& uv, thread const float& d, constant VVUniforms& _49)
{
    float4 p = _49.gbufferProjectionInverse * float4((float3(uv, d) * 2.0) - float3(1.0), 1.0);
    return p.xyz / float3(p.w);
}

static inline __attribute__((always_inline))
float3 viewToPlayer(thread const float3& v, constant VVUniforms& _49)
{
    return (float3x3(_49.gbufferModelViewInverse[0].xyz, _49.gbufferModelViewInverse[1].xyz, _49.gbufferModelViewInverse[2].xyz) * v) + _49.gbufferModelViewInverse[3].xyz;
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

fragment vv_pm_water_fs_out vv_pm_water_fs(vv_pm_water_fs_in in [[stage_in]], constant VVUniforms& _49 [[buffer(0)]], texture2d<float> depthtex1 [[texture(0)]], texture2d<float> pmWorld [[texture(1)]], texture2d<float> pmDepth [[texture(2)]], texture2d<float> pmWater [[texture(3)]], sampler depthtex1Smplr [[sampler(0)]], sampler pmWorldSmplr [[sampler(1)]], sampler pmDepthSmplr [[sampler(2)]], sampler pmWaterSmplr [[sampler(3)]], float4 gl_FragCoord [[position]])
{
    vv_pm_water_fs_out out = {};
    int2 p = int2(gl_FragCoord.xy);
    float4 mark = pmWater.read(uint2(p), 0);
    float finalDepth = pmDepth.read(uint2(p), 0).x;
    float param = pmWorld.read(uint2(p), 0).w;
    float coverage = saturate0(param);
    out.outWater = float4(0.0);
    if (mark.x <= 0.0)
    {
        return out;
    }
    float param_1 = mark.x;
    float markZ = viewZOfGameDepth(param_1, _49);
    float param_2 = markZ;
    if (glDepthOfViewZ(param_2, _49) > depthtex1.read(uint2(p), 0).x)
    {
        return out;
    }
    float tolerance = fast::max(finalDepth * 9.9999997473787516355514526367188e-06, 9.999999717180685365747194737196e-10);
    bool covered = mark.x < (finalDepth - tolerance);
    if (covered && (coverage >= 0.9900000095367431640625))
    {
        return out;
    }
    float param_3 = markZ;
    float2 param_4 = in.vUv;
    float param_5 = glDepthOfViewZ(param_3, _49);
    float3 view = viewAt(param_4, param_5, _49);
    float3 param_6 = view;
    float3 pos = viewToPlayer(param_6, _49);
    int zi = int(mark.z + 0.5);
    int wi = int(mark.w + 0.5);
    int face = zi & 7;
    int blk = zi >> 4;
    int tex = wi & 31;
    float3 _306;
    if (face < 6)
    {
        _306 = _317[face];
    }
    else
    {
        _306 = float3(0.0, 1.0, 0.0);
    }
    float3 N = _306;
    float2 s = (float2(float((wi >> 5) & 63), float((wi >> 11) & 63)) - float2(32.0)) * 0.00967741943895816802978515625;
    float dist = length(pos);
    float pixel = (2.0 * dist) / (_49.gbufferProjection[1].y * _49.viewHeight);
    float texels = (pixel * 16.0) / fast::max(abs(dot(N, pos)) / fast::max(dist, 0.001000000047497451305389404296875), 0.20000000298023223876953125);
    float lod = fast::max(log2(fast::max(texels, 9.9999999747524270787835121154785e-07)), 0.0);
    s *= (1.0 - fast::min(lod * lod, 1.0));
    float3 _393;
    if ((abs(N.y) > 0.5) || (face == 6))
    {
        _393 = float3(s.x, 0.0, s.y);
    }
    else
    {
        float3 _406;
        if (abs(N.x) > 0.5)
        {
            _406 = float3(0.0, s.y, s.x);
        }
        else
        {
            _406 = float3(s.x, s.y, 0.0);
        }
        _393 = _406;
    }
    float3 slope = _393;
    N = fast::normalize(N - slope);
    float _428;
    if (covered)
    {
        _428 = floor((coverage * 255.0) + 0.5);
    }
    else
    {
        _428 = 0.0;
    }
    float cover = _428;
    float3 param_7 = N;
    float2 _441 = octEncode(param_7);
    float2 oct = _441;
    float param_8 = mark.y;
    out.outWater = float4(oct.x + (4.0 * float(tex + (32 * blk))), oct.y, (saturate0(param_8) + (covered ? 2.0 : 0.0)) + (4.0 * cover), fast::max(length(view), 0.001000000047497451305389404296875));
    return out;
}

