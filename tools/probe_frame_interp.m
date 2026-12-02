// Probe for MetalFX Frame Interpolation (macOS 26+): GPU cost per generated frame and quality on a moving object
// with true motion vectors vs camera-only motion vectors (what Pure Metal has today).
// Build: clang -fobjc-arc -O2 -arch arm64 -mmacosx-version-min=14.0 -framework Metal -framework MetalFX
//        -framework Foundation -framework CoreGraphics -framework ImageIO tools/probe_frame_interp.m -o /tmp/probe_fi
// Run:   /tmp/probe_fi [png-out-dir]
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#include <math.h>

static NSString *const kShader = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct V { float4 pos [[position]]; };\n"
"vertex V vs(uint vid [[vertex_id]]) { float2 p = float2((vid << 1) & 2, vid & 2); V o; o.pos = float4(p * 2.0 - 1.0, 0, 1); return o; }\n"
"struct P { float camX; float objX; float objY; float objS; float camV; float objV; int trueMv; int pad; };\n"
"struct O { float4 color [[color(0)]]; float2 motion [[color(1)]]; float depth [[depth(any)]]; };\n"
"static float3 bg(float2 w) {\n"
"  float c = fmod(floor(w.x / 32.0) + floor(w.y / 32.0), 2.0);\n"
"  float s = 0.5 + 0.5 * sin(w.x * 0.11) * cos(w.y * 0.07);\n"
"  return mix(float3(0.15, 0.35, 0.15), float3(0.55, 0.75, 0.4), c * 0.6 + s * 0.4);\n"
"}\n"
"fragment O fs(V in [[stage_in]], constant P &p [[buffer(0)]]) {\n"
"  float2 sp = in.pos.xy; O o;\n"
"  float2 local = sp - float2(p.objX, p.objY);\n"
"  bool obj = all(local >= 0.0) && all(local < p.objS);\n"
"  if (obj) {\n"
"    float c = fmod(floor(local.x / 16.0) + floor(local.y / 16.0), 2.0);\n"
"    o.color = float4(mix(float3(0.9, 0.2, 0.1), float3(1.0, 0.85, 0.2), c), 1);\n"
"    o.depth = 0.5;\n"
"    o.motion = p.trueMv ? float2(-p.objV, 0) : float2(p.camV, 0);\n"
"  } else {\n"
"    o.color = float4(bg(sp + float2(p.camX, 0)), 1);\n"
"    o.depth = 0.99;\n"
"    o.motion = float2(p.camV, 0);\n"
"  }\n"
"  return o;\n"
"}\n";

typedef struct { float camX, objX, objY, objS, camV, objV; int trueMv, pad; } Params;

static id<MTLDevice> dev;
static id<MTLCommandQueue> queue;
static id<MTLRenderPipelineState> pso;
static id<MTLDepthStencilState> dss;

static id<MTLTexture> tex(MTLPixelFormat f, NSUInteger w, NSUInteger h, MTLTextureUsage u, MTLStorageMode m) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    d.usage = u; d.storageMode = m;
    return [dev newTextureWithDescriptor:d];
}

typedef struct { id<MTLTexture> color, depth, motion; } Frame;

static const float kCamV = 8.0f, kObjV = 24.0f;

static void render(Frame f, float t, NSUInteger w, NSUInteger h, int trueMv) {
    Params p = { t * kCamV, w * 0.3f + t * kObjV, h * 0.4f, 220.0f, kCamV, kObjV, trueMv, 0 };
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = f.color; rp.colorAttachments[0].loadAction = MTLLoadActionDontCare; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[1].texture = f.motion; rp.colorAttachments[1].loadAction = MTLLoadActionDontCare; rp.colorAttachments[1].storeAction = MTLStoreActionStore;
    rp.depthAttachment.texture = f.depth; rp.depthAttachment.loadAction = MTLLoadActionClear; rp.depthAttachment.clearDepth = 1.0; rp.depthAttachment.storeAction = MTLStoreActionStore;
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    [e setRenderPipelineState:pso]; [e setDepthStencilState:dss];
    [e setFragmentBytes:&p length:sizeof p atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding]; [cb commit]; [cb waitUntilCompleted];
}

