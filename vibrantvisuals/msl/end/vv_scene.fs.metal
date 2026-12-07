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

constant spvUnsafeArray<float3, 6> _2253 = spvUnsafeArray<float3, 6>({ float3(0.0, 1.0, 0.0), float3(0.0, -1.0, 0.0), float3(1.0, 0.0, 0.0), float3(-1.0, 0.0, 0.0), float3(0.0, 0.0, 1.0), float3(0.0, 0.0, -1.0) });

struct vv_vv_scene_fs_out
{
    float4 outColor [[color(0)]];
};

struct vv_vv_scene_fs_in
{
    float2 vUv [[user(locn0)]];
};

static inline __attribute__((always_inline))
float3 viewToPlayer(thread const float3& v, constant VVUniforms& _270)
{
    return (float3x3(_270.gbufferModelViewInverse[0].xyz, _270.gbufferModelViewInverse[1].xyz, _270.gbufferModelViewInverse[2].xyz) * v) + _270.gbufferModelViewInverse[3].xyz;
}

static inline __attribute__((always_inline))
float3 viewAt(thread const float2& uv, thread const float& d, constant VVUniforms& _270)
{
    float4 p = _270.gbufferProjectionInverse * float4((float3(uv, d) * 2.0) - float3(1.0), 1.0);
    return p.xyz / float3(p.w);
}

static inline __attribute__((always_inline))
float3 keyDir(constant VVUniforms& _270)
{
    float3 _394;
    if (dot(_270.shadowLightPosition, _270.shadowLightPosition) > 1.0)
    {
        _394 = fast::normalize(float3x3(_270.gbufferModelViewInverse[0].xyz, _270.gbufferModelViewInverse[1].xyz, _270.gbufferModelViewInverse[2].xyz) * _270.shadowLightPosition);
    }
    else
    {
        _394 = float3(0.0, 1.0, 0.0);
    }
    return _394;
}

static inline __attribute__((always_inline))
int waterTexBlk(thread const float4& water)
{
    return int(floor((water.x + 1.0) / 4.0) + 0.5);
}

static inline __attribute__((always_inline))
float3 octDecode(thread const float2& p)
{
    float3 n = float3(p, (1.0 - abs(p.x)) - abs(p.y));
    float t = fast::max(-n.z, 0.0);
    float _349 = n.x;
    float _354 = n.y;
    float3 _359 = n;
    float2 _361 = _359.xy - (float2((_349 >= 0.0) ? 1.0 : (-1.0), (_354 >= 0.0) ? 1.0 : (-1.0)) * t);
    n.x = _361.x;
    n.y = _361.y;
    return fast::normalize(n);
}

static inline __attribute__((always_inline))
float3 waterNormal(thread const float4& water)
{
    float2 param = float2(water.x - (4.0 * floor((water.x + 1.0) / 4.0)), water.y);
    return octDecode(param);
}

static inline __attribute__((always_inline))
float saturate0(thread const float& x)
{
    return fast::clamp(x, 0.0, 1.0);
}

static inline __attribute__((always_inline))
float maxOf(thread const float3& c)
{
    return fast::max(c.x, fast::max(c.y, c.z));
}

static inline __attribute__((always_inline))
bool shadowsOn(constant VVUniforms& _270, texture2d<float> shadowtex0, sampler shadowtex0Smplr)
{
    bool _741 = _270.vvShadowOrigin.w > 0.5;
    bool _750;
    if (_741)
    {
        _750 = int2(shadowtex0.get_width(), shadowtex0.get_height()).x > 1;
    }
    else
    {
        _750 = _741;
    }
    return _750;
}

static inline __attribute__((always_inline))
float3 texelCentre(thread const float3& p, thread const float3& n, constant VVUniforms& _270)
{
    float3 toCentre = float3(0.03125) - mod(p + mod(_270.cameraPosition, float3(0.0625)), float3(0.0625));
    return (p + toCentre) - (n * dot(toCentre, n));
}

static inline __attribute__((always_inline))
float3 shadowSpace(thread const float3& p, constant VVUniforms& _270)
{
    float3 q = p - _270.vvShadowOrigin.xyz;
    return float3(dot(_270.vvShadowX.xyz, q), dot(_270.vvShadowY.xyz, q), dot(_270.vvShadowZ.xyz, q));
}

