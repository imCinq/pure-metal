// Render-thread-owned template arena. A model is appended once, never overwritten.
// An instance page may only be written after the last command buffer has retired.
typedef struct PMModelRecord {
    float offset[3];
    uint32_t first;
    uint32_t light, overlay, vertices, drawVertex;
} PMModelRecord;
_Static_assert(sizeof(PMModelRecord) == 32, "instance stride");
enum { PM_MODEL_SLOTS = 512, PM_MODEL_VERTICES = 128, PM_MODEL_STRIDE = 36 };
static const char kModelSource, kModelPipeline;
@interface PMInstancePage : NSObject {
   @public
    _Atomic(bool) busy;
    id<MTLBuffer> buffer;
    NSUInteger count;
}
@end
@implementation PMInstancePage
@end
@interface PMModels : NSObject {
   @public
    NSString *header;
    id<MTLBuffer> geometry;
    NSMutableArray<PMInstancePage *> *pages;
    unsigned slots;
    unsigned lengths[PM_MODEL_SLOTS];
    bool cpu;
}
@end
@implementation PMModels
@end
// A Metal 3 command buffer retains its bound buffers through completion. Swap the backing
// allocation on reload so no in-flight draw sees slots from a newer model generation.
static bool pm_model_geometry(PMDevice *d, PMModels *s) {
    id<MTLBuffer> buffer = [DEV_MTL(d) newBufferWithLength:PM_MODEL_VERTICES * PM_MODEL_STRIDE * PM_MODEL_SLOTS
                                                   options:MTLResourceStorageModeShared];
    if (!buffer) return false;
    buffer.label = @"Resident container models";
    s->geometry = buffer;
    s->slots = 0;
    return true;
}

PM_EXPORT int pm_model_reset(PMDevice *d) {
    @autoreleasepool {
        PMModels *s = PM_OBJ(PMModels *, d->models);
        return s && pm_model_geometry(d, s);
    }
}

PM_EXPORT int pm_models_init(PMDevice *d, const char *source, int cpu) {
    @autoreleasepool {
        if (!d || d->m4 || !source || d->models) return 0;
        PMModels *s = [PMModels new];
        s->header = [NSString stringWithUTF8String:source];
        s->pages = [NSMutableArray new];
        s->cpu = cpu != 0;
        if (!s->header || !pm_model_geometry(d, s)) return 0;
        d->models = pm_retain(s);
        return 1;
    }
}
PM_EXPORT int pm_model_store(PMDevice *d, const void *bytes, int count) {
    @autoreleasepool {
        PMModels *s = PM_OBJ(PMModels *, d->models);
        if (!s || !bytes || s->slots >= PM_MODEL_SLOTS || count <= 0 || count % 4 || count > PM_MODEL_VERTICES) return -1;
        unsigned slot = s->slots++;
        s->lengths[slot] = count;
        unsigned start = slot * PM_MODEL_VERTICES;
        memcpy((char *)s->geometry.contents + start * PM_MODEL_STRIDE, bytes, count * PM_MODEL_STRIDE);
        return (int)start;
    }
}
static void pm_model_source(PMDevice *d, id<MTLLibrary> lib, const char *src, MTLCompileOptions *opts) {
    if (!d->models || !src || !opts || !strstr(src, "float3 Normal [[attribute(5)]]") || !strstr(src, "main0_in in [[stage_in]]")) return;
    NSString *text = [NSString stringWithUTF8String:src];
    if (!text) return;
    objc_setAssociatedObject(lib, &kModelSource, @{@"src" : text, @"options" : opts},
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static void pm_model_variant(PMDevice *d, id<MTLRenderPipelineState> state, MTLRenderPipelineDescriptor *descriptor) {
    PMModels *s = PM_OBJ(PMModels *, d->models);
    if (!s || !descriptor.vertexFunction ||
        !([descriptor.label isEqualToString:@"minecraft:pipeline/entity_cutout_cull"] ||
          [descriptor.label isEqualToString:@"minecraft:pipeline/entity_cutout"] ||
          [descriptor.label isEqualToString:@"minecraft:pipeline/entity_solid"]))
        return;
    NSDictionary *info = objc_getAssociatedObject(descriptor.vertexFunction, &kFunctionInfoKey);
    if (!info || info[@"index"] || info[@"spec"]) return;
    NSDictionary *saved = objc_getAssociatedObject(info[@"lib"], &kModelSource);
    NSMutableString *src = [saved[@"src"] mutableCopy];
    if (!src || [src containsString:@"[[buffer(16)]]"] || [src containsString:@"[[buffer(17)]]"]) return;
    NSRange start = [src rangeOfString:@"vertex main0_out main0("];
    NSRange params = [src rangeOfString:@"main0_in in [[stage_in]]"];
    if (start.location == NSNotFound || params.location == NSNotFound || start.location >= params.location) return;
    NSRange body = [src rangeOfString:@"{" options:0 range:NSMakeRange(NSMaxRange(params), src.length - NSMaxRange(params))];
    if (body.location == NSNotFound) return;
    [src insertString:@"\n    main0_in in = pmLoadModel(pmModels,pmRecords,pmVertex,pmInstance);\n" atIndex:NSMaxRange(body)];
    [src replaceCharactersInRange:params
                       withString:@"uint pmVertex [[vertex_id]], uint pmInstance [[instance_id]], device const PMModelVertex* "
                                  @"pmModels [[buffer(16)]], device const PMModelInstance* pmRecords [[buffer(17)]]"];
    [src insertString:s->header atIndex:start.location];
    NSError *error = nil;
    id<MTLLibrary> lib = [DEV_MTL(d) newLibraryWithSource:src options:saved[@"options"] error:&error];
    if (!lib) {
        NSLog(@"Pure Metal: static model compilation %@", error);
        return;
    }
    MTLRenderPipelineDescriptor *p = [descriptor copy];
    p.vertexDescriptor = nil;
    p.vertexFunction = [lib newFunctionWithName:info[@"name"]];
    p.label = [@"Instanced " stringByAppendingString:descriptor.label];
    if (!p.vertexFunction) return;
    id<MTLRenderPipelineState> variant = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error];
    if (variant)
        objc_setAssociatedObject(state, &kModelPipeline, variant, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    else
        NSLog(@"Pure Metal: model pipeline unavailable %@", error);
}
