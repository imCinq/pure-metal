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

constant spvUnsafeArray<float3, 6> _608 = spvUnsafeArray<float3, 6>({ float3(0.0, 1.0, 0.0), float3(0.0, -1.0, 0.0), float3(1.0, 0.0, 0.0), float3(-1.0, 0.0, 0.0), float3(0.0, 0.0, 1.0), float3(0.0, 0.0, -1.0) });

struct vv_vv_reflect_fs_out
{
    float4 outReflection [[color(0)]];
};

static inline __attribute__((always_inline))
float2 screenSize(constant VVUniforms& _65)
{
    return float2(_65.viewWidth, _65.viewHeight);
}

static inline __attribute__((always_inline))
float3 viewToPlayer(thread const float3& v, constant VVUniforms& _65)
{
    return (float3x3(_65.gbufferModelViewInverse[0].xyz, _65.gbufferModelViewInverse[1].xyz, _65.gbufferModelViewInverse[2].xyz) * v) + _65.gbufferModelViewInverse[3].xyz;
}

static inline __attribute__((always_inline))
float3 viewAt(thread const float2& uv, thread const float& d, constant VVUniforms& _65)
{
    float4 p = _65.gbufferProjectionInverse * float4((float3(uv, d) * 2.0) - float3(1.0), 1.0);
    return p.xyz / float3(p.w);
}

static inline __attribute__((always_inline))
float3 octDecode(thread const float2& p)
{
    float3 n = float3(p, (1.0 - abs(p.x)) - abs(p.y));
    float t = fast::max(-n.z, 0.0);
    float _188 = n.x;
    float _194 = n.y;
    float3 _199 = n;
    float2 _201 = _199.xy - (float2((_188 >= 0.0) ? 1.0 : (-1.0), (_194 >= 0.0) ? 1.0 : (-1.0)) * t);
    n.x = _201.x;
    n.y = _201.y;
    return fast::normalize(n);
}

static inline __attribute__((always_inline))
float3 waterNormal(thread const float4& water)
{
    float2 param = float2(water.x - (4.0 * floor((water.x + 1.0) / 4.0)), water.y);
    return octDecode(param);
}

static inline __attribute__((always_inline))
float3 playerToView(thread const float3& p, constant VVUniforms& _65)
{
    return float3x3(_65.gbufferModelView[0].xyz, _65.gbufferModelView[1].xyz, _65.gbufferModelView[2].xyz) * (p - _65.gbufferModelViewInverse[3].xyz);
}

static inline __attribute__((always_inline))
float2 viewToUv(thread const float3& v, constant VVUniforms& _65)
{
    float4 c = _65.gbufferProjection * float4(v, 1.0);
    return ((c.xy / float2(c.w)) * 0.5) + float2(0.5);
}

static inline __attribute__((always_inline))
float pixelNoise(thread const float2& p)
{
    return fract(52.98291778564453125 * fract(dot(p, float2(0.067110560834407806396484375, 0.005837149918079376220703125))));
}

static inline __attribute__((always_inline))
float saturate0(thread const float& x)
{
    return fast::clamp(x, 0.0, 1.0);
}

