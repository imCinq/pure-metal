// Runs the patched Distant Horizons terrain helper (pm_dh_shade) on Metal with a real 32-float PmDhParams buffer at fragment buffer 27.
// Build: clang -fobjc-arc -O2 -mmacosx-version-min=14.0 -Wall -Werror -framework Foundation -framework Metal tools/test_dh_haze.m -o /tmp/test-dh-haze
// Run: /tmp/test-dh-haze <dh-fragment-patched.metal> (written by tools/TestDhShaderPatch.java)
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

#define CHECK(c, ...) do { if (!(c)) { fprintf(stderr, "FAIL %s:%d: ", __FILE__, __LINE__); fprintf(stderr, __VA_ARGS__); fprintf(stderr, "\n"); return 1; } } while (0)

static const char *KERNEL = "\n"
    "kernel void test_dh(device float4 *outs [[buffer(0)]], constant float4 *frag [[buffer(1)]], constant float *wpos [[buffer(2)]],\n"
    "    constant uint *nidx [[buffer(3)]], constant int *water [[buffer(4)]], constant PmDhParams& p [[buffer(27)]], uint id [[thread_position_in_grid]]) {\n"
    "  float3 w = float3(wpos[id * 3], wpos[id * 3 + 1], wpos[id * 3 + 2]);\n"
    "  outs[id] = pm_dh_shade(frag[id], w, nidx[id], water[id], p);\n"
    "}\n";

