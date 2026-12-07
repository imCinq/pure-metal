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

constant spvUnsafeArray<float3, 6> _161 = spvUnsafeArray<float3, 6>({ float3(0.0, 1.0, 0.0), float3(0.0, -1.0, 0.0), float3(1.0, 0.0, 0.0), float3(-1.0, 0.0, 0.0), float3(0.0, 0.0, 1.0), float3(0.0, 0.0, -1.0) });

struct vv_pm_depth_fs_out
{
    float4 outDepth [[color(0)]];
};

static inline __attribute__((always_inline))
float glDepthOfViewZ(thread const float& z, constant VVUniforms& _22)
{
    float n = _22.pmDepthParams.z;
    float f = _22.pmDepthParams.w;
    return fast::clamp((((((f + n) * z) + ((2.0 * f) * n)) / ((f - n) * z)) * 0.5) + 0.5, 0.0, 0.999999940395355224609375);
}

static inline __attribute__((always_inline))
float viewZOfGameDepth(thread const float& d, constant VVUniforms& _22)
{
    return (-_22.pmDepthParams.y) / (d + _22.pmDepthParams.x);
}

fragment vv_pm_depth_fs_out vv_pm_depth_fs(constant VVUniforms& _22 [[buffer(0)]], texture2d<float> pmDepth [[texture(0)]], texture2d<float> pmDhDepth [[texture(1)]], sampler pmDepthSmplr [[sampler(0)]], sampler pmDhDepthSmplr [[sampler(1)]], float4 gl_FragCoord [[position]])
{
    vv_pm_depth_fs_out out = {};
    float d = pmDepth.read(uint2(int2(gl_FragCoord.xy)), 0).x;
    if (d <= 0.0)
    {
        if (_22.pmDhDepthParams.z > 0.5)
        {
            int2 q = int2((gl_FragCoord.xy * float2(int2(pmDhDepth.get_width(), pmDhDepth.get_height()))) / float2(int2(pmDepth.get_width(), pmDepth.get_height())));
            float lod = pmDhDepth.read(uint2(q), 0).x;
            if (lod != _22.pmDhDepthParams.w)
            {
                float param = (-_22.pmDhDepthParams.y) / (lod + _22.pmDhDepthParams.x);
                out.outDepth = float4(glDepthOfViewZ(param, _22));
                return out;
            }
        }
        out.outDepth = float4(1.0);
        return out;
    }
    float param_1 = d;
    float param_2 = viewZOfGameDepth(param_1, _22);
    out.outDepth = float4(glDepthOfViewZ(param_2, _22));
    return out;
}