static uint8_t *readback(id<MTLTexture> t) {
    NSUInteger w = t.width, h = t.height;
    id<MTLTexture> s = tex(MTLPixelFormatRGBA8Unorm, w, h, MTLTextureUsageShaderRead, MTLStorageModeShared);
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromTexture:t toTexture:s]; [b endEncoding]; [cb commit]; [cb waitUntilCompleted];
    uint8_t *px = malloc(w * h * 4);
    [s getBytes:px bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    return px;
}

// RMSE over a rectangle (0..1 units).
static double rmse(const uint8_t *a, const uint8_t *b, NSUInteger w, NSUInteger x0, NSUInteger y0, NSUInteger x1, NSUInteger y1) {
    double s = 0; size_t n = 0;
    for (NSUInteger y = y0; y < y1; y++) for (NSUInteger x = x0; x < x1; x++) for (int c = 0; c < 3; c++) {
        double d = (a[(y * w + x) * 4 + c] - b[(y * w + x) * 4 + c]) / 255.0; s += d * d; n++;
    }
    return sqrt(s / n);
}

static void writePng(const uint8_t *px, NSUInteger w, NSUInteger h, NSString *path) {
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate((void *)px, w, h, 8, w * 4, cs, (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CGImageDestinationRef dst = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], CFSTR("public.png"), 1, NULL);
    CGImageDestinationAddImage(dst, img, NULL); CGImageDestinationFinalize(dst);
    CFRelease(dst); CGImageRelease(img); CGContextRelease(ctx); CGColorSpaceRelease(cs);
}

static id<MTLFXFrameInterpolator> makeInterp(NSUInteger w, NSUInteger h) API_AVAILABLE(macos(26.0)) {
    MTLFXFrameInterpolatorDescriptor *d = [MTLFXFrameInterpolatorDescriptor new];
    d.colorTextureFormat = MTLPixelFormatRGBA8Unorm;
    d.outputTextureFormat = MTLPixelFormatRGBA8Unorm;
    d.depthTextureFormat = MTLPixelFormatDepth32Float;
    d.motionTextureFormat = MTLPixelFormatRG16Float;
    d.uiTextureFormat = MTLPixelFormatRGBA8Unorm;
    d.inputWidth = w; d.inputHeight = h; d.outputWidth = w; d.outputHeight = h;
    return [d newFrameInterpolatorWithDevice:dev];
}

static void configure(id<MTLFXFrameInterpolator> fi, NSUInteger w, NSUInteger h, Frame prev, Frame cur, id<MTLTexture> out, BOOL reset) API_AVAILABLE(macos(26.0)) {
    fi.colorTexture = cur.color; fi.prevColorTexture = prev.color;
    fi.depthTexture = cur.depth; fi.motionTexture = cur.motion;
    fi.motionVectorScaleX = 1.0f; fi.motionVectorScaleY = 1.0f;
    fi.deltaTime = 1.0f / 60.0f; fi.nearPlane = 0.05f; fi.farPlane = 1000.0f;
    fi.fieldOfView = 70.0f; fi.aspectRatio = (float)w / (float)h;
    fi.jitterOffsetX = 0; fi.jitterOffsetY = 0;
    fi.depthReversed = NO; fi.shouldResetHistory = reset;
    fi.outputTexture = out;
}

static Frame makeFrame(NSUInteger w, NSUInteger h, id<MTLFXFrameInterpolator> fi) API_AVAILABLE(macos(26.0)) {
    Frame f;
    f.color = tex(MTLPixelFormatRGBA8Unorm, w, h, MTLTextureUsageRenderTarget | fi.colorTextureUsage, MTLStorageModePrivate);
    f.depth = tex(MTLPixelFormatDepth32Float, w, h, MTLTextureUsageRenderTarget | fi.depthTextureUsage, MTLStorageModePrivate);
    f.motion = tex(MTLPixelFormatRG16Float, w, h, MTLTextureUsageRenderTarget | fi.motionTextureUsage, MTLStorageModePrivate);
    return f;
}

