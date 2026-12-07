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

struct Surface
{
    float roughness;
    float sss;
    float emissive;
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

constant spvUnsafeArray<float3, 6> _2418 = spvUnsafeArray<float3, 6>({ float3(0.0, 1.0, 0.0), float3(0.0, -1.0, 0.0), float3(1.0, 0.0, 0.0), float3(-1.0, 0.0, 0.0), float3(0.0, 0.0, 1.0), float3(0.0, 0.0, -1.0) });

struct vv_deferred_fs_out
{
    float4 outColor [[color(0)]];
    float4 outDirect [[color(1)]];
    float4 outGlow [[color(2)]];
};

struct vv_deferred_fs_in
{
    float2 vUv [[user(locn0)]];
};

static inline __attribute__((always_inline))
float3 viewAt(thread const float2& uv, thread const float& d, constant VVUniforms& _302)
{
    float4 p = _302.gbufferProjectionInverse * float4((float3(uv, d) * 2.0) - float3(1.0), 1.0);
    return p.xyz / float3(p.w);
}

static inline __attribute__((always_inline))
float3 viewToPlayer(thread const float3& v, constant VVUniforms& _302)
{
    return (float3x3(_302.gbufferModelViewInverse[0].xyz, _302.gbufferModelViewInverse[1].xyz, _302.gbufferModelViewInverse[2].xyz) * v) + _302.gbufferModelViewInverse[3].xyz;
}

static inline __attribute__((always_inline))
float saturate0(thread const float& x)
{
    return fast::clamp(x, 0.0, 1.0);
}

static inline __attribute__((always_inline))
float bandFade(thread const float& h, thread const float& span)
{
    float param = h / fast::max(span, 9.9999997473787516355514526367188e-05);
    float t = saturate0(param);
    float f = 1.0 - ((t * t) * (3.0 - (2.0 * t)));
    return (f * f) * f;
}

static inline __attribute__((always_inline))
float3 sunDir(constant VVUniforms& _302)
{
    return fast::normalize(float3x3(_302.gbufferModelViewInverse[0].xyz, _302.gbufferModelViewInverse[1].xyz, _302.gbufferModelViewInverse[2].xyz) * _302.sunPosition);
}

static inline __attribute__((always_inline))
float3 moonDir(constant VVUniforms& _302)
{
    return fast::normalize(float3x3(_302.gbufferModelViewInverse[0].xyz, _302.gbufferModelViewInverse[1].xyz, _302.gbufferModelViewInverse[2].xyz) * _302.moonPosition);
}

static inline __attribute__((always_inline))
float rayleigh(thread const float& c)
{
    return 0.75 * (1.0 + (c * c));
}

static inline __attribute__((always_inline))
float glowLobe(thread const float& c)
{
    float x = 1.809999942779541015625 - (1.7999999523162841796875 * c);
    return 0.0361000001430511474609375 / (x * sqrt(x));
}

static inline __attribute__((always_inline))
float3 skyRadiance(thread const float3& dir, constant VVUniforms& _302)
{
    float h = dir.y + 0.25;
    float param = h;
    float param_1 = _302.vvHorizon.w;
    float3 gradient = mix(_302.vvZenith.xyz, _302.vvHorizon.xyz, float3(bandFade(param, param_1))) * (_302.vvZenith.w * 0.079577468335628509521484375);
    float cs = dot(dir, sunDir(_302));
    float cm = dot(dir, moonDir(_302));
    float param_2 = cs;
    float param_3 = cm;
    float3 sky = gradient * ((rayleigh(param_2) * _302.vvSun.w) + (rayleigh(param_3) * _302.vvMoon.w));
    if ((_302.vvHalo.x > 0.0) && (cs > 0.0))
    {
        float lobe = powr(cs, _302.vvHalo.y);
        float param_4 = lobe;
        float param_5 = h;
        float param_6 = _302.vvHalo.z;
        sky += ((((_302.vvSun.xyz * (((_302.vvSun.w * _302.vvHalo.x) * lobe) * glowLobe(param_4))) * bandFade(param_5, param_6)) * _302.vvHorizon.xyz) * 0.079577468335628509521484375);
    }
    return sky;
}

static inline __attribute__((always_inline))
float3 finite(thread const float3& c)
{
    bool _232 = any(isnan(c));
    bool _239;
    if (!_232)
    {
        _239 = any(isinf(c));
    }
    else
    {
        _239 = _232;
    }
    float3 _240;
    if (_239)
    {
        _240 = float3(0.0);
    }
    else
    {
        _240 = fast::clamp(c, float3(0.0), float3(65000.0));
    }
    return _240;
}

static inline __attribute__((always_inline))
float sceneLuminance(constant VVUniforms& _302, texture2d<float> colortex7, sampler colortex7Smplr)
{
    float a = colortex7.read(uint2(int2(0)), 0).x;
    return (((_302.frameCounter > 1) && (a > 0.0)) && (a < 1000000.0)) ? a : 1.0;
}

static inline __attribute__((always_inline))
float screenScale(constant VVUniforms& _302, texture2d<float> colortex7, sampler colortex7Smplr)
{
    return fast::clamp(sceneLuminance(_302, colortex7, colortex7Smplr), 0.125, 16.0) / 0.180000007152557373046875;
}

static inline __attribute__((always_inline))
float3 toSrgb(thread float3& c)
{
    c = fast::max(c, float3(0.0));
    return mix(c * 12.9200000762939453125, (powr(c, float3(0.4166666567325592041015625)) * 1.05499994754791259765625) - float3(0.054999999701976776123046875), step(float3(0.003130800090730190277099609375), c));
}

static inline __attribute__((always_inline))
void present(thread const float3& light, constant VVUniforms& _302, texture2d<float> colortex7, sampler colortex7Smplr, thread float4& outColor)
{
    float3 param = light;
    float3 param_1 = finite(param) / float3(screenScale(_302, colortex7, colortex7Smplr));
    float3 _1884 = toSrgb(param_1);
    outColor = float4(_1884, 0.0);
}

static inline __attribute__((always_inline))
int materialClass(thread const float& kind)
{
    return int(kind + 0.5) - 2;
}

static inline __attribute__((always_inline))
float3 octDecode(thread const float2& p)
{
    float3 n = float3(p, (1.0 - abs(p.x)) - abs(p.y));
    float t = fast::max(-n.z, 0.0);
    float _370 = n.x;
    float _375 = n.y;
    float3 _380 = n;
    float2 _382 = _380.xy - (float2((_370 >= 0.0) ? 1.0 : (-1.0), (_375 >= 0.0) ? 1.0 : (-1.0)) * t);
    n.x = _382.x;
    n.y = _382.y;
    return fast::normalize(n);
}

static inline __attribute__((always_inline))
float3 toLinear(thread float3& c)
{
    c = fast::max(c, float3(0.0));
    return mix(c / float3(12.9200000762939453125), powr((c + float3(0.054999999701976776123046875)) / float3(1.05499994754791259765625), float3(2.400000095367431640625)), step(float3(0.040449999272823333740234375), c));
}

static inline __attribute__((always_inline))
float luminance(thread const float3& c)
{
    return dot(c, float3(0.2125999927520751953125, 0.715200006961822509765625, 0.072200000286102294921875));
}

static inline __attribute__((always_inline))
float maxOf(thread const float3& c)
{
    return fast::max(c.x, fast::max(c.y, c.z));
}

static inline __attribute__((always_inline))
Surface surfaceOf(thread const int& cls, thread const float3& srgb, thread const float3& normal, thread const float3& world)
{
    float3 param = srgb;
    float lum = luminance(param);
    float3 param_1 = srgb;
    float mx = maxOf(param_1);
    float mn = fast::min(srgb.x, fast::min(srgb.y, srgb.z));
    float _1175;
    if (mx > 0.0)
    {
        _1175 = (mx - mn) / mx;
    }
    else
    {
        _1175 = 0.0;
    }
    float sat = _1175;
    Surface s = Surface{ 1.0, 0.0, 0.0 };
    float flame = smoothstep(0.550000011920928955078125, 0.920000016689300537109375, mx) * smoothstep(0.1500000059604644775390625, 0.4000000059604644775390625, sat + (lum * 0.5));
    float core = fast::max(smoothstep(0.89999997615814208984375, 0.9700000286102294921875, mx), smoothstep(0.550000011920928955078125, 0.64999997615814208984375, mx) * smoothstep(0.89999997615814208984375, 0.949999988079071044921875, sat));
    float bright = smoothstep(0.25, 0.85000002384185791015625, mx);
    switch (cls)
    {
        case 1:
        {
            s = Surface{ 0.800000011920928955078125, 1.0, 0.0 };
            break;
        }
        case 2:
        {
            float _1256;
            if (sat > 0.25)
            {
                bool _1263 = srgb.x > srgb.y;
                bool _1271;
                if (_1263)
                {
                    _1271 = srgb.z > srgb.y;
                }
                else
                {
                    _1271 = _1263;
                }
                float _1272;
                if (_1271)
                {
                    _1272 = 0.829999983310699462890625;
                }
                else
                {
                    bool _1281 = srgb.x > srgb.z;
                    bool _1289;
                    if (_1281)
                    {
                        _1289 = srgb.x >= srgb.y;
                    }
                    else
                    {
                        _1289 = _1281;
                    }
                    _1272 = _1289 ? 0.38999998569488525390625 : 1.0;
                }
                _1256 = _1272;
            }
            else
            {
                _1256 = 1.0;
            }
            float own = _1256;
            float param_2 = lum * 1.60000002384185791015625;
            s = Surface{ mix(0.85000002384185791015625, 0.449999988079071044921875, saturate0(param_2)), own, 0.0 };
            break;
        }
        case 3:
        {
            s = Surface{ 0.7200000286102294921875, 0.87000000476837158203125, 0.0 };
            break;
        }
        case 4:
        {
            float param_3 = lum;
            s = Surface{ mix(0.60000002384185791015625, 0.2199999988079071044921875, saturate0(param_3)), 1.0, 0.0 };
            break;
        }
        case 5:
        {
            s = Surface{ 0.0500000007450580596923828125, 0.0, 0.0 };
            break;
        }
        case 6:
        {
            s = Surface{ mix(0.9900000095367431640625, 0.709999978542327880859375, lum), 1.0, 0.0 };
            break;
        }
        case 7:
        {
            s.roughness = mix(0.920000016689300537109375, 0.7200000286102294921875, lum);
            break;
        }
        case 8:
        {
            s.roughness = mix(0.62000000476837158203125, 0.4199999868869781494140625, lum);
            break;
        }
        case 9:
        {
            s.roughness = 0.949999988079071044921875;
            break;
        }
        case 10:
        {
            s.roughness = mix(0.949999988079071044921875, 0.800000011920928955078125, lum);
            break;
        }
        case 11:
        {
            s.roughness = mix(0.9900000095367431640625, 0.699999988079071044921875, lum);
            break;
        }
        case 12:
        {
            s.roughness = mix(0.550000011920928955078125, 0.2199999988079071044921875, lum);
            break;
        }
        case 13:
        {
            s.roughness = mix(0.87999999523162841796875, 0.300000011920928955078125, smoothstep(0.25, 0.5, sat) * smoothstep(0.25, 0.449999988079071044921875, lum));
            break;
        }
        case 14:
        {
            s.roughness = mix(0.87999999523162841796875, 0.1500000059604644775390625, smoothstep(0.20000000298023223876953125, 0.449999988079071044921875, sat) * smoothstep(0.20000000298023223876953125, 0.4000000059604644775390625, lum));
            break;
        }
        case 15:
        {
            s.roughness = mix(0.5, 0.25, lum);
            break;
        }
        case 16:
        {
            s = Surface{ fast::clamp(0.21600000560283660888671875 + (0.823000013828277587890625 * lum), 0.439999997615814208984375, 0.939999997615814208984375), 0.5, 0.0 };
            break;
        }
        case 17:
        {
            float _1386;
            if (normal.y > 0.5)
            {
                _1386 = mix(0.9900000095367431640625, 0.810000002384185791015625, lum);
            }
            else
            {
                _1386 = mix(0.86000001430511474609375, 0.75, lum);
            }
            s.roughness = _1386;
            break;
        }
        case 20:
        {
            s = Surface{ 0.4000000059604644775390625, 0.0, 1.0 };
            break;
        }
        case 21:
        {
            s = Surface{ 0.60000002384185791015625, 0.0, bright };
            break;
        }
        case 22:
        {
            float param_4 = 0.0579999983310699462890625 + (0.10300000011920928955078125 * lum);
            s = Surface{ 0.60000002384185791015625, 0.0, bright * saturate0(param_4) };
            break;
        }
        case 23:
        {
            float param_5 = 0.01400000043213367462158203125 + (0.046999998390674591064453125 * lum);
            s = Surface{ 0.60000002384185791015625, 0.0, bright * saturate0(param_5) };
            break;
        }
        case 24:
        {
            s = Surface{ 0.699999988079071044921875, 0.0, flame * 0.1500000059604644775390625 };
            break;
        }
        case 25:
        {
            float param_6 = 0.4900000095367431640625 - (0.3849999904632568359375 * lum);
            s = Surface{ 0.699999988079071044921875, 0.0, (flame * saturate0(param_6)) * 0.75 };
            break;
        }
        case 31:
        {
            s = Surface{ 0.699999988079071044921875, 0.0, smoothstep(0.85000002384185791015625, 0.980000019073486328125, mx) * 0.0500000007450580596923828125 };
            break;
        }
        case 32:
        {
            s = Surface{ 0.699999988079071044921875, 0.0, flame * 0.1500000059604644775390625 };
            break;
        }
        case 26:
        {
            s = Surface{ 0.60000002384185791015625, 0.0, core * 0.23000000417232513427734375 };
            break;
        }
        case 30:
        {
            s = Surface{ 0.60000002384185791015625, 0.0, fast::max(core, smoothstep(0.60000002384185791015625, 0.699999988079071044921875, mx) * smoothstep(0.3499999940395355224609375, 0.449999988079071044921875, srgb.x - srgb.z)) * 0.23000000417232513427734375 };
            break;
        }
        case 27:
        {
            s.emissive = fast::max(smoothstep(0.449999988079071044921875, 0.75, mx) * smoothstep(0.300000011920928955078125, 0.550000011920928955078125, sat), ((smoothstep(0.180000007152557373046875, 0.2199999988079071044921875, mx) * smoothstep(0.930000007152557373046875, 0.9700000286102294921875, sat)) * smoothstep(-0.039999999105930328369140625, 0.0, srgb.y - srgb.z)) * smoothstep(0.1500000059604644775390625, 0.20000000298023223876953125, srgb.y - srgb.x));
            break;
        }
        case 28:
        {
            s.emissive = smoothstep(0.07999999821186065673828125, 0.1599999964237213134765625, srgb.y - srgb.x) * smoothstep(0.25, 0.37999999523162841796875, mx);
            if (fract(world.y - (normal.y * 0.0040000001899898052215576171875)) < 0.8125)
            {
                s.emissive = 0.0;
            }
            break;
        }
        case 29:
        {
            s = Surface{ mix(0.5, 0.25, lum), 0.0, smoothstep(0.699999988079071044921875, 0.85000002384185791015625, sat) * smoothstep(0.100000001490116119384765625, 0.2199999988079071044921875, fast::min(srgb.x, srgb.z)) };
            break;
        }
        default:
        {
            break;
        }
    }
    return s;
}

static inline __attribute__((always_inline))
float3 keyDir(constant VVUniforms& _302)
{
    float3 _430;
    if (_302.vvKey.w > 0.5)
    {
        _430 = sunDir(_302);
    }
    else
    {
        _430 = moonDir(_302);
    }
    return _430;
}

static inline __attribute__((always_inline))
bool shadowsOn(constant VVUniforms& _302, texture2d<float> shadowtex0, sampler shadowtex0Smplr)
{
    bool _886 = _302.vvShadowOrigin.w > 0.5;
    bool _895;
    if (_886)
    {
        _895 = int2(shadowtex0.get_width(), shadowtex0.get_height()).x > 1;
    }
    else
    {
        _895 = _886;
    }
    return _895;
}

static inline __attribute__((always_inline))
float3 texelCentre(thread const float3& p, thread const float3& n, constant VVUniforms& _302)
{
    float3 toCentre = float3(0.03125) - mod(p + mod(_302.cameraPosition, float3(0.0625)), float3(0.0625));
    return (p + toCentre) - (n * dot(toCentre, n));
}

static inline __attribute__((always_inline))
float3 shadowSpace(thread const float3& p, constant VVUniforms& _302)
{
    float3 q = p - _302.vvShadowOrigin.xyz;
    return float3(dot(_302.vvShadowX.xyz, q), dot(_302.vvShadowY.xyz, q), dot(_302.vvShadowZ.xyz, q));
}

static inline __attribute__((always_inline))
float shadowAt(thread float3& p, thread const float3& n, thread float& thickness, constant VVUniforms& _302, texture2d<float> shadowtex0, sampler shadowtex0Smplr)
{
    thickness = 0.0;
    if (!shadowsOn(_302, shadowtex0, shadowtex0Smplr))
    {
        return 1.0;
    }
    float3 L = _302.vvShadowZ.xyz;
    bool surface = dot(n, n) > 0.0;
    float _966;
    if (surface)
    {
        float param = dot(n, L);
        _966 = saturate0(param);
    }
    else
    {
        _966 = 1.0;
    }
    float NdotL = _966;
    if (surface)
    {
        float3 param_1 = p;
        float3 param_2 = n;
        p = texelCentre(param_1, param_2, _302) + (n * (0.0199999995529651641845703125 + (0.0599999986588954925537109375 * (1.0 - NdotL))));
    }
    float3 param_3 = p;
    float3 ls = shadowSpace(param_3, _302);
    float extent = _302.vvShadowParams.x;
    float texel = _302.vvShadowParams.y;
    float res = _302.vvShadowParams.z;
    float edge = fast::max(abs(ls.x), abs(ls.y));
    if (edge >= extent)
    {
        return 1.0;
    }
    float ndl = fast::max(NdotL, 0.100000001490116119384765625);
    float bias0 = 0.0199999995529651641845703125 + ((texel * 0.5) * fast::min(sqrt(1.0 - (ndl * ndl)) / ndl, 4.0));
    float2 P = (((ls.xy / float2(extent)) * 0.5) + float2(0.5)) * res;
    float _1051;
    if (surface)
    {
        _1051 = 0.015625 / texel;
    }
    else
    {
        _1051 = 0.0;
    }
    float r = _1051;
    float lit = 0.0;
    float deepest = -1000000015047466219876688855040.0;
    float _1077;
    float _1087;
    for (int i = 0; i < 4; i++)
    {
        if ((i == 0) || (i == 2))
        {
            _1077 = -r;
        }
        else
        {
            _1077 = r;
        }
        if (i < 2)
        {
            _1087 = -r;
        }
        else
        {
            _1087 = r;
        }
        float2 o = float2(_1077, _1087);
        int2 t = clamp(int2(floor(P + o)), int2(0), int2(int(res)) - int2(1));
        float z = shadowtex0.read(uint2(t), 0).x;
        lit += ((z > (ls.z + bias0)) ? 0.0 : 1.0);
        deepest = fast::max(deepest, z);
    }
    thickness = fast::max(deepest - ls.z, 0.0);
    float _1135;
    if (surface)
    {
        _1135 = step(1.5, lit);
    }
    else
    {
        _1135 = lit * 0.25;
    }
    float v = _1135;
    return mix(v, 1.0, smoothstep(extent - 8.0, extent, edge));
}

static inline __attribute__((always_inline))
float3 cloudCamera(constant VVUniforms& _302, texture2d<float> cloudTex, sampler cloudTexSmplr)
{
    float2 period = float2(int2(cloudTex.get_width(), cloudTex.get_height())) * 12.0;
    return float3(mod(_302.cameraPosition.x, period.x), _302.cameraPosition.y, mod(_302.cameraPosition.z, period.y));
}

static inline __attribute__((always_inline))
bool cloudsKnown(constant VVUniforms& _302)
{
    return _302.cloudHeight > 1.0;
}

static inline __attribute__((always_inline))
float cloudBottom(constant VVUniforms& _302)
{
    return _302.cloudHeight;
}

static inline __attribute__((always_inline))
float2 cloudGrid(thread const float2& xz, constant VVUniforms& _302)
{
    return xz + float2(_302.cloudTime, 3.96000003814697265625);
}

static inline __attribute__((always_inline))
int2 cloudCellAt(thread const float2& xz, constant VVUniforms& _302)
{
    float2 param = xz;
    return int2(floor(cloudGrid(param, _302) / float2(12.0)));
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
float cloudShadow(thread const float3& world, thread const float3& light, constant VVUniforms& _302, texture2d<float> cloudTex, sampler cloudTexSmplr)
{
    bool _838 = !cloudsKnown(_302);
    bool _846;
    if (!_838)
    {
        _846 = light.y < 0.0199999995529651641845703125;
    }
    else
    {
        _846 = _838;
    }
    if (_846)
    {
        return 1.0;
    }
    float layer = cloudBottom(_302) + 2.0;
    if (world.y > layer)
    {
        return 1.0;
    }
    float2 hit = world.xz + (light.xz * ((layer - world.y) / light.y));
    float2 param = hit;
    int2 param_1 = cloudCellAt(param, _302);
    return cloudCell(param_1, cloudTex, cloudTexSmplr) ? 0.60000002384185791015625 : 1.0;
}

static inline __attribute__((always_inline))
float pow5(thread const float& x)
{
    float x2 = x * x;
    return (x2 * x2) * x;
}

static inline __attribute__((always_inline))
float ggx(thread const float& NdotH, thread const float& a2)
{
    float t = ((NdotH * NdotH) * (a2 - 1.0)) + 1.0;
    return a2 / ((t * t) * 3.1415927410125732421875);
}

static inline __attribute__((always_inline))
float smithG1(thread const float& NdotX, thread const float& k)
{
    return NdotX / (((NdotX * (1.0 - k)) + k) + 9.9999997473787516355514526367188e-05);
}

static inline __attribute__((always_inline))
uint cellHash(thread const float2& cell)
{
    uint2 q = uint2(int2(mod(cell, float2(256.0))));
    uint h = (q.x * 1597334677u) ^ (q.y * 3812015801u);
    h *= 2654435769u;
    h ^= (h >> 16u);
    h *= 2246822507u;
    h ^= (h >> 13u);
    return h;
}

static inline __attribute__((always_inline))
float causticNet(thread const float2& p, thread const float& f)
{
    float2 i = floor(p);
    float d1 = 9.0;
    float d2 = 9.0;
    float d3 = 9.0;
    for (int y = -1; y <= 1; y++)
    {
        for (int x = -1; x <= 1; x++)
        {
            float2 c = i + float2(float(x), float(y));
            float2 param = c;
            uint h = cellHash(param);
            uint g = (h * 668265261u) ^ (h >> 15u);
            float2 base = (float2(float(h & 255u), float((h >> 8u) & 255u)) * 0.0027450979687273502349853515625) + float2(0.1500000059604644775390625);
            float a = (float((h >> 16u) & 1023u) * 0.0061359233222901821136474609375) + ((f * 0.098174773156642913818359375) * (1.0 + float(g & 1u)));
            float r = 0.0599999986588954925537109375 + ((0.07999999821186065673828125 * float((g >> 1u) & 255u)) / 255.0);
            float d = length(((c + base) + (float2(cos(a), sin(a)) * r)) - p);
            if (d < d1)
            {
                d3 = d2;
                d2 = d1;
                d1 = d;
            }
            else
            {
                if (d < d2)
                {
                    d3 = d2;
                    d2 = d;
                }
                else
                {
                    if (d < d3)
                    {
                        d3 = d;
                    }
                }
            }
        }
    }
    float line = 1.0 - smoothstep(0.0, 0.2599999904632568359375, d2 - d1);
    float corner = 1.0 - smoothstep(0.0, 0.4000000059604644775390625, d3 - d1);
    return (line * line) * (0.300000011920928955078125 + (0.699999988079071044921875 * corner));
}

static inline __attribute__((always_inline))
float causticFactor(thread const float3& world, thread const float3& n, constant VVUniforms& _302)
{
    float2 w = mod(_302.cameraPosition.xz, float2(96.0)) + (world.xz - _302.cameraPosition.xz);
    float2 texel = (floor(w * 16.0) + float2(0.5)) / float2(16.0);
    float f = mod(floor(_302.frameTimeCounter / 0.0900000035762786865234375), 64.0);
    float2 param = texel / float2(0.375);
    float param_1 = f;
    float param_2 = n.y;
    return (causticNet(param, param_1) * 3.099999904632568359375) * saturate0(param_2);
}

static inline __attribute__((always_inline))
float eyeSky(constant VVUniforms& _302)
{
    float param = float(_302.eyeBrightnessSmooth.y) / 240.0;
    return saturate0(param);
}

static inline __attribute__((always_inline))
float skyResponse(thread const float& s, constant VVUniforms& _302)
{
    float s3 = (s * s) * s;
    float s5 = (s3 * s) * s;
    return mix(s5, s3, eyeSky(_302));
}

static inline __attribute__((always_inline))
float3 surfaceSkyLight(constant VVUniforms& _302)
{
    float _694;
    if (_302.vvKey.w > 0.5)
    {
        float3 param = _302.vvKey.xyz;
        float3 param_1 = _302.vvSun.xyz;
        float param_2 = maxOf(param) / fast::max(maxOf(param_1) * _302.vvSun.w, 9.9999999747524270787835121154785e-07);
        _694 = saturate0(param_2);
    }
    else
    {
        _694 = 0.0;
    }
    float sun = _694;
    return _302.vvAmbient.xyz * mix(1.0, 0.5, sun);
}

static inline __attribute__((always_inline))
float3 blockLight(thread const float& level0)
{
    float x = level0 * level0;
    return float3(x, x * mix(0.63999998569488525390625, 1.0, x), x * mix(0.4000000059604644775390625, 1.0, x * x)) * 5.625;
}

static inline __attribute__((always_inline))
float glowWhite(thread const int& cls)
{
    float _1549;
    if (cls == 32)
    {
        _1549 = 0.550000011920928955078125;
    }
    else
    {
        _1549 = (cls == 25) ? 0.3499999940395355224609375 : 0.100000001490116119384765625;
    }
    return _1549;
}

static inline __attribute__((always_inline))
float3 emission(thread const float3& albedo, thread const float& emissive, thread const float& white)
{
    float3 param = albedo;
    return mix(albedo, float3(luminance(param)), float3(white)) * (emissive * 321.70001220703125);
}

static inline __attribute__((always_inline))
float fogAmount(thread const float& dist, constant VVUniforms& _302)
{
    float param = (dist - _302.vvFog.x) * _302.vvFog.y;
    return fast::max(saturate0(param), 1.0 - exp((-dist) * _302.vvFog.z));
}

static inline __attribute__((always_inline))
float3 fogColour(thread const float3& dir, thread const float& skyLight, constant VVUniforms& _302)
{
    float3 param = dir;
    float3 sky = skyRadiance(param, _302);
    return sky * fast::max(skyLight, eyeSky(_302));
}

static inline __attribute__((always_inline))
float2 envBrdf(thread const float& NdotV, thread const float& roughness)
{
    float4 r = (float4(-1.0, -0.0274999998509883880615234375, -0.572000026702880859375, 0.02199999988079071044921875) * roughness) + float4(1.0, 0.0425000004470348358154296875, 1.03999996185302734375, -0.039999999105930328369140625);
    float a = (fast::min(r.x * r.x, exp2((-9.27999973297119140625) * NdotV)) * r.x) + r.y;
    return (float2(-1.03999996185302734375, 1.03999996185302734375) * a) + r.zw;
}

fragment vv_deferred_fs_out vv_deferred_fs(vv_deferred_fs_in in [[stage_in]], constant VVUniforms& _302 [[buffer(0)]], texture2d<float> colortex0 [[texture(0)]], texture2d<float> colortex1 [[texture(1)]], texture2d<float> colortex2 [[texture(2)]], texture2d<float> colortex7 [[texture(3)]], texture2d<float> depthtex1 [[texture(4)]], texture2d<float> shadowtex0 [[texture(5)]], texture2d<float> cloudTex [[texture(6)]], sampler colortex0Smplr [[sampler(0)]], sampler colortex1Smplr [[sampler(1)]], sampler colortex2Smplr [[sampler(2)]], sampler colortex7Smplr [[sampler(3)]], sampler depthtex1Smplr [[sampler(4)]], sampler shadowtex0Smplr [[sampler(5)]], sampler cloudTexSmplr [[sampler(6)]], float4 gl_FragCoord [[position]])
{
    vv_deferred_fs_out out = {};
    int2 p = int2(gl_FragCoord.xy);
    float4 g1 = colortex1.read(uint2(p), 0);
    float2 param = in.vUv;
    float param_1 = depthtex1.read(uint2(p), 0).x;
    float3 viewPos = viewAt(param, param_1, _302);
    float3 param_2 = viewPos;
    float3 pos = viewToPlayer(param_2, _302);
    float dist = length(pos);
    float3 V = pos / float3(fast::max(dist, 9.9999997473787516355514526367188e-06));
    out.outDirect = float4(0.0);
    out.outGlow = float4(0.0);
    if (g1.w < 0.5)
    {
        float2 param_3 = in.vUv;
        float param_4 = 1.0;
        float3 param_5 = viewAt(param_3, param_4, _302);
        float3 param_6 = float3(0.0);
        float3 param_7 = fast::normalize(viewToPlayer(param_5, _302) - viewToPlayer(param_6, _302));
        float3 sky = skyRadiance(param_7, _302);
        float3 param_8 = sky;
        present(param_8, _302, colortex7, colortex7Smplr, out.outColor);
        return out;
    }
    if (g1.w < 1.5)
    {
        float3 param_9 = colortex0.read(uint2(p), 0).xyz;
        present(param_9, _302, colortex7, colortex7Smplr, out.outColor);
        return out;
    }
    float4 g2 = colortex2.read(uint2(p), 0);
    float param_10 = g1.w;
    int cls = materialClass(param_10);
    float2 param_11 = g2.xy;
    float3 N = octDecode(param_11);
    float blockLevel = g2.z;
    float skyLevel = g2.w;
    float3 param_12 = g1.xyz;
    float3 _1993 = toLinear(param_12);
    float3 albedo = _1993;
    float3 world = pos + _302.cameraPosition;
    int param_13 = cls;
    float3 param_14 = g1.xyz;
    float3 param_15 = N;
    float3 param_16 = world;
    Surface s = surfaceOf(param_13, param_14, param_15, param_16);
    bool underwater = _302.isEyeInWater == 1;
    float3 L = keyDir(_302);
    float NdL = dot(N, L);
    float3 diffuse = float3(0.0);
    float3 specular = float3(0.0);
    float3 param_17 = _302.vvKey.xyz;
    bool _2029 = maxOf(param_17) > 0.0;
    bool _2037;
    if (_2029)
    {
        _2037 = (skyLevel >= 0.00196078442968428134918212890625) || underwater;
    }
    else
    {
        _2037 = _2029;
    }
    bool lightOn = _2037;
    bool _2050;
    if (lightOn)
    {
        bool _2042 = NdL > 0.0;
        bool _2049;
        if (!_2042)
        {
            _2049 = s.sss > 0.0;
        }
        else
        {
            _2049 = _2042;
        }
        _2050 = _2049;
    }
    else
    {
        _2050 = lightOn;
    }
    if (_2050)
    {
        float3 param_18 = pos;
        float3 param_19 = N;
        float param_20;
        float _2060 = shadowAt(param_18, param_19, param_20, _302, shadowtex0, shadowtex0Smplr);
        float thickness = param_20;
        float shadow = _2060;
        float3 param_21 = pos;
        float3 param_22 = N;
        float3 param_23 = texelCentre(param_21, param_22, _302) + cloudCamera(_302, cloudTex, cloudTexSmplr);
        float3 param_24 = L;
        float visibility = fast::min(shadow, cloudShadow(param_23, param_24, _302, cloudTex, cloudTexSmplr));
        float NdotL = fast::max(NdL, 0.0);
        float NdotV = fast::max(dot(N, -V), 0.0);
        float front = mix(NdotL, fast::max((NdL + 0.5) / 2.25, 0.0), s.sss);
        float back = (fast::max((0.5 - NdL) / 2.25, 0.0) * s.sss) * exp((-thickness) * 1.5);
        float3 H = fast::normalize(L - V);
        float alpha = fast::max(s.roughness, 0.0500000007450580596923828125);
        alpha *= alpha;
        float k = alpha * 0.5;
        float param_25 = 1.0 - dot(-V, H);
        float param_26 = saturate0(param_25);
        float F = 0.039999999105930328369140625 + (0.959999978542327880859375 * pow5(param_26));
        float param_27 = fast::max(dot(N, H), 0.0);
        float param_28 = alpha * alpha;
        float D = ggx(param_27, param_28);
        float param_29 = NdotV;
        float param_30 = k;
        float param_31 = NdotL;
        float param_32 = k;
        float G = smithG1(param_29, param_30) * smithG1(param_31, param_32);
        float3 lambert = albedo * 0.31830990314483642578125;
        float3 radiance = _302.vvKey.xyz * ((_302.vvKey.w > 0.5) ? 1.5 : 1.0);
        if (underwater)
        {
            float3 param_33 = world;
            float3 param_34 = N;
            radiance *= causticFactor(param_33, param_34, _302);
        }
        diffuse = ((lambert * back) + ((lambert * ((1.0 - F) * front)) * visibility)) * radiance;
        specular = (float3((((F * D) * G) / (((NdotL * NdotV) * 4.0) + 9.9999997473787516355514526367188e-05)) * NdotL) * visibility) * radiance;
    }
    float param_35 = skyLevel;
    float share = skyResponse(param_35, _302);
    float3 skyLight = surfaceSkyLight(_302);
    float floorLight = _302.vvAmbient.w;
    if (underwater)
    {
        float _2230;
        if (skyLevel > 0.0)
        {
            _2230 = (1.0 - skyLevel) * 15.0;
        }
        else
        {
            _2230 = fast::max(15.0, 63.0 - world.y);
        }
        float depth = _2230;
        share = fast::max(share, exp((-depth) * 0.0199999995529651641845703125) * 2.5);
        float3 param_36 = _302.vvAmbient.xyz;
        skyLight = float3(0.066666670143604278564453125, 0.3960784375667572021484375, 0.690196096897125244140625) * maxOf(param_36);
        floorLight *= 4.0;
    }
    float held = float(max(_302.heldBlockLightValue, _302.heldBlockLightValue2));
    float param_37 = (held - dist) / 15.0;
    float level0 = fast::max(blockLevel, saturate0(param_37));
    float param_38 = level0;
    float3 ambient = fast::max(blockLight(param_38) + (skyLight * share), float3(floorLight));
    int param_39 = cls;
    float3 param_40 = albedo;
    float param_41 = s.emissive;
    float param_42 = glowWhite(param_39);
    float3 col = ((diffuse + specular) + (albedo * ambient)) + emission(param_40, param_41, param_42);
    col *= (1.0 + ((_302.nightVision * 4.0) * (1.0 - skyLevel)));
    float param_43 = dist;
    float fogT = fogAmount(param_43, _302);
    float3 param_44 = V;
    float param_45 = skyLevel;
    col = mix(col, fogColour(param_44, param_45, _302), float3(fogT));
    float param_46 = dot(N, -V);
    float NdotV_1 = saturate0(param_46);
    float3 R = reflect(V, N);
    float3 envDir = fast::normalize(mix(R, N, float3(s.roughness * s.roughness)));
    float skyFade = smoothstep(0.800000011920928955078125, 1.0, skyLevel);
    float param_47 = NdotV_1;
    float param_48 = s.roughness;
    float2 brdf = envBrdf(param_47, param_48);
    float3 param_49 = envDir;
    float3 env = skyRadiance(param_49, _302) * ((0.5 * skyFade) * skyFade);
    col += ((env * ((0.039999999105930328369140625 * brdf.x) + brdf.y)) * (1.0 - fogT));
    float3 param_50 = col;
    present(param_50, _302, colortex7, colortex7Smplr, out.outColor);
    out.outDirect = float4((diffuse + specular) * (1.0 - fogT), 1.0);
    float param_51 = s.emissive;
    out.outGlow = float4(saturate0(param_51) * (1.0 - fogT), 0.0, 0.0, 1.0);
    return out;
}

