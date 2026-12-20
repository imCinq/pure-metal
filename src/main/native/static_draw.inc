static id<MTLRenderPipelineState> pm_model_current(PMDevice *d) {
    if (!d->models || d->m4 || !d->render || !d->indexBuffer || !d->bindings.pipeline ||
        !(d->bindings.vertexBufferSet & (1u << 16)) || !d->bindings.vertexBuffers[16] ||
        (d->bindings.vertexBufferSet & (1u << 17)) || (d->inlineValid & (1u << 17)))
        return nil;
    return objc_getAssociatedObject(PM_OBJ(id<MTLRenderPipelineState>, d->bindings.pipeline), &kModelPipeline);
}
PM_EXPORT int pm_model_ready(PMDevice *d) {
    @autoreleasepool {
        return pm_model_current(d) != nil;
    }
}
// Reserve an unreferenced page. Comparing in cache-line-sized blocks means a
// changed lamp or a newly opened lid does not force an entire arena upload.
static PMInstancePage *pm_instance_page(PMDevice *d, PMModels *s, const PMModelRecord *records, NSUInteger count,
                                        uint32_t *dirty) {
    PMInstancePage *page = nil;
    for (PMInstancePage *p in s->pages) {
        if (atomic_load_explicit(&p->busy, memory_order_acquire)) continue;
        if (p->count == count) {
            page = p;
            break;
        }
        if (!page) page = p;
    }
    if (!page) {
        if (s->pages.count >= 24) return nil;
        page = [PMInstancePage new];
        [s->pages addObject:page];
    }
    NSUInteger bytes = count * sizeof(PMModelRecord);
    if (!page->buffer || page->buffer.length < bytes) {
        page->buffer = [DEV_MTL(d) newBufferWithLength:(bytes + 16383) & ~(NSUInteger)16383 options:MTLResourceStorageModeShared];
        if (!page->buffer) return nil;
        page->buffer.label = @"Entity transforms and light";
        page->count = 0;
    }
    char *dst = (char *)page->buffer.contents;
    const char *src = (const char *)records;
    *dirty = 0;
    for (NSUInteger offset = 0; offset < bytes; offset += 128) {
        NSUInteger length = MIN(bytes - offset, (NSUInteger)128);
        if (offset + length <= page->count * sizeof(PMModelRecord) && memcmp(dst + offset, src + offset, length) == 0) continue;
        memcpy(dst + offset, src + offset, length);
        *dirty += (uint32_t)length;
    }
    page->count = count;
    atomic_store_explicit(&page->busy, true, memory_order_release);
    [PM_OBJ(id<MTLCommandBuffer>, d->cb) addCompletedHandler:^(id<MTLCommandBuffer> finished) {
      atomic_store_explicit(&page->busy, false, memory_order_release);
    }];
    return page;
}
// Correctness fallback for an unsupported PSO or a full ring. It reuses the
// unaltered vertex function and the immutable templates, including atlas UVs.
static id<MTLBuffer> pm_expand_models(PMDevice *d, PMModels *s, const PMModelRecord *records, int n, NSUInteger bytes) {
    id<MTLBuffer> vb = [DEV_MTL(d) newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    if (!vb) return nil;
    uint8_t *dst = (uint8_t *)vb.contents;
    const uint8_t *src = (const uint8_t *)s->geometry.contents;
    for (int i = 0; i < n; i++) {
        const PMModelRecord *m = records + i;
        for (unsigned v = 0; v < m->vertices; v++) {
            memcpy(dst, src + (m->first + v) * PM_MODEL_STRIDE, PM_MODEL_STRIDE);
            for (unsigned j = 0; j < 3; j++) ((float *)dst)[j] += m->offset[j];
            memcpy(dst + 24, &m->overlay, 4);
            memcpy(dst + 28, &m->light, 4);
            dst += PM_MODEL_STRIDE;
        }
    }
    return vb;
}
PM_EXPORT int64_t pm_model_render(PMDevice *d, const PMModelRecord *records, int n, int original, int base) {
    @autoreleasepool {
        PMModels *s = PM_OBJ(PMModels *, d->models);
        if (!s || d->m4 || !d->cb || !d->render || !d->indexBuffer || !d->bindings.pipeline ||
            !(d->bindings.vertexBufferSet & (1u << 16)) || !d->bindings.vertexBuffers[16] ||
            (d->inlineValid & (1u << 17)) ||
            !records || n < 1 || n > 16384 || original < 0 || original % 6 || base < 0)
            return -1;
        NSUInteger total = 0;
        id<MTLBuffer> indices = PM_OBJ(id<MTLBuffer>, d->indexBuffer);
        id<MTLBuffer> vb = PM_OBJ(id<MTLBuffer>, d->bindings.vertexBuffers[16]);
        NSUInteger bound = d->bindings.vertexOffsets[16];
        NSUInteger originalVertices = (NSUInteger)base + (NSUInteger)(original / 6) * 4;
        if ((NSUInteger)original > indices.length / index_size(d) || bound > vb.length ||
            originalVertices > (vb.length - bound) / PM_MODEL_STRIDE)
            return -2;
        for (int i = 0; i < n; i++) {
            const PMModelRecord *m = records + i;
            unsigned slot = m->first / PM_MODEL_VERTICES;
            if (slot >= s->slots || m->first % PM_MODEL_VERTICES || !m->vertices || m->vertices != s->lengths[slot] ||
                !isfinite(m->offset[0]) || !isfinite(m->offset[1]) || !isfinite(m->offset[2]) || m->drawVertex % 4 ||
                m->drawVertex / 4 > (unsigned)original / 6 || (i && records[i - 1].drawVertex > m->drawVertex) ||
                m->vertices / 4 * 6 * index_size(d) > indices.length)
                return -2;
            total += (NSUInteger)m->vertices * PM_MODEL_STRIDE;
        }
        uint32_t dirty = 0;
        id<MTLRenderPipelineState> variant = pm_model_current(d);
        PMInstancePage *page = (!s->cpu && variant) ? pm_instance_page(d, s, records, n, &dirty) : nil;
        id<MTLBuffer> fallback = page ? nil : pm_expand_models(d, s, records, n, total);
        if (!page && !fallback) return -3;
        id<MTLRenderCommandEncoder> e = REN(d);
        id<MTLRenderPipelineState> orig = PM_OBJ(id<MTLRenderPipelineState>, d->bindings.pipeline);
        uint32_t runs = 0;
        int last = 0;
        NSUInteger offset = 0;
        for (int i = 0; i < n;) {
            const PMModelRecord m = records[i];
            int split = (int)(m.drawVertex / 4) * 6;
            if (split > last)
                draw_indexed(d, e, MTLPrimitiveTypeTriangle, split - last, 1, (uint64_t)last * index_size(d), base, 0);
            last = split;
            unsigned indexCount = m.vertices / 4 * 6;
            if (page) {
                int j = i + 1;
                while (j < n && records[j].vertices == m.vertices && records[j].drawVertex == m.drawVertex) j++;
                [e setRenderPipelineState:variant];
                [e setVertexBuffer:s->geometry offset:0 atIndex:16];
                [e setVertexBuffer:page->buffer offset:0 atIndex:17];
                draw_indexed(d, e, MTLPrimitiveTypeTriangle, (int)indexCount, j - i, 0, 0, i);
                [e setRenderPipelineState:orig];
                i = j;
            } else {
                [e setVertexBuffer:fallback offset:offset atIndex:16];
                draw_indexed(d, e, MTLPrimitiveTypeTriangle, (int)indexCount, 1, 0, 0, 0);
                offset += m.vertices * PM_MODEL_STRIDE;
                i++;
            }
            [e setVertexBuffer:vb offset:d->bindings.vertexOffsets[16] atIndex:16];
            runs++;
        }
        if (page) [e setVertexBuffer:nil offset:0 atIndex:17];
        if (last < original)
            draw_indexed(d, e, MTLPrimitiveTypeTriangle, original - last, 1, (uint64_t)last * index_size(d), base, 0);
        return (page ? 0 : INT64_C(1) << 62) | ((int64_t)runs << 32) | (int64_t)(page ? dirty : total);
    }
}
