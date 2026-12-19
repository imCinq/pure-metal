// Standalone Metal probe. See docs/GPU_PROFILING.md. No game, window or settings.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

static void check(BOOL ok, NSString *message) {
    if (!ok) { fprintf(stderr, "%s\n", message.UTF8String); exit(1); }
}

static id<MTLRenderPipelineState> pipeline(id<MTLDevice> device, BOOL named) {
    NSString *entry = named ? @"pm_0123456789abcdef_safe_c0_1_main0" : @"main0";
    NSString *prefix = named ? [NSString stringWithFormat:@"#define main0 %@\n", entry] : @"";
    NSString *source = [prefix stringByAppendingString:
        @"#include <metal_stdlib>\nusing namespace metal;\n"
         "constant bool enabled [[function_constant(0)]];\n"
         "vertex float4 pm_probe_vs(uint i [[vertex_id]]) {"
         "return float4(i == 1 ? 3 : -1, i == 2 ? 3 : -1, 0, 1); }\n"
         "fragment float4 main0(float4 p [[position]]) {"
         "float2 q = p.xy * 0.001f;"
         "for(int i=0;i<24;i++) q=sin(q.yx*1.35f+q);"
         "return float4(q*0.5f+0.5f, enabled ? 1.0f : 0.0f, 1.0f); }"];
    MTLCompileOptions *opts = [MTLCompileOptions new];
    opts.languageVersion = MTLLanguageVersion3_0;
    opts.mathMode = MTLMathModeSafe;
    NSError *error = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:source options:opts error:&error];
    check(lib != nil, error.description);
    MTLFunctionConstantValues *values = [MTLFunctionConstantValues new];
    bool enabled = true;
    [values setConstantValue:&enabled type:MTLDataTypeBool atIndex:0];
    MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
    pd.vertexFunction = [lib newFunctionWithName:@"pm_probe_vs"];
    pd.fragmentFunction = [lib newFunctionWithName:entry constantValues:values error:&error];
    check(pd.fragmentFunction != nil, error.description);
    pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    id<MTLRenderPipelineState> state = [device newRenderPipelineStateWithDescriptor:pd error:&error];
    check(state != nil, error.description);
    return state;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        check(argc <= 2, @"Usage: pmprobe [output.gputrace]");
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        check(device != nil, @"No Metal device");
        id<MTLCommandQueue> queue = [device newCommandQueue];
        printf("Device: %s\n", device.name.UTF8String);
        NSMutableArray<id<MTLCounterSampleBuffer>> *buffers = [NSMutableArray array];
        NSMutableArray<id<MTLCounterSet>> *sets = [NSMutableArray array];
        for (id<MTLCounterSet> set in device.counterSets) {
            printf("%s: %s\n", set.name.UTF8String, [[set.counters valueForKey:@"name"] componentsJoinedByString:@", "].UTF8String);
            if (![device supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]) continue;
            if (![set.name isEqual:MTLCommonCounterSetTimestamp] && ![set.name isEqual:MTLCommonCounterSetStatistic]
                && ![set.name isEqual:MTLCommonCounterSetStageUtilization]) continue;
            MTLCounterSampleBufferDescriptor *desc = [MTLCounterSampleBufferDescriptor new];
            desc.counterSet = set;
            desc.storageMode = MTLStorageModeShared;
            desc.sampleCount = 4;
            NSError *error = nil;
            id<MTLCounterSampleBuffer> buffer = [device newCounterSampleBufferWithDescriptor:desc error:&error];
            check(buffer != nil, error.description);
            [buffers addObject:buffer];
            [sets addObject:set];
        }
        id<MTLRenderPipelineState> plain = pipeline(device, NO), named = pipeline(device, YES);
        const NSUInteger w = 1024, h = 1024;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> target = [device newTextureWithDescriptor:td];
        check(target != nil, @"Texture allocation failed");
        NSMutableData *reference = [NSMutableData dataWithLength:w*h*4];
        NSMutableData *actual = [NSMutableData dataWithLength:w*h*4];
        MTLCaptureManager *manager = MTLCaptureManager.sharedCaptureManager;
        double end = NSProcessInfo.processInfo.systemUptime + (argc == 2 ? 0 : 4);
        NSUInteger frame = 0;
        while (frame < 2 || NSProcessInfo.processInfo.systemUptime < end) @autoreleasepool {
            if (argc == 2 && frame == 1) {
                MTLCaptureDescriptor *capture = [MTLCaptureDescriptor new];
                capture.captureObject = queue;
                capture.destination = MTLCaptureDestinationGPUTraceDocument;
                capture.outputURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]];
                NSError *error = nil;
                check([manager startCaptureWithDescriptor:capture error:&error], error.description ?: @"Set MTL_CAPTURE_ENABLED=1");
            }
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = target;
            pass.colorAttachments[0].loadAction = MTLLoadActionClear;
            pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            if (frame == 1) for (NSUInteger i = 0; i < buffers.count; ++i) {
                MTLRenderPassSampleBufferAttachmentDescriptor *a = pass.sampleBufferAttachments[i];
                a.sampleBuffer = buffers[i];
                a.startOfVertexSampleIndex = 0;
                a.endOfVertexSampleIndex = 1;
                a.startOfFragmentSampleIndex = 2;
                a.endOfFragmentSampleIndex = 3;
            }
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:pass];
            [enc setRenderPipelineState:frame == 0 ? plain : named];
            [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [enc endEncoding];
            [cb commit];
            if (argc == 2 && frame == 1) [manager stopCapture];
            [cb waitUntilCompleted];
            check(cb.status == MTLCommandBufferStatusCompleted, cb.error.description ?: @"Draw failed");
            if (frame < 2) {
                [target getBytes:(frame ? actual : reference).mutableBytes bytesPerRow:w*4 fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:0];
            }
            ++frame;
        }
        check(((const uint8_t *)reference.bytes)[2] == 255, @"Missing probe output");
        check([reference isEqualToData:actual], @"Named shader output differs");
        printf("%lu draws, identical RGBA8 output\n", (unsigned long)frame);
        for (NSUInteger j = 0; j < buffers.count; j++) {
            id<MTLCounterSampleBuffer> buffer = buffers[j];
            NSData *data = [buffer resolveCounterRange:NSMakeRange(0,4)];
            NSUInteger stride = sets[j].counters.count;
            check(data.length == 4*stride*sizeof(uint64_t), @"Invalid sample data");
            const uint64_t *v = data.bytes;
            for (NSUInteger i = 0; i < stride; i++) {
                uint64_t start = v[2*stride+i], stop = v[3*stride+i];
                if (start != MTLCounterErrorValue && stop != MTLCounterErrorValue && stop >= start)
                    printf("Fragment stage %s delta: %llu\n", sets[j].counters[i].name.UTF8String, stop-start);
            }
        }
    }
    return 0;
}
