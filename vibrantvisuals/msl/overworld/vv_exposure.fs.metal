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

constant spvUnsafeArray<float3, 6> _346 = spvUnsafeArray<float3, 6>({ float3(0.0, 1.0, 0.0), float3(0.0, -1.0, 0.0), float3(1.0, 0.0, 0.0), float3(-1.0, 0.0, 0.0), float3(0.0, 0.0, 1.0), float3(0.0, 0.0, -1.0) });

struct vv_vv_exposure_fs_out
{
    float4 outExposure [[color(0)]];
};

static inline __attribute__((always_inline))
float3 finite(thread const float3& c)
{
    bool _43 = any(isnan(c));
    bool _50;
    if (!_43)
    {
        _50 = any(isinf(c));
    }
    else
    {
        _50 = _43;
    }
    float3 _51;
    if (_50)
    {
        _51 = float3(0.0);
    }
    else
    {
        _51 = fast::clamp(c, float3(0.0), float3(65000.0));
    }
    return _51;
}

static inline __attribute__((always_inline))
float luminance(thread const float3& c)
{
    return dot(c, float3(0.2125999927520751953125, 0.715200006961822509765625, 0.072200000286102294921875));
}

static inline __attribute__((always_inline))
float saturate0(thread const float& x)
{
    return fast::clamp(x, 0.0, 1.0);
}

static inline __attribute__((always_inline))
float sceneLuminance(texture2d<float> colortex7, sampler colortex7Smplr, constant VVUniforms& _83)
{
    float a = colortex7.read(uint2(int2(0)), 0).x;
    return (((_83.frameCounter > 1) && (a > 0.0)) && (a < 1000000.0)) ? a : 1.0;
}

fragment vv_vv_exposure_fs_out vv_vv_exposure_fs(constant VVUniforms& _83 [[buffer(0)]], texture2d<float> colortex0 [[texture(0)]], texture2d<float> colortex7 [[texture(1)]], sampler colortex0Smplr [[sampler(0)]], sampler colortex7Smplr [[sampler(1)]], float4 gl_FragCoord [[position]])
{
    vv_vv_exposure_fs_out out = {};
    if (any(int2(gl_FragCoord.xy) != int2(0)))
    {
        out.outExposure = float4(0.0);
        return out;
    }
    spvUnsafeArray<float, 64> bins;
    for (int i = 0; i < 64; i++)
    {
        bins[i] = 0.0;
    }
    float total = 0.0;
    spvUnsafeArray<float3, 16> row;
    for (int y = 0; y < 12; y++)
    {
        for (int x = 0; x < 16; x++)
        {
            row[x] = colortex0.sample(colortex0Smplr, ((float2(float(x), float(y)) + float2(0.5)) / float2(16.0, 12.0))).xyz;
        }
        for (int x_1 = 0; x_1 < 16; x_1++)
        {
            float2 uv = (float2(float(x_1), float(y)) + float2(0.5)) / float2(16.0, 12.0);
            float3 param = row[x_1];
            float3 param_1 = finite(param);
            float lum = luminance(param_1);
            if (lum < 0.00095000001601874828338623046875)
            {
                continue;
            }
            float param_2 = (log2(lum) - (-3.0)) / 20.0;
            int bin = min(int(saturate0(param_2) * 64.0), 63);
            float2 o = uv - float2(0.5);
            float w = exp((-dot(o, o)) * 25.0);
            bins[bin] += w;
            total += w;
        }
    }
    float below = 0.0;
    float sum = 0.0;
    float weight = 0.0;
    for (int i_1 = 0; i_1 < 64; i_1++)
    {
        float from = fast::max(total * 0.800000011920928955078125, below);
        below += bins[i_1];
        float part = fast::max(0.0, fast::min(total, below) - from);
        sum += (part * (float(i_1) + 0.5));
        weight += part;
    }
    float previous = sceneLuminance(colortex7, colortex7Smplr, _83);
    float result = previous;
    if (weight > 9.9999999747524270787835121154785e-07)
    {
        float target = (-3.0) + ((sum / weight) * 0.3125);
        float last = log2(fast::max(previous, 0.00095000001601874828338623046875));
        float blend = 1.0 - exp(-fast::clamp(_83.frameTime, 0.0, 1.0));
        float _321;
        if (_83.frameCounter > 1)
        {
            _321 = mix(last, target, blend);
        }
        else
        {
            _321 = target;
        }
        result = exp2(_321);
    }
    out.outExposure = float4(result, 0.0, 0.0, 1.0);
    return out;
}

