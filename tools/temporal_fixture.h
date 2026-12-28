#pragma once

static inline float halton_seq(int index, int base) {
    float f = 1.0f, r = 0.0f;
    while (index > 0) {
        f /= (float)base;
        r += f * (float)(index % base);
        index /= base;
    }
    return r;
}

static inline simd_float4x4 revz_perspective(float fovy, float aspect, float zNear, float zFar) {
    float f = 1.0f / tanf(fovy * 0.5f);
    float m22 = zNear / (zFar - zNear);
    float m32 = (zNear * zFar) / (zFar - zNear);
    return (simd_float4x4){{
        { f / aspect, 0, 0, 0 },
        { 0, f, 0, 0 },
        { 0, 0, m22, -1 },
        { 0, 0, m32, 0 }
    }};
}

static inline void init_motion_params(float *params, float strength) {
    simd_float4x4 proj = revz_perspective(1.2f, 1.0f, 0.05f, 100.0f);
    simd_float4x4 invProj = simd_inverse(proj);
    memset(params, 0, 38 * sizeof(float));
    memcpy(&params[0], &invProj, sizeof(invProj));
    memcpy(&params[16], &proj, sizeof(proj));
    params[35] = strength;
    params[36] = 1.0f;
    params[37] = 0.0f;
}