static void timing(NSUInteger w, NSUInteger h) API_AVAILABLE(macos(26.0)) {
    id<MTLFXFrameInterpolator> fi = makeInterp(w, h);
    if (!fi) { printf("timing %lux%lu: interpolator creation FAILED\n", (unsigned long)w, (unsigned long)h); return; }
    Frame a = makeFrame(w, h, fi), b = makeFrame(w, h, fi);
    id<MTLTexture> out = tex(MTLPixelFormatRGBA8Unorm, w, h, fi.outputTextureUsage, MTLStorageModePrivate);
    render(a, 0, w, h, 1); render(b, 1, w, h, 1);
    double total = 0, best = 1e9; int n = 0;
    for (int i = 0; i < 80; i++) {
        configure(fi, w, h, (i & 1) ? b : a, (i & 1) ? a : b, out, i == 0);
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        [fi encodeToCommandBuffer:cb]; [cb commit]; [cb waitUntilCompleted];
        if (cb.error) { printf("timing error: %s\n", cb.error.localizedDescription.UTF8String); return; }
        double ms = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
        if (i >= 20) { total += ms; n++; if (ms < best) best = ms; }
    }
    // Back-to-back: 30 encodes in one command buffer, so the GPU stays clocked up (closer to in-game load).
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    for (int i = 0; i < 30; i++) { configure(fi, w, h, (i & 1) ? b : a, (i & 1) ? a : b, out, NO); [fi encodeToCommandBuffer:cb]; }
    [cb commit]; [cb waitUntilCompleted];
    double batched = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0 / 30.0;
    printf("timing %lux%lu: isolated avg %.2f ms (best %.2f), back-to-back %.2f ms per interpolated frame (GPU)\n", (unsigned long)w, (unsigned long)h, total / n, best, batched);
}

