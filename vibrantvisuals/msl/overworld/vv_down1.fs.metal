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

constant spvUnsafeArray<float3, 6> _251 = spvUnsafeArray<float3, 6>({ float3(0.0, 1.0, 0.0), float3(0.0, -1.0, 0.0), float3(1.0, 0.0, 0.0), float3(-1.0, 0.0, 0.0), float3(0.0, 0.0, 1.0), float3(0.0, 0.0, -1.0) });

struct vv_vv_down1_fs_out
{
    float4 outBloom [[color(0)]];
};

struct vv_vv_down1_fs_in
{
    float2 vUv [[user(locn0)]];
};

static inline __attribute__((always_inline))
float sceneLuminance(constant VVUniforms& _75, texture2d<float> colortex7, sampler colortex7Smplr)
{
    float a = colortex7.read(uint2(int2(0)), 0).x;
    return (((_75.frameCounter > 1) && (a > 0.0)) && (a < 1000000.0)) ? a : 1.0;
}

static inline __attribute__((always_inline))
float exposureAverage(constant VVUniforms& _75, texture2d<float> colortex7, sampler colortex7Smplr)
{
    return fast::clamp(sceneLuminance(_75, colortex7, colortex7Smplr), 0.015625, 2.0);
}

static inline __attribute__((always_inline))
float exposureFactor(constant VVUniforms& _75, texture2d<float> colortex7, sampler colortex7Smplr)
{
    float ev = float(_75.isEyeInWater == 3);
    return (0.180000007152557373046875 / exposureAverage(_75, colortex7, colortex7Smplr)) * exp2(ev);
}

static inline __attribute__((always_inline))
float2 screenSize(constant VVUniforms& _75)
{
    return float2(_75.viewWidth, _75.viewHeight);
}

static inline __attribute__((always_inline))
float3 finite(thread const float3& c)
{
    bool _48 = any(isnan(c));
    bool _55;
    if (!_48)
    {
        _55 = any(isinf(c));
    }
    else
    {
        _55 = _48;
    }
    float3 _56;
    if (_55)
    {
        _56 = float3(0.0);
    }
    else
    {
        _56 = fast::clamp(c, float3(0.0), float3(65000.0));
    }
    return _56;
}

static inline __attribute__((always_inline))
float luminance(thread const float3& c)
{
    return dot(c, float3(0.2125999927520751953125, 0.715200006961822509765625, 0.072200000286102294921875));
}

static inline __attribute__((always_inline))
float4 tap(thread const float2& uv, thread const float& glowShare, texture2d<float> colortex0, sampler colortex0Smplr, texture2d<float> colortex15, sampler colortex15Smplr)
{
    float3 param = colortex0.sample(colortex0Smplr, uv).xyz;
    float3 c = finite(param);
    float glow = colortex15.sample(colortex15Smplr, uv).x;
    float3 param_1 = c;
    return float4(c * (1.0 + (glowShare * glow)), log2(fast::clamp(luminance(param_1), 0.0009765625, 1048576.0)));
}

fragment vv_vv_down1_fs_out vv_vv_down1_fs(vv_vv_down1_fs_in in [[stage_in]], constant VVUniforms& _75 [[buffer(0)]], texture2d<float> colortex0 [[texture(0)]], texture2d<float> colortex7 [[texture(1)]], texture2d<float> colortex15 [[texture(2)]], sampler colortex0Smplr [[sampler(0)]], sampler colortex7Smplr [[sampler(1)]], sampler colortex15Smplr [[sampler(2)]])
{
    vv_vv_down1_fs_out out = {};
    float share = 8.0 * powr(2.0 / exposureFactor(_75, colortex7, colortex7Smplr), 0.75);
    float2 h = float2(3.0) / screenSize(_75);
    float2 param = in.vUv;
    float param_1 = share;
    float2 param_2 = in.vUv + h;
    float param_3 = share;
    float2 param_4 = in.vUv - h;
    float param_5 = share;
    float2 param_6 = in.vUv + float2(h.x, -h.y);
    float param_7 = share;
    float2 param_8 = in.vUv + float2(-h.x, h.y);
    float param_9 = share;
    out.outBloom = (tap(param, param_1, colortex0, colortex0Smplr, colortex15, colortex15Smplr) * 0.5) + ((((tap(param_2, param_3, colortex0, colortex0Smplr, colortex15, colortex15Smplr) + tap(param_4, param_5, colortex0, colortex0Smplr, colortex15, colortex15Smplr)) + tap(param_6, param_7, colortex0, colortex0Smplr, colortex15, colortex15Smplr)) + tap(param_8, param_9, colortex0, colortex0Smplr, colortex15, colortex15Smplr)) * 0.125);
    return out;
}