static inline __attribute__((always_inline))
float3 screenReflection(thread const float3& vp, thread const float3& vr, constant VVUniforms& _65, thread float4& gl_FragCoord, texture2d<float> depthtex0, sampler depthtex0Smplr, texture2d<float> colortex3, sampler colortex3Smplr)
{
    float reach = 160.0;
    if (vr.z > 9.9999997473787516355514526367188e-05)
    {
        reach = fast::min(reach, fast::max(((-0.20000000298023223876953125) - vp.z) / vr.z, 0.0));
    }
    float3 ve = vp + (vr * reach);
    float3 param = vp;
    float2 u0 = viewToUv(param, _65);
    float3 param_1 = ve;
    float2 u1 = viewToUv(param_1, _65);
    float k0 = 1.0 / vp.z;
    float k1 = 1.0 / ve.z;
    float2 param_2 = gl_FragCoord.xy;
    float jitter = pixelNoise(param_2);
    float before = 0.0;
    for (int i = 0; i < 24; i++)
    {
        float f = (float(i) + jitter) / 24.0;
        f *= f;
        float2 uv = mix(u0, u1, float2(f));
        bool _314 = uv.x < 0.0;
        bool _321;
        if (!_314)
        {
            _321 = uv.y < 0.0;
        }
        else
        {
            _321 = _314;
        }
        bool _328;
        if (!_321)
        {
            _328 = uv.x > 1.0;
        }
        else
        {
            _328 = _321;
        }
        bool _335;
        if (!_328)
        {
            _335 = uv.y > 1.0;
        }
        else
        {
            _335 = _328;
        }
        if (_335)
        {
            break;
        }
        float rayZ = 1.0 / mix(k0, k1, f);
        float2 param_3 = uv;
        float param_4 = depthtex0.sample(depthtex0Smplr, uv).x;
        float sceneZ = viewAt(param_3, param_4, _65).z;
        float behind = sceneZ - rayZ;
        bool _364 = behind > 0.0;
        bool _374;
        if (_364)
        {
            _374 = behind < fast::max(1.0, (-rayZ) * 0.100000001490116119384765625);
        }
        else
        {
            _374 = _364;
        }
        if (_374)
        {
            float a = before;
            float b = f;
            for (int j = 0; j < 5; j++)
            {
                float m = 0.5 * (a + b);
                float2 q = mix(u0, u1, float2(m));
                float2 param_5 = q;
                float param_6 = depthtex0.sample(depthtex0Smplr, q).x;
                if ((viewAt(param_5, param_6, _65).z - (1.0 / mix(k0, k1, m))) > 0.0)
                {
                    b = m;
                }
                else
                {
                    a = m;
                }
            }
            uv = mix(u0, u1, float2(b));
            if (colortex3.read(uint2(int2(uv * screenSize(_65))), 0).w > 0.0)
            {
                return float3(0.0);
            }
            float2 edge = fast::min(uv, float2(1.0) - uv);
            float param_7 = fast::min(edge.x, edge.y) * 12.0;
            return float3(uv, saturate0(param_7));
        }
        before = f;
    }
    return float3(0.0);
}

fragment vv_vv_reflect_fs_out vv_vv_reflect_fs(constant VVUniforms& _65 [[buffer(0)]], texture2d<float> colortex0 [[texture(0)]], texture2d<float> colortex3 [[texture(1)]], texture2d<float> depthtex0 [[texture(2)]], sampler colortex0Smplr [[sampler(0)]], sampler colortex3Smplr [[sampler(1)]], sampler depthtex0Smplr [[sampler(2)]], float4 gl_FragCoord [[position]])
{
    vv_vv_reflect_fs_out out = {};
    out.outReflection = float4(0.0);
    if (_65.isEyeInWater == 1)
    {
        return out;
    }
    int2 base = int2(gl_FragCoord.xy) * int2(2);
    int2 last = int2(screenSize(_65)) - int2(1);
    int2 p = base;
    float4 water = float4(0.0);
    int i = 0;
    for (;;)
    {
        bool _502 = i < 4;
        bool _508;
        if (_502)
        {
            _508 = water.w <= 0.0;
        }
        else
        {
            _508 = _502;
        }
        if (_508)
        {
            p = min((base + int2(i & 1, i >> 1)), last);
            water = colortex3.read(uint2(p), 0);
            i++;
            continue;
        }
        else
        {
            break;
        }
    }
    if (water.w <= 0.0)
    {
        return out;
    }
    float3 param = float3(0.0);
    float3 eye = viewToPlayer(param, _65);
    float2 param_1 = (float2(p) + float2(0.5)) / screenSize(_65);
    float param_2 = 1.0;
    float3 param_3 = viewAt(param_1, param_2, _65);
    float3 dir = fast::normalize(viewToPlayer(param_3, _65) - eye);
    float4 param_4 = water;
    float3 R = reflect(dir, waterNormal(param_4));
    float3 param_5 = eye + (dir * water.w);
    float3 param_6 = playerToView(param_5, _65);
    float3 param_7 = float3x3(_65.gbufferModelView[0].xyz, _65.gbufferModelView[1].xyz, _65.gbufferModelView[2].xyz) * R;
    float3 hit = screenReflection(param_6, param_7, _65, gl_FragCoord, depthtex0, depthtex0Smplr, colortex3, colortex3Smplr);
    if (hit.z > 0.0)
    {
        out.outReflection = float4(colortex0.sample(colortex0Smplr, hit.xy).xyz * hit.z, hit.z);
    }
    return out;
}

