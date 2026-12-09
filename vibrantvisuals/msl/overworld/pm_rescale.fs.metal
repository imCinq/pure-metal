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

constant spvUnsafeArray<float3, 6> _1224 = spvUnsafeArray<float3, 6>({ float3(0.0, 1.0, 0.0), float3(0.0, -1.0, 0.0), float3(1.0, 0.0, 0.0), float3(-1.0, 0.0, 0.0), float3(0.0, 0.0, 1.0), float3(0.0, 0.0, -1.0) });

struct vv_pm_rescale_fs_out
{
    float4 outColor [[color(0)]];
    float4 outSky [[color(1)]];
};

struct vv_pm_rescale_fs_in
{
    float2 vUv [[user(locn0)]];
};

static inline __attribute__((always_inline))
float saturate0(thread const float& x)
{
    return fast::clamp(x, 0.0, 1.0);
}

static inline __attribute__((always_inline))
float3 finite(thread const float3& c)
{
    bool _126 = any(isnan(c));
    bool _133;
    if (!_126)
    {
        _133 = any(isinf(c));
    }
    else
    {
        _133 = _126;
    }
    float3 _134;
    if (_133)
    {
        _134 = float3(0.0);
    }
    else
    {
        _134 = fast::clamp(c, float3(0.0), float3(65000.0));
    }
    return _134;
}

static inline __attribute__((always_inline))
float3 toLinear(thread float3& c)
{
    c = fast::max(c, float3(0.0));
    return mix(c / float3(12.9200000762939453125), powr((c + float3(0.054999999701976776123046875)) / float3(1.05499994754791259765625), float3(2.400000095367431640625)), step(float3(0.040449999272823333740234375), c));
}

static inline __attribute__((always_inline))
float sceneLuminance(constant VVUniforms& _177, texture2d<float> colortex7, sampler colortex7Smplr)
{
    float a = colortex7.read(uint2(int2(0)), 0).x;
    return (((_177.frameCounter > 1) && (a > 0.0)) && (a < 1000000.0)) ? a : 1.0;
}

static inline __attribute__((always_inline))
float screenScale(constant VVUniforms& _177, texture2d<float> colortex7, sampler colortex7Smplr)
{
    return fast::clamp(sceneLuminance(_177, colortex7, colortex7Smplr), 0.125, 16.0) / 0.180000007152557373046875;
}

static inline __attribute__((always_inline))
bool cloudsKnown(constant VVUniforms& _177)
{
    return _177.cloudHeight > 1.0;
}

static inline __attribute__((always_inline))
float3 viewAt(thread const float2& uv, thread const float& d, constant VVUniforms& _177)
{
    float4 p = _177.gbufferProjectionInverse * float4((float3(uv, d) * 2.0) - float3(1.0), 1.0);
    return p.xyz / float3(p.w);
}

static inline __attribute__((always_inline))
float viewZOfGameDepth(thread const float& d, constant VVUniforms& _177)
{
    return (-_177.pmDepthParams.y) / (d + _177.pmDepthParams.x);
}

static inline __attribute__((always_inline))
float3 viewToPlayer(thread const float3& v, constant VVUniforms& _177)
{
    return (float3x3(_177.gbufferModelViewInverse[0].xyz, _177.gbufferModelViewInverse[1].xyz, _177.gbufferModelViewInverse[2].xyz) * v) + _177.gbufferModelViewInverse[3].xyz;
}

static inline __attribute__((always_inline))
float3 cloudCamera(constant VVUniforms& _177, texture2d<float> cloudTex, sampler cloudTexSmplr)
{
    float2 period = float2(int2(cloudTex.get_width(), cloudTex.get_height())) * 12.0;
    return float3(mod(_177.cameraPosition.x, period.x), _177.cameraPosition.y, mod(_177.cameraPosition.z, period.y));
}

static inline __attribute__((always_inline))
float cloudBottom(constant VVUniforms& _177)
{
    return _177.cloudHeight;
}

static inline __attribute__((always_inline))
float2 cloudGrid(thread const float2& xz, constant VVUniforms& _177)
{
    return xz + float2(_177.cloudTime, 3.96000003814697265625);
}