// Depth/motion at (iw, ih), color/output at (w, h): what a Temporal-upscaled world would feed in.
static void timingSplit(NSUInteger iw, NSUInteger ih, NSUInteger w, NSUInteger h) API_AVAILABLE(macos(26.0)) {
    MTLFXFrameInterpolatorDescriptor *d = [MTLFXFrameInterpolatorDescriptor new];
    d.colorTextureFormat = MTLPixelFormatRGBA8Unorm; d.outputTextureFormat = MTLPixelFormatRGBA8Unorm;
    d.depthTextureFormat = MTLPixelFormatDepth32Float; d.motionTextureFormat = MTLPixelFormatRG16Float;
    d.uiTextureFormat = MTLPixelFormatRGBA8Unorm;
    d.inputWidth = iw; d.inputHeight = ih; d.outputWidth = w; d.outputHeight = h;
    id<MTLFXFrameInterpolator> fi = [d newFrameInterpolatorWithDevice:dev];
    if (!fi) { printf("split %lux%lu -> %lux%lu: creation FAILED\n", (unsigned long)iw, (unsigned long)ih, (unsigned long)w, (unsigned long)h); return; }
    Frame small = makeFrame(iw, ih, fi);
    render(small, 1, iw, ih, 1);
    id<MTLTexture> c0 = tex(MTLPixelFormatRGBA8Unorm, w, h, MTLTextureUsageRenderTarget | fi.colorTextureUsage, MTLStorageModePrivate);
    id<MTLTexture> c1 = tex(MTLPixelFormatRGBA8Unorm, w, h, MTLTextureUsageRenderTarget | fi.colorTextureUsage, MTLStorageModePrivate);
    id<MTLTexture> out = tex(MTLPixelFormatRGBA8Unorm, w, h, fi.outputTextureUsage, MTLStorageModePrivate);
    Frame a = { c0, small.depth, small.motion }, b = { c1, small.depth, small.motion };
    configure(fi, w, h, a, b, out, YES);
    id<MTLCommandBuffer> warm = [queue commandBuffer]; [fi encodeToCommandBuffer:warm]; [warm commit]; [warm waitUntilCompleted];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    for (int i = 0; i < 30; i++) { configure(fi, w, h, (i & 1) ? b : a, (i & 1) ? a : b, out, NO); [fi encodeToCommandBuffer:cb]; }
    [cb commit]; [cb waitUntilCompleted];
    if (cb.error) { printf("split error: %s\n", cb.error.localizedDescription.UTF8String); return; }
    printf("split depth/motion %lux%lu -> output %lux%lu: %.2f ms per interpolated frame (GPU)\n", (unsigned long)iw, (unsigned long)ih, (unsigned long)w, (unsigned long)h, (cb.GPUEndTime - cb.GPUStartTime) * 1000.0 / 30.0);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (@available(macOS 26.0, *)) {} else { printf("SKIP: needs macOS 26\n"); return 0; }
        dev = MTLCreateSystemDefaultDevice();
        if (![MTLFXFrameInterpolatorDescriptor supportsDevice:dev]) { printf("SKIP: frame interpolation unsupported on %s\n", dev.name.UTF8String); return 0; }
        queue = [dev newCommandQueue];
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:kShader options:nil error:&err];
        if (!lib) { printf("shader: %s\n", err.localizedDescription.UTF8String); return 1; }
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [lib newFunctionWithName:@"vs"]; pd.fragmentFunction = [lib newFunctionWithName:@"fs"];
        pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
        pd.colorAttachments[1].pixelFormat = MTLPixelFormatRG16Float;
        pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        pso = [dev newRenderPipelineStateWithDescriptor:pd error:&err];
        if (!pso) { printf("pso: %s\n", err.localizedDescription.UTF8String); return 1; }
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = MTLCompareFunctionAlways; dd.depthWriteEnabled = YES;
        dss = [dev newDepthStencilStateWithDescriptor:dd];
        printf("device: %s\n", dev.name.UTF8String);

        timing(1280, 832);
        timing(1710, 1112);
        timing(2560, 1664);
        timing(3420, 2224);
        timingSplit(1710, 1112, 3420, 2224);
        timingSplit(1280, 832, 2560, 1664);

        // Quality at 2560x1664: interpolate between frame t=9 and t=10, compare with ground truth at t=9.5.
        NSUInteger w = 2560, h = 1664;
        id<MTLFXFrameInterpolator> fi = makeInterp(w, h);
        id<MTLTexture> out = tex(MTLPixelFormatRGBA8Unorm, w, h, fi.outputTextureUsage, MTLStorageModePrivate);
        Frame gt = makeFrame(w, h, fi);
        render(gt, 9.5f, w, h, 1);
        uint8_t *truth = readback(gt.color);
        NSUInteger oy0 = (NSUInteger)(h * 0.4f), oy1 = oy0 + 220;
        NSUInteger ox0 = (NSUInteger)(w * 0.3f + 8 * kObjV) - 40, ox1 = (NSUInteger)(w * 0.3f + 11 * kObjV) + 220 + 40;
        const char *outDir = argc > 1 ? argv[1] : NULL;
        for (int mode = 1; mode >= 0; mode--) {
            Frame f[11];
            for (int i = 0; i < 11; i++) { f[i] = makeFrame(w, h, fi); render(f[i], (float)i, w, h, mode); }
            uint8_t *px = NULL;
            for (int i = 1; i <= 10; i++) {
                configure(fi, w, h, f[i - 1], f[i], out, i == 1);
                id<MTLCommandBuffer> cb = [queue commandBuffer];
                [fi encodeToCommandBuffer:cb]; [cb commit]; [cb waitUntilCompleted];
            }
            px = readback(out);
            uint8_t *prev = readback(f[9].color), *cur = readback(f[10].color);
            printf("%s motion: object RMSE interp=%.4f (repeat prev=%.4f, repeat cur=%.4f) | background RMSE interp=%.4f\n",
                mode ? "true" : "camera-only",
                rmse(px, truth, w, ox0, oy0, ox1, oy1), rmse(prev, truth, w, ox0, oy0, ox1, oy1), rmse(cur, truth, w, ox0, oy0, ox1, oy1),
                rmse(px, truth, w, 0, 0, w, oy0 - 50));
            if (outDir) {
                writePng(px, w, h, [NSString stringWithFormat:@"%s/interp_%s.png", outDir, mode ? "true_mv" : "camera_mv"]);
                if (mode) writePng(truth, w, h, [NSString stringWithFormat:@"%s/ground_truth.png", outDir]);
            }
            free(px); free(prev); free(cur);
        }
        free(truth);
    }
    return 0;
}