static inline __attribute__((always_inline))
float shadowAt(thread float3& p, thread const float3& n, thread float& thickness, constant VVUniforms& _270, texture2d<float> shadowtex0, sampler shadowtex0Smplr)
{
    thickness = 0.0;
    if (!shadowsOn(_270, shadowtex0, shadowtex0Smplr))
    {
        return 1.0;
    }
    float3 L = _270.vvShadowZ.xyz;
    bool surface = dot(n, n) > 0.0;
    float _820;
    if (surface)
    {
        float param = dot(n, L);
        _820 = saturate0(param);
    }
    else
    {
        _820 = 1.0;
    }
    float NdotL = _820;
    if (surface)
    {
        float3 param_1 = p;
        float3 param_2 = n;
        p = texelCentre(param_1, param_2, _270) + (n * (0.0199999995529651641845703125 + (0.0599999986588954925537109375 * (1.0 - NdotL))));
    }
    float3 param_3 = p;
    float3 ls = shadowSpace(param_3, _270);
    float extent = _270.vvShadowParams.x;
    float texel = _270.vvShadowParams.y;
    float res = _270.vvShadowParams.z;
    float edge = fast::max(abs(ls.x), abs(ls.y));
    if (edge >= extent)
    {
        return 1.0;
    }
    float ndl = fast::max(NdotL, 0.100000001490116119384765625);
    float bias0 = 0.0199999995529651641845703125 + ((texel * 0.5) * fast::min(sqrt(1.0 - (ndl * ndl)) / ndl, 4.0));
    float2 P = (((ls.xy / float2(extent)) * 0.5) + float2(0.5)) * res;
    float _905;
    if (surface)
    {
        _905 = 0.015625 / texel;
    }
    else
    {
        _905 = 0.0;
    }
    float r = _905;
    float lit = 0.0;
    float deepest = -1000000015047466219876688855040.0;
    float _933;
    float _943;
    for (int i = 0; i < 4; i++)
    {
        if ((i == 0) || (i == 2))
        {
            _933 = -r;
        }
        else
        {
            _933 = r;
        }
        if (i < 2)
        {
            _943 = -r;
        }
        else
        {
            _943 = r;
        }
        float2 o = float2(_933, _943);
        int2 t = clamp(int2(floor(P + o)), int2(0), int2(int(res)) - int2(1));
        float z = shadowtex0.read(uint2(t), 0).x;
        lit += ((z > (ls.z + bias0)) ? 0.0 : 1.0);
        deepest = fast::max(deepest, z);
    }
    thickness = fast::max(deepest - ls.z, 0.0);
    float _991;
    if (surface)
    {
        _991 = step(1.5, lit);
    }
    else
    {
        _991 = lit * 0.25;
    }
    float v = _991;
    return mix(v, 1.0, smoothstep(extent - 8.0, extent, edge));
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
float causticFactor(thread const float3& world, thread const float3& n, constant VVUniforms& _270)
{
    float2 w = mod(_270.cameraPosition.xz, float2(96.0)) + (world.xz - _270.cameraPosition.xz);
    float2 texel = (floor(w * 16.0) + float2(0.5)) / float2(16.0);
    float f = mod(floor(_270.frameTimeCounter / 0.0900000035762786865234375), 64.0);
    float2 param = texel / float2(0.375);
    float param_1 = f;
    float param_2 = n.y;
    return (causticNet(param, param_1) * 3.099999904632568359375) * saturate0(param_2);
}

static inline __attribute__((always_inline))
float eyeSky()
{
    return 1.0;
}

static inline __attribute__((always_inline))
float phaseHG(thread const float& g, thread const float& c)
{
    float d = fast::max((1.0 + (g * g)) - ((2.0 * g) * c), 0.001000000047497451305389404296875);
    return ((1.0 - (g * g)) * 0.079577468335628509521484375) / (d * sqrt(d));
}

static inline __attribute__((always_inline))
float3 cloudCamera(constant VVUniforms& _270, texture2d<float> cloudTex, sampler cloudTexSmplr)
{
    float2 period = float2(int2(cloudTex.get_width(), cloudTex.get_height())) * 12.0;
    return float3(mod(_270.cameraPosition.x, period.x), _270.cameraPosition.y, mod(_270.cameraPosition.z, period.y));
}

static inline __attribute__((always_inline))
bool cloudsKnown(constant VVUniforms& _270)
{
    return _270.cloudHeight > 1.0;
}

static inline __attribute__((always_inline))
float cloudBottom(constant VVUniforms& _270)
{
    return _270.cloudHeight;
}

static inline __attribute__((always_inline))
float2 cloudGrid(thread const float2& xz, constant VVUniforms& _270)
{
    return xz + float2(_270.cloudTime, 3.96000003814697265625);
}

static inline __attribute__((always_inline))
int2 cloudCellAt(thread const float2& xz, constant VVUniforms& _270)
{
    float2 param = xz;
    return int2(floor(cloudGrid(param, _270) / float2(12.0)));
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
float cloudShadow(thread const float3& world, thread const float3& light, constant VVUniforms& _270, texture2d<float> cloudTex, sampler cloudTexSmplr)
{
    bool _693 = !cloudsKnown(_270);
    bool _701;
    if (!_693)
    {
        _701 = light.y < 0.0199999995529651641845703125;
    }
    else
    {
        _701 = _693;
    }
    if (_701)
    {
        return 1.0;
    }
    float layer = cloudBottom(_270) + 2.0;
    if (world.y > layer)
    {
        return 1.0;
    }
    float2 hit = world.xz + (light.xz * ((layer - world.y) / light.y));
    float2 param = hit;
    int2 param_1 = cloudCellAt(param, _270);
    return cloudCell(param_1, cloudTex, cloudTexSmplr) ? 0.60000002384185791015625 : 1.0;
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
float pow5(thread const float& x)
{
    float x2 = x * x;
    return (x2 * x2) * x;
}

static inline __attribute__((always_inline))
float waterFresnel(thread const float& c)
{
    float param = 1.0 - c;
    float param_1 = saturate0(param);
    return 0.0199999995529651641845703125 + (0.980000019073486328125 * pow5(param_1));
}

static inline __attribute__((always_inline))
float skyResponse(thread const float& s)
{
    float s3 = (s * s) * s;
    float s5 = (s3 * s) * s;
    return mix(s5, s3, eyeSky());
}

static inline __attribute__((always_inline))
float3 blockLight(thread const float& level0)
{
    float x = level0 * level0;
    return float3(x, x * mix(0.63999998569488525390625, 1.0, x), x * mix(0.4000000059604644775390625, 1.0, x * x)) * 5.625;
}

static inline __attribute__((always_inline))
float3 mediumColour(thread const float3& tint, thread const float3& skyAtEye, constant VVUniforms& _270)
{
    float param = float(_270.eyeBrightnessSmooth.x) / 240.0;
    float param_1 = saturate0(param);
    float3 blockAtEye = blockLight(param_1) * 2.0;
    return fast::max(skyAtEye + blockAtEye, float3(_270.vvAmbient.w * 6.0)) * tint;
}

static inline __attribute__((always_inline))
float3 sunDir(constant VVUniforms& _270)
{
    return fast::normalize(float3x3(_270.gbufferModelViewInverse[0].xyz, _270.gbufferModelViewInverse[1].xyz, _270.gbufferModelViewInverse[2].xyz) * _270.sunPosition);
}

static inline __attribute__((always_inline))
float luminance(thread const float3& c)
{
    return dot(c, float3(0.2125999927520751953125, 0.715200006961822509765625, 0.072200000286102294921875));
}

static inline __attribute__((always_inline))
float3 underwaterFog(constant VVUniforms& _270)
{
    float3 tint = float3(0.066666670143604278564453125, 0.3960784375667572021484375, 0.690196096897125244140625);
    float3 param = _270.vvAmbient.xyz;
    float3 param_1 = tint;
    float3 param_2 = tint * maxOf(param);
    float3 fog = mediumColour(param_1, param_2, _270);
    float3 target = float3(mix(float2(0.007000000216066837310791015625, 0.20999999344348907470703125), float2(0.02999999932944774627685546875, 0.38999998569488525390625), float2(smoothstep(-0.0500000007450580596923828125, 0.1500000059604644775390625, sunDir(_270).y))), 1.0);
    float3 param_3 = fog;
    float3 param_4 = target;
    return target * (luminance(param_3) / luminance(param_4));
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
float3 skyRadiance(thread const float3& dir, constant VVUniforms& _270)
{
    float h = dir.y + 0.25;
    float param = h;
    float param_1 = _270.vvHorizon.w;
    float3 gradient = mix(_270.vvZenith.xyz, _270.vvHorizon.xyz, float3(bandFade(param, param_1))) * (_270.vvZenith.w * 0.079577468335628509521484375);
    return gradient * (150.0 * (1.0 + (dir.y * dir.y)));
}

static inline __attribute__((always_inline))
float2 screenSize(constant VVUniforms& _270)
{
    return float2(_270.viewWidth, _270.viewHeight);
}

static inline __attribute__((always_inline))
float2 envBrdf(thread const float& NdotV, thread const float& roughness)
{
    float4 r = (float4(-1.0, -0.0274999998509883880615234375, -0.572000026702880859375, 0.02199999988079071044921875) * roughness) + float4(1.0, 0.0425000004470348358154296875, 1.03999996185302734375, -0.039999999105930328369140625);
    float a = (fast::min(r.x * r.x, exp2((-9.27999973297119140625) * NdotV)) * r.x) + r.y;
    return (float2(-1.03999996185302734375, 1.03999996185302734375) * a) + r.zw;
}

static inline __attribute__((always_inline))
float fogAmount(thread const float& dist, constant VVUniforms& _270)
{
    float param = (dist - _270.vvFog.x) * _270.vvFog.y;
    return fast::max(saturate0(param), 1.0 - exp((-dist) * _270.vvFog.z));
}

static inline __attribute__((always_inline))
float3 fogColour(thread const float3& dir, thread const float& skyLight, constant VVUniforms& _270)
{
    float3 param = dir;
    float3 sky = skyRadiance(param, _270);
    sky *= 0.00313999992795288562774658203125;
    return sky * fast::max(skyLight, eyeSky());
}

static inline __attribute__((always_inline))
float3 toLinear(thread float3& c)
{
    c = fast::max(c, float3(0.0));
    return mix(c / float3(12.9200000762939453125), powr((c + float3(0.054999999701976776123046875)) / float3(1.05499994754791259765625), float3(2.400000095367431640625)), step(float3(0.040449999272823333740234375), c));
}

static inline __attribute__((always_inline))
float3 surfaceSkyLight(constant VVUniforms& _270)
{
    float _543;
    if (_270.vvKey.w > 0.5)
    {
        float3 param = _270.vvKey.xyz;
        float3 param_1 = _270.vvSun.xyz;
        float param_2 = maxOf(param) / fast::max(maxOf(param_1) * _270.vvSun.w, 9.9999999747524270787835121154785e-07);
        _543 = saturate0(param_2);
    }
    else
    {
        _543 = 0.0;
    }
    float sun = _543;
    return _270.vvAmbient.xyz * mix(1.0, 0.5, sun);
}

static inline __attribute__((always_inline))
float waterReflectance(thread const float& cosView, thread const bool& fromBelow)
{
    if (!fromBelow)
    {
        float param = cosView;
        return waterFresnel(param);
    }
    float sin2 = 1.0 - (cosView * cosView);
    float _1063;
    if (sin2 > 0.56529998779296875)
    {
        _1063 = 1.0;
    }
    else
    {
        float param_1 = sqrt(1.0 - (sin2 * 1.76890003681182861328125));
        _1063 = waterFresnel(param_1);
    }
    return _1063;
}

static inline __attribute__((always_inline))
float3 finite(thread const float3& c)
{
    bool _222 = any(isnan(c));
    bool _229;
    if (!_222)
    {
        _229 = any(isinf(c));
    }
    else
    {
        _229 = _222;
    }
    float3 _230;
    if (_229)
    {
        _230 = float3(0.0);
    }
    else
    {
        _230 = fast::clamp(c, float3(0.0), float3(65000.0));
    }
    return _230;
}

fragment vv_vv_scene_fs_out vv_vv_scene_fs(vv_vv_scene_fs_in in [[stage_in]], constant VVUniforms& _270 [[buffer(0)]], texture2d<float> colortex0 [[texture(0)]], texture2d<float> colortex2 [[texture(1)]], texture2d<float> colortex3 [[texture(2)]], texture2d<float> colortex4 [[texture(3)]], texture2d<float> colortex5 [[texture(4)]], texture2d<float> colortex6 [[texture(5)]], texture2d<float> colortex8 [[texture(6)]], texture2d<float> depthtex1 [[texture(7)]], texture2d<float> shadowtex0 [[texture(8)]], texture2d<float> cloudTex [[texture(9)]], sampler colortex0Smplr [[sampler(0)]], sampler colortex2Smplr [[sampler(1)]], sampler colortex3Smplr [[sampler(2)]], sampler colortex4Smplr [[sampler(3)]], sampler colortex5Smplr [[sampler(4)]], sampler colortex6Smplr [[sampler(5)]], sampler colortex8Smplr [[sampler(6)]], sampler depthtex1Smplr [[sampler(7)]], sampler shadowtex0Smplr [[sampler(8)]], sampler cloudTexSmplr [[sampler(9)]], float4 gl_FragCoord [[position]])
{
    vv_vv_scene_fs_out out = {};
    int2 p = int2(gl_FragCoord.xy);
    float3 col = colortex0.read(uint2(p), 0).xyz;
    float4 objects = colortex4.read(uint2(p), 0);
    float4 vol = colortex8.sample(colortex8Smplr, in.vUv);
    float4 water = colortex3.read(uint2(p), 0);
    float opaqueDepth = depthtex1.read(uint2(p), 0).x;
    bool sky = opaqueDepth >= 1.0;
    bool hasWater = water.w > 0.0;
    float3 param = float3(0.0);
    float3 eye = viewToPlayer(param, _270);
    float2 param_1 = in.vUv;
    float param_2 = 1.0;
    float3 param_3 = viewAt(param_1, param_2, _270);
    float3 dir = fast::normalize(viewToPlayer(param_3, _270) - eye);
    float renderDist = fast::max(_270.far, 16.0);
    float _1544;
    if (sky)
    {
        _1544 = renderDist;
    }
    else
    {
        float2 param_4 = in.vUv;
        float param_5 = opaqueDepth;
        _1544 = length(viewAt(param_4, param_5, _270));
    }
    float floorDist = _1544;
    bool underwater = _270.isEyeInWater == 1;
    float3 L = keyDir(_270);
    if (hasWater)
    {
        float z = water.z;
        float cover = floor(z / 4.0);
        float rest = z - (cover * 4.0);
        bool covered = rest >= 2.0;
        float skyLevel = rest - (covered ? 2.0 : 0.0);
        float coverage = cover / 255.0;
        float surfaceDist = water.w;
        float3 pos = eye + (dir * surfaceDist);
        float3 V = dir;
        float4 param_6 = water;
        int texBlk = waterTexBlk(param_6);
        float4 param_7 = water;
        float3 N = waterNormal(param_7);
        float3 before = col;
        float param_8 = dot(N, -V);
        float NdotV = saturate0(param_8);
        bool _1619 = !underwater;
        bool _1628;
        if (_1619)
        {
            float3 param_9 = _270.vvKey.xyz;
            _1628 = maxOf(param_9) > 0.0;
        }
        else
        {
            _1628 = _1619;
        }
        float _1629;
        float thickness;
        if (_1628)
        {
            float3 param_10 = pos;
            float3 param_11 = float3(0.0, 1.0, 0.0);
            float param_12;
            float _1637 = shadowAt(param_10, param_11, param_12, _270, shadowtex0, shadowtex0Smplr);
            thickness = param_12;
            _1629 = _1637;
        }
        else
        {
            _1629 = 0.0;
        }
        float surfaceLit = _1629;
        if (!underwater)
        {
            float path = fast::max(fast::min(floorDist, renderDist) - fast::min(surfaceDist, renderDist), 0.0);
            if (!sky)
            {
                float3 floorPos = eye + (dir * floorDist);
                float2 param_13 = colortex2.read(uint2(p), 0).xy;
                float3 floorN = octDecode(param_13);
                float3 param_14 = floorPos + _270.cameraPosition;
                float3 param_15 = floorN;
                col = fast::max(col + ((colortex5.read(uint2(p), 0).xyz * exp((-path) * 0.11200000345706939697265625)) * (causticFactor(param_14, param_15, _270) - 1.0)), float3(0.0));
            }
            float param_16 = 0.60000002384185791015625;
            float param_17 = dot(V, L);
            float3 inLight = (fast::max(_270.vvAmbient.xyz * eyeSky(), float3(_270.vvAmbient.w)) * 0.079577468335628509521484375) + (_270.vvKey.xyz * (surfaceLit * phaseHG(param_16, param_17)));
            float colourPath = path + (1.5 * exp((-path) / 1.5));
            float T = exp((-colourPath) * 0.11200000345706939697265625);
            col = ((col * T) + ((float3(0.02290000021457672119140625, 0.254000008106231689453125, 0.926999986171722412109375) * (1.0 - T)) * inLight)) * exp(float3(0.3089999854564666748046875, 0.061099998652935028076171875, 0.0410999990999698638916015625) * (-colourPath));
        }
        float3 spec = float3(0.0);
        bool _1764 = (!underwater) && (skyLevel >= 0.00196078442968428134918212890625);
        bool _1773;
        if (_1764)
        {
            float3 param_18 = _270.vvKey.xyz;
            _1773 = maxOf(param_18) > 0.0;
        }
        else
        {
            _1773 = _1764;
        }
        bool _1779;
        if (_1773)
        {
            _1779 = L.y > 0.0;
        }
        else
        {
            _1779 = _1773;
        }
        bool _1786;
        if (_1779)
        {
            _1786 = dot(N, L) > 0.0;
        }
        else
        {
            _1786 = _1779;
        }
        if (_1786)
        {
            float3 param_19 = pos;
            float3 param_20 = float3(0.0, 1.0, 0.0);
            float3 param_21 = texelCentre(param_19, param_20, _270) + cloudCamera(_270, cloudTex, cloudTexSmplr);
            float3 param_22 = L;
            float vis = fast::min(surfaceLit, cloudShadow(param_21, param_22, _270, cloudTex, cloudTexSmplr));
            float3 H = fast::normalize(L - V);
            float alpha = 0.0063999998383224010467529296875;
            float k = alpha * 0.5;
            float NdotL = dot(N, L);
            float param_23 = fast::max(dot(N, H), 0.0);
            float param_24 = alpha * alpha;
            float D = ggx(param_23, param_24);
            float param_25 = NdotV;
            float param_26 = k;
            float param_27 = NdotL;
            float param_28 = k;
            float G = smithG1(param_25, param_26) * smithG1(param_27, param_28);
            float param_29 = fast::max(dot(-V, H), 0.0);
            spec = (float3((((D * G) * waterFresnel(param_29)) / (((NdotL * NdotV) * 4.0) + 9.9999997473787516355514526367188e-05)) * NdotL) * vis) * _270.vvKey.xyz;
        }
        float skyFade = smoothstep(0.800000011920928955078125, 1.0, skyLevel);
        skyFade *= skyFade;
        float param_30 = skyLevel;
        float3 ambient = fast::max(_270.vvAmbient.xyz * skyResponse(param_30), float3(_270.vvAmbient.w));
        float param_31 = NdotV;
        spec += (ambient * ((1.0 - skyFade) * waterFresnel(param_31)));
        float3 env;
        if (underwater)
        {
            env = underwaterFog(_270);
        }
        else
        {
            float3 R = reflect(V, N);
            float3 param_32 = R;
            env = skyRadiance(param_32, _270) * (skyFade * 0.5);
            float2 o = float2(1.0) / screenSize(_270);
            float4 hit = (((colortex6.sample(colortex6Smplr, (in.vUv - o)) + colortex6.sample(colortex6Smplr, (in.vUv + o))) + colortex6.sample(colortex6Smplr, (in.vUv + float2(o.x, -o.y)))) + colortex6.sample(colortex6Smplr, (in.vUv + float2(-o.x, o.y)))) * 0.25;
            env = (env * (1.0 - hit.w)) + hit.xyz;
        }
        float param_33 = NdotV;
        float param_34 = 0.07999999821186065673828125;
        float2 brdf = envBrdf(param_33, param_34);
        env *= ((0.062899999320507049560546875 * brdf.x) + brdf.y);
        float _1974;
        if (underwater)
        {
            _1974 = 0.0;
        }
        else
        {
            float param_35 = surfaceDist;
            _1974 = fogAmount(param_35, _270);
        }
        float fogT = _1974;
        float3 param_36 = V;
        float param_37 = skyLevel;
        float3 surface = mix(spec, fogColour(param_36, param_37, _270), float3(fogT)) + (env * (1.0 - fogT));
        if (abs(N.y) < 0.5)
        {
            float3 param_38 = float3(0.24705882370471954345703125, 0.4627451002597808837890625, 0.894117653369903564453125) * (float(texBlk & 31) / 31.0);
            float3 _2016 = toLinear(param_38);
            float3 albedo = _2016;
            float3 param_39 = _270.vvKey.xyz;
            float _2024;
            if (maxOf(param_39) > 0.0)
            {
                float3 param_40 = pos;
                float3 param_41 = N;
                float param_42;
                float _2032 = shadowAt(param_40, param_41, param_42, _270, shadowtex0, shadowtex0Smplr);
                thickness = param_42;
                float3 param_43 = pos + cloudCamera(_270, cloudTex, cloudTexSmplr);
                float3 param_44 = L;
                _2024 = fast::min(_2032, cloudShadow(param_43, param_44, _270, cloudTex, cloudTexSmplr));
            }
            else
            {
                _2024 = 0.0;
            }
            float lit = _2024;
            float param_45 = float(texBlk >> 5) / 15.0;
            float param_46 = skyLevel;
            float3 light = fast::max(blockLight(param_45) + (surfaceSkyLight(_270) * skyResponse(param_46)), float3(_270.vvAmbient.w)) + (_270.vvKey.xyz * ((fast::max(dot(N, L), 0.0) * lit) * 0.31830990314483642578125));
            col = mix(col, albedo * light, float3(0.4199999868869781494140625));
        }
        float param_47 = NdotV;
        bool param_48 = underwater;
        col = surface + ((col * (1.0 - waterReflectance(param_47, param_48))) * (1.0 - fogT));
        if (covered)
        {
            col = mix(col, before, float3(coverage));
        }
        floorDist = surfaceDist;
    }
    if (underwater)
    {
        float3 param_49 = _270.vvKey.xyz;
        float _2115;
        if (maxOf(param_49) > 0.0)
        {
            float3 param_50 = eye;
            float3 param_51 = float3(0.0);
            float param_52;
            float _2123 = shadowAt(param_50, param_51, param_52, _270, shadowtex0, shadowtex0Smplr);
            float thickness_1 = param_52;
            _2115 = _2123;
        }
        else
        {
            _2115 = 0.0;
        }
        float lit_1 = _2115;
        float param_53 = 0.60000002384185791015625;
        float param_54 = dot(dir, L);
        float3 inLight_1 = (fast::max(_270.vvAmbient.xyz * eyeSky(), float3(_270.vvAmbient.w)) * 0.079577468335628509521484375) + (_270.vvKey.xyz * (lit_1 * phaseHG(param_53, param_54)));
        float T_1 = exp((-floorDist) * 0.11200000345706939697265625);
        col = (col * T_1) + ((float3(0.02290000021457672119140625, 0.254000008106231689453125, 0.926999986171722412109375) * (1.0 - T_1)) * inLight_1);
        float param_55 = _270.vvWeather.z;
        float param_56 = floorDist / (60.0 * mix(0.25, 1.0, saturate0(param_55)));
        col = mix(col, underwaterFog(_270), float3(saturate0(param_56)));
    }
    else
    {
        if (_270.isEyeInWater == 2)
        {
            float3 param_57 = float3(0.60000002384185791015625, 0.101960785686969757080078125, 0.0);
            float3 _2191 = toLinear(param_57);
            float param_58 = (floorDist / 0.63999998569488525390625) * 1.5;
            col = mix(col, _2191 * 4.0, float3(saturate0(param_58)));
        }
        else
        {
            if (_270.isEyeInWater == 3)
            {
                float3 param_59 = float3(0.6235294342041015625, 0.7333333492279052734375, 0.784313738346099853515625);
                float3 _2212 = toLinear(param_59);
                float param_60 = eyeSky();
                float3 param_61 = _2212;
                float3 param_62 = _270.vvAmbient.xyz * skyResponse(param_60);
                float param_63 = floorDist / 2.0;
                col = mix(col, mediumColour(param_61, param_62, _270), float3(saturate0(param_63)));
            }
            else
            {
                col = (col * vol.w) + vol.xyz;
            }
        }
    }
    float3 param_64 = col;
    out.outColor = float4(finite(param_64), 1.0);
    return out;
}