int main(int argc, char **argv) {
    @autoreleasepool {
        CHECK(argc == 2, "usage: %s <dh-fragment-patched.metal>", argv[0]);
        NSString *msl = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:argv[1]] encoding:NSUTF8StringEncoding error:nil];
        CHECK(msl, "missing %s", argv[1]);
        NSRange a = [msl rangeOfString:@"struct PmDhParams"];
        NSRange fb = [msl rangeOfString:@"fragment "];
        CHECK(a.location != NSNotFound && fb.location != NSNotFound && fb.location > a.location, "patched MSL without pm_dh_shade helper");
        NSString *helper = [msl substringWithRange:NSMakeRange(a.location, fb.location - a.location)];
        CHECK([helper containsString:@"pm_dh_shade("], "helper without pm_dh_shade");
        NSString *src = [@"#include <metal_stdlib>\nusing namespace metal;\n" stringByAppendingString:[helper stringByAppendingString:[NSString stringWithUTF8String:KERNEL]]];

        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        CHECK(dev, "no Metal device");
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
        CHECK(lib, "compile failed: %s", [[err localizedDescription] UTF8String]);
        id<MTLComputePipelineState> ps = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"test_dh"] error:&err];
        CHECK(ps, "pipeline failed: %s", [[err localizedDescription] UTF8String]);

        float p[32];
        memset(p, 0, sizeof(p));
        p[0] = 0; p[1] = 1; p[2] = 0; p[3] = 0; // sunDir, dayness 0: haze only
        p[12] = 0.68f; p[13] = 0.78f; p[14] = 0.95f; p[15] = 1.0f; // hazeCol (horizon fog color), clearness 1
        p[20] = 0; p[21] = 0; p[22] = 0; p[23] = 1048976.0f; // cam, fog end 1e6
        p[28] = 1.0f / 700.0f; p[29] = 0.68f; p[30] = 0.40f; p[31] = 0.0f; // haze

        float frag[4 * 3] = {0.2f, 0.4f, 0.1f, 1.0f, 0.2f, 0.4f, 0.1f, 1.0f, 0.2f, 0.4f, 0.1f, 1.0f};
        float wpos[3 * 3] = {1500.0f, 20.0f, 0.0f, 50.0f, 0.0f, 0.0f, 1500.0f, 20.0f, 0.0f};
        uint nidx[3] = {3, 3, 3};
        int water[3] = {0, 0, 0};

        id<MTLBuffer> outb = [dev newBufferWithLength:sizeof(float) * 12 options:MTLResourceStorageModeShared];
        id<MTLBuffer> fragb = [dev newBufferWithBytes:frag length:sizeof(frag) options:MTLResourceStorageModeShared];
        id<MTLBuffer> wposb = [dev newBufferWithBytes:wpos length:sizeof(wpos) options:MTLResourceStorageModeShared];
        id<MTLBuffer> nidxb = [dev newBufferWithBytes:nidx length:sizeof(nidx) options:MTLResourceStorageModeShared];
        id<MTLBuffer> waterb = [dev newBufferWithBytes:water length:sizeof(water) options:MTLResourceStorageModeShared];
        id<MTLBuffer> paramb = [dev newBufferWithBytes:p length:sizeof(p) options:MTLResourceStorageModeShared];
        id<MTLCommandQueue> q = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        [e setComputePipelineState:ps];
        [e setBuffer:outb offset:0 atIndex:0];
        [e setBuffer:fragb offset:0 atIndex:1];
        [e setBuffer:wposb offset:0 atIndex:2];
        [e setBuffer:nidxb offset:0 atIndex:3];
        [e setBuffer:waterb offset:0 atIndex:4];
        [e setBuffer:paramb offset:0 atIndex:27];
        [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(3, 1, 1)];
        [e endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        CHECK(!cb.error, "compute error: %s", [[cb.error localizedDescription] UTF8String]);
        float *o = (float *)outb.contents;

        float hz = (1.0f - expf(-(1500.0f - 96.0f) / 700.0f)) * fminf(0.68f, 0.85f);
        float lum = 0.2126f * 0.2f + 0.7152f * 0.4f + 0.0722f * 0.1f;
        float ts = hz * 0.40f;
        float r = (0.2f + (lum - 0.2f) * ts) * (1.0f - hz) + 0.68f * hz;
        float g = (0.4f + (lum - 0.4f) * ts) * (1.0f - hz) + 0.78f * hz;
        float b = (0.1f + (lum - 0.1f) * ts) * (1.0f - hz) + 0.95f * hz;
        printf("hz=%.4f dist1500=(%.4f %.4f %.4f) expected=(%.4f %.4f %.4f)\n", hz, o[0], o[1], o[2], r, g, b);
        CHECK(fabsf(hz - 0.5883f) < 0.002f, "expected ~59%% blend at 1500 blocks, got hz %.4f", hz);
        CHECK(fabsf(o[0] - r) < 0.002f && fabsf(o[1] - g) < 0.002f && fabsf(o[2] - b) < 0.002f, "haze blend mismatch");
        CHECK(fabsf(o[4] - 0.2f) < 1e-4f && fabsf(o[5] - 0.4f) < 1e-4f && fabsf(o[6] - 0.1f) < 1e-4f, "near LOD should be unchanged");

        // Far sun glow must not depend on fogEnd (1e6 with vanilla fog off); look toward the sun at +x.
        p[0] = 1.0f;
        p[16] = 0.5f; p[17] = 0.4f; p[18] = 0.2f; p[19] = 1.0f / 1048976.0f;
        memcpy(paramb.contents, p, sizeof(p));
        cb = [q commandBuffer];
        e = [cb computeCommandEncoder];
        [e setComputePipelineState:ps];
        [e setBuffer:outb offset:0 atIndex:0];
        [e setBuffer:fragb offset:0 atIndex:1];
        [e setBuffer:wposb offset:0 atIndex:2];
        [e setBuffer:nidxb offset:0 atIndex:3];
        [e setBuffer:waterb offset:0 atIndex:4];
        [e setBuffer:paramb offset:0 atIndex:27];
        [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [e endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        printf("farT dist1500 r=%.4f (without glow %.4f)\n", o[0], r);
        CHECK(o[0] > r + 0.05f, "far sun glow should be visible at 1500 blocks with fog end 1e6");

        // Linked haze: what the atmosphere pass gives nearby chunks (1 - exp(-density x distance) toward fog color + glow), no start distance, no desaturation.
        p[3] = 0.0f; p[28] = 1.0f / 1400.0f; p[29] = 0.85f; p[30] = 0.0f; p[31] = 1.0f;
        float at[2] = {128.0f, 1000.0f};
        for (int i = 0; i < 2; i++) {
            p[0] = 0.0f; p[1] = 1.0f; // the sun straight up, the view level
            float view[9] = {at[i], 0.0f, 0.0f};
            memcpy(paramb.contents, p, sizeof(p));
            memcpy(wposb.contents, view, sizeof(view));
            cb = [q commandBuffer];
            e = [cb computeCommandEncoder];
            [e setComputePipelineState:ps];
            [e setBuffer:outb offset:0 atIndex:0];
            [e setBuffer:fragb offset:0 atIndex:1];
            [e setBuffer:wposb offset:0 atIndex:2];
            [e setBuffer:nidxb offset:0 atIndex:3];
            [e setBuffer:waterb offset:0 atIndex:4];
            [e setBuffer:paramb offset:0 atIndex:27];
            [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
            [e endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            float amount = 1.0f - expf(-at[i] / 1400.0f), lobe = powf(0.28f / sqrtf(1.0f + 0.72f * 0.72f), 3.0f);
            for (int c = 0; c < 3; c++) {
                float want = frag[c] + (p[12 + c] + p[16 + c] * lobe - frag[c]) * amount;
                CHECK(fabsf(o[c] - want) < 0.002f, "linked haze at %.0f channel %d: %.4f, expected %.4f", at[i], c, o[c], want);
            }
            printf("linked haze at %.0f blocks: %.1f %%\n", at[i], amount * 100.0f);
        }

        printf("PASS DH haze applies at block distance and far glow works with vanilla fog off\n");
    }
    return 0;
}