static inline __attribute__((always_inline))
int2 cloudCellAt(thread const float2& xz, constant VVUniforms& _177)
{
    float2 param = xz;
    return int2(floor(cloudGrid(param, _177) / float2(12.0)));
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
bool cloudAt(thread const int2& p, thread float3& pos, thread float3& normal, constant VVUniforms& _177, texture2d<float> cloudTex, sampler cloudTexSmplr, texture2d<float> pmDepth, sampler pmDepthSmplr, texture2d<float> depthtex0, sampler depthtex0Smplr, texture2d<float> depthtex1, sampler depthtex1Smplr, thread float2& vUv)
{
    float d = pmDepth.read(uint2(p), 0).x;
    bool _731 = d <= 0.0;
    bool _737;
    if (!_731)
    {
        _737 = !cloudsKnown(_177);
    }
    else
    {
        _737 = _731;
    }
    bool _754;
    if (!_737)
    {
        _754 = depthtex0.read(uint2(p), 0).x >= depthtex1.read(uint2(p), 0).x;
    }
    else
    {
        _754 = _737;
    }
    if (_754)
    {
        return false;
    }
    float2 param = vUv;
    float param_1 = 0.5;
    float3 ray = viewAt(param, param_1, _177);
    float param_2 = d;
    float3 param_3 = ray * (viewZOfGameDepth(param_2, _177) / ray.z);
    pos = viewToPlayer(param_3, _177);
    float3 world = pos + cloudCamera(_177, cloudTex, cloudTexSmplr);
    float h = world.y - cloudBottom(_177);
    if ((h < (-0.25)) || (h > 4.25))
    {
        return false;
    }
    float2 param_4 = world.xz;
    float2 f = fract(cloudGrid(param_4, _177) / float2(12.0));
    float dy = fast::min(abs(h), abs(h - 4.0));
    float2 dxz = fast::min(f, float2(1.0) - f) * 12.0;
    float3 away = float3((pos.x > 0.0) ? (-1.0) : 1.0, (pos.y > 0.0) ? (-1.0) : 1.0, (pos.z > 0.0) ? (-1.0) : 1.0);
    float3 _838;
    if (dy <= fast::min(dxz.x, dxz.y))
    {
        _838 = float3(0.0, away.y, 0.0);
    }
    else
    {
        float3 _850;
        if (dxz.x <= dxz.y)
        {
            _850 = float3(away.x, 0.0, 0.0);
        }
        else
        {
            _850 = float3(0.0, 0.0, away.z);
        }
        _838 = _850;
    }
    normal = _838;
    float2 param_5 = (world - (normal * 0.0500000007450580596923828125)).xz;
    int2 param_6 = cloudCellAt(param_5, _177);
    bool _871 = cloudCell(param_6, cloudTex, cloudTexSmplr);
    bool _884;
    if (!_871)
    {
        float2 param_7 = (world + (normal * 0.0500000007450580596923828125)).xz;
        int2 param_8 = cloudCellAt(param_7, _177);
        _884 = cloudCell(param_8, cloudTex, cloudTexSmplr);
    }
    else
    {
        _884 = _871;
    }
    return _884;
}

static inline __attribute__((always_inline))
float3 sunDir(constant VVUniforms& _177)
{
    return fast::normalize(float3x3(_177.gbufferModelViewInverse[0].xyz, _177.gbufferModelViewInverse[1].xyz, _177.gbufferModelViewInverse[2].xyz) * _177.sunPosition);
}

static inline __attribute__((always_inline))
float3 moonDir(constant VVUniforms& _177)
{
    return fast::normalize(float3x3(_177.gbufferModelViewInverse[0].xyz, _177.gbufferModelViewInverse[1].xyz, _177.gbufferModelViewInverse[2].xyz) * _177.moonPosition);
}

static inline __attribute__((always_inline))
float3 keyDir(constant VVUniforms& _177)
{
    float3 _275;
    if (_177.vvKey.w > 0.5)
    {
        _275 = sunDir(_177);
    }
    else
    {
        _275 = moonDir(_177);
    }
    return _275;
}

static inline __attribute__((always_inline))
float maxOf(thread const float3& c)
{
    return fast::max(c.x, fast::max(c.y, c.z));
}

static inline __attribute__((always_inline))
float cloudPath(thread const float3& p, thread const float3& d, constant VVUniforms& _177, texture2d<float> cloudTex, sampler cloudTexSmplr)
{
    float bottom = cloudBottom(_177);
    float top = bottom + 4.0;
    float _568;
    if (d.y > 9.9999997473787516355514526367188e-05)
    {
        _568 = (top - p.y) / d.y;
    }
    else
    {
        float _583;
        if (d.y < (-9.9999997473787516355514526367188e-05))
        {
            _583 = (bottom - p.y) / d.y;
        }
        else
        {
            _583 = 1000000000.0;
        }
        _568 = _583;
    }
    float exitY = _568;
    float limit = fast::min(fast::max(exitY, 0.0), 96.0);
    float2 param = p.xz;
    float2 g = cloudGrid(param, _177) / float2(12.0);
    int2 cell = int2(floor(g));
    float2 dir = d.xz / float2(12.0);
    float2 stepSign = float2((dir.x >= 0.0) ? 1.0 : (-1.0), (dir.y >= 0.0) ? 1.0 : (-1.0));
    float2 inv = float2(1.0) / fast::max(abs(dir), float2(9.9999999747524270787835121154785e-07));
    float2 next = ((stepSign * (float2(cell) - g)) + fast::max(stepSign, float2(0.0))) * inv;
    float t = 0.0;
    for (int i = 0; i < 12; i++)
    {
        int2 param_1 = cell;
        if (!cloudCell(param_1, cloudTex, cloudTexSmplr))
        {
            return t;
        }
        float edge = fast::min(next.x, next.y);
        if (edge >= limit)
        {
            return limit;
        }
        t = edge;
        if (next.x < next.y)
        {
            cell.x += int(stepSign.x);
            next.x += inv.x;
        }
        else
        {
            cell.y += int(stepSign.y);
            next.y += inv.y;
        }
    }
    return fast::min(t, limit);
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
float3 skyRadiance(thread const float3& dir, constant VVUniforms& _177)
{
    float h = dir.y + 0.25;
    float param = h;
    float param_1 = _177.vvHorizon.w;
    float3 gradient = mix(_177.vvZenith.xyz, _177.vvHorizon.xyz, float3(bandFade(param, param_1))) * (_177.vvZenith.w * 0.079577468335628509521484375);
    float cs = dot(dir, sunDir(_177));
    float cm = dot(dir, moonDir(_177));
    float param_2 = cs;
    float param_3 = cm;
    float3 sky = gradient * ((rayleigh(param_2) * _177.vvSun.w) + (rayleigh(param_3) * _177.vvMoon.w));
    if ((_177.vvHalo.x > 0.0) && (cs > 0.0))
    {
        float lobe = powr(cs, _177.vvHalo.y);
        float param_4 = lobe;
        float param_5 = h;
        float param_6 = _177.vvHalo.z;
        sky += ((((_177.vvSun.xyz * (((_177.vvSun.w * _177.vvHalo.x) * lobe) * glowLobe(param_4))) * bandFade(param_5, param_6)) * _177.vvHorizon.xyz) * 0.079577468335628509521484375);
    }
    return sky;
}

static inline __attribute__((always_inline))
float3 cloudShade(thread const float3& pos, thread const float3& normal, constant VVUniforms& _177, texture2d<float> cloudTex, sampler cloudTexSmplr)
{
    float dist = fast::max(length(pos), 9.9999997473787516355514526367188e-06);
    float3 ray = pos / float3(dist);
    float _902;
    if (abs(normal.y) > 0.5)
    {
        _902 = (normal.y > 0.0) ? 1.0 : 0.749019622802734375;
    }
    else
    {
        _902 = (abs(normal.x) > 0.5) ? 0.9215686321258544921875 : 1.0;
    }
    float face = _902;
    float3 weather = mix(float3(1.0), float3(0.749019622802734375), float3(_177.rainStrength * 0.949999988079071044921875));
    float param = _177.vvWeather.x;
    weather = mix(weather, float3(0.117647059261798858642578125), float3((_177.thunderStrength * 0.949999988079071044921875) * (1.0 - saturate0(param))));
    float3 param_1 = weather;
    float3 _947 = toLinear(param_1);
    float3 albedo = _947 * face;
    float3 col = _177.vvAmbient.xyz * albedo;
    float3 L = keyDir(_177);
    float3 param_2 = _177.vvKey.xyz;
    if (maxOf(param_2) > 0.0)
    {
        float3 inside = (pos + cloudCamera(_177, cloudTex, cloudTexSmplr)) - (normal * 0.0199999995529651641845703125);
        float3 param_3 = inside;
        float3 param_4 = ray;
        float through = cloudPath(param_3, param_4, _177, cloudTex, cloudTexSmplr);
        float escape = 0.0;
        for (int i = 0; i < 3; i++)
        {
            float3 param_5 = inside + (ray * ((through * (float(i) + 0.5)) / 3.0));
            float3 param_6 = L;
            escape += exp((-0.0625) * cloudPath(param_5, param_6, _177, cloudTex, cloudTexSmplr));
        }
        escape /= 3.0;
        float x = fast::max(1.25 - (1.0 * dot(ray, L)), 0.001000000047497451305389404296875);
        float phase = 0.0596831031143665313720703125 / (x * sqrt(x));
        float param_7 = (through * 0.5) / 16.0;
        float t1 = saturate0(param_7);
        float param_8 = through / 16.0;
        float t2 = saturate0(param_8);
        float rimThin = 1.0 - ((t1 * t1) * (3.0 - (2.0 * t1)));
        float backThin = 1.0 - ((t2 * t2) * (3.0 - (2.0 * t2)));
        float c = dot(normal, L);
        float wrapNorm = 0.58539474010467529296875;
        float front = fast::max(c + 0.3070000112056732177734375, 0.0) * wrapNorm;
        float back = fast::max(0.3070000112056732177734375 - c, 0.0) * wrapNorm;
        col += (_177.vvKey.xyz * (((albedo * 0.31830990314483642578125) * (front + (back * backThin))) + float3((phase * escape) * rimThin)));
    }
    float param_9 = (dist / fast::max(_177.far * 3.0, 256.0)) - 0.89999997615814208984375;
    float fade = fast::max(saturate0(param_9), 1.0 - exp((-dist) * _177.vvFog.z));
    float3 param_10 = ray;
    return mix(col, skyRadiance(param_10, _177), float3(fade));
}

fragment vv_pm_rescale_fs_out vv_pm_rescale_fs(vv_pm_rescale_fs_in in [[stage_in]], constant VVUniforms& _177 [[buffer(0)]], texture2d<float> colortex0 [[texture(0)]], texture2d<float> colortex4 [[texture(1)]], texture2d<float> colortex7 [[texture(2)]], texture2d<float> depthtex0 [[texture(3)]], texture2d<float> depthtex1 [[texture(4)]], texture2d<float> cloudTex [[texture(5)]], texture2d<float> pmDepth [[texture(6)]], sampler colortex0Smplr [[sampler(0)]], sampler colortex4Smplr [[sampler(1)]], sampler colortex7Smplr [[sampler(2)]], sampler depthtex0Smplr [[sampler(3)]], sampler depthtex1Smplr [[sampler(4)]], sampler cloudTexSmplr [[sampler(5)]], sampler pmDepthSmplr [[sampler(6)]], float4 gl_FragCoord [[position]])
{
    vv_pm_rescale_fs_out out = {};
    int2 p = int2(gl_FragCoord.xy);
    float4 c = colortex0.read(uint2(p), 0);
    float4 s = colortex4.read(uint2(p), 0);
    float param = c.w;
    float cover = saturate0(param);
    float3 param_1 = c.xyz;
    float3 param_2 = finite(param_1);
    float3 _1159 = toLinear(param_2);
    float3 color = _1159 * screenScale(_177, colortex7, colortex7Smplr);
    int2 param_3 = p;
    float3 param_4;
    float3 param_5;
    bool _1170 = cloudAt(param_3, param_4, param_5, _177, cloudTex, cloudTexSmplr, pmDepth, pmDepthSmplr, depthtex0, depthtex0Smplr, depthtex1, depthtex1Smplr, in.vUv);
    float3 pos = param_4;
    float3 normal = param_5;
    bool cloud = _1170;
    if (cloud)
    {
        float3 param_6 = pos;
        float3 param_7 = normal;
        float3 param_8 = cloudShade(param_6, param_7, _177, cloudTex, cloudTexSmplr);
        color = mix(color, finite(param_8), float3(0.89999997615814208984375 * (1.0 - cover)));
    }
    out.outColor = float4(color, 1.0);
    float4 _1198;
    if (cloud)
    {
        _1198 = float4(0.0);
    }
    else
    {
        _1198 = float4(s.xyz * (1.0 - cover), s.w);
    }
    out.outSky = _1198;
    return out;
}

