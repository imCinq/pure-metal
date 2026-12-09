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

constant spvUnsafeArray<float3, 6> _168 = spvUnsafeArray<float3, 6>({ float3(0.0, 1.0, 0.0), float3(0.0, -1.0, 0.0), float3(1.0, 0.0, 0.0), float3(-1.0, 0.0, 0.0), float3(0.0, 0.0, 1.0), float3(0.0, 0.0, -1.0) });

struct vv_vv_up5_fs_out
{
    float4 outBloom [[color(0)]];
};

struct vv_vv_up5_fs_in
{
    float2 vUv [[user(locn0)]];
};

static inline __attribute__((always_inline))
float3 bloomUp(texture2d<float> lower, sampler lowerSmplr, thread const float2& uv)
{
    float2 h = float2(1.5) / float2(int2(lower.get_width(), lower.get_height()));
    float3 acc = lower.sample(lowerSmplr, uv).xyz * 4.0;
    acc += ((((lower.sample(lowerSmplr, (uv + float2(h.x, 0.0))).xyz + lower.sample(lowerSmplr, (uv - float2(h.x, 0.0))).xyz) + lower.sample(lowerSmplr, (uv + float2(0.0, h.y))).xyz) + lower.sample(lowerSmplr, (uv - float2(0.0, h.y))).xyz) * 2.0);
    acc += (((lower.sample(lowerSmplr, (uv + h)).xyz + lower.sample(lowerSmplr, (uv - h)).xyz) + lower.sample(lowerSmplr, (uv + float2(h.x, -h.y))).xyz) + lower.sample(lowerSmplr, (uv + float2(-h.x, h.y))).xyz);
    return acc / float3(16.0);
}

fragment vv_vv_up5_fs_out vv_vv_up5_fs(vv_vv_up5_fs_in in [[stage_in]], texture2d<float> colortex13 [[texture(0)]], texture2d<float> colortex14 [[texture(1)]], sampler colortex13Smplr [[sampler(0)]], sampler colortex14Smplr [[sampler(1)]])
{
    vv_vv_up5_fs_out out = {};
    float4 own = colortex13.sample(colortex13Smplr, in.vUv);
    float2 param = in.vUv;
    out.outBloom = float4(own.xyz + bloomUp(colortex14, colortex14Smplr, param), own.w);
    return out;
}

