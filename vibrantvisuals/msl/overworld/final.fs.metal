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

// Implementation of signed integer mod accurate to SPIR-V specification
template<typename Tx, typename Ty>
inline Tx spvSMod(Tx x, Ty y)
{
    Tx remainder = x - y * (x / y);
    return select(Tx(remainder + y), remainder, remainder == 0 || (x >= 0) == (y >= 0));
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

constant spvUnsafeArray<float3, 6> _387 = spvUnsafeArray<float3, 6>({ float3(0.0, 1.0, 0.0), float3(0.0, -1.0, 0.0), float3(1.0, 0.0, 0.0), float3(-1.0, 0.0, 0.0), float3(0.0, 0.0, 1.0), float3(0.0, 0.0, -1.0) });

struct vv_final_fs_out
{
    float4 outColor [[color(0)]];
};

struct vv_final_fs_in
{
    float2 vUv [[user(locn0)]];
};

static inline __attribute__((always_inline))
float3 finite(thread const float3& c)
{
    bool _74 = any(isnan(c));
    bool _81;
    if (!_74)
    {
        _81 = any(isinf(c));
    }
    else
    {
        _81 = _74;
    }
    float3 _82;
    if (_81)
    {
        _82 = float3(0.0);
    }
    else
    {
        _82 = fast::clamp(c, float3(0.0), float3(65000.0));
    }
    return _82;
}

static inline __attribute__((always_inline))
float sceneLuminance(texture2d<float> colortex7, sampler colortex7Smplr, constant VVUniforms& _123)
{
    float a = colortex7.read(uint2(int2(0)), 0).x;
    return (((_123.frameCounter > 1) && (a > 0.0)) && (a < 1000000.0)) ? a : 1.0;
}

static inline __attribute__((always_inline))
float exposureAverage(texture2d<float> colortex7, sampler colortex7Smplr, constant VVUniforms& _123)
{
    return fast::clamp(sceneLuminance(colortex7, colortex7Smplr, _123), 0.015625, 2.0);
}

static inline __attribute__((always_inline))
float luminance(thread const float3& c)
{
    return dot(c, float3(0.2125999927520751953125, 0.715200006961822509765625, 0.072200000286102294921875));
}

static inline __attribute__((always_inline))
float exposureFactor(texture2d<float> colortex7, sampler colortex7Smplr, constant VVUniforms& _123)
{
    float ev = float(_123.isEyeInWater == 3);
    return (0.180000007152557373046875 / exposureAverage(colortex7, colortex7Smplr, _123)) * exp2(ev);
}

static inline __attribute__((always_inline))
float maxOf(thread const float3& c)
{
    return fast::max(c.x, fast::max(c.y, c.z));
}

static inline __attribute__((always_inline))
float3 toneOverworld(thread const float3& x)
{
    float3 param = x;
    float peak = fast::max(maxOf(param), 9.9999999747524270787835121154785e-07);
    float3 ratio = fast::max(x, float3(0.0)) / float3(peak);
    float mapped = peak / ((0.99725997447967529296875 * peak) + 1.36751997470855712890625);
    ratio = powr(fast::max(ratio, float3(9.9999999747524270787835121154785e-07)), float3(0.125));
    ratio = mix(ratio, float3(1.0), float3(powr(fast::max(mapped, 0.0), 25.0)));
    return powr(ratio, float3(8.0)) * mapped;
}

static inline __attribute__((always_inline))
float pixelNoise(thread const float2& p)
{
    return fract(52.98291778564453125 * fract(dot(p, float2(0.067110560834407806396484375, 0.005837149918079376220703125))));
}

static inline __attribute__((always_inline))
float3 saturate0(thread const float3& x)
{
    return fast::clamp(x, float3(0.0), float3(1.0));
}

fragment vv_final_fs_out vv_final_fs(vv_final_fs_in in [[stage_in]], constant VVUniforms& _123 [[buffer(0)]], texture2d<float> colortex0 [[texture(0)]], texture2d<float> colortex7 [[texture(1)]], texture2d<float> colortex9 [[texture(2)]], texture2d<float> colortex12 [[texture(3)]], texture2d<float> colortex14 [[texture(4)]], sampler colortex0Smplr [[sampler(0)]], sampler colortex7Smplr [[sampler(1)]], sampler colortex9Smplr [[sampler(2)]], sampler colortex12Smplr [[sampler(3)]], sampler colortex14Smplr [[sampler(4)]], float4 gl_FragCoord [[position]])
{
    vv_final_fs_out out = {};
    float3 param = colortex0.read(uint2(int2(gl_FragCoord.xy)), 0).xyz;
    float3 col = finite(param);
    float2 tap = float2(1.5) / float2(int2(colortex9.get_width(), colortex9.get_height()));
    float3 bloom = ((colortex9.sample(colortex9Smplr, (in.vUv + tap)).xyz + colortex9.sample(colortex9Smplr, (in.vUv - tap)).xyz) + colortex9.sample(colortex9Smplr, (in.vUv + float2(tap.x, -tap.y))).xyz) + colortex9.sample(colortex9Smplr, (in.vUv + float2(-tap.x, tap.y))).xyz;
    col += (bloom * 0.004999999888241291046142578125);
    float raw = sceneLuminance(colortex7, colortex7Smplr, _123);
    float avg = exposureAverage(colortex7, colortex7Smplr, _123);
    float local = mix(colortex14.sample(colortex14Smplr, in.vUv).w, colortex12.sample(colortex12Smplr, in.vUv).w, 0.4000000059604644775390625);
    col *= exp2((log2(fast::clamp(raw, 0.0009765625, 1048576.0)) - local) * 0.25);
    col = powr(fast::max(col, float3(0.0)) / float3(avg), float3(1.14999997615814208984375)) * avg;
    float3 param_1 = col;
    col = fast::max(mix(float3(luminance(param_1)), col, float3(1.0499999523162841796875)), float3(0.0));
    float3 x = col * exposureFactor(colortex7, colortex7Smplr, _123);
    float3 param_2 = x;
    float3 display = powr(fast::max(toneOverworld(param_2), float3(0.0)), float3(0.516528904438018798828125));
    float2 q = gl_FragCoord.xy + (float2(5.588237762451171875, 3.150000095367431640625) * float(spvSMod(_123.frameCounter, 64)));
    float2 param_3 = q;
    float2 param_4 = q + float2(17.0, 31.0);
    display += float3(((pixelNoise(param_3) + pixelNoise(param_4)) - 1.0) / 255.0);
    float3 param_5 = display;
    out.outColor = float4(saturate0(param_5), 1.0);
    return out;
}

