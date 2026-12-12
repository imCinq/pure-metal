// Pure Metal native bridge. Every object handed to Java is retained (+1) and released with pm_release.
// Java owns ordering: all encoding happens on the render thread, in call order, into the device's current
// command buffer. Enums arrive as Pure Metal codes (see MetalConst.java) and are mapped here by name.

#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <MetalFX/MetalFX.h>
#import <Foundation/Foundation.h>
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <sys/sysctl.h>
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <string.h>
#include <math.h>
#include "present_credits.h"

#define PM_EXPORT __attribute__((visibility("default")))

#ifdef PM_TEST_FAIL_INJECT
static int pm_test_fail_temporal_alloc = 0;
static int pm_test_fail_temporal_reactive_alloc = 0;
#endif

// Opt-in frame trace (-Dpuremetal.frameTrace=true): a bounded ring of timestamped events, read back by the bench.
typedef struct { uint64_t t; int64_t a, b, c; int32_t type, pad; } PMTraceEv;
#define PM_TRACE_CAP 262144
static PMTraceEv g_trace[PM_TRACE_CAP];
static _Atomic uint64_t g_traceN;
static _Atomic int g_traceOn;
static pthread_mutex_t g_traceLock = PTHREAD_MUTEX_INITIALIZER;
static mach_timebase_info_data_t g_tb;
// Filled when the library loads: pm_now_ns() runs in normal play too (HDR watcher, present path), not only once tracing starts.
__attribute__((constructor)) static void pm_timebase_init(void) { mach_timebase_info(&g_tb); }
static uint64_t pm_now_ns(void) { return mach_absolute_time() * g_tb.numer / g_tb.denom; }
// GPU timestamps, MTL4CounterHeap entries included, are in mach ticks rather than nanoseconds (unlike MTLCounterResultTimestamp).
static uint64_t pm_ticks_ns(uint64_t ticks) {
    if (!g_tb.denom) mach_timebase_info(&g_tb);
    return g_tb.denom ? ticks * g_tb.numer / g_tb.denom : 0;
}
static uint64_t pm_sec_ns(double sec) { return sec > 0 ? (uint64_t)(sec * 1e9) : 0; }
static void pm_atomic_max(_Atomic uint64_t *counter, uint64_t value) {
    uint64_t previous = atomic_load_explicit(counter, memory_order_relaxed);
    while (previous < value && !atomic_compare_exchange_weak_explicit(counter, &previous, value,
            memory_order_relaxed, memory_order_relaxed)) { }
}
static inline void trace_ev(int type, int64_t a, int64_t b, int64_t c) {
    if (!atomic_load_explicit(&g_traceOn, memory_order_relaxed)) return;
    pthread_mutex_lock(&g_traceLock);
    if (atomic_load(&g_traceOn)) {
        uint64_t i = atomic_fetch_add(&g_traceN, 1) % PM_TRACE_CAP;
        g_trace[i] = (PMTraceEv){ pm_now_ns(), a, b, c, type, 0 };
    }
    pthread_mutex_unlock(&g_traceLock);
}
PM_EXPORT void pm_trace_enable(void) {
    pthread_mutex_lock(&g_traceLock);
    mach_timebase_info(&g_tb);
    atomic_store(&g_traceOn, 1);
    pthread_mutex_unlock(&g_traceLock);
}
PM_EXPORT void pm_trace_mark(int type, int64_t a, int64_t b, int64_t c) { trace_ev(type, a, b, c); }
// Stops recording and copies the newest events (oldest first) into out; returns how many.
PM_EXPORT int pm_trace_read(PMTraceEv *out, int cap) {
    atomic_store(&g_traceOn, 0);
    // Wait for any record already being written before copying the ring.
    pthread_mutex_lock(&g_traceLock);
    uint64_t n = atomic_load(&g_traceN);
    uint64_t count = n < PM_TRACE_CAP ? n : PM_TRACE_CAP;
    if (count > (uint64_t)cap) count = cap;
    for (uint64_t k = 0; k < count; k++) out[k] = g_trace[(n - count + k) % PM_TRACE_CAP];
    pthread_mutex_unlock(&g_traceLock);
    return (int)count;
}
// Opt-in encode CPU profile (-Dpuremetal.bench): native time spent encoding, counted per outermost entry so nested calls are not
// added twice, by category, plus the Metal calls actually issued. Off, every entry point costs one relaxed flag load.
enum { PM_ENC_PASS, PM_ENC_BIND, PM_ENC_DRAW, PM_ENC_COPY, PM_ENC_UPSCALE, PM_ENC_SUBMIT, PM_ENC_PRESENT, PM_ENC_PRESENT_THREAD, PM_ENC_CATS };
enum { PM_ENC_DRAWS = PM_ENC_CATS, PM_ENC_BUFFER_BINDS, PM_ENC_TEXTURE_BINDS, PM_ENC_ENCODERS, PM_ENC_CBS_CREATED, PM_ENC_CBS_COMMITTED,
       PM_ENC_ENTRIES, PM_ENC_BARRIERS, PM_ENC_SLOTS };
static _Atomic int g_encOn;
static _Atomic uint64_t g_enc[PM_ENC_SLOTS];
static _Thread_local int t_encDepth;
typedef struct { uint64_t t0; int cat; } PMEncScope;
static inline PMEncScope enc_enter(int cat) {
    PMEncScope s = { 0, -1 };
    if (!atomic_load_explicit(&g_encOn, memory_order_relaxed)) return s;
    if (t_encDepth++ == 0) {
        s.t0 = pm_now_ns();
        atomic_fetch_add_explicit(&g_enc[PM_ENC_ENTRIES], 1, memory_order_relaxed);
    }
    s.cat = cat;
    return s;
}
static inline void enc_leave(PMEncScope *s) {
    if (s->cat >= 0 && --t_encDepth == 0) atomic_fetch_add_explicit(&g_enc[s->cat], pm_now_ns() - s->t0, memory_order_relaxed);
}
#define PM_ENC_SCOPE(cat) PMEncScope pm_enc_scope __attribute__((cleanup(enc_leave))) = enc_enter(cat)
#define PM_ENC_COUNT(slot, n) do { if (atomic_load_explicit(&g_encOn, memory_order_relaxed)) \
    atomic_fetch_add_explicit(&g_enc[slot], (uint64_t)(n), memory_order_relaxed); } while (0)
PM_EXPORT void pm_enc_enable(void) {
    mach_timebase_info(&g_tb);
    atomic_store(&g_encOn, 1);
}
// Copies and resets the PM_ENC_SLOTS counters: ns per category, then draws, buffer binds, texture/sampler binds, encoders created,
// command buffers created and committed, outermost entries timed, Metal 4 queue barriers encoded.
PM_EXPORT void pm_enc_take(uint64_t *out) {
    for (int i = 0; i < PM_ENC_SLOTS; i++) out[i] = atomic_exchange(&g_enc[i], 0);
}

#define PM_MAX_COLOR 8
#define PM_VERTEX_BUFFER_BASE 16
#define PM_MAX_VERTEX_SLOTS 31 // Metal's vertex layout and attribute tables each have 31 entries

// The device running the Metal 4 command model, or NULL. Metal 4 does not retain what a command buffer uses, so every retain and
// release of a buffer, texture, pipeline or sampler is routed through m4_retained / m4_released (below).
static struct PMDevice *g_m4Device;
static void m4_retained(id obj);
static bool m4_released(void *object);
PM_EXPORT void pm_release(void *obj);

// Java owns one explicit retain; temporary Objective-C objects are drained at each native entry point.
static inline void *pm_retain(id obj) {
    if (obj && g_m4Device) m4_retained(obj);
    return obj ? (void *)CFBridgingRetain(obj) : NULL;
}
#define PM_OBJ(type, ptr) ((__bridge type)(ptr))

static void pm_copy_string(NSString *s, char *out, int cap) {
    if (!out || cap <= 0) return;
    const char *c = s ? [s UTF8String] : "";
    strncpy(out, c ? c : "", (size_t)cap - 1);
    out[cap - 1] = 0;
}

// ---------------------------------------------------------------------------------------------------------------
// Formats. Order must match MetalConst.FORMAT_NAMES.

static const MTLPixelFormat PIXEL_FORMATS[] = {
    MTLPixelFormatR8Unorm, MTLPixelFormatR8Snorm, MTLPixelFormatRG8Unorm, MTLPixelFormatRG8Snorm,
    MTLPixelFormatInvalid, MTLPixelFormatInvalid, MTLPixelFormatRGBA8Unorm, MTLPixelFormatRGBA8Snorm,
    MTLPixelFormatR16Unorm, MTLPixelFormatR16Snorm, MTLPixelFormatRG16Unorm, MTLPixelFormatRG16Snorm,
    MTLPixelFormatInvalid, MTLPixelFormatInvalid, MTLPixelFormatRGBA16Unorm, MTLPixelFormatRGBA16Snorm,
    MTLPixelFormatR8Uint, MTLPixelFormatR8Sint, MTLPixelFormatRG8Uint, MTLPixelFormatRG8Sint,
    MTLPixelFormatInvalid, MTLPixelFormatInvalid, MTLPixelFormatRGBA8Uint, MTLPixelFormatRGBA8Sint,
    MTLPixelFormatR16Uint, MTLPixelFormatR16Sint, MTLPixelFormatRG16Uint, MTLPixelFormatRG16Sint,
    MTLPixelFormatInvalid, MTLPixelFormatInvalid, MTLPixelFormatRGBA16Uint, MTLPixelFormatRGBA16Sint,
    MTLPixelFormatR32Uint, MTLPixelFormatR32Sint, MTLPixelFormatRG32Uint, MTLPixelFormatRG32Sint,
    MTLPixelFormatInvalid, MTLPixelFormatInvalid, MTLPixelFormatRGBA32Uint, MTLPixelFormatRGBA32Sint,
    MTLPixelFormatR16Float, MTLPixelFormatRG16Float, MTLPixelFormatInvalid, MTLPixelFormatRGBA16Float,
    MTLPixelFormatR32Float, MTLPixelFormatRG32Float, MTLPixelFormatInvalid, MTLPixelFormatRGBA32Float,
    MTLPixelFormatRGB10A2Unorm, MTLPixelFormatRGB10A2Uint, MTLPixelFormatRG11B10Float,
    MTLPixelFormatDepth32Float, MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatDepth32Float_Stencil8,
    MTLPixelFormatDepth16Unorm, MTLPixelFormatStencil8,
};

static const MTLVertexFormat VERTEX_FORMATS[] = {
    MTLVertexFormatUCharNormalized, MTLVertexFormatCharNormalized, MTLVertexFormatUChar2Normalized, MTLVertexFormatChar2Normalized,
    MTLVertexFormatUChar3Normalized, MTLVertexFormatChar3Normalized, MTLVertexFormatUChar4Normalized, MTLVertexFormatChar4Normalized,
    MTLVertexFormatUShortNormalized, MTLVertexFormatShortNormalized, MTLVertexFormatUShort2Normalized, MTLVertexFormatShort2Normalized,
    MTLVertexFormatUShort3Normalized, MTLVertexFormatShort3Normalized, MTLVertexFormatUShort4Normalized, MTLVertexFormatShort4Normalized,
    MTLVertexFormatUChar, MTLVertexFormatChar, MTLVertexFormatUChar2, MTLVertexFormatChar2,
    MTLVertexFormatUChar3, MTLVertexFormatChar3, MTLVertexFormatUChar4, MTLVertexFormatChar4,
    MTLVertexFormatUShort, MTLVertexFormatShort, MTLVertexFormatUShort2, MTLVertexFormatShort2,
    MTLVertexFormatUShort3, MTLVertexFormatShort3, MTLVertexFormatUShort4, MTLVertexFormatShort4,
    MTLVertexFormatUInt, MTLVertexFormatInt, MTLVertexFormatUInt2, MTLVertexFormatInt2,
    MTLVertexFormatUInt3, MTLVertexFormatInt3, MTLVertexFormatUInt4, MTLVertexFormatInt4,
    MTLVertexFormatHalf, MTLVertexFormatHalf2, MTLVertexFormatHalf3, MTLVertexFormatHalf4,
    MTLVertexFormatFloat, MTLVertexFormatFloat2, MTLVertexFormatFloat3, MTLVertexFormatFloat4,
    MTLVertexFormatUInt1010102Normalized, MTLVertexFormatInvalid, MTLVertexFormatFloatRG11B10,
    MTLVertexFormatInvalid, MTLVertexFormatInvalid, MTLVertexFormatInvalid, MTLVertexFormatInvalid, MTLVertexFormatInvalid,
};

#define FORMAT_COUNT ((int)(sizeof(PIXEL_FORMATS) / sizeof(PIXEL_FORMATS[0])))
_Static_assert(sizeof(PIXEL_FORMATS) / sizeof(PIXEL_FORMATS[0]) == sizeof(VERTEX_FORMATS) / sizeof(VERTEX_FORMATS[0]), "format tables differ");

static MTLPixelFormat pixel_format(int code) { return code >= 0 && code < FORMAT_COUNT ? PIXEL_FORMATS[code] : MTLPixelFormatInvalid; }

PM_EXPORT int pm_format_count(void) { return FORMAT_COUNT; }
PM_EXPORT int pm_pixel_format_supported(int code) { return pixel_format(code) != MTLPixelFormatInvalid; }

static MTLCompareFunction compare_fn(int c) {
    switch (c) {
        case 0: return MTLCompareFunctionAlways;
        case 1: return MTLCompareFunctionLess;
        case 2: return MTLCompareFunctionLessEqual;
        case 3: return MTLCompareFunctionEqual;
        case 4: return MTLCompareFunctionNotEqual;
        case 5: return MTLCompareFunctionGreaterEqual;
        case 6: return MTLCompareFunctionGreater;
        default: return MTLCompareFunctionNever;
    }
}

static MTLBlendFactor blend_factor(int c) {
    switch (c) {
        case 0: return MTLBlendFactorBlendAlpha;
        case 1: return MTLBlendFactorBlendColor;
        case 2: return MTLBlendFactorDestinationAlpha;
        case 3: return MTLBlendFactorDestinationColor;
        case 4: return MTLBlendFactorOne;
        case 5: return MTLBlendFactorOneMinusBlendAlpha;
        case 6: return MTLBlendFactorOneMinusBlendColor;
        case 7: return MTLBlendFactorOneMinusDestinationAlpha;
        case 8: return MTLBlendFactorOneMinusDestinationColor;
        case 9: return MTLBlendFactorOneMinusSourceAlpha;
        case 10: return MTLBlendFactorOneMinusSourceColor;
        case 11: return MTLBlendFactorSourceAlpha;
        case 12: return MTLBlendFactorSourceAlphaSaturated;
        case 13: return MTLBlendFactorSourceColor;
        default: return MTLBlendFactorZero;
    }
}

static MTLBlendOperation blend_op(int c) {
    switch (c) {
        case 1: return MTLBlendOperationSubtract;
        case 2: return MTLBlendOperationReverseSubtract;
        case 3: return MTLBlendOperationMin;
        case 4: return MTLBlendOperationMax;
        default: return MTLBlendOperationAdd;
    }
}

// Pure Metal primitive codes: 0 triangles, 1 triangle strip, 2 lines, 3 line strip, 4 points.
static MTLPrimitiveType primitive(int c) {
    switch (c) {
        case 1: return MTLPrimitiveTypeTriangleStrip;
        case 2: return MTLPrimitiveTypeLine;
        case 3: return MTLPrimitiveTypeLineStrip;
        case 4: return MTLPrimitiveTypePoint;
        default: return MTLPrimitiveTypeTriangle;
    }
}

static MTLPrimitiveTopologyClass topology_class(int c) {
    switch (c) {
        case 2: case 3: return MTLPrimitiveTopologyClassLine;
        case 4: return MTLPrimitiveTopologyClassPoint;
        default: return MTLPrimitiveTopologyClassTriangle;
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Device and command stream.

#define PM_MAX_PENDING_CLEARS 8
#define PM_BUFFER_BINDINGS 31
#define PM_TEXTURE_BINDINGS 31
#define PM_SAMPLER_BINDINGS 16

// Two frames on the GPU, one waiting for the screen, one being presented and a spare, so the newest frame always
// finds a slot (with 3, the newest frames were dropped and older ones shown, ~75 ms behind).
#define PM_PRESENT_SLOTS 5

// Metal 4 path: command allocators and inline-constant chunks are kept per frame slot. Java waits for submit N - 4 at most, so a
// slot's previous frame has finished by the time it is reused.
#define PM_M4_FRAMES 6

// Completion counters (completed, m4Done) are prefixes, not high-water marks: Java recycles a buffer, runs a deferred action and
// returns from pm_wait on `tag <= completed`, so a single commit's feedback may only move the counter to an index every index at or
// below which has finished. Finished indexes that arrive out of order are remembered in a ring of one byte per slot, keyed by
// index & (PM_DONE_RING - 1), until the prefix reaches them.
#define PM_DONE_RING 64
#define PM_M4_CHUNKS 64
#define PM_M4_CHUNK_BYTES (1u << 20)
#define PM_M4_SIGNALS 8
#define PM_M4_HAZARDS 64
// Barrier tracking (frame command buffer): resources with a recorded access since the last epoch. A new epoch starts when the
// table passes PM_M4_TRACK_SOFT at an encoder boundary; PM_M4_TRACK_MAX is the hard limit.
#define PM_M4_TRACK_SLOTS 16384
#define PM_M4_TRACK_MAX 8192
#define PM_M4_TRACK_SOFT 6144
// -Dpuremetal.m4BarrierLog=N: dump every barrier and fence the Metal 4 path issues, one line each, for N frames starting after the
// first PM_M4_LOG_SKIP, the default of -Dpuremetal.m4BarrierLogSkip=K (startup compiles, the first residency commit and the window's
// first frames stay out of the log; the skip moves the window to, say, the position the bench measures).
#define PM_M4_LOG_SKIP 600
// -Dpuremetal.profile / -Dpuremetal.passTiming on Metal 4: MTL4 pass descriptors cannot carry a counter sample buffer, so GPU
// spans come from timestamps written into an MTL4CounterHeap instead. A render pass writes before its first draw, after its vertex
// work and after its fragment work (three entries, two samples: span and fragment tail); a compute or blit encoder writes one pair
// (its start when the encoder is created, its end when the next encoder starts). Heap slot, entries used and sample list belong to
// the frame slot and are only reused once that frame's commit feedback has resolved them.
#define PM_M4_TS_PAIRS 512
#define PM_M4_TS_ENTRIES 1024
#define PM_M4_TS_PASSES 256
#define PM_M4_Q_ENTRIES 1024
#define PM_QUERY_PENDING_MAX 65536

typedef struct PMQuerySlot {
    uint64_t gen;      // bumped on every pm_query_write so late completions never overwrite reused slots
    uint64_t valueNs;  // resolved GPU timestamp in nanoseconds
    uint8_t ready;     // 1 when the submit matching `gen` completed
} PMQuerySlot;

typedef struct PMQueryPool {
    _Atomic int refs;      // 1 owned by Java + 1 per pending submit record referencing this pool
    pthread_mutex_t lock;  // guards slots[] and closed
    int size;
    bool closed;
    PMQuerySlot *slots;
} PMQueryPool;

typedef struct PMPendingQuery {
    PMQueryPool *pool;     // retained (+1 ref)
    uint32_t index;
    uint64_t gen;
    uint8_t isEnd;         // 0 = before any frame work in this submit, 1 = after work
    int32_t m4HeapIndex;   // >= 0: entry in d->m4QHeap[slot] on Metal 4; -1: use GPUStartTime/GPUEndTime
} PMPendingQuery;

typedef struct PMQueryBatch {
    _Atomic int refs;
    pthread_mutex_t lock;
    bool done;
    bool allM4;            // true when every item has a Metal 4 counter-heap entry
    PMPendingQuery *items;
    int count;
    int m4Slot;            // >= 0 when this batch owns entries in d->m4QHeap[m4Slot]
    int m4Used;
} PMQueryBatch;

enum { PM_STAGE_VERTEX = 1, PM_STAGE_FRAGMENT = 2 };

// -Dpuremetal.m4PreciseBarriers: which shader stages of one pipeline can read each bound slot, from the pipeline's reflection.
// 0 for a slot means the reflection said nothing about it (or there is none), and callers fall back to both stages: a hazard
// is never dropped for a slot the reflection does not describe.
typedef struct PMBindMask {
    uint8_t buffer[PM_BUFFER_BINDINGS], texture[PM_TEXTURE_BINDINGS];
} PMBindMask;

// Borrowed identities of resources retained by the render encoder/command buffer. This cache belongs to one
// encoder, never to a pipeline: switching shaders doesn't clear Metal's argument tables.
typedef struct PMBindingState {
    void *pipeline, *depth;
    // -Dpuremetal.m4PreciseBarriers: a pipeline set after the binds were recorded may narrow or move their stages (the same
    // table slot is still bound), so the first draw after a pipeline change re-registers them with that pipeline's masks.
    bool stageMaskStale;
    // -Dpuremetal.m4PreciseBarriers: the masks of the pipeline that is set, resolved once when it is set (pm_pass_set_pipeline)
    // so a bind that changes nothing pays no associated-object fetch. False when the pipeline carries no reflection.
    PMBindMask bindMask;
    bool bindMaskKnown;
    void *vertexBuffers[PM_BUFFER_BINDINGS], *fragmentBuffers[PM_BUFFER_BINDINGS];
    uint64_t vertexOffsets[PM_BUFFER_BINDINGS], fragmentOffsets[PM_BUFFER_BINDINGS];
    uint32_t vertexBufferSet, fragmentBufferSet;
    void *textures[PM_TEXTURE_BINDINGS], *samplers[PM_SAMPLER_BINDINGS];
    uint32_t textureSet, samplerSet;
} PMBindingState;

// The buffer addresses and texture and sampler resource IDs last written to the Metal 4 render table. The table outlives encoders
// and logical passes (a draw snapshots it when encoded). The m4_table_* setters skip writes to valid slots with the same value.
typedef struct PMTableCache {
    uint64_t buffer[PM_BUFFER_BINDINGS], texture[PM_TEXTURE_BINDINGS], sampler[PM_SAMPLER_BINDINGS];
    uint32_t bufferSet, textureSet, samplerSet;
} PMTableCache;

typedef struct PMPendingClear {
    void *texture;  // id<MTLTexture>, retained while pending
    float color[4];
    double depth;
} PMPendingClear;

#define PM_DIAG_PIECES 24
typedef struct PMDiagPiece {
    char name[64];
    _Atomic uint64_t ns, count;
} PMDiagPiece;

// Per-pass GPU timing (-Dpuremetal.passTiming, Metal 3): one entry per distinct "label WxH[+d]", filled from completion handlers.
#define PM_PASS_KEYS 96
#define PM_SHADER_BENCH_ROWS 4096
enum { PM_TIMING_OVERFLOW = PM_PASS_KEYS - 1, PM_BENCH_FRAME = -1, PM_BENCH_SHADERS = -2 };
typedef struct { int key; uint64_t ns; } PMShaderBenchRow;
#define PM_PASS_MAX 256 // timed render encoders per command buffer; each takes 4 samples
typedef struct PMPassKey {
    char name[72];
    uint64_t count, vertexNs, fragmentNs, spanNs; // guarded by PMDevice.passLock
} PMPassKey;
// The sample buffer and keys of one command buffer's timed encoders. Owned by the command buffer's completion handler after commit.
typedef struct PMPassSamples {
    void *buffer; // retained id<MTLCounterSampleBuffer>
    int used;
    uint32_t epoch; // PMDevice.passEpoch when the set was opened; a set from before a reset is discarded
    uint16_t key[PM_PASS_MAX];
    bool shaderBench;
} PMPassSamples;

typedef struct PMProbeQuery { int32_t x0, y0, x1, y1; float nearest; uint32_t uncertain; } PMProbeQuery;
// One observation's buffers. The pyramid follows the depth size; queries and results hold the 4096 queries a submit can carry.
// `busy` is set when the slot is picked for a submit and cleared by that submit's completion, the only moment it can be reused.
#define PM_PROBE_SLOTS 4
typedef struct PMProbeSlot {
    void *pyramid, *queries, *results, *samples;
    uint32_t width, height, count;
    _Atomic int busy;
} PMProbeSlot;

// Metal 4 does not track hazards between the commands of one blit/compute encoder: the resources (root textures, buffers) the encoder
// has copied from or to, so a copy that depends on an earlier one can get a barrier first.
typedef struct PMBlitHazard {
    void *resource[PM_M4_HAZARDS];
    bool written[PM_M4_HAZARDS];
    int count;
} PMBlitHazard;

// One resource (buffer or root texture) an encoder has used since the last epoch. prev* are the stages of earlier encoders'
// accesses, cur* those of the encoder `enc`; `ordered` says the encoder already has a barrier for a read (1) / write (2), and
// ordR / ordW hold the stages those barriers actually hold back (m4PreciseBarriers: a second access at another stage still
// needs its own barrier). `frame` is the newest frame (m4Seq) that accessed it: the entry outlives the frame it was recorded in,
// and m4_prune drops it once that frame has finished on the GPU. wframe / rframe are the frames of the newest write and read, so
// m4_prune can drop the write (read) history a finished frame left behind without dropping the entry a later frame still reads.
// m4PreciseBarriers adds the producer-side ordering: pubV / pubA / pubQ are the stages of prevW a producer barrier already
// published to the vertex stage only, to every render and dispatch stage, or to every stage; pendV holds the fragment writes
// whose publishing is still owed, and upW says the early-upload encoder wrote the resource. frameWSeq is the newest frame whose
// own encoder (not the early-upload one) wrote it: the upload command buffer executes before the frame's, so a write from the
// frame being recorded is never covered by the upload's producer barrier, even when the same frame's upload wrote it as well.
typedef struct PMM4Use {
    void *res;
    uint64_t frame, wframe, rframe, frameWSeq;
    uint32_t gen, enc, prevW, prevR, curW, curR;
    uint32_t ordR, ordW;
    uint32_t pubV, pubA, pubQ, pendV;
    uint8_t ordered;
    bool readAtVertex;  // a vertex stage read it: its fragment writes are published as the encoder that wrote them ends
    bool upW;           // the early-upload encoder wrote it: end_uploads publishes that write to every consumer stage
} PMM4Use;
typedef struct PMM4Track {
    PMM4Use *uses;
    uint32_t gen, serial, count, fullStages; // fullStages: the stages a full-barrier fallback of this encoder covers (reset at each encoder start)
    bool started, poisoned;
    bool pendV; // an entry has fragment writes waiting for the producer barrier m4_publish_fragment_writes owes them
} PMM4Track;

// Something pm_release was called on while a frame that may use it was still recording or running (Metal 4 path).
typedef struct PMGrave {
    void *object;
    uint64_t frame;          // m4Seq at the time: freed once that frame has finished on the GPU
} PMGrave;

// Opt-in (bench) per-physical-pass attachment trace: what each render encoder loaded and stored.
typedef struct PMPassTraceAtt {
    int kind;                // 0 color, 1 depth
    int idx;
    unsigned format;
    unsigned width, height;
    uint64_t bytes;
    char name[40];
    int load;                // MTLLoadAction
} PMPassTraceAtt;
typedef struct PMPassTrace {
    char label[48];
    int width, height, merged, count;
    PMPassTraceAtt att[PM_MAX_COLOR + 1];
} PMPassTrace;
#define PM_TRACE_ENTRIES 128
typedef struct PMTraceEntry { char key[768]; uint64_t count; } PMTraceEntry;

// Shaders per-frame data (phase 1): filled once per enabled frame by pm_shaders_resolve for the passes of later phases. Floats from
// Java (layout in ShaderPasses.frameData): time, unused, render size, camera position fraction, level projection and its inverse
// (column-major); the frame index travels as its own integer so it never loses bits to a float.
typedef struct {
    float time;            // seconds on a real-time clock, wrapped to [0, 4096)
    uint32_t frameIndex;   // counts enabled frames, wraps at 2^32
    float renderSize[2];   // the size the world was drawn at, in pixels
    float cameraFrac[3];   // fractional part of the camera position in blocks (precision for camera-relative math)
    float pad;
    float projection[16];
    float inverseProjection[16];
} PMShFrame;

// Shaders phase 6 sky parameter block (see PM_SKY_FN).
typedef struct {
    float invViewProj[16];
    float size[4], sun[4], moon[4], zenith[4], fog[4], gold[4], pink[4], belt[4], sunCol[4], moonCol[4], lobes[4], misc[4];
    float lut[128][4];
} PMSkyParams;
_Static_assert(sizeof(PMSkyParams) == 64 + 12 * 16 + 128 * 16, "PMSkyParams layout (SkyModel.PARAM_BYTES)");

// Shaders phase 7 cloud parameter block (see SHADERS_CLOUD_SHADER; filled per frame by visual/CloudModel.java, CloudModel.PARAM_BYTES).
typedef struct {
    float invViewProj[16];   // unjittered effective camera-relative view-projection, inverse (the trace's rays)
    float viewProj[16];      // the same, forward (the upsample maps a pixel's ray into the trace)
    float prevViewProj[16];  // the previous frame's unjittered view-projection (history reprojection)
    float cam[4], slab[4], cov[4], wind[4], delta[4], light[4], lightCol[4], phase[4], march[4], size[4], shadow[4], shadowL[4], haze[4], scales[4], misc[4];
} PMCloudParams;
_Static_assert(sizeof(PMCloudParams) == 192 + 15 * 16, "PMCloudParams layout (CloudModel.PARAM_BYTES)");
struct PMCloudNoise;
#define PM_HAS_CLOUDS 1 // phase 7 (tools that also build against older revisions test for it)

// Shaders phase 8 water parameter block (see SHADERS_WATER_SHADER; filled per frame by visual/WaterModel.java, WaterModel.PARAM_BYTES). shadowO and shadowD are
// written on the native side at the prep (the cloud shadow lookup of this frame); Java leaves them 0.
typedef struct {
    float invViewProj[16];   // effective (jittered) camera-relative view-projection, inverse: the depth buffer's camera
    float viewProj[16];      // the same, forward (SSR projects with it)
    float size[4], cam[4], sun[4], sunCol[4], moon[4], moonCol[4], amb[4], blk[4], wave[4], offs[16], absorb[4], misc[4], fog[4], fogCol[4];
    float still[4], flow[4], over[4], shadowO[4], shadowD[4];
} PMWaterParams;
_Static_assert(sizeof(PMWaterParams) == 120 * 4, "PMWaterParams layout (WaterModel.PARAM_BYTES)");
#define PM_HAS_WATER 1 // phase 8

typedef struct PMDevice {
    void *device;            // id<MTLDevice>
    void *queue;             // id<MTLCommandQueue>
    void *cb;                // id<MTLCommandBuffer>, current
    void *blit;              // id<MTLBlitCommandEncoder>, current
    void *render;            // id<MTLRenderCommandEncoder>, current
    // A render pass that ended but whose encoder is kept open, so a following pass on the same attachments can
    // continue in it instead of storing and reloading them (at 4K that is ~100 MB of traffic per pass). Any other
    // command buffer use ends it first, via current_cb.
    void *parked;
    void *passColors[PM_MAX_COLOR], *parkedColors[PM_MAX_COLOR];
    void *passDepth, *parkedDepth;
    int passWidth, passHeight, parkedWidth, parkedHeight;
    int passViewport[4], passScissor[4], passArea[4]; // passArea: the render area given to pm_pass_begin
    // Whole-texture clears not encoded yet. The next pass that attaches the texture clears it through its load
    // action instead (a separate clear pass writes the full target and the next pass reads it straight back: at 4K
    // that is ~116 MB per frame for the main color + depth). Anything else that could observe it encodes them first.
    PMPendingClear clears[PM_MAX_PENDING_CLEARS];
    int clearCount;
    void *presentPipeline;    // id<MTLRenderPipelineState> for BGRA8Unorm SDR presenting
    void *presentLibrary;     // id<MTLLibrary> for SDR presenting
    void *presentHdrPipeline; // id<MTLRenderPipelineState> for RGBA16Float HDR presenting (lazy)
    void *presentHdrLibrary;  // id<MTLLibrary> for HDR presenting (lazy)
    // World-only HDR mask: zeros the main target's alpha channel at the world/HUD boundary (writeMask = Alpha only).
    void *alphaZeroLibrary;
    void *alphaZeroPipelines[3]; // keyed by depth format slot: 0 invalid, 1 Depth32Float, 2 Depth32Float_Stencil8
    MTLPixelFormat alphaZeroColorFormats[3];
    void *alphaZeroDepthState;
    // Temporal reactive mask: zeroes the world target's alpha channel in-pass after opaque draws.
    void *txAlphaClearPipelines[3]; // keyed by depth format slot: 0 invalid, 1 Depth32Float, 2 Depth32Float_Stencil8
    MTLPixelFormat txAlphaClearColorFormats[3];
    // Keep identical attachments open across a full depth-only clear; on by default (depthClearFold A/B switch).
    // PUREMETAL_DEPTH_CLEAR_FOLD=0 disables it.
    bool foldDepthClears;
    void *depthClearLibrary, *depthClearPipeline, *depthClearState;
    void *partialDepthLibrary, *partialDepthPipeline, *partialDepthState;
    MTLPixelFormat partialDepthFormat;
    MTLPixelFormat depthClearFormats[PM_MAX_COLOR];
    // Render scale: the world drawn smaller is upscaled into the full-size target (pm_upscale).
    void *upscalePipeline;   // id<MTLRenderPipelineState> keyed to upscaleFormat
    MTLPixelFormat upscaleFormat;
    void *upscaleSampler;    // id<MTLSamplerState>, linear clamp
    void *upscaleDepthPipeline; // the same pass for a target drawn with a Depth32Float attachment, keyed to upscaleDepthFormat
    MTLPixelFormat upscaleDepthFormat;
    // Upscale result (temporal or bilinear/MetalFX spatial) still to be stretched into bgDst (the full-size target): folded into
    // the next pass that loads bgDst as that pass's first draw, or encoded as a pass of its own before anything else runs
    // (flush_backdrop). PUREMETAL_UPSCALE_FOLD=0 makes pm_upscale encode its own pass again and keep the scaled depth.
    void *bgDst, *bgSrc;     // id<MTLTexture> (root texture of the target / the image to stretch), retained while pending
    float bgSharp;           // sharpening amount of the pending stretch (0 = none)
    bool bgZeroAlpha;        // HDR Highlights: clear alpha to 0 in the folded upscale draw so HUD coverage accumulates cleanly
    bool bgResolve;          // the pending draw is the Shaders P2b resolve (bgSrc is the RGBA16F world) instead of a stretch
    uint32_t bgFrame;        // resolve only: the frame index that seeds its dither
    float bgAmp;             // resolve only: the dither amplitude
    bool foldUpscale;
    void *fxScaler;          // id<MTLFXSpatialScaler> keyed to the fx* sizes and format below
    void *fxOut;             // id<MTLTexture>, the scaler's full-size output
    NSUInteger fxInW, fxInH, fxOutW, fxOutH;
    MTLPixelFormat fxFormat, fxSrcFormat;
    int fxUnsupported;
    int fxAllocFailed;       // the output texture could not be allocated for the fx* sizes (retried when they change)
    // MetalFX temporal upscaling (pm_temporal_*): the scaler, its world-sized inputs and the compute pipelines that fill them.
    void *txScaler, *txColor, *txMotion, *txDepth, *txOut, *txExposure, *txReactive;
    void *txLibrary, *txMotionPipeline, *txHandPipeline, *txHandCopyPipeline, *txCopyPipeline;
    void *txMotionReactivePipeline, *txHandReactivePipeline, *txHandCopyReactivePipeline;
    // Shaders P1 light pass (pm_shaders_light_pass): decodes the light packed into the world color's alpha and restores the alpha, between the two
    // halves of a split world pass or standalone. Render thread only. The light texture is private RG8Uint in the world's size (R = sky 0..15, G = block
    // 0..15 with 15 = emissive, 255 in both = no data), allocated on first use, reallocated with the target and released with it.
    // Pipelines: [color format: 0 RGBA8Unorm, 1 RGBA16Float][mode: 0 plain, 1 debug view, 2 with the phase 6 sky, 3 sky view].
    void *shLightLibrary, *shLightPipeline[2][4], *shLight;
    // Sky optimization pass: fast 1D elevation LUT ring (256x3 RGBA16F shared, 6 KB each), specialized fast-math sky pipelines and Early-Z depth states.
    // shSkyFastPipe[colorFmt: 0 RGBA8, 1 RGBA16F][layout: 0 1draw, 1 2draw+D32, 2 2draw+D32S8, 3 skyOnly+D32, 4 skyOnly+D32S8][spec: sun|moon|sunset|weather].
    void *shSkyFastLibrary, *shSkyLightDepthPipe[2][2], *shSkyFastPipe[2][5][16];
    void *shSkyLut[8], *shSkyDsLess, *shSkyDsGe;
    int shSkyFastLibFailed, shSkyLutIdx, shSkyLutFailed;
    uint64_t shSkyLutSub[8]; // per ring slot: the submit index that last read it (the slot is writable once pm_completed reaches it)
    uint64_t recSubmit;      // index of the last pm_submit; the submit being recorded is recSubmit + 1
    int shSkyLightDepthFailed[2][2], shSkyFastFailed[2][5][16];
    // Phase 6: the sky parameter block of this frame (pm_shaders_sky_params; consumed by the next light pass with the sky flag) and the P2b grading
    // parameters of the last resolve (pm_shaders_resolve_graded: wb rgb + saturation, cool tint rgb + strength). hdrGraded: the HDR Highlights weight of
    // this frame is taken from the graded image (pm_clear_alpha_graded), so the passes that compute it undo the tone curve first.
    PMSkyParams shSky;
    int shSkyValid, shSkyDrawn;
    float shGrade[12];
    int shGradeOn, hdrGraded;
    void *alphaZeroGradedPipelines[3];
    MTLPixelFormat alphaZeroGradedColorFormats[3];
    NSUInteger shLightW, shLightH;
    NSUInteger shFailW, shFailH;   // sizes whose light texture allocation failed (retried when the size changes)
    // Shaders phase 3 voxel debug view (pm_shaders_voxel_debug): pipelines per world color format [RGBA8Unorm, RGBA16Float]. Render thread only.
    void *shVoxLibrary, *shVoxPipeline[2];
    int shVoxFailed[2], shVoxSkipLogged;
    // Shaders phase 4 (pm_shaders_sun_pass): library and pipelines [trace, filter, relight RGBA8, relight RGBA16F], the two half resolution RGBA8Uint targets
    // (trace output and filter ping-pong) and the debug counters. Render thread only.
    // Phase 5 adds pipelines [4] trace with the AO downsample, [5] AO, [6] AO blur and the AO targets on the sun texel grid (depth, flags, value ping-pong).
    // The speed round specializes the filter and the relight with function constants: entry [which * 8 + spec] (ensure_sun_pipeline).
    void *shSunLibrary, *shSunPipe[80], *shSunT0, *shSunT1, *shSunD, *shRain;
    int shSunLibraryFailed, shSunFailed[80];
    void *shAoZ, *shAoF, *shAoA, *shAoB;
    NSUInteger shAoW, shAoH, shAoFailW, shAoFailH;
    NSUInteger shSunW, shSunH, shSunFailW, shSunFailH;
    uint64_t shSunPasses, shSunEncodeNs, shSunLoggedMs;
    int shSunSpecUsed; // last sun pass: bit 0 the filter, bit 1 the relight ran a specialized pipeline (tests assert it, PM_SUN_SPEC_REPORT)
    // Sun temporal (pm_shaders_sun_pass): the visibility history ping-pong on the shadow texel grid and what it was made with (reprojection and reset checks).
    // A struct so the tests can keep one history per sequence of frames.
    int shSunTemporalOff; // tests only: no sun temporal pass
    struct PMSunHistory {
        void *tex[2];
        int cur, valid, frames;
        NSUInteger w, h, div;
        float prevVP[16];
        double cam[3];
        float light[3];
        float cfg[4];
        float jit[2];
        double time;
    } shSunHist;
    // Shaders phase 7 (pm_shaders_clouds*): the noise job (built on a worker once) and its textures (shape 64^3 R16Unorm, detail 32^3 R8Unorm, weather 128^2
    // R16Unorm), the cloud library and pipelines [0 shadow map, 1 trace, 2 temporal, 3 upsample RGBA8, 4 upsample RGBA16F], the cloud shadow map (256^2 R16F),
    // the trace targets (radiance and transmittance RGBA16F, depths RGBA16F) and the history ping-pong of both. The parameter block of this frame and a copy of
    // the sky block (pm_shaders_cloud_params) are used by the cloud passes of one frame. Render thread only (the job only fills CPU arrays).
    struct PMCloudNoise *shCloudJob;
    void *shCloudShape, *shCloudDetail, *shCloudWeather;
    int shCloudNoiseFailed;
    void *shCloudLibrary, *shCloudPipe[8];
    int shCloudLibFailed, shCloudPipeFailed[8];
    void *shCloudShadowMap;
    void *shCloudTraceC, *shCloudTraceD, *shCloudHistC[2], *shCloudHistD[2];
    NSUInteger shCloudW, shCloudH, shCloudFailW, shCloudFailH;
    int shCloudCur, shCloudHistValid, shCloudValid, shCloudShadowReady, shCloudShadowFailed;
    uint32_t shCloudFrame;
    int shCloudFailWait; // interleave phase: each frame traces one pixel of every 2x2 block of the trace grid
    PMCloudParams shCloud;
    PMSkyParams shCloudSky;
    // Shaders phase 9 (pm_shaders_atmos): the library and pipelines (ensure_atmos_pipeline), the bloom chain (down and up levels, RG11B10Float, half resolution
    // and below), the three quarter resolution shaft targets (mask and the radial blur ping-pong, R16Float) and 1x1 dummies bound in place of unused inputs.
    // shCloudFresh and shLightFresh: this frame's cloud history and light texture were written (set by their passes, consumed by the atmosphere pass).
    void *shAtLibrary, *shAtPipe[14], *shAtBloomD[6], *shAtBloomU[6], *shAtShaft[3], *shAtDummyF, *shAtDummyU;
    int shAtLibFailed, shAtPipeFailed[14], shAtLevels, shAtFailWait, shAtDummyFailed, shAtDrawn, shCloudFresh, shLightFresh, shAtSnapFresh;
    NSUInteger shAtBloomW, shAtBloomH, shAtShaftW, shAtShaftH, shAtFailW, shAtFailH;
    // Shaders phase 8 (pm_shaders_water*): the library and pipelines (ensure_water_pipeline), the sideband mark buffer (two words per pixel: the nearest water
    // depth bits and the info word, see WaterMarkPatch), the P1 snapshot (color RGBA16F and depth R32Float, taken after the sun pass and before the clouds),
    // the Hi-Z max pyramid (High; R32Float with mips, one view per level), the sky and cloud hemisphere map, the wave tile (baked once). The parameter block
    // and a copy of the sky block are staged per frame; shWaterPrepared opens the terrain mark binding (pm_pass_bind_water) until the P1.5 pass. Render thread.
    void *shWaterLibrary, *shWaterPipe[28], *shWaterDepthState;
    int shWaterLibFailed, shWaterPipeFailed[28];
    void *shWaterMark, *shWaterSnapC, *shWaterSnapD, *shWaterHiz, *shWaterHiz2, *shWaterHizView[14], *shWaterHemi, *shWaterTile;
    int shWaterHizLevels, shWaterTileFailed;
    void *shWaterGate;    // the water Hi-Z gate, written by the GPU only (pm_wa_hemi_fs): the pyramid is built only within PM_WATER_GATE_HOLD frames of shaded water
    NSUInteger shWaterW, shWaterH, shWaterFailW, shWaterFailH;
    // Waving Leaves (WavePatch): the sprite class grid (one byte per block atlas texel, shared buffer) and the per frame block (three float4: phases, config, camera).
    void *waveGrid;
    int waveW, waveH, waveParamsOk;
    float waveParams[12];
    int dhParamsOk;
    float dhParams[28];
    int shWaterValid, shWaterPrepared, shWaterDirty, shWaterClouds, shWaterCloudSh, shWaterReadLogged, shWaterSkyDone, shWaterHizBuilt;
    PMWaterParams shWater;
    PMSkyParams shWaterSky;
    int shPipelineFailed[2][4], shSkipLogged;
    uint64_t shProbes, shEncodeNs, shLoggedMs;
    // Shaders P2b (pm_shaders_resolve): the fullscreen resolve of the RGBA16F world into the 8-bit target, and the frame data.
    // Render thread only. The pipeline is keyed to the 8-bit target's format; a failed build is not retried for that format.
    void *shResolveLibrary, *shResolvePipeline, *shResolveDepthPipeline;
    MTLPixelFormat shResolveDepthFormat;
    MTLPixelFormat shResolveFormat, shResolveFailedFormat;
    // Grading optimization pass: FP16 fast-math specialized graded resolve pipelines [withDepth: 0/1][spec: contrast|shade|wbCap|zeroAlpha] + 64x64 R16F TPDF dither LUT.
    void *shGradeFastLib, *shGradeFastPipe[2][16], *shGradeDitherTex;
    MTLPixelFormat shGradeFastFormat;
    int shGradeFastLibFailed, shGradeDitherFailed, shGradeFastFailed[2][16];
    int shDeferredResolveFailed;
    int shResolveSkipLogged;
    PMShFrame shFrame;
    uint64_t txScalerGen;   // incremented each time a temporal scaler is created (detects recreations without pointer comparison)
    NSUInteger txInW, txInH, txDstW, txDstH; // txDst* is the full-size target
    NSUInteger txCapW, txCapH, txOutW, txOutH;
    float txMinScale, txMaxScale;
    MTLPixelFormat txColorFormat, txOutFormat;
    int txUnsupported, txNativeAaUnsupported, txPrepared, txFresh, txDirect, txDynamic, txDynamicAttempted, txColorWrite, txDiag;
    int txReactiveEnabled, txReactiveAttempted;
    int txReactiveUnsupported; // a reactive scaler descriptor was refused (or its helper kernels failed): not retried until pm_upscale_reset
    int txReactivePipelinesFailed, txAlphaClearFailed;
    // A texture allocation failed for these sizes (not a missing capability): skipped until they change or the state is reset.
    int txAllocFailed, txFailDynamic, txFailReactive;
    NSUInteger txFailInW, txFailInH, txFailCapW, txFailCapH, txFailDstW, txFailDstH;
    MTLPixelFormat txFailColorFormat, txFailOutFormat;
    float txFailOutScale;
    float txOutScale;        // 1 = scaler writes full size; below 1 it writes a smaller image the final pass stretches
    // Opt-in (puremetal.profile) temporal diagnostics, taken with pm_take_stat(12 + i): scaler creations, scaler resets,
    // encoders the temporal path added, command buffer splits, GPU ns of the temporal span (stages 1-5), spans measured,
    // direct frames, chain ns (first stage start to last stage end), then GPU ns per stage at 8..13: world flush, motion,
    // hand pass, hand patch, scaler, copy.
    _Atomic uint64_t txDiagStats[16];
    _Atomic uint64_t txChainStart; // GPUStartTime of the current span's first stage, ns
    // Hand-pass breakdown (diagnostics): while txSpan is set every render pass starts a new timed command buffer, and the GPU
    // time of each is added to the entry named after the pass (label, size, depth), logged once a second.
    int txSpan, txPiece;
    PMDiagPiece txPieces[PM_DIAG_PIECES];
    atomic_int txPieceCount;
    _Atomic uint64_t txPieceSpans, txPieceReportedMs;
    char txInfo[768];        // what the scaler was last created with (read once by pm_temporal_info)
    int txInfoPending;
    atomic_int handlers;     // command-buffer completion handlers not yet finished (they touch this struct)
    MTLIndexType indexType;
    void *indexBuffer;       // borrowed id<MTLBuffer>
    uint64_t indexAddress, indexLength; // its GPU address and length, read when it is bound (Metal 4 draws take them)
    // Cull, fill and depth bias last sent to the open render encoder; cleared whenever a render encoder begins.
    int stateSet, cullSet, wireSet;
    float biasSet[2];
    PMBindingState bindings;
    // Bounded content snapshots for inline bindings, not borrowed CPU pointers. No per-draw allocations.
    unsigned char inlineBytes[PM_BUFFER_BINDINGS][4096];
    uint16_t inlineLengths[PM_BUFFER_BINDINGS];
    uint32_t inlineValid;
    int debugLabels;
    // Metal 4 shader compiler, created on first use. mtl4On is the compile path (toggleable); m4 below is the command model.
    // m4Pipelines=false (-Dpuremetal.m4Pipelines=false) keeps Metal 4 command encoding but builds libraries and pipelines on the
    // classic Metal 3 device path. Default on, so the option changes nothing.
    void *mtl4Compiler;      // id<MTL4Compiler>
    pthread_mutex_t compilerLock;
    void *byteCopyPipeline, *byteMovePipeline; // id<MTLComputePipelineState>, lazy compute kernels for unaligned copies
    _Atomic int mtl4On, mtl4Warned, cbWarned; // cbWarned: no frame command buffer could be created (logged once)
    bool m4Pipelines;
    // Metal 4 command model, decided once in pm_device_create (opt-in). With m4 set, the command buffer, render and blit slots above hold
    // MTL4CommandBuffer / MTL4RenderCommandEncoder / MTL4ComputeCommandEncoder objects (blits run on the compute encoder). Code both
    // paths share only sends them selectors both protocols declare; everything else branches on m4.
    int m4;
    char m4Reason[160];
    void *m4Queue;           // id<MTL4CommandQueue>
    void *m4PresentQueue;    // id<MTL4CommandQueue>, used by the present thread
    void *m4Residency;       // id<MTLResidencySet> holding every buffer and root texture: committed before each command buffer
    void *m4Table, *m4PresentTable; // id<MTL4ArgumentTable>: bindings of the encoder being recorded (render thread / present thread)
    void *m4Event;           // id<MTLSharedEvent> for pm_wait_idle and the early-upload hand-off
    uint64_t m4EventValue;
    // Completion timeline: the frame queue signals m4FrameEvent with the frame's sequence value behind every frame, and the listener
    // below advances completed / m4Done from it, so the render thread learns about completion without waiting for the commit
    // feedback (which stays for GPU timings and errors).
    void *m4FrameEvent;      // id<MTLSharedEvent>, signaled with the frame number once the frame's command buffer has finished
    void *m4CompletionQueue; // dispatch_queue_t (serial), retained
    void *m4CompletionListener; // MTLSharedEventListener for m4FrameEvent, retained
    int64_t m4IndexBase;     // submit index - frame number, fixed once: the timeline counts frames, Java waits on submit indexes
    bool m4IndexKnown;
    bool m4EventCompletion;  // A/B switch (-Dpuremetal.m4EventCompletion=false): completion comes only from the commit feedback
    // One allocator and reusable command buffer per frame slot (frame m4Seq uses slot m4Seq % PM_M4_FRAMES), reset when the slot's
    // previous frame has finished; the early-upload command buffer has its own because both are recorded at once.
    void *m4Alloc[PM_M4_FRAMES], *m4UploadAlloc[PM_M4_FRAMES];
    void *m4Cb[PM_M4_FRAMES], *m4UploadCb[PM_M4_FRAMES];
    void *m4PresentAlloc[PM_PRESENT_SLOTS], *m4PresentCb[PM_PRESENT_SLOTS]; // per present slot, reset when the slot is reused
    void *m4PresentConst[PM_PRESENT_SLOTS];                                  // id<MTLBuffer>, the present pass's constant
    void *m4Scratch;         // id<MTLBuffer>, target of the fence encoder's fill
    _Atomic uint64_t m4Seq;  // frame being recorded, from 1; advanced by every pm_submit (the present thread reads it under m4Lock)
    uint64_t m4UploadWait;   // event value the next frame command buffer waits for: signaled behind the early uploads
    uint64_t m4Armed, m4UploadArmed; // frame whose allocator has been reset
    _Atomic uint64_t m4Done; // newest frame the GPU has finished (a prefix: every frame <= it has finished)
    uint8_t m4DoneMark[PM_DONE_RING]; // frames finished ahead of m4Done, see done_mark
    _Atomic uint64_t m4FrameFences; // fences at a frame boundary since the last pm_take_stat(28): 0 unless a switch or an overflow asks for one
    // Inline constants (setBytes has no Metal 4 counterpart): bump-allocated from shared chunks, per frame slot.
    void *m4Chunks[PM_M4_FRAMES][PM_M4_CHUNKS];
    int m4ChunkCount[PM_M4_FRAMES], m4ChunkCur;
    uint32_t m4ChunkUsed;
    uint64_t m4ChunkSeq;
    PMBlitHazard blitHaz, uploadHaz;
    PMTableCache m4Cache;    // contents of m4Table (render thread)
    // Barrier tracking for the frame's command buffer; the early-upload one keeps a full barrier unless m4TrackedUploads takes it
    // through the tracker as well. Its resource history survives the frame boundary (m4_prune trims it), so an encoder only waits
    // for what earlier frames still have in flight.
    PMM4Track m4Track;
    bool m4FullBarriers;     // A/B switch (-Dpuremetal.m4FullBarriers=true): every encoder waits for the whole queue
    bool m4PreciseBarriers;  // A/B switch (-Dpuremetal.m4PreciseBarriers=true): barriers name only the stages that really touch the resource,
                             // using each pipeline's binding reflection; it also implies the tracked upload path (m4_uploads_tracked)
    bool m4FrameFence;       // A/B switch (-Dpuremetal.m4FrameFence=true): the frame's first encoder waits for the whole queue
    bool m4UploadOrderAll;   // the tracker had no room for an early upload: the upload buffer ends with a queue-wide barrier instead
    bool m4UploadNeedsFull;  // a fence cleared the tracker's history: the next early copy must wait for the whole queue before it writes
    bool m4EarlyUploads;     // A/B switch (-Dpuremetal.m4EarlyUploads=false): early copies go into the frame's command buffer
    bool m4TrackedUploads;   // A/B switch (-Dpuremetal.m4TrackedUploads=true): the early-upload encoder tracks the copies' resources and the
                             // frame commits it ahead of its own buffer, instead of waiting for the whole queue
    // -Dpuremetal.m4TileSize=N: tile width and height of the Metal 4 render pass descriptors. 0 leaves the choice to Metal, like
    // Metal 3 does. No API reports the sizes a GPU accepts, so pm_set_option accepts 16, 32 and 64 and ignores anything else.
    uint32_t m4TileSize;
    bool m4TileWarned;
    // -Dpuremetal.m4BarrierLog=N: diagnostics for the ordering question the Metal System Trace raised (does anything on Metal 4 order
    // a frame's vertex work behind the previous one's fragment work?). 0, the default, records nothing: every hook in this path is one
    // branch on m4BarrierLog, and the encoder bookkeeping below only runs while a frame is actually being logged.
    int m4BarrierLog;
    // -Dpuremetal.m4BarrierLogSkip=K: first frame the dump covers (default PM_M4_LOG_SKIP). The attribution state of the dump is
    // per thread (see PMM4LogCtx): the presenter records on another thread, so it must not write the render thread's fields.
    uint64_t m4LogSkip;
    // Event signals the frame's command buffer owes (queue signals run after the commit, not inside the buffer).
    struct { void *event; uint64_t value; } m4Signals[PM_M4_SIGNALS];
    int m4SignalCount;
    // -Dpuremetal.profile on Metal 4: per-pass GPU timing through MTL4CounterHeaps (one per frame slot) instead of the Metal 3
    // counter sample attachments. Each sample names the two heap entries it spans and the report bin it belongs to (0 render
    // encoder span, 1 the fragment tail after its last vertex work, 2 compute/blit). m4TsOpen is the entry of the compute/blit
    // span being recorded and m4TsPass the one of the open render encoder, -1 when none is open. Both stay -1 with profiling
    // off, and every hook tests m4Profile plus the heap first, so the default path writes nothing. Render thread only: the
    // presenter records on another thread and another command buffer, and never touches this state.
    void *m4TsHeap[PM_M4_FRAMES];
    struct {
        uint16_t used, count, passCount;
        uint32_t epoch;
        bool shaderBench;
        struct { uint16_t first, second; uint8_t bin; } pair[PM_M4_TS_PAIRS];
        struct { uint16_t base, key; } pass[PM_M4_TS_PASSES];
    } m4Ts[PM_M4_FRAMES];
    uint64_t m4TsFreq; // GPU timestamp ticks per second from queryTimestampFrequency (0 falls back to Mach timebase)
    _Atomic int m4TsBusy[PM_M4_FRAMES]; // set while a submitted frame's heap still has to be resolved for its slot to be reusable
    void *m4QHeap[PM_M4_FRAMES];        // Metal 4 timestamp query pools: lazy MTL4CounterHeap per frame slot
    int m4QUsed[PM_M4_FRAMES];
    _Atomic int m4QBusy[PM_M4_FRAMES];
    bool m4QInitFailed;
    PMPendingQuery *pendingQueries;     // render-thread list of queries written into the current submit
    int pendingQueryCount, pendingQueryCap;
    bool frameRendered;                 // true once any render pass began in the current submit (reset in pm_submit)
    _Atomic uint64_t m4TsDropped;       // samples the heap's capacity could not hold (pm_take_stat 37)
    int m4TsOpen, m4TsPass;
    int m4Profile;
    // Encoder opens per frame by kind (render, clear, blit on the frame command buffer, upload blit, compute, present): pm_take_stat
    // 29..34. Then the time blocked in the surface's vsyncDepth/slotsFree semaphore waits and how many of those waits blocked: 35, 36.
    _Atomic uint64_t encCounts[6];
    _Atomic uint64_t surfaceWaitNs, surfaceWaitCount; // blocked only: the uncontended attempt is not counted
    _Atomic uint64_t drawableWaitMaxNs, layerConfigureMaxNs; // frame-trace only; consumed once per reporting interval
    // pm_release deferrals (a Metal 4 command buffer does not retain what it uses) and how many handles of each tracked allocation exist.
    pthread_mutex_t m4Lock;
    CFMutableDictionaryRef m4Tracked;
    PMGrave *m4Grave;
    int m4GraveCount, m4GraveCap, m4Dirty;
    pthread_mutex_t lock;
    pthread_cond_t cond;
    _Atomic uint64_t completed;
    uint8_t doneMark[PM_DONE_RING]; // submit indexes finished ahead of completed, see done_mark
    _Atomic int failed;
    _Atomic uint64_t gpuNs;
    _Atomic uint64_t gpuFrames;
    _Atomic uint64_t uploadGpuNs;
    _Atomic uint64_t uploadGpuCommands;
    void *profileCounterSet;
    unsigned profileSamples;
    _Atomic uint64_t profileStats[6]; // Metal 3: vertex ns, fragment ns, in-frame blit ns, then sample counts; Metal 4: render
                                      // encoder span and its fragment tail, then compute/blit
    int passTiming; // -Dpuremetal.passTiming: every logical render pass gets its own encoder and stage-boundary samples
    PMPassKey passKeys[PM_PASS_KEYS];
    atomic_int passKeyCount;
    void *passSamplesCb;       // retained command buffer that passSamples belongs to (compared by identity, never dereferenced)
    PMPassSamples *passSamples; // the open command buffer's samples; only valid while passSamplesCb is the current buffer
    pthread_mutex_t passLock; // one lock for the key totals: completion handlers, the drain and the reset
    uint32_t passEpoch;       // guarded by passLock; bumped by pm_pass_timing_reset
    // Bench-only, guarded by passLock except shaderBenchRecording (render thread only).
    PMShaderBenchRow *shaderBenchRows;
    unsigned shaderBenchCount, shaderBenchPending;
    bool shaderBenchRecording, shaderBenchOverflow, shaderBenchMissing;
    _Atomic uint64_t passTimingDropped, passTimingPartial; // passes with no / only one valid stage pair
    void *probeRead, *probeReduce, *probeQuery;
    PMProbeSlot probeSlots[PM_PROBE_SLOTS]; // pooled per in-flight submission, reused only after its commit has finished
    PMProbeSlot *probeCur;                  // the slot encoded for the submit being recorded, handed to its completion in pm_submit
    PMProbeQuery probeQueries[4096];
    unsigned probeCount;
    bool probeSampledSubmit;
    uint32_t probeReverse;
    _Atomic uint64_t probeStats[6]; // completed queries, hidden, dropped, compute-span ns, probes, valid spans
    // Render-thread counters for the bench line: new render encoders, merged passes, blit encoders, blits that closed a
    // parked render encoder, attachment bytes loaded and stored, uploads moved ahead of the frame, then pass-closing blits
    // by kind (buffer copy, buffer to texture, texture to buffer, texture to texture, present).
    uint64_t stats[12];
    int traceOn, traceCount;
    PMPassTrace traceRender, traceParked;
    PMTraceEntry trace[PM_TRACE_ENTRIES];
    // Uploads into buffers the current frame hasn't touched yet go into this command buffer, committed just before the
    // frame's, so they don't split the frame's render passes (each split stores and reloads every attachment).
    void *uploadCb;
    void *uploadBlit;
    char error[512];
} PMDevice;
static void sun_release_textures(PMDevice *d); // Shaders phase 4 half resolution targets
static void ao_release_textures(PMDevice *d);  // Shaders phase 5 AO targets
static void cloud_release_all(PMDevice *d);    // Shaders phase 7 cloud textures, noise and job
static void water_release_targets(PMDevice *d); // Shaders phase 8 water mark buffer, snapshot, Hi-Z, hemisphere map
static void cloud_release_targets(PMDevice *d); // Shaders phase 7 cloud trace and history targets
static void atmos_release_all(PMDevice *d);     // Shaders phase 9 atmosphere targets, pipelines and dummies
static void atmos_release_targets(PMDevice *d); // Shaders phase 9 bloom chain and shaft targets


static void reset_temporal(PMDevice *d);
static int ensure_upscale_pipeline(PMDevice *d, MTLPixelFormat format);
static int ensure_upscale_depth_pipeline(PMDevice *d, MTLPixelFormat format);
static void draw_stretch(PMDevice *d, id<MTLRenderCommandEncoder> e, id<MTLTexture> src, int width, int height, bool withDepth, float sharpness, bool zeroAlpha,
                         bool resolve, uint32_t resolveFrame, float resolveAmp);
static int ensure_shaders_resolve_pipeline(PMDevice *d, MTLPixelFormat format);
static int ensure_shaders_resolve_depth_pipeline(PMDevice *d, MTLPixelFormat format);

static void encode_probe(PMDevice *d, void *depth);
#define DEV_MTL(d) PM_OBJ(id<MTLDevice>, (d)->device)

// ---------------------------------------------------------------------------------------------------------------
// Metal 4 compile path. Libraries and pipelines come from MTL4Compiler when enabled (macOS 26+); the results are the
// same MTLLibrary / MTLRenderPipelineState / MTLComputePipelineState objects the Metal 3 encoders use. Any failure
// is logged once and that object is built on the Metal 3 path instead.

static const char kFunctionInfoKey = 0;
static const char kPipelineBindMaskKey = 0;

// -Dpuremetal.m4PreciseBarriers: the pipeline reflection names the slots each stage actually reads (MTLBinding.index, .used),
// which is what lets pm_pass_bind register a texture the fragment shader alone samples for MTLStageFragment only. Buffers and
// textures have separate index spaces in the reflection, just as in the argument table. The mask lives on the pipeline state as
// an associated object: the objects handed to Java are the MTLRenderPipelineStates themselves, so there is nowhere else to keep
// it, and the association goes away with the pipeline.
API_AVAILABLE(macos(13.0))
static void pm_pipeline_attach_mask(id<MTLRenderPipelineState> state, MTLRenderPipelineReflection *reflection) {
    if (!state) return;
    PMBindMask mask;
    memset(&mask, 0, sizeof(mask));
    for (id<MTLBinding> b in reflection.vertexBindings) {
        if (!b.used) continue;
        if (b.type == MTLBindingTypeBuffer) {
            if (b.index < PM_BUFFER_BINDINGS) mask.buffer[b.index] |= PM_STAGE_VERTEX;
        } else if (b.type == MTLBindingTypeTexture && b.index < PM_TEXTURE_BINDINGS) {
            mask.texture[b.index] |= PM_STAGE_VERTEX;
        }
    }
    for (id<MTLBinding> b in reflection.fragmentBindings) {
        if (!b.used) continue;
        if (b.type == MTLBindingTypeBuffer) {
            if (b.index < PM_BUFFER_BINDINGS) mask.buffer[b.index] |= PM_STAGE_FRAGMENT;
        } else if (b.type == MTLBindingTypeTexture && b.index < PM_TEXTURE_BINDINGS) {
            mask.texture[b.index] |= PM_STAGE_FRAGMENT;
        }
    }
    objc_setAssociatedObject(state, &kPipelineBindMaskKey, [NSData dataWithBytes:&mask length:sizeof(mask)],
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// The mask recorded for this pipeline, if any. False means the caller has to assume both stages.
static bool pm_pipeline_bind_mask(void *pipeline, PMBindMask *out) {
    if (!pipeline) return false;
    NSData *data = objc_getAssociatedObject((__bridge id<MTLRenderPipelineState>)pipeline, &kPipelineBindMaskKey);
    if (!data || data.length != sizeof(*out)) return false;
    [data getBytes:out length:sizeof(*out)];
    return true;
}

static void pm_mtl4_failed(PMDevice *d, NSString *what, NSError *error) {
    if (atomic_exchange(&d->mtl4Warned, 1) == 0) {
        NSLog(@"Pure Metal: Metal 4 compiler failed on a %@ (%@); building it with Metal 3 (further failures are not logged)",
              what, error ? error.localizedDescription : @"unknown error");
    }
}

// Remembers where a function came from; MTL4 pipelines are described by library + name, not by MTLFunction.
static id<MTLFunction> pm_track_function(id<MTLFunction> fn, id<MTLLibrary> lib, NSString *name, NSNumber *constIndex, NSNumber *constValue) {
    if (fn) {
        NSMutableDictionary *info = [@{@"lib": lib, @"name": name} mutableCopy];
        if (constIndex) { info[@"index"] = constIndex; info[@"value"] = constValue; }
        objc_setAssociatedObject(fn, &kFunctionInfoKey, info, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    return fn;
}

static id<MTLLibrary> pm_new_library(PMDevice *d, NSString *source, MTLCompileOptions *opts, NSError **error) {
    if (atomic_load(&d->mtl4On) && d->m4Pipelines) {
        if (@available(macOS 26.0, *)) {
            MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
            ld.source = source;
            ld.options = opts;
            NSError *e4 = nil;
            id<MTLLibrary> lib = [PM_OBJ(id<MTL4Compiler>, d->mtl4Compiler) newLibraryWithDescriptor:ld error:&e4];
            if (lib) return lib;
            pm_mtl4_failed(d, @"library", e4);
        }
    }
    return [DEV_MTL(d) newLibraryWithSource:source options:opts error:error];
}

API_AVAILABLE(macos(26.0))
static MTL4FunctionDescriptor *pm_mtl4_function(id<MTLFunction> fn) {
    NSDictionary *info = fn ? objc_getAssociatedObject(fn, &kFunctionInfoKey) : nil;
    if (!info) return nil;
    MTL4LibraryFunctionDescriptor *f = [MTL4LibraryFunctionDescriptor new];
    f.library = info[@"lib"];
    f.name = info[@"name"];
    if (!info[@"index"] && !info[@"spec"]) return f;
    // A function that declares function constants must be specialized even when every default is fine (an empty value set).
    MTLFunctionConstantValues *values = [MTLFunctionConstantValues new];
    if (info[@"index"]) {
        bool v = [info[@"value"] intValue] != 0;
        [values setConstantValue:&v type:MTLDataTypeBool atIndex:[info[@"index"] unsignedIntegerValue]];
    }
    MTL4SpecializedFunctionDescriptor *s = [MTL4SpecializedFunctionDescriptor new];
    s.functionDescriptor = f;
    s.constantValues = values;
    return s;
}

// MTL4 pipeline descriptors carry no depth/stencil formats, so those are dropped. A pipeline without a fragment function
// (depth only) or built from an untracked function stays on Metal 3. With -Dpuremetal.m4Pipelines=false every pipeline is built
// here: the state is the same MTLRenderPipelineState the MTL4 encoders take, and its depth/stencil formats come along.
static id<MTLRenderPipelineState> pm_new_render_pipeline(PMDevice *d, MTLRenderPipelineDescriptor *p, NSError **error) {
    if (atomic_load(&d->mtl4On) && d->m4Pipelines && p.fragmentFunction) {
        if (@available(macOS 26.0, *)) {
            MTL4FunctionDescriptor *vs = pm_mtl4_function(p.vertexFunction), *fs = pm_mtl4_function(p.fragmentFunction);
            if (vs && fs) {
                MTL4RenderPipelineDescriptor *rd = [MTL4RenderPipelineDescriptor new];
                rd.label = p.label;
                rd.vertexFunctionDescriptor = vs;
                rd.fragmentFunctionDescriptor = fs;
                rd.vertexDescriptor = p.vertexDescriptor;
                rd.inputPrimitiveTopology = p.inputPrimitiveTopology;
                rd.rasterSampleCount = p.rasterSampleCount;
                for (NSUInteger i = 0; i < PM_MAX_COLOR; i++) {
                    MTLRenderPipelineColorAttachmentDescriptor *c = p.colorAttachments[i];
                    if (c.pixelFormat == MTLPixelFormatInvalid) continue;
                    MTL4RenderPipelineColorAttachmentDescriptor *t = rd.colorAttachments[i];
                    t.pixelFormat = c.pixelFormat;
                    t.writeMask = c.writeMask;
                    if (c.blendingEnabled) {
                        t.blendingState = MTL4BlendStateEnabled;
                        t.sourceRGBBlendFactor = c.sourceRGBBlendFactor;
                        t.destinationRGBBlendFactor = c.destinationRGBBlendFactor;
                        t.rgbBlendOperation = c.rgbBlendOperation;
                        t.sourceAlphaBlendFactor = c.sourceAlphaBlendFactor;
                        t.destinationAlphaBlendFactor = c.destinationAlphaBlendFactor;
                        t.alphaBlendOperation = c.alphaBlendOperation;
                    }
                }
                NSError *e4 = nil;
                // -Dpuremetal.m4PreciseBarriers: ask for the binding reflection the masks on the pipeline are built from.
                if (d->m4PreciseBarriers) {
                    MTL4PipelineOptions *opts = [MTL4PipelineOptions new];
                    opts.shaderReflection = MTL4ShaderReflectionBindingInfo;
                    rd.options = opts;
                }
                id<MTLRenderPipelineState> state = [PM_OBJ(id<MTL4Compiler>, d->mtl4Compiler) newRenderPipelineStateWithDescriptor:rd
                                                                                                               compilerTaskOptions:nil error:&e4];
                if (state) {
                    if (d->m4PreciseBarriers && state.reflection) pm_pipeline_attach_mask(state, state.reflection);
                    return state;
                }
                pm_mtl4_failed(d, @"render pipeline", e4);
            }
        }
    }
    if (d->m4PreciseBarriers) {
        // Metal 3 fallback with the same reflection, so the masks do not depend on which path built the pipeline.
        MTLAutoreleasedRenderPipelineReflection reflection = nil;
        id<MTLRenderPipelineState> state = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p options:MTLPipelineOptionBindingInfo
                                                                                reflection:&reflection error:error];
        if (state && reflection) pm_pipeline_attach_mask(state, reflection);
        return state;
    }
    return [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:error];
}

static id<MTLComputePipelineState> pm_new_compute_pipeline(PMDevice *d, id<MTLLibrary> lib, NSString *name, NSError **error) {
    if (atomic_load(&d->mtl4On) && d->m4Pipelines) {
        if (@available(macOS 26.0, *)) {
            MTL4LibraryFunctionDescriptor *f = [MTL4LibraryFunctionDescriptor new];
            f.library = lib;
            f.name = name;
            MTL4ComputePipelineDescriptor *cd = [MTL4ComputePipelineDescriptor new];
            cd.computeFunctionDescriptor = f;
            NSError *e4 = nil;
            id<MTLComputePipelineState> state = [PM_OBJ(id<MTL4Compiler>, d->mtl4Compiler) newComputePipelineStateWithDescriptor:cd
                                                                                                             compilerTaskOptions:nil error:&e4];
            if (state) return state;
            pm_mtl4_failed(d, @"compute pipeline", e4);
        }
    }
    id<MTLFunction> function = [lib newFunctionWithName:name];
    if (!function) {
        if (error) *error = [NSError errorWithDomain:@"PureMetal" code:1 userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"compute function %@ is missing", name]}];
        return nil;
    }
    return [DEV_MTL(d) newComputePipelineStateWithFunction:function error:error];
}

// The device's MTL4Compiler, created on first use (by the compile path, or by the Metal 4 command model for its MetalFX scalers).
API_AVAILABLE(macos(26.0))
static id<MTL4Compiler> pm_mtl4_compiler(PMDevice *d, NSString **why) {
    pthread_mutex_lock(&d->compilerLock);
    if (!d->mtl4Compiler) {
        NSError *error = nil;
        id<MTL4Compiler> compiler = [DEV_MTL(d) newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
        if (!compiler) {
            if (why) *why = [NSString stringWithFormat:@"could not create the compiler: %@", error.localizedDescription];
            pthread_mutex_unlock(&d->compilerLock);
            return nil;
        }
        d->mtl4Compiler = pm_retain(compiler);
    }
    id<MTL4Compiler> result = PM_OBJ(id<MTL4Compiler>, d->mtl4Compiler);
    pthread_mutex_unlock(&d->compilerLock);
    return result;
}

// Turns the Metal 4 compile path on or off. Returns whether it is active; reason says why (or why not).
PM_EXPORT int pm_metal4_enable(PMDevice *d, int enable, char *reason, int cap) {
    @autoreleasepool {
        if (!enable) {
            atomic_store(&d->mtl4On, 0);
            pm_copy_string(@"turned off", reason, cap);
            return 0;
        }
        if (@available(macOS 26.0, *)) {
            if (![DEV_MTL(d) supportsFamily:MTLGPUFamilyApple7]) {
                pm_copy_string(@"this GPU is older than Apple7", reason, cap);
                return 0;
            }
            NSString *why = nil;
            if (!pm_mtl4_compiler(d, &why)) {
                pm_copy_string(why, reason, cap);
                return 0;
            }
            atomic_store(&d->mtl4On, 1);
            pm_copy_string(@"enabled", reason, cap);
            return 1;
        }
        pm_copy_string(@"needs macOS 26 or newer", reason, cap);
        return 0;
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Metal 4 command model (opt-in, decided once in pm_device_create). Commands go through an MTL4CommandQueue with one
// MTL4CommandAllocator per frame slot, bindings through MTL4ArgumentTables and residency through one MTLResidencySet that holds
// every buffer and root texture. Metal 4 tracks no hazards and retains nothing a command buffer uses, so this section also owns:
//  - barriers: an encoder waits for the stages that last wrote (or, for a write, read) a resource it touches, tracked per buffer /
//    root texture in PMM4Track. The tracker keeps its history across frame boundaries: it tags an entry with the frame that last
//    used the resource and drops it once that frame has finished, so consecutive frames overlap and an encoder only waits for what
//    is still in flight. Anything the tracker cannot follow (MetalFX passes, table overflow) ends in a new epoch with a fence.
//    The early-upload command buffer keeps a full barrier per encoder unless -Dpuremetal.m4TrackedUploads takes it through the
//    tracker too, in which case it is committed in the same queue commit as the frame's own buffer, ahead of it, so the copies run
//    before the frame without an event the frame would have to wait for; a fence makes the next early copy wait for the whole queue
//    instead, since it cannot lean on a barrier that comes after it in queue order. The present queue also keeps full barriers, as
//    does -Dpuremetal.m4FullBarriers.
//    -Dpuremetal.m4PreciseBarriers narrows each tracked barrier to the stages that actually touch the resource (an attachment is
//    fragment work, a vertex attribute buffer or index buffer is vertex work, a fragment-only texture is fragment work) and lets
//    one encoder take a second barrier for a stage an earlier one did not cover.
//    -Dpuremetal.m4FrameFence restores the fence at the frame's first encoder (the whole queue must finish before the frame starts).
//    -Dpuremetal.m4BarrierLog=N dumps every barrier and fence of N frames after the first PM_M4_LOG_SKIP (the default of
//    -Dpuremetal.m4BarrierLogSkip=K), one NSLog line each, with frame, encoder, direction (consumer / producer / intra / fence),
//    call site, resource and both stage sets: the diagnostic for what orders vertex work behind earlier fragment work.
//    Copies inside one encoder get a barrier only when they touch a resource an earlier copy in it did (PMBlitHazard).
//  - lifetimes: pm_release defers buffers, textures, pipelines, samplers and scalers until the frame being recorded has finished.

static void set_error(PMDevice *d, NSString *msg);

// Only a statement prefix works: clang accepts @available alone in an if condition.
#define PM_IF_M4(d) if (@available(macOS 26.0, *)) if ((d)->m4)

// 1: a buffer or texture (tracked in the residency set), 2: something else a command can reference (freed late), 0: anything else.
// The answer is per class, cached in a small table (pointers to classes are aligned, so the low bits hold the answer).
static int pm_kind(id obj) {
    static _Atomic uintptr_t cache[64];
    uintptr_t key = (uintptr_t)object_getClass(obj);
    _Atomic uintptr_t *slot = &cache[(key >> 4) & 63];
    uintptr_t entry = atomic_load_explicit(slot, memory_order_relaxed);
    if ((entry & ~(uintptr_t)3) == key) return (int)(entry & 3);
    int kind = 0;
    if ([obj conformsToProtocol:@protocol(MTLBuffer)] || [obj conformsToProtocol:@protocol(MTLTexture)]) kind = 1;
    else if ([obj conformsToProtocol:@protocol(MTLRenderPipelineState)] || [obj conformsToProtocol:@protocol(MTLComputePipelineState)]
             || [obj conformsToProtocol:@protocol(MTLDepthStencilState)] || [obj conformsToProtocol:@protocol(MTLSamplerState)]
             || [obj conformsToProtocol:@protocol(MTLFXSpatialScalerBase)] || [obj conformsToProtocol:@protocol(MTLFXTemporalScalerBase)]) kind = 2;
    atomic_store_explicit(slot, key | (uintptr_t)kind, memory_order_relaxed);
    return kind;
}

// Every pm_retain of a buffer or texture counts one handle; the first one puts a root allocation (not a view, not a texel buffer's
// texture, which share their parent's memory) into the residency set, committed before the next command buffer.
static void m4_retained(id obj) {
    PMDevice *d = g_m4Device;
    if (!d || pm_kind(obj) != 1) return;
    if (@available(macOS 26.0, *)) {
        pthread_mutex_lock(&d->m4Lock);
        uintptr_t handles = (uintptr_t)CFDictionaryGetValue(d->m4Tracked, (__bridge const void *)obj);
        CFDictionarySetValue(d->m4Tracked, (__bridge const void *)obj, (const void *)(handles + 1));
        if (handles == 0) {
            bool root = true;
            if ([obj conformsToProtocol:@protocol(MTLTexture)]) {
                id<MTLTexture> t = (id<MTLTexture>)obj;
                root = !t.parentTexture && !t.buffer;
            }
            if (root) {
                [PM_OBJ(id<MTLResidencySet>, d->m4Residency) addAllocation:(id<MTLAllocation>)obj];
                d->m4Dirty = 1;
            }
        }
        pthread_mutex_unlock(&d->m4Lock);
    }
}

// Returns true when the object must not be released now: it is parked until the frame being recorded has finished on the GPU
// (m4_sync frees it). Other handles of the same allocation, and objects no command can reference, are released at once.
static bool m4_released(void *object) {
    PMDevice *d = g_m4Device;
    int kind = d ? pm_kind((__bridge id)object) : 0;
    if (kind == 0) return false;
    pthread_mutex_lock(&d->m4Lock);
    if (kind == 1) {
        uintptr_t handles = (uintptr_t)CFDictionaryGetValue(d->m4Tracked, object);
        if (handles > 1) {
            CFDictionarySetValue(d->m4Tracked, object, (const void *)(handles - 1));
            pthread_mutex_unlock(&d->m4Lock);
            return false;
        }
        CFDictionaryRemoveValue(d->m4Tracked, object);
    }
    if (d->m4GraveCount == d->m4GraveCap) {
        d->m4GraveCap = d->m4GraveCap ? d->m4GraveCap * 2 : 256;
        PMGrave *grown = realloc(d->m4Grave, (size_t)d->m4GraveCap * sizeof(PMGrave));
        if (!grown) {
            // Out of memory: keep the old table and leak this one object; releasing it now could free memory the GPU still reads.
            d->m4GraveCap = d->m4GraveCount;
            pthread_mutex_unlock(&d->m4Lock);
            return true;
        }
        d->m4Grave = grown;
    }
    d->m4Grave[d->m4GraveCount++] = (PMGrave){ object, d->m4Seq };
    pthread_mutex_unlock(&d->m4Lock);
    return true;
}

// Metal recycles a freed texture's or sampler's resource ID, and a freed buffer's address (checked: create, free, create returns the same
// value nearly every time). A slot written for the retired object must be written again even when the new value matches, so every cached slot
// that points at the retired object is dropped. A buffer slot holds address + offset, so a slot inside the buffer's range counts.
API_AVAILABLE(macos(26.0))
static void m4_forget_object(PMDevice *d, id object) {
    PMTableCache *cache = &d->m4Cache;
    if ([object conformsToProtocol:@protocol(MTLTexture)]) {
        if (!cache->textureSet) return;
        uint64_t rid = [(id<MTLTexture>)object gpuResourceID]._impl;
        for (uint32_t slots = cache->textureSet; slots; slots &= slots - 1) {
            int index = __builtin_ctz(slots);
            if (cache->texture[index] == rid) cache->textureSet &= ~(1u << index);
        }
    } else if ([object conformsToProtocol:@protocol(MTLSamplerState)]) {
        if (!cache->samplerSet) return;
        uint64_t rid = [(id<MTLSamplerState>)object gpuResourceID]._impl;
        for (uint32_t slots = cache->samplerSet; slots; slots &= slots - 1) {
            int index = __builtin_ctz(slots);
            if (cache->sampler[index] == rid) cache->samplerSet &= ~(1u << index);
        }
    } else if ([object conformsToProtocol:@protocol(MTLBuffer)]) {
        if (!cache->bufferSet) return;
        uint64_t base = [(id<MTLBuffer>)object gpuAddress], end = base + [(id<MTLBuffer>)object length];
        for (uint32_t slots = cache->bufferSet; slots; slots &= slots - 1) {
            int index = __builtin_ctz(slots);
            if (cache->buffer[index] >= base && cache->buffer[index] < end) cache->bufferSet &= ~(1u << index);
        }
    }
}

// Frees what pm_release parked once the GPU has finished its frame (all of it when `all`), and commits residency changes so the
// command buffer about to be committed sees every allocation created since. Render thread, before each commit.
API_AVAILABLE(macos(26.0))
static void m4_sync(PMDevice *d, bool all) {
    id<MTLResidencySet> set = PM_OBJ(id<MTLResidencySet>, d->m4Residency);
    uint64_t done = all ? UINT64_MAX : atomic_load(&d->m4Done);
    pthread_mutex_lock(&d->m4Lock);
    int keep = 0;
    for (int i = 0; i < d->m4GraveCount; i++) {
        if (d->m4Grave[i].frame > done) {
            PMGrave tmp = d->m4Grave[keep];
            d->m4Grave[keep++] = d->m4Grave[i];
            d->m4Grave[i] = tmp;
        }
    }
    for (int i = keep; i < d->m4GraveCount; i++) {
        void *obj = d->m4Grave[i].object;
        if (pm_kind((__bridge id)obj) == 1 && !CFDictionaryGetValue(d->m4Tracked, obj)
                && [set containsAllocation:(__bridge id<MTLAllocation>)obj]) {
            bool stillPending = false;
            for (int j = 0; j < keep; j++) {
                if (d->m4Grave[j].object == obj) { stillPending = true; break; }
            }
            if (!stillPending) {
                [set removeAllocation:(__bridge id<MTLAllocation>)obj];
                d->m4Dirty = 1;
            }
        }
        m4_forget_object(d, (__bridge id)obj);
        CFRelease(obj);
    }
    d->m4GraveCount = keep;
    if (d->m4Dirty) {
        [set commit];
        d->m4Dirty = 0;
    }
    pthread_mutex_unlock(&d->m4Lock);
}

// Waits (bounded) until the frame that last used the slot of the frame being recorded has finished, so its allocator can be reset.
// With -Dpuremetal.profile the slot also waits for its commit feedback to resolve the pass timestamps out of its counter heap.
API_AVAILABLE(macos(26.0))
static bool m4_slot_ready(PMDevice *d) {
    int slot = (int)(d->m4Seq % PM_M4_FRAMES);
    // Frames before the pool is full never wait on a previous frame (there is none), but a heap already submitted on this slot may
    // still be resolving.
    uint64_t need = d->m4Seq > PM_M4_FRAMES ? d->m4Seq - PM_M4_FRAMES : 0;
    if (atomic_load(&d->m4Done) >= need && !atomic_load(&d->m4TsBusy[slot]) && !atomic_load(&d->m4QBusy[slot])) return true;
    struct timespec deadline;
    clock_gettime(CLOCK_REALTIME, &deadline);
    deadline.tv_sec += 5;
    pthread_mutex_lock(&d->lock);
    int rc = 0;
    while ((atomic_load(&d->m4Done) < need || atomic_load(&d->m4TsBusy[slot]) || atomic_load(&d->m4QBusy[slot])) && rc == 0) {
        rc = pthread_cond_timedwait(&d->cond, &d->lock, &deadline);
    }
    pthread_mutex_unlock(&d->lock);
    if (atomic_load(&d->m4Done) >= need && !atomic_load(&d->m4TsBusy[slot]) && !atomic_load(&d->m4QBusy[slot])) return true;
    set_error(d, @"the GPU did not release a command allocator within 5s");
    return false;
}

// Begins the frame's command buffer (or the early-upload one) on this frame slot's allocator, reset once per frame.
API_AVAILABLE(macos(26.0))
static id<MTL4CommandBuffer> m4_begin_cb(PMDevice *d, bool upload) {
    if (!m4_slot_ready(d)) return nil;
    int slot = (int)(d->m4Seq % PM_M4_FRAMES);
    if (!upload) d->m4Track.started = false; // the frame's first encoder prepares the tracker
    uint64_t *armed = upload ? &d->m4UploadArmed : &d->m4Armed;
    id<MTL4CommandAllocator> alloc = PM_OBJ(id<MTL4CommandAllocator>, upload ? d->m4UploadAlloc[slot] : d->m4Alloc[slot]);
    if (*armed != d->m4Seq) {
        [alloc reset];
        *armed = d->m4Seq;
    }
    id<MTL4CommandBuffer> cb = PM_OBJ(id<MTL4CommandBuffer>, upload ? d->m4UploadCb[slot] : d->m4Cb[slot]);
    if (!upload) {
        // No span is open when a frame's command buffer begins. Set it unconditionally: with profiling off the heap pointers are
        // nil, and a close must find nothing to write into. The sample lists of the slot reset only when they are used: the
        // previous frame on this slot has already resolved them (m4_slot_ready).
        d->m4TsOpen = -1;
        d->m4TsPass = -1;
        d->m4QUsed[slot] = 0;
        if (d->m4Profile) {
            d->m4Ts[slot].used = 0;
            d->m4Ts[slot].count = 0;
            d->m4Ts[slot].passCount = 0;
        }
    }
    [cb beginCommandBufferWithAllocator:alloc];
    return cb;
}

// The resource a texture access conflicts on: the buffer behind a texel buffer's texture, else the root of a view chain.
static void *tex_key(id<MTLTexture> t) {
    for (id<MTLTexture> p = t.parentTexture; p; p = t.parentTexture) t = p;
    id<MTLBuffer> b = t.buffer;
    return b ? (__bridge void *)b : (__bridge void *)t;
}

static void *tex_key_ptr(void *texture) { return tex_key(PM_OBJ(id<MTLTexture>, texture)); }

// ---------------------------------------------------------------------------------------------------------------
// -Dpuremetal.m4BarrierLog=N: one NSLog line per barrier and fence the Metal 4 path issues, for N frames after the first
// -Dpuremetal.m4BarrierLogSkip=K (PM_M4_LOG_SKIP by default). It answers the question the Metal System Trace raised (nothing on
// Metal 3 orders a pass's vertex work behind an earlier pass's fragment work, so the two overlap; what on Metal 4 would?): every queue
// barrier, fence and encoder-local barrier is listed with the frame, the encoder that recorded it, its direction, the call site, the
// resource and both stage sets. 0, the default, means every hook below returns on its first test, so the path costs one branch per
// barrier.

// The dump's per-encoder attribution state, and the reason it is per thread: the render thread records into the frame's command
// buffer while the presenter records into its own on another thread, so a shared copy let a presenter encoder relabel the render
// thread's following barrier lines (or turn them into encoder -1). Each thread names its encoder here, and the barrier and bind
// lines that follow look it up. The label buffer is part of that state, so the two threads never format into the same string.
typedef struct {
    uint64_t frame;   // frame the index below belongs to (the frame command buffer's counter restarts with it)
    uint32_t next;    // next encoder index of this thread's command buffer
    uint32_t index;   // index of the encoder `enc` stands for
    void *enc;        // encoder the following barrier lines are attributed to (pointer compare only, no retain)
    char kind[96];    // that encoder's kind and label
} PMM4LogCtx;

static _Thread_local PMM4LogCtx pm_m4_log;

// MTLStages as letters: V, F, B, D(ispatch), A(ll). All is a mask of every bit, not a bit of its own, so it is decoded apart
// from the four named stages (and anything left over after them shows as `?`).
API_AVAILABLE(macos(26.0))
static void m4_log_stages(MTLStages stages, char *out, size_t cap) {
    static const struct { MTLStages bit; char letter; } letters[] = {
        { MTLStageVertex, 'V' }, { MTLStageFragment, 'F' }, { MTLStageBlit, 'B' }, { MTLStageDispatch, 'D' },
    };
    if (!stages) { snprintf(out, cap, "-"); return; }
    if ((NSUInteger)stages == (NSUInteger)MTLStageAll) { snprintf(out, cap, "A"); return; }
    size_t n = 0;
    NSUInteger left = (NSUInteger)stages;
    for (size_t i = 0; i < sizeof(letters) / sizeof(letters[0]) && n + 1 < cap; i++) {
        if (stages & letters[i].bit) { out[n++] = letters[i].letter; left &= ~(NSUInteger)letters[i].bit; }
    }
    if (left && n + 1 < cap) out[n++] = '?';
    out[n] = 0;
}

// The frame's inline-constant chunks are ordinary buffers to the tracker: name them, since a barrier that names one is a barrier
// against buffers written on the CPU every frame.
static bool m4_log_inline(PMDevice *d, void *res) {
    int slot = (int)(atomic_load(&d->m4Seq) % PM_M4_FRAMES);
    for (int i = 0; i < d->m4ChunkCount[slot]; i++) if (d->m4Chunks[slot][i] == res) return true;
    return false;
}

// A short identity of the resource a barrier names: kind, pointer, size (buffers) or format (textures).
static void m4_log_resource(PMDevice *d, void *res, char *out, size_t cap) {
    if (!res) { snprintf(out, cap, "none"); return; }
    id obj = PM_OBJ(id, res);
    if ([obj conformsToProtocol:@protocol(MTLBuffer)]) {
        snprintf(out, cap, "buffer %p %lluB%s", res, (unsigned long long)((id<MTLBuffer>)obj).length,
                 m4_log_inline(d, res) ? " inline-ring" : "");
    } else if ([obj conformsToProtocol:@protocol(MTLTexture)]) {
        id<MTLTexture> t = (id<MTLTexture>)obj;
        snprintf(out, cap, "texture %p %lux%lu fmt %lu", res, (unsigned long)t.width, (unsigned long)t.height,
                 (unsigned long)t.pixelFormat);
    } else {
        snprintf(out, cap, "resource %p", res);
    }
}

// Is this one of the frames the option asks for? Frames start at 1, so the first logged one is m4LogSkip + 1.
static bool m4_log_frame(PMDevice *d, uint64_t frame) {
    return frame > d->m4LogSkip && frame - d->m4LogSkip <= (uint64_t)d->m4BarrierLog;
}

// Names an encoder as it is created, so the barrier lines that follow it carry an index and a label. `frameCb` selects the frame
// command buffer's counter (restarted when the recorder moves to the next frame) from the presenter's, which records on another
// thread into another command buffer and therefore keeps its own attribution state.
API_AVAILABLE(macos(26.0))
static void m4_log_encoder(PMDevice *d, id<MTL4CommandEncoder> e, bool frameCb, const char *kind, const char *label) {
    if (!d->m4BarrierLog) return;
    uint64_t frame = atomic_load(&d->m4Seq);
    PMM4LogCtx *c = &pm_m4_log;
    if (frameCb && c->frame != frame) { c->frame = frame; c->next = 0; }
    c->index = c->next++;
    c->enc = (__bridge void *)e;
    // Formatted on the stack, then copied into this thread's context: the string the following lines print is per thread, so the
    // presenter's label and the render thread's never share a formatting buffer.
    char kindText[96] = {0};
    snprintf(kindText, sizeof(kindText), "%s%s%s", kind, label && label[0] ? ": " : "", label && label[0] ? label : "");
    memcpy(c->kind, kindText, sizeof(c->kind));
    if (!m4_log_frame(d, frame)) return;
    NSLog(@"Pure Metal m4 order: frame %llu encoder %u %s (created)", (unsigned long long)frame, (unsigned int)c->index, c->kind);
}

// One barrier line. `kind` is the barrier's direction, so a queue-wide wait for earlier work is never counted as a barrier that
// holds later encoders back: "consumer" for barrierAfterQueueStages: (waits for prior queue work before this encoder's stages),
// "producer" for barrierAfterStages:beforeQueueStages: (holds back later encoders' stages), "intra" for
// barrierAfterEncoderStages:beforeEncoderStages:, "fence" for the fence marker's own queue-wide wait (m4_fence). `site` is the
// function that issued it, `role` what the resource is to the encoder (attachment, copy destination, ...), `res` the tracked buffer
// or root texture (nil when the barrier names no resource), and `full` says whether it is a queue-wide full barrier rather than a
// tracked one. `after` / `before` are the stages the barrier names in its own terms: the stages that must finish, then the stages
// held until they have.
API_AVAILABLE(macos(26.0))
static void m4_log_barrier(PMDevice *d, id<MTL4CommandEncoder> e, const char *kind, const char *site, const char *role, void *res,
                           MTLStages after, MTLStages before, bool full) {
    if (!d->m4BarrierLog) return;
    uint64_t frame = atomic_load(&d->m4Seq);
    if (!m4_log_frame(d, frame)) return;
    PMM4LogCtx *c = &pm_m4_log;
    bool current = (__bridge void *)e == c->enc;
    char afterText[16], beforeText[16], resText[128];
    m4_log_stages(after, afterText, sizeof(afterText));
    m4_log_stages(before, beforeText, sizeof(beforeText));
    m4_log_resource(d, res, resText, sizeof(resText));
    NSLog(@"Pure Metal m4 order: frame %llu encoder %d %s kind=%s %s site=%s after=%s before=%s res=%s role=%s%s",
          (unsigned long long)frame, current ? (int)c->index : -1, current ? c->kind : "?", kind,
          full ? "FULL" : "barrier", site, afterText, beforeText, resText, role ? role : "-",
          full ? " (full barrier)" : "");
}

API_AVAILABLE(macos(26.0))
static void m4_full_barrier(PMDevice *d, id<MTL4CommandEncoder> e, const char *kind, const char *site, const char *role, void *res,
                            MTLStages before) {
    [e barrierAfterQueueStages:MTLStageAll beforeStages:before visibilityOptions:MTL4VisibilityOptionDevice];
    PM_ENC_COUNT(PM_ENC_BARRIERS, 1);
    if (d->m4BarrierLog) m4_log_barrier(d, e, kind, site, role, res, MTLStageAll, before, true);
}

// Waits for everything before it in the queue and holds everything after it back: MetalFX encodes its own passes into the command
// buffer, and Metal 4 has nothing else ordering them behind the pass that produced their input. It also starts a tracking epoch:
// after it, nothing recorded earlier can still be running, so the tracker forgets it.
API_AVAILABLE(macos(26.0))
static void m4_fence(PMDevice *d, id<MTL4CommandBuffer> cb) {
    id<MTL4ComputeCommandEncoder> e = [cb computeCommandEncoder];
    if (!e) return;
    PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
    if (d->m4BarrierLog) m4_log_encoder(d, e, true, "compute", "fence");
    m4_full_barrier(d, e, "fence", "m4_fence", "none", NULL, MTLStageDispatch | MTLStageBlit);
    if (!d->m4Scratch) {
        id<MTLBuffer> scratch = [DEV_MTL(d) newBufferWithLength:16 options:MTLResourceStorageModePrivate];
        d->m4Scratch = pm_retain(scratch);
    }
    [e fillBuffer:PM_OBJ(id<MTLBuffer>, d->m4Scratch) range:NSMakeRange(0, 4) value:0];
    // barrierAfterStages:beforeQueueStages: names the fill's blit work first and the queue stages it holds back second (this used to
    // be logged the other way round, which read like a consumer wait for the whole queue).
    [e barrierAfterStages:MTLStageBlit beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
    if (d->m4BarrierLog) m4_log_barrier(d, e, "producer", "m4_fence", "scratch fill", d->m4Scratch, MTLStageBlit, MTLStageAll,
                                        true);
    [e endEncoding];
    PMM4Track *t = &d->m4Track;
    t->gen++;
    t->count = 0;
    t->poisoned = false;
    t->started = true;
    // The epoch reset forgets what earlier frames still have in flight: the early uploads of this frame execute before this fence in
    // queue order (they are committed ahead of the whole frame buffer), so they cannot rely on it to order their writes against those
    // forgotten reads. The next early copy waits for the whole queue instead (see pm_copy_buffer_early).
    d->m4UploadNeedsFull = true;
}

API_AVAILABLE(macos(26.0))
static PMM4Use *m4_track_find(PMM4Track *t, void *res) {
    uint32_t i = (uint32_t)((((uint64_t)(uintptr_t)res >> 4) * 0x9E3779B97F4A7C15ull) >> 50) & (PM_M4_TRACK_SLOTS - 1);
    for (uint32_t n = 0; n < PM_M4_TRACK_SLOTS; n++, i = (i + 1) & (PM_M4_TRACK_SLOTS - 1)) {
        PMM4Use *u = &t->uses[i];
        if (u->gen != t->gen) {
            if (t->count >= PM_M4_TRACK_MAX) return NULL;
            *u = (PMM4Use){ .res = res, .gen = t->gen };
            t->count++;
            return u;
        }
        if (u->res == res) return u;
    }
    return NULL;
}

// Records that the encoder being recorded (`e`, running `stages`) reads and/or writes `res`, and first encodes a barrier if an
// earlier encoder (of this command buffer or of a frame still in flight) wrote it, or, for a write, read it: waiting only for the
// stages of those accesses, only for the stages of this encoder, and only once per encoder, stage and kind of access. When the
// table is full the encoder gets a full barrier instead (once per stage it has not covered yet) and the next encoder starts a new
// epoch. `role` only names the resource's part in the pass for -Dpuremetal.m4BarrierLog.
API_AVAILABLE(macos(26.0))
static void m4_use(PMDevice *d, id<MTL4CommandEncoder> e, void *res, MTLStages stages, bool read, bool write, const char *role) {
    PMM4Track *t = &d->m4Track;
    PMM4Use *u = m4_track_find(t, res);
    if (!u) {
        // No room to track the resource: a full barrier covers this encoder's stages, remembered so a later untracked access in a
        // stage no fallback of this encoder covered yet still gets its wait instead of relying on one issued for another stage.
        // fullStages belongs to the current encoder: m4_prepare clears it whenever one starts, so it never outlives its encoder.
        uint32_t uncovered = (uint32_t)stages & ~t->fullStages;
        if (uncovered) {
            m4_full_barrier(d, e, "consumer", "m4_use (tracker full)", role, res, (MTLStages)uncovered);
            t->fullStages |= uncovered;
        }
        t->poisoned = true;
        return;
    }
    if (u->enc != t->serial) {
        u->prevW |= u->curW;
        u->prevR |= u->curR;
        u->curW = u->curR = 0;
        u->enc = t->serial;
        u->ordered = 0;
        u->ordR = u->ordW = 0;
    }
    uint32_t need = write ? (u->prevW | u->prevR) : u->prevW;
    if (d->m4PreciseBarriers) {
        // m4PreciseBarriers: part of the earlier writes may already be ordered for the reader by a producer barrier
        // (m4_publish_fragment_writes, end_uploads): those writes are complete and visible at the reader's stages, so this read
        // waits only for the rest. A write still waits for everything (it needs the earlier readers and writers out of the way).
        // A publication only covers the stages its barrier named (pubV: the vertex stage, pubA: the render and dispatch stages,
        // pubQ: every stage), so with several stages in one access the wait is only dropped for what all of them have published:
        // a read at the vertex and fragment stages still waits at the fragment stage, and a copy at the blit stage only accepts
        // a publication that named the blit stage.
        if (!write) {
            uint32_t published = u->pubV | u->pubA | u->pubQ;
            if (stages & (MTLStageFragment | MTLStageDispatch)) published &= u->pubA | u->pubQ;
            if (stages & MTLStageBlit) published &= u->pubQ;
            need &= ~published;
        }
        // Hold back only the stages of this access that no barrier of this encoder covers yet: an earlier barrier issued for a
        // fragment read does not order a vertex read, and this access needs nothing at the stages it already waited for.
        uint32_t wait = (uint32_t)stages & ~(write ? u->ordW : u->ordR);
        if (need && wait) {
            [e barrierAfterQueueStages:(MTLStages)need beforeStages:(MTLStages)wait visibilityOptions:MTL4VisibilityOptionDevice];
            PM_ENC_COUNT(PM_ENC_BARRIERS, 1);
            if (d->m4BarrierLog) m4_log_barrier(d, e, "consumer", "m4_use", role, res, (MTLStages)need, (MTLStages)wait, false);
            u->ordR |= wait; // a write barrier waits for everything a read barrier does, so it covers reads too
            if (write) u->ordW |= wait;
        }
    } else {
        uint8_t kind = write ? 2 : 1;
        if (need && !(u->ordered & kind)) {
            [e barrierAfterQueueStages:(MTLStages)need beforeStages:stages visibilityOptions:MTL4VisibilityOptionDevice];
            PM_ENC_COUNT(PM_ENC_BARRIERS, 1);
            if (d->m4BarrierLog) m4_log_barrier(d, e, "consumer", "m4_use", role, res, (MTLStages)need, stages, false);
            u->ordered |= write ? 3 : 1;
        }
    }
    if (write) {
        u->curW |= (uint32_t)stages;
        u->wframe = d->m4Seq;
        // A fresh write has not been published by any producer barrier yet.
        u->pubV &= ~(uint32_t)stages;
        u->pubA &= ~(uint32_t)stages;
        u->pubQ &= ~(uint32_t)stages;
        // The early-upload command buffer is committed ahead of the frame's, so any write a frame encoder records (before or after
        // that copy) runs after the upload's producer barrier on the queue and must not be published by it: remember the frame
        // that wrote it, so m4_publish_upload_writes can leave this write to the consumer-side tracking.
        if ((__bridge void *)e != d->uploadBlit) u->frameWSeq = d->m4Seq;
        // A fragment write of a resource vertex shaders read is published when the encoder recording it ends, so a later encoder's
        // vertex stage is ordered behind it without a queue barrier of its own (m4_publish_fragment_writes).
        if (d->m4PreciseBarriers && u->readAtVertex && (stages & MTLStageFragment)) {
            u->pendV |= (uint32_t)stages & (uint32_t)MTLStageFragment;
            t->pendV = true;
        }
    }
    if (read) {
        u->curR |= (uint32_t)stages;
        u->rframe = d->m4Seq;
        // Sticky: from now on the fragment writes of this resource are published for vertex readers as the writing encoder ends.
        if (stages & MTLStageVertex) u->readAtVertex = true;
    }
    u->frame = d->m4Seq; // the entry now belongs to this frame's history: m4_prune keeps it until that frame has finished
}

// A draw's read of a buffer or root texture, `stages` being the stages whose bindings made it reachable (a vertex attribute buffer
// is read by the vertex stage only, a sampled texture bound to the fragment stage only by that stage).
API_AVAILABLE(macos(26.0))
static inline void m4_read(PMDevice *d, id e, void *res, MTLStages stages) {
    // Without m4PreciseBarriers every read is a read by both shader stages, whatever stage the binding that made it reachable named.
    if (!d->m4PreciseBarriers) stages = MTLStageVertex | MTLStageFragment;
    if (res && !d->m4FullBarriers) m4_use(d, (id<MTL4CommandEncoder>)e, res, stages, true, false, "bound");
}

// Attachment load and store traffic is the work of the pass's fragments: the vertex stage never reads or writes an attachment, so
// under m4PreciseBarriers a dependency on one only has to wait for (and hold back) MTLStageFragment, which lets the next pass's
// vertex work start while the previous pass's fragments drain. With the switch off, both stages, as before it existed.
API_AVAILABLE(macos(26.0))
static void m4_attachment(PMDevice *d, id<MTL4CommandEncoder> e, MTLRenderPassAttachmentDescriptor *a) {
    id<MTLTexture> texture = a.texture;
    MTLStages stages = d->m4PreciseBarriers ? MTLStageFragment : (MTLStageVertex | MTLStageFragment);
    if (texture) m4_use(d, e, tex_key(texture), stages, a.loadAction == MTLLoadActionLoad, true,
                        a.loadAction == MTLLoadActionLoad ? "attachment load" : "attachment store");
}

// Drops the history of frames the GPU has finished: nothing they recorded can still be running, so the barriers this frame emits
// only have to wait for the frames still in flight. Runs at the start of a frame (m4_prepare), which is what lets the tracker keep
// its entries across frame boundaries without filling up. The survivors are reinserted under a new generation rather than holes
// being punched into the table: a freed slot would end a linear-probing chain early and hide the entries after it.
// -Dpuremetal.m4PreciseBarriers also drops the access history of the survivors' finished frames, keeping the entry itself: a
// resource a pass wrote once at the fragment stage and reads from vertex shaders every frame (the 16x16 lightmap) stays in the
// table for its reads, but the write bits of the finished frame that recorded it are gone, so it is not waited for any more.
API_AVAILABLE(macos(26.0))
static void m4_prune(PMDevice *d) {
    static PMM4Use *keep; // render thread only
    if (!keep) keep = malloc(PM_M4_TRACK_SLOTS * sizeof(PMM4Use));
    if (!keep) return; // nothing pruned: the table fills and the frame falls back to a fence
    PMM4Track *t = &d->m4Track;
    uint64_t done = atomic_load(&d->m4Done);
    uint32_t live = t->count, seen = 0, kept = 0;
    for (uint32_t i = 0; i < PM_M4_TRACK_SLOTS && seen < live; i++) {
        PMM4Use *u = &t->uses[i];
        if (u->gen != t->gen) continue;
        seen++;
        if (u->frame > done) {
            if (d->m4PreciseBarriers) {
                // Every write (read) of an entry happened at a frame <= wframe (rframe), because frames only grow: once the newest
                // one has finished, all of them have, and no barrier of this frame has to wait for any of them. This frame's own
                // accesses are stamped with m4Seq, which is newer than every finished frame, so they are never cleared here.
                if (u->wframe <= done) {
                    u->prevW = u->curW = 0;
                    u->pubV = u->pubA = u->pubQ = u->pendV = 0;
                    u->upW = false;
                }
                if (u->rframe <= done) u->prevR = u->curR = 0;
            }
            keep[kept++] = *u;
        }
    }
    if (kept == live) return;
    t->gen++;
    t->count = 0;
    for (uint32_t k = 0; k < kept; k++) {
        PMM4Use *u = m4_track_find(t, keep[k].res);
        uint32_t gen = u->gen;
        *u = keep[k];
        u->gen = gen;
    }
}

// Records a copy in the early-upload command buffer, which is committed before the frame's: its copies are earlier work on the
// queue for every encoder of the frame, whichever order they were recorded in. Recording them here is what makes the frame's reads
// of an uploaded resource wait for the copy (m4_use) now that the frame no longer starts with a fence.
API_AVAILABLE(macos(26.0))
static void m4_early_use(PMDevice *d, void *res, bool write) {
    if (!res || d->m4FullBarriers) return;
    PMM4Track *t = &d->m4Track;
    PMM4Use *u = m4_track_find(t, res);
    if (!u) {
        // No room to remember it: commit_uploads orders the whole frame behind the uploads instead, with a queue-wide barrier.
        d->m4UploadOrderAll = true;
        t->poisoned = true;
        return;
    }
    if (write) {
        u->prevW |= (uint32_t)MTLStageBlit;
        u->wframe = d->m4Seq;
    } else {
        u->prevR |= (uint32_t)MTLStageBlit;
        u->rframe = d->m4Seq;
    }
    u->frame = d->m4Seq;
}

// -Dpuremetal.m4PreciseBarriers: publishes the fragment writes this encoder just ended made to resources that some vertex shader
// reads, with a producer barrier before its endEncoding. `barrierAfterStages:beforeQueueStages:` (the SDK has no encoder-stages
// variant of it) waits for the stages named by afterStages of the commands encoded before it (this encoder's and, per
// MTL4CommandEncoder, the ones before it) and holds back the stages named by beforeQueueStages of every later encoder: the next
// encoder's vertex work is therefore ordered behind this write without a `barrierAfterQueueStages:MTLStageFragment
// beforeStages:MTLStageVertex` of its own, which would have waited for the fragment work of *every* encoder on the queue. m4_use
// sees the write in pubV and drops it from the read's wait. A fragment read of the same resource still waits (pubV covers the
// vertex stage only).
API_AVAILABLE(macos(26.0))
static void m4_publish_fragment_writes(PMDevice *d, id<MTL4CommandEncoder> e, const char *site) {
    PMM4Track *t = &d->m4Track;
    if (!d->m4PreciseBarriers || !t->pendV) return;
    t->pendV = false;
    uint32_t published = 0, live = t->count, seen = 0;
    for (uint32_t i = 0; i < PM_M4_TRACK_SLOTS && seen < live; i++) {
        PMM4Use *u = &t->uses[i];
        if (u->gen != t->gen) continue;
        seen++;
        if (!u->pendV) continue;
        published |= u->pendV;
        u->pubV |= u->pendV;
        u->pendV = 0;
    }
    if (!published) return;
    [e barrierAfterStages:(MTLStages)published beforeQueueStages:MTLStageVertex visibilityOptions:MTL4VisibilityOptionDevice];
    PM_ENC_COUNT(PM_ENC_BARRIERS, 1);
    if (d->m4BarrierLog) {
        m4_log_barrier(d, e, "producer", site, "fragment writes read at vertex", NULL, (MTLStages)published,
                       MTLStageVertex, false);
    }
}

// -Dpuremetal.m4PreciseBarriers: remembers that the early-upload encoder is the writer of `res`. The tracker already has the copy
// (m4_blit_deps records it as a blit write), but the copy may be recorded after a frame encoder has started, so the entry cannot be
// told apart by encoder serial at end_uploads: this bit is what lets the upload publish exactly the writes it made.
API_AVAILABLE(macos(26.0))
static void m4_upload_written(PMDevice *d, void *res) {
    if (!d->m4PreciseBarriers || !res) return;
    PMM4Use *u = m4_track_find(&d->m4Track, res);
    if (u) u->upW = true;
}

// -Dpuremetal.m4PreciseBarriers: the upload encoder's copies are earlier work on the queue than every encoder of the frame (its
// command buffer is committed ahead of the frame's), so its blit writes can be published once, for all render and dispatch stages,
// with a producer barrier at its end. Later readers then skip the `barrierAfterQueueStages:MTLStageBlit` they would otherwise emit
// for every uploaded buffer; writers still wait for the earlier readers (prevR) as before. `everyStage`: the queue-wide barrier
// end_uploads already encoded for an untracked upload covers the blit stage too. Returns the published stages, 0 when this upload
// wrote nothing tracked.
API_AVAILABLE(macos(26.0))
static uint32_t m4_publish_upload_writes(PMDevice *d, bool everyStage) {
    PMM4Track *t = &d->m4Track;
    if (!d->m4PreciseBarriers) return 0;
    uint32_t published = 0, live = t->count, seen = 0;
    for (uint32_t i = 0; i < PM_M4_TRACK_SLOTS && seen < live; i++) {
        PMM4Use *u = &t->uses[i];
        if (u->gen != t->gen) continue;
        seen++;
        if (!u->upW) continue;
        u->upW = false;
        // A frame encoder also wrote it in the frame being recorded: that write is after this upload's producer barrier on the
        // queue, so publishing here would let later readers skip a wait that is still owed. The normal consumer-side tracking
        // (prevW / wframe) orders that write; nothing of this upload is left to publish.
        if (u->frameWSeq == d->m4Seq) continue;
        if (everyStage) u->pubQ |= (uint32_t)MTLStageBlit;
        else u->pubA |= (uint32_t)MTLStageBlit;
        published |= (uint32_t)MTLStageBlit;
    }
    return published;
}

// Before the first encoder of the frame's command buffer, and when the tracker cannot follow any more: a fresh epoch. The first
// encoder of a frame otherwise keeps the tracker's history (m4_prune trims what the GPU has finished), so this frame's encoders
// barrier only against the resources the frames still in flight touched.
API_AVAILABLE(macos(26.0))
static void m4_prepare(PMDevice *d, id<MTL4CommandBuffer> cb) {
    PMM4Track *t = &d->m4Track;
    // Every encoder starts with no fallback barrier of its own, whatever encoder a previous serial number belonged to.
    t->fullStages = 0;
    bool first = !t->started;
    if (first) {
        t->started = true;
        if (d->m4FrameFence || t->poisoned) {
            atomic_fetch_add(&d->m4FrameFences, 1);
            m4_fence(d, cb);
        } else {
            m4_prune(d);
            if (t->count >= PM_M4_TRACK_SOFT) {
                atomic_fetch_add(&d->m4FrameFences, 1);
                m4_fence(d, cb);
            }
        }
    } else if (t->poisoned || t->count >= PM_M4_TRACK_SOFT) {
        m4_fence(d, cb);
    }
    t->serial++;
}

// -Dpuremetal.profile on Metal 4: GPU timestamps written into the frame slot's MTL4CounterHeap. Every hook below tests this
// first, so with the option off (or a slot whose heap could not be created) no timestamp is written at all: the default path
// only reads one int. m4TsOpen/m4TsPass stay -1 then, so a close finds nothing to write.
API_AVAILABLE(macos(26.0))
static bool m4_ts_ready(PMDevice *d) {
    return d->m4Profile && d->m4TsHeap[(int)(d->m4Seq % PM_M4_FRAMES)] != NULL;
}

API_AVAILABLE(macos(26.0))
static bool m4_ts_room(PMDevice *d, int entries, int pairs) {
    if (!m4_ts_ready(d)) return false;
    int slot = (int)(d->m4Seq % PM_M4_FRAMES);
    if (d->m4Ts[slot].used + entries > PM_M4_TS_ENTRIES || d->m4Ts[slot].count + pairs > PM_M4_TS_PAIRS) {
        // The heap holds 128 entries / 64 samples per frame slot. Beyond that the sample is dropped and counted
        // (pm_take_stat 37) instead of being folded into another bin or read from an entry that was never written.
        atomic_fetch_add(&d->m4TsDropped, (uint64_t)pairs);
        return false;
    }
    return true;
}

API_AVAILABLE(macos(26.0))
static id<MTL4CounterHeap> m4_ts_heap(PMDevice *d) {
    return PM_OBJ(id<MTL4CounterHeap>, d->m4TsHeap[(int)(d->m4Seq % PM_M4_FRAMES)]);
}

// A compute or blit encoder opens a span: its first timestamp is written into the encoder itself, its second when the next encoder
// starts (or before the frame is committed), which is the same point on the GPU timeline as this encoder's end.
API_AVAILABLE(macos(26.0))
static void m4_ts_span_open(PMDevice *d, id<MTL4ComputeCommandEncoder> e) {
    d->m4TsOpen = -1;
    if (!m4_ts_room(d, 2, 1)) return;
    int slot = (int)(d->m4Seq % PM_M4_FRAMES);
    int first = d->m4Ts[slot].used;
    [e writeTimestampWithGranularity:MTL4TimestampGranularityRelaxed intoHeap:m4_ts_heap(d) atIndex:(NSUInteger)first];
    d->m4Ts[slot].used = (uint16_t)(first + 2);
    d->m4Ts[slot].pair[d->m4Ts[slot].count].first = (uint16_t)first;
    d->m4Ts[slot].pair[d->m4Ts[slot].count].second = (uint16_t)(first + 1);
    d->m4Ts[slot].pair[d->m4Ts[slot].count++].bin = 2;
    d->m4TsOpen = first;
}

API_AVAILABLE(macos(26.0))
static void m4_ts_span_close(PMDevice *d, id<MTL4CommandBuffer> cb) {
    int first = d->m4TsOpen;
    d->m4TsOpen = -1;
    if (first < 0 || !m4_ts_ready(d)) return;
    [cb writeTimestampIntoHeap:m4_ts_heap(d) atIndex:(NSUInteger)first + 1];
}

static uint64_t m4_ticks_ns(PMDevice *d, uint64_t ticks) {
    if (d->m4TsFreq) return (uint64_t)(((__uint128_t)ticks * 1000000000ULL) / d->m4TsFreq);
    return pm_ticks_ns(ticks);
}

// Shader render encoders have dimension-independent timing keys. Repeated stages with the same label
// (e.g. Hi-Z levels) are summed within their submission before a frame sample is emitted.
static bool shader_pass_label(const char *label) {
    return strncmp(label, "Pure Metal sun", 14) == 0 || strncmp(label, "Pure Metal ao", 13) == 0
        || strncmp(label, "Pure Metal cloud", 16) == 0 || strncmp(label, "Pure Metal water", 16) == 0
        || strncmp(label, "Pure Metal shaders ", 19) == 0 || strcmp(label, "Pure Metal sky") == 0
        || strcmp(label, "Pure Metal grading") == 0 || strcmp(label, "Pure Metal voxel debug") == 0
        || strncmp(label, "Pure Metal bloom", 16) == 0 || strncmp(label, "Pure Metal shafts", 17) == 0
        || strcmp(label, "Pure Metal haze") == 0;
}

// Called on the render thread if a shader encoder could not reserve timestamp slots.
static void shader_bench_missing(PMDevice *d, const char *label) {
    if (!d->shaderBenchRecording || !shader_pass_label(label)) return;
    pthread_mutex_lock(&d->passLock);
    d->shaderBenchMissing = true;
    pthread_mutex_unlock(&d->passLock);
}

// Caller holds passLock.
static void shader_bench_row(PMDevice *d, int key, uint64_t ns) {
    if (d->shaderBenchCount == PM_SHADER_BENCH_ROWS) {
        d->shaderBenchOverflow = true;
        return;
    }
    d->shaderBenchRows[d->shaderBenchCount++] = (PMShaderBenchRow){ key, ns };
}

static void shader_bench_passes(PMDevice *d, const uint64_t *totals, const bool *seen) {
    uint64_t shaderTotal = 0;
    for (int i = 0; i < PM_PASS_KEYS; i++) {
        if (!seen[i]) continue;
        shader_bench_row(d, i, totals[i]);
        if (shader_pass_label(d->passKeys[i].name)) shaderTotal += totals[i];
    }
    shader_bench_row(d, PM_BENCH_SHADERS, shaderTotal);
    d->shaderBenchPending--;
}

// One render pass encoder, whatever number of logical passes were merged into it: the span starts with the encoder and closes when
// it ends, so merged passes can never lose their coverage. The samples are attributed to the encoder, i.e. the first pass's label
// (the pass the trace reports, whose merged counter says how many logical passes it carries) and the encoder's bin. A pair
// reopened at every logical pass end would charge only the first pass of a merged encoder.
API_AVAILABLE(macos(26.0))
static void m4_ts_render_open(PMDevice *d, id<MTL4RenderCommandEncoder> e, int passKey) {
    d->m4TsPass = -1;
    if (!m4_ts_room(d, 3, 2)) {
        if (passKey >= 0) {
            atomic_fetch_add(&d->passTimingDropped, 1);
            shader_bench_missing(d, d->passKeys[passKey].name);
        }
        return;
    }
    int slot = (int)(d->m4Seq % PM_M4_FRAMES);
    int first = d->m4Ts[slot].used;
    id<MTL4CounterHeap> heap = m4_ts_heap(d);
    [e writeTimestampWithGranularity:MTL4TimestampGranularityRelaxed afterStage:MTLRenderStageVertex intoHeap:heap atIndex:(NSUInteger)first];
    d->m4Ts[slot].used = (uint16_t)(first + 3);
    // Bin 0 is the encoder's whole span: start to its last fragment work, the primary render number. Bin 1 is only the tail after
    // its last vertex work (completion, not fragment shading time), reported as such.
    d->m4Ts[slot].pair[d->m4Ts[slot].count].first = (uint16_t)first;
    d->m4Ts[slot].pair[d->m4Ts[slot].count].second = (uint16_t)(first + 2);
    d->m4Ts[slot].pair[d->m4Ts[slot].count++].bin = 0;
    d->m4Ts[slot].pair[d->m4Ts[slot].count].first = (uint16_t)(first + 1);
    d->m4Ts[slot].pair[d->m4Ts[slot].count].second = (uint16_t)(first + 2);
    d->m4Ts[slot].pair[d->m4Ts[slot].count++].bin = 1;
    if (passKey >= 0) {
        if (d->m4Ts[slot].passCount < PM_M4_TS_PASSES) {
            if (d->m4Ts[slot].passCount == 0) {
                pthread_mutex_lock(&d->passLock);
                d->m4Ts[slot].epoch = d->passEpoch;
                d->m4Ts[slot].shaderBench = d->shaderBenchRecording;
                if (d->shaderBenchRecording) d->shaderBenchPending++;
                pthread_mutex_unlock(&d->passLock);
            }
            d->m4Ts[slot].pass[d->m4Ts[slot].passCount].base = (uint16_t)first;
            d->m4Ts[slot].pass[d->m4Ts[slot].passCount++].key = (uint16_t)passKey;
        } else {
            atomic_fetch_add(&d->passTimingDropped, 1);
            shader_bench_missing(d, d->passKeys[passKey].name);
        }
    }
    d->m4TsPass = first;
}

// Writes the encoder's last two timestamps. Must run before the encoder is ended; end_parked_actions, clear encoders when pass
// timing is active, and the two upscale encoders are the only places a render encoder ends.
API_AVAILABLE(macos(26.0))
static void m4_ts_render_close(PMDevice *d, id<MTL4RenderCommandEncoder> e) {
    int first = d->m4TsPass;
    d->m4TsPass = -1;
    if (first < 0 || !e || !m4_ts_ready(d)) return;
    id<MTL4CounterHeap> heap = m4_ts_heap(d);
    [e writeTimestampWithGranularity:MTL4TimestampGranularityRelaxed afterStage:MTLRenderStageVertex intoHeap:heap atIndex:(NSUInteger)first + 1];
    [e writeTimestampWithGranularity:MTL4TimestampGranularityRelaxed afterStage:MTLRenderStageFragment intoHeap:heap atIndex:(NSUInteger)first + 2];
}

// Resolves one finished frame's heap into the profile bins and per-pass totals (when pass timing is active) and frees its slot.
API_AVAILABLE(macos(26.0))
static void m4_ts_finish(PMDevice *d, uint64_t frame) {
    int slot = (int)(frame % PM_M4_FRAMES);
    id<MTL4CounterHeap> heap = PM_OBJ(id<MTL4CounterHeap>, d->m4TsHeap[slot]);
    if (d->m4Profile && heap) {
        int used = d->m4Ts[slot].used, count = d->m4Ts[slot].count, pcount = d->m4Ts[slot].passCount;
        const MTL4TimestampHeapEntry *entries = NULL;
        if (used > 0 && (count > 0 || pcount > 0)) {
            NSData *data = [heap resolveCounterRange:NSMakeRange(0, (NSUInteger)used)];
            if (data.length >= (NSUInteger)used * sizeof(MTL4TimestampHeapEntry)) {
                entries = data.bytes;
                for (int i = 0; i < count; i++) {
                    uint64_t ticks[2];
                    ticks[0] = entries[d->m4Ts[slot].pair[i].first].timestamp;
                    ticks[1] = entries[d->m4Ts[slot].pair[i].second].timestamp;
                    unsigned bin = d->m4Ts[slot].pair[i].bin;
                    // The entries are raw ticks: convert the difference, never the absolute values. Invalid entries read as 0 and
                    // are skipped rather than counted as a zero-length sample.
                    if (ticks[0] && ticks[1] && ticks[1] >= ticks[0]) {
                        atomic_fetch_add(&d->profileStats[bin], m4_ticks_ns(d, ticks[1] - ticks[0]));
                        atomic_fetch_add(&d->profileStats[bin + 3], 1);
                    }
                }
            }
        }
        if (pcount > 0) {
            uint64_t dropped = 0, partial = 0;
            uint64_t prevEnd = 0;
            pthread_mutex_lock(&d->passLock);
            bool capture = d->m4Ts[slot].shaderBench;
            uint64_t totals[PM_PASS_KEYS];
            bool seen[PM_PASS_KEYS];
            if (capture) {
                memset(totals, 0, sizeof(totals));
                memset(seen, 0, sizeof(seen));
            }
            if (d->m4Ts[slot].epoch == d->passEpoch) {
                for (int i = 0; i < pcount; i++) {
                    int keyIndex = d->m4Ts[slot].pass[i].key;
                    if (!entries) {
                        if (capture && shader_pass_label(d->passKeys[keyIndex].name)) d->shaderBenchMissing = true;
                        dropped++;
                        continue;
                    }
                    uint16_t base = d->m4Ts[slot].pass[i].base;
                    uint64_t t0 = entries[base].timestamp;
                    uint64_t t1 = entries[base + 1].timestamp;
                    uint64_t t2 = entries[base + 2].timestamp;
                    uint64_t lo = UINT64_MAX, hi = 0; // the surviving timestamps, like Metal 3
                    const uint64_t all3[3] = { t0, t1, t2 };
                    for (int k = 0; k < 3; k++) {
                        if (!all3[k]) continue;
                        if (all3[k] < lo) lo = all3[k];
                        if (all3[k] > hi) hi = all3[k];
                    }
                    bool spanOk = hi > lo;
                    bool vOk = t0 && t1 && t1 >= t0;
                    bool fOk = t1 && t2 && t2 >= t1;
                    if (!spanOk && !vOk && !fOk) {
                        if (capture && shader_pass_label(d->passKeys[keyIndex].name)) d->shaderBenchMissing = true;
                        dropped++;
                        continue;
                    }
                    if (!vOk || !fOk) partial++;
                    PMPassKey *key = &d->passKeys[keyIndex];
                    key->count++;
                    key->vertexNs += vOk ? m4_ticks_ns(d, t1 - t0) : 0;
                    key->fragmentNs += fOk ? m4_ticks_ns(d, t2 - t1) : 0;
                    uint64_t span = 0;
                    if (spanOk) { // attributed time, see the Metal 3 path above; a missing start falls back to the vertex end like Metal 3 does
                        uint64_t from = lo > prevEnd ? lo : prevEnd;
                        span = hi > from ? m4_ticks_ns(d, hi - from) : 0;
                        key->spanNs += span;
                        if (hi > prevEnd) prevEnd = hi;
                    }
                    if (capture) {
                        totals[keyIndex] += span;
                        seen[keyIndex] = true;
                    }
                }
                if (capture) shader_bench_passes(d, totals, seen);
                if (dropped) atomic_fetch_add(&d->passTimingDropped, dropped);
                if (partial) atomic_fetch_add(&d->passTimingPartial, partial);
            }
            pthread_mutex_unlock(&d->passLock);
        }
        if (used > 0) [heap invalidateCounterRange:NSMakeRange(0, (NSUInteger)used)];
        d->m4Ts[slot].used = 0;
        d->m4Ts[slot].count = 0;
        d->m4Ts[slot].passCount = 0;
    }
    atomic_store(&d->m4TsBusy[slot], 0);
}

// Blit copies and compute dispatches share one encoder type. `tracked`: the frame's command buffer (barriers follow the resources
// the encoder touches, see m4_use); otherwise the encoder waits for everything before it in the queue. `stamp`: the encoder belongs
// to the render thread's frame command buffer and takes part in pass timing; the presenter's encoders pass false, so a second
// thread never touches the frame's timestamp state.
API_AVAILABLE(macos(26.0))
static id<MTL4ComputeCommandEncoder> m4_compute_encoder(PMDevice *d, id<MTL4CommandBuffer> cb, bool tracked, bool stamp,
                                                        const char *label) {
    if (stamp) m4_ts_span_close(d, cb);
    bool frameCb = tracked; // the presenter never takes this path; both of its encoder kinds are recorded below
    tracked = tracked && !d->m4FullBarriers;
    if (tracked) m4_prepare(d, cb);
    id<MTL4ComputeCommandEncoder> e = [cb computeCommandEncoder];
    if (!e) return nil;
    if (d->m4BarrierLog) m4_log_encoder(d, e, frameCb, "compute", label);
    if (stamp) m4_ts_span_open(d, e);
    if (!tracked) m4_full_barrier(d, e, "consumer", "m4_compute_encoder", "none", NULL, MTLStageDispatch | MTLStageBlit);
    return e;
}

// Starts a tracked encoder that does not begin the frame (the early-upload buffer): its own fallback barriers and stage dedup, and a
// new serial so the accesses of the encoders recorded before it (a frame still in flight included) count as previous work it must
// barrier against. The frame-boundary work (prune, fence) stays with m4_prepare, which owns the frame's first encoder.
API_AVAILABLE(macos(26.0))
static void m4_prepare_encoder(PMDevice *d) {
    d->m4Track.fullStages = 0;
    d->m4Track.serial++;
}

// -Dpuremetal.m4PreciseBarriers implies the tracked upload path (-Dpuremetal.m4TrackedUploads): a full-barrier upload encoder
// orders every stage of the queue behind its copies, which also serializes the next pass's vertex work behind the previous
// pass's fragments. With it, the frame's own command buffer is committed together with the uploads (pm_submit), so they still
// execute first without the queue-wide barrier.
static bool m4_uploads_tracked(PMDevice *d) { return d->m4TrackedUploads || d->m4PreciseBarriers; }

// The early-upload buffer's copy encoder. `tracked`: its copies wait only for the earlier accesses to the resources they touch
// (m4_use), so the uploads of one frame start while the previous one is still rendering instead of after it; otherwise the encoder
// waits for everything before it in the queue, as before.
API_AVAILABLE(macos(26.0))
static id<MTL4ComputeCommandEncoder> m4_upload_encoder(PMDevice *d, id<MTL4CommandBuffer> cb, bool tracked) {
    tracked = tracked && !d->m4FullBarriers;
    if (tracked) m4_prepare_encoder(d);
    id<MTL4ComputeCommandEncoder> e = [cb computeCommandEncoder];
    if (e && d->m4BarrierLog) m4_log_encoder(d, e, true, "compute", "upload");
    if (e && !tracked) m4_full_barrier(d, e, "consumer", "m4_upload_encoder", "none", NULL, MTLStageDispatch | MTLStageBlit);
    return e;
}

// The returned encoder is an MTL4RenderCommandEncoder; shared code sends it only selectors MTLRenderCommandEncoder also declares.
// `stamp`: the encoder is a render pass of the render thread's frame command buffer, so it opens a timestamp span that
// m4_ts_render_close closes when the encoder ends. The presenter's encoder passes false (other thread, other command buffer).
// `label` only names the encoder in the -Dpuremetal.m4BarrierLog dump; callers still set the Metal label they want.
API_AVAILABLE(macos(26.0))
static id<MTLRenderCommandEncoder> m4_render_encoder(PMDevice *d, id<MTL4CommandBuffer> cb, MTL4RenderPassDescriptor *rp, void *table,
                                                     bool tracked, bool stamp, const char *label, int passKey) {
    // A compute/blit span still open ends here, at the render encoder that follows it.
    if (stamp) m4_ts_span_close(d, cb);
    bool frameCb = tracked; // the presenter passes false: its encoder belongs to the present command buffer
    tracked = tracked && !d->m4FullBarriers;
    if (tracked) m4_prepare(d, cb);
    id<MTL4RenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:rp];
    if (!e) return nil;
    if (d->m4BarrierLog) m4_log_encoder(d, e, frameCb, "render", label);
    if (tracked) {
        // Attachments are read (when loaded) and written by the whole pass: their barriers go in before any draw.
        for (NSUInteger i = 0; i < PM_MAX_COLOR; i++) m4_attachment(d, e, rp.colorAttachments[i]);
        m4_attachment(d, e, rp.depthAttachment);
        m4_attachment(d, e, rp.stencilAttachment);
    } else {
        m4_full_barrier(d, e, "consumer", "m4_render_encoder", "none", NULL, MTLStageVertex | MTLStageFragment);
    }
    // After the pass barriers: the span measures the pass's own work, not the wait it needed first.
    if (stamp) m4_ts_render_open(d, e, passKey);
    [e setArgumentTable:PM_OBJ(id<MTL4ArgumentTable>, table) atStages:MTLRenderStageVertex | MTLRenderStageFragment];
    return (id)e;
}

// Pass descriptors expose the same attachment accessors on both paths, so pass setup is shared.
static MTLRenderPassDescriptor *new_pass_descriptor(PMDevice *d) {
    PM_IF_M4(d) {
        MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
        // Unset, Metal sizes the tiles itself; the Metal 3 path never sets them either.
        if (d->m4TileSize) {
            rp.tileWidth = d->m4TileSize;
            rp.tileHeight = d->m4TileSize;
        }
        return (MTLRenderPassDescriptor *)rp;
    }
    return [MTLRenderPassDescriptor renderPassDescriptor];
}

// Encoder opens by kind, for the bench (pm_take_stat 29..34). Clears are counted apart from the passes they break, and are only
// bracketed by pass timestamps when passTiming explicitly assigns them a passKey.
static id<MTLRenderCommandEncoder> new_render_encoder_kind(PMDevice *d, id<MTLCommandBuffer> cb, MTLRenderPassDescriptor *rp, int kind,
                                                           const char *label, int passKey) {
    id<MTLRenderCommandEncoder> e = nil;
    if (d->m4) {
        if (@available(macOS 26.0, *)) {
            e = m4_render_encoder(d, (id<MTL4CommandBuffer>)cb, (MTL4RenderPassDescriptor *)rp, d->m4Table, true, kind == 0 || passKey >= 0, label, passKey);
        }
    } else {
        e = [cb renderCommandEncoderWithDescriptor:rp];
    }
    if (e) atomic_fetch_add(&d->encCounts[kind], 1);
    return e;
}

static id<MTLRenderCommandEncoder> new_render_encoder(PMDevice *d, id<MTLCommandBuffer> cb, MTLRenderPassDescriptor *rp, const char *label,
                                                      int passKey) {
    return new_render_encoder_kind(d, cb, rp, 0, label, passKey);
}

// Copies `length` bytes into this frame's inline-constant chunks (Metal 4 has no setBytes) and returns their GPU address.
API_AVAILABLE(macos(26.0))
static MTLGPUAddress m4_inline(PMDevice *d, const void *data, NSUInteger length) {
    // A value larger than one chunk would overflow the chunk after rolling to a new one, so reject it up front.
    if (length > PM_M4_CHUNK_BYTES) { set_error(d, @"inline constant is larger than an inline constant buffer"); return 0; }
    int slot = (int)(d->m4Seq % PM_M4_FRAMES);
    if (d->m4ChunkSeq != d->m4Seq) {
        d->m4ChunkSeq = d->m4Seq;
        d->m4ChunkCur = -1;
        d->m4ChunkUsed = 0;
    }
    uint32_t offset = (d->m4ChunkUsed + 255u) & ~255u;
    if (d->m4ChunkCur < 0 || offset >= PM_M4_CHUNK_BYTES || length > PM_M4_CHUNK_BYTES - offset) {
        int next = d->m4ChunkCur + 1;
        if (next >= PM_M4_CHUNKS) { set_error(d, @"too many inline constants in one frame"); return 0; }
        if (next >= d->m4ChunkCount[slot]) {
            id<MTLBuffer> chunk = [DEV_MTL(d) newBufferWithLength:PM_M4_CHUNK_BYTES options:MTLResourceStorageModeShared];
            if (!chunk) { set_error(d, @"could not create an inline constant buffer"); return 0; }
            chunk.label = @"Pure Metal inline constants";
            d->m4Chunks[slot][next] = pm_retain(chunk);
            d->m4ChunkCount[slot] = next + 1;
        }
        d->m4ChunkCur = next;
        offset = 0;
    }
    id<MTLBuffer> chunk = PM_OBJ(id<MTLBuffer>, d->m4Chunks[slot][d->m4ChunkCur]);
    memcpy((char *)chunk.contents + offset, data, length);
    d->m4ChunkUsed = offset + (uint32_t)length;
    return chunk.gpuAddress + offset;
}

// Writes of the render table (d->m4Table), skipped when the slot already holds the value. Counted when they reach Metal.
API_AVAILABLE(macos(26.0))
static void m4_table_address(PMDevice *d, NSUInteger index, uint64_t address) {
    PMTableCache *c = &d->m4Cache;
    uint32_t bit = 1u << index;
    if ((c->bufferSet & bit) && c->buffer[index] == address) return;
    [PM_OBJ(id<MTL4ArgumentTable>, d->m4Table) setAddress:address atIndex:index];
    c->buffer[index] = address;
    c->bufferSet |= bit;
    PM_ENC_COUNT(PM_ENC_BUFFER_BINDS, 1);
}

API_AVAILABLE(macos(26.0))
static void m4_table_texture(PMDevice *d, NSUInteger index, id<MTLTexture> t) {
    PMTableCache *c = &d->m4Cache;
    uint32_t bit = 1u << index;
    MTLResourceID rid = t.gpuResourceID;
    if ((c->textureSet & bit) && c->texture[index] == rid._impl) return;
    [PM_OBJ(id<MTL4ArgumentTable>, d->m4Table) setTexture:rid atIndex:index];
    c->texture[index] = rid._impl;
    c->textureSet |= bit;
    PM_ENC_COUNT(PM_ENC_TEXTURE_BINDS, 1);
}

API_AVAILABLE(macos(26.0))
static void m4_table_sampler(PMDevice *d, NSUInteger index, id<MTLSamplerState> s) {
    PMTableCache *c = &d->m4Cache;
    uint32_t bit = 1u << index;
    MTLResourceID rid = s.gpuResourceID;
    if ((c->samplerSet & bit) && c->sampler[index] == rid._impl) return;
    [PM_OBJ(id<MTL4ArgumentTable>, d->m4Table) setSamplerState:rid atIndex:index];
    c->sampler[index] = rid._impl;
    c->samplerSet |= bit;
    PM_ENC_COUNT(PM_ENC_TEXTURE_BINDS, 1);
}

API_AVAILABLE(macos(26.0))
static void m4_set_buffer(PMDevice *d, NSUInteger index, id<MTLBuffer> buffer, uint64_t offset) {
    m4_table_address(d, index, buffer ? buffer.gpuAddress + offset : 0);
}

// Binds inline bytes at a buffer slot through the frame's constant chunks.
API_AVAILABLE(macos(26.0))
static void m4_set_bytes(PMDevice *d, NSUInteger index, const void *data, NSUInteger length) {
    m4_table_address(d, index, m4_inline(d, data, length));
}

// Before a copy in a blit encoder: a barrier if it reads something an earlier copy in the encoder wrote, or writes something it used;
// for the frame's command buffer (`tracked`) also the barrier against earlier encoders, see m4_use. src / dst are buffers or
// texture keys (tex_key; either may be NULL).
API_AVAILABLE(macos(26.0))
static void m4_blit_deps(PMDevice *d, PMBlitHazard *h, id<MTL4ComputeCommandEncoder> e, void *src, void *dst, bool tracked) {
    if (tracked && !d->m4FullBarriers) {
        if (src) m4_use(d, e, src, MTLStageBlit, true, false, "copy source");
        if (dst) m4_use(d, e, dst, MTLStageBlit, false, true, "copy destination");
    }
    bool conflict = h->count + 2 > PM_M4_HAZARDS;
    for (int i = 0; i < h->count && !conflict; i++) {
        conflict = (src && h->resource[i] == src && h->written[i]) || (dst && h->resource[i] == dst);
    }
    if (conflict) {
        [e barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        if (d->m4BarrierLog) {
            m4_log_barrier(d, e, "intra", "m4_blit_deps", "earlier copy in this encoder", dst ? dst : src, MTLStageBlit,
                           MTLStageBlit, false);
        }
        h->count = 0;
    }
    if (src) { h->resource[h->count] = src; h->written[h->count++] = false; }
    if (dst) { h->resource[h->count] = dst; h->written[h->count++] = true; }
}

// Commits one or two command buffers on the frame queue, in that order: the GPU starts them in that order, so an earlier buffer's copies
// are earlier work on the queue for every encoder of the later one. finished(start, end, failure) runs when the GPU is done with all of
// them (failure is the error text). One commit is one unit of completion: the feedback comes after the last buffer in it.
API_AVAILABLE(macos(26.0))
static void m4_commit_buffers(PMDevice *d, id<MTL4CommandBuffer> first, id<MTL4CommandBuffer> second,
                              void (^finished)(CFTimeInterval, CFTimeInterval, NSString *)) {
    [first endCommandBuffer];
    if (second) [second endCommandBuffer];
    m4_sync(d, false);
    MTL4CommitOptions *options = [MTL4CommitOptions new];
    if (finished) {
        [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
            @autoreleasepool {
                finished(feedback.GPUStartTime, feedback.GPUEndTime, feedback.error ? feedback.error.localizedDescription : nil);
            }
        }];
    }
    id<MTL4CommandBuffer> list[2] = { first, second ? second : first };
    [PM_OBJ(id<MTL4CommandQueue>, d->m4Queue) commit:list count:second ? 2 : 1 options:options];
}

API_AVAILABLE(macos(26.0))
static void m4_commit(PMDevice *d, id<MTL4CommandBuffer> cb, void (^finished)(CFTimeInterval, CFTimeInterval, NSString *)) {
    m4_commit_buffers(d, cb, nil, finished);
}

// Completion counters move as prefixes, never as high-water marks, because a still-in-flight submit may finish after a newer one:
// the feedback handlers are not ordered against each other. `value` therefore only advances while the next index is marked finished,
// so it keeps meaning "every index <= value has finished", which is what Java's recycling (tag <= completed) and pm_wait assume.
// Both counters are fed under d->lock: done_mark, done_advance and done_mark_through expect it to be held.

// Remembers that `index` finished, ahead of the prefix. An index PM_DONE_RING or more ahead is dropped rather than remembered: its
// ring slot may still hold an older, unfinished index, and clearing that would claim work that is still on the GPU. Dropping only
// leaves the prefix short, so the wait gets longer; nothing is freed early. With Java's 2 (clamped 1..4) submits in flight plus the
// present thread's commits and the completion listener, the window is a handful of indexes wide, far inside 64.
static void done_mark(uint8_t *mark, _Atomic uint64_t *value, uint64_t index) {
    uint64_t done = atomic_load_explicit(value, memory_order_relaxed);
    if (index <= done || index - done >= PM_DONE_RING) return;
    mark[index & (PM_DONE_RING - 1)] = 1;
}

// Advances the prefix over every consecutive finished index.
static void done_advance(uint8_t *mark, _Atomic uint64_t *value) {
    uint64_t done = atomic_load_explicit(value, memory_order_relaxed);
    while (mark[(done + 1) & (PM_DONE_RING - 1)]) {
        mark[(done + 1) & (PM_DONE_RING - 1)] = 0;
        done++;
    }
    atomic_store_explicit(value, done, memory_order_release);
}

// `index` and everything below it finished: a shared event's value is a finished prefix of the queue, so no slot of the ring can be
// left marked and the prefix moves in one step. Only for sources that prove a prefix, never for one commit's feedback.
static void done_mark_through(uint8_t *mark, _Atomic uint64_t *value, uint64_t index) {
    uint64_t done = atomic_load_explicit(value, memory_order_relaxed);
    if (index <= done) return;
    if (index - done >= PM_DONE_RING) {
        memset(mark, 0, PM_DONE_RING);
        atomic_store_explicit(value, index, memory_order_release);
        return;
    }
    for (uint64_t i = done + 1; i <= index; i++) mark[i & (PM_DONE_RING - 1)] = 1;
    done_advance(mark, value);
}

// Records that submit `index` finished and moves `completed` over it. Held under d->lock; the caller broadcasts d->cond.
static void submit_finished(PMDevice *d, uint64_t index) {
    done_mark(d->doneMark, &d->completed, index);
    done_advance(d->doneMark, &d->completed);
}

static void query_batch_finish(PMDevice *d, PMQueryBatch *batch, CFTimeInterval start, CFTimeInterval end, bool failed, bool allowFallback);
static void query_batch_release(PMQueryBatch *batch);

// Signals the frame on the completion timeline: the queue runs the signal after the frame's command buffer, so the listener below
// learns about completion from the GPU itself instead of from the commit feedback. `index` is the submit Java waits on and advances
// with the frame number, so the difference between the two is fixed and the timeline can carry both.
API_AVAILABLE(macos(26.0))
static void m4_signal_frame(PMDevice *d, uint64_t frame, uint64_t index, PMQueryBatch *eventQueries) {
    id<MTLSharedEvent> event = PM_OBJ(id<MTLSharedEvent>, d->m4FrameEvent);
    if (!event || !d->m4EventCompletion) {
        query_batch_release(eventQueries);
        return;
    }
    if (!d->m4IndexKnown) {
        d->m4IndexBase = (int64_t)index - (int64_t)frame;
        d->m4IndexKnown = true;
    }
    // The notification holds the handlers count, so teardown waits for it like it waits for the feedback handlers. Registering
    // before the signal means the value can never be missed.
    atomic_fetch_add(&d->handlers, 1);
    [event notifyListener:PM_OBJ(MTLSharedEventListener *, d->m4CompletionListener) atValue:frame
                    block:^(id<MTLSharedEvent> signaled, uint64_t value) {
        @autoreleasepool {
            (void)signaled;
            trace_ev(16, (int64_t)value, 0, 0); // the frame's completion event fired on the listener queue
            if (eventQueries) {
                // Only publish genuine Metal 4 GPU counter-heap entries here; if any entry failed to resolve, leave the
                // batch untouched so MTL4CommitFeedback can apply real GPUStartTime/GPUEndTime instead of CPU time.
                query_batch_finish(d, eventQueries, 0.0, 0.0, false, false);
                query_batch_release(eventQueries);
            }
            pthread_mutex_lock(&d->lock);
            int64_t doneIndex = (int64_t)value + d->m4IndexBase;
            if (doneIndex > 0) done_mark_through(d->doneMark, &d->completed, (uint64_t)doneIndex);
            // The timeline is a completed prefix: every frame before this one has finished. (The feedback handler may have got there first.)
            done_mark_through(d->m4DoneMark, &d->m4Done, value);
            pthread_cond_broadcast(&d->cond);
            pthread_mutex_unlock(&d->lock);
            atomic_fetch_sub(&d->handlers, 1);
        }
    }];
    [PM_OBJ(id<MTL4CommandQueue>, d->m4Queue) signalEvent:event value:frame];
}

// Event signals are queue operations here, not commands inside the buffer: they run after the frame's buffer is committed.
API_AVAILABLE(macos(26.0))
static void m4_flush_signals(PMDevice *d) {
    for (int i = 0; i < d->m4SignalCount; i++) {
        [PM_OBJ(id<MTL4CommandQueue>, d->m4Queue) signalEvent:PM_OBJ(id<MTLEvent>, d->m4Signals[i].event) value:d->m4Signals[i].value];
    }
    d->m4SignalCount = 0;
}

API_AVAILABLE(macos(26.0))
static id<MTL4ArgumentTable> m4_new_table(id<MTLDevice> device, NSString *label, NSString **why) {
    MTL4ArgumentTableDescriptor *td = [MTL4ArgumentTableDescriptor new];
    td.maxBufferBindCount = PM_BUFFER_BINDINGS;
    td.maxTextureBindCount = PM_TEXTURE_BINDINGS;
    td.maxSamplerStateBindCount = PM_SAMPLER_BINDINGS;
    td.initializeBindings = YES;
    td.label = label;
    NSError *error = nil;
    id<MTL4ArgumentTable> table = [device newArgumentTableWithDescriptor:td error:&error];
    if (!table) *why = [NSString stringWithFormat:@"could not create an argument table: %@", error.localizedDescription];
    return table;
}

// Creates the Metal 4 queues, allocators, residency set and tables. Nothing is stored in the device unless all of it exists, so a
// failure leaves the device on Metal 3 for the session; `why` says what failed.
API_AVAILABLE(macos(26.0))
static bool m4_setup(PMDevice *d, id<MTLDevice> device, NSString **why) {
    if (![device supportsFamily:MTLGPUFamilyApple7]) { *why = @"this GPU is older than Apple7"; return false; }
    NSError *error = nil;
    MTL4CommandQueueDescriptor *qd = [MTL4CommandQueueDescriptor new];
    qd.label = @"Pure Metal";
    id<MTL4CommandQueue> queue = [device newMTL4CommandQueueWithDescriptor:qd error:&error];
    qd.label = @"Pure Metal present";
    id<MTL4CommandQueue> presentQueue = [device newMTL4CommandQueueWithDescriptor:qd error:&error];
    MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
    rd.label = @"Pure Metal resources";
    rd.initialCapacity = 4096;
    id<MTLResidencySet> residency = [device newResidencySetWithDescriptor:rd error:&error];
    id<MTLSharedEvent> event = [device newSharedEvent];
    id<MTLSharedEvent> frameEvent = [device newSharedEvent];
    dispatch_queue_t completionQueue = dispatch_queue_create("puremetal.m4.completion",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    MTLSharedEventListener *completionListener = completionQueue ? [[MTLSharedEventListener alloc] initWithDispatchQueue:completionQueue] : nil;
    if (!queue || !presentQueue || !residency || !event || !frameEvent || !completionListener) {
        *why = [NSString stringWithFormat:@"could not create the queue or residency set: %@", error.localizedDescription];
        return false;
    }

    id<MTL4ArgumentTable> table = m4_new_table(device, @"Pure Metal bindings", why);
    id<MTL4ArgumentTable> presentTable = table ? m4_new_table(device, @"Pure Metal present bindings", why) : nil;
    if (!presentTable) return false;
    if (!pm_mtl4_compiler(d, why)) return false;
    id allocs[PM_M4_FRAMES], uploadAllocs[PM_M4_FRAMES], cbs[PM_M4_FRAMES], uploadCbs[PM_M4_FRAMES];
    id presentAllocs[PM_PRESENT_SLOTS], presentCbs[PM_PRESENT_SLOTS];
    id<MTLBuffer> presentConst[PM_PRESENT_SLOTS];
    for (int i = 0; i < PM_M4_FRAMES; i++) {
        allocs[i] = [device newCommandAllocator];
        uploadAllocs[i] = [device newCommandAllocator];
        cbs[i] = [device newCommandBuffer];
        uploadCbs[i] = [device newCommandBuffer];
        if (!allocs[i] || !uploadAllocs[i] || !cbs[i] || !uploadCbs[i]) { *why = @"could not create a command allocator or buffer"; return false; }
    }
    for (int i = 0; i < PM_PRESENT_SLOTS; i++) {
        presentAllocs[i] = [device newCommandAllocator];
        presentCbs[i] = [device newCommandBuffer];
        presentConst[i] = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
        if (!presentAllocs[i] || !presentCbs[i] || !presentConst[i]) { *why = @"could not create a present command allocator or buffer"; return false; }
    }
    PMM4Use *uses = calloc(PM_M4_TRACK_SLOTS, sizeof(PMM4Use));
    if (!uses) { *why = @"could not allocate the barrier table"; return false; }
    [queue addResidencySet:residency];
    [presentQueue addResidencySet:residency];
    d->m4Track = (PMM4Track){ .uses = uses, .gen = 1 };
    pthread_mutex_init(&d->m4Lock, NULL);
    d->m4Tracked = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
    d->m4Queue = pm_retain(queue);
    d->m4PresentQueue = pm_retain(presentQueue);
    d->m4Residency = pm_retain(residency);
    d->m4Event = pm_retain(event);
    d->m4FrameEvent = pm_retain(frameEvent);
    d->m4CompletionQueue = (__bridge_retained void *)completionQueue;
    d->m4CompletionListener = pm_retain(completionListener);
    d->m4EventCompletion = true;
    d->m4EarlyUploads = true;
    d->m4TrackedUploads = false; // -Dpuremetal.m4TrackedUploads: the early-upload encoder tracks its copies instead of waiting for the queue
    d->m4TileSize = 0;           // -Dpuremetal.m4TileSize: 0 lets Metal pick the tile size, as the Metal 3 path does
    d->m4Table = pm_retain(table);
    d->m4PresentTable = pm_retain(presentTable);
    for (int i = 0; i < PM_M4_FRAMES; i++) {
        d->m4Alloc[i] = pm_retain(allocs[i]);
        d->m4UploadAlloc[i] = pm_retain(uploadAllocs[i]);
        d->m4Cb[i] = pm_retain(cbs[i]);
        d->m4UploadCb[i] = pm_retain(uploadCbs[i]);
    }
    for (int i = 0; i < PM_PRESENT_SLOTS; i++) {
        d->m4PresentAlloc[i] = pm_retain(presentAllocs[i]);
        d->m4PresentCb[i] = pm_retain(presentCbs[i]);
    }
    d->m4Seq = 1;
    d->m4TsFreq = [device respondsToSelector:@selector(queryTimestampFrequency)] ? [device queryTimestampFrequency] : 0;
    // With profiling off nothing writes these, but they must already mean "no span open": a close (which every frame runs) must
    // find nothing to write into a heap that does not exist.
    d->m4TsOpen = -1;
    d->m4TsPass = -1;
    d->m4 = 1;
    g_m4Device = d;
    // From here on pm_retain tracks buffers: these join the residency set.
    for (int i = 0; i < PM_PRESENT_SLOTS; i++) d->m4PresentConst[i] = pm_retain(presentConst[i]);
    return true;
}

// 1 when the Metal 4 command model is active; reason says why it is not (empty when it was not asked for).
PM_EXPORT int pm_metal4_encoding(PMDevice *d, char *reason, int cap) {
    if (reason && cap > 0) {
        strncpy(reason, d->m4Reason, (size_t)cap - 1);
        reason[cap - 1] = 0;
    }
    return d->m4;
}

// Frees what m4_setup created, after the GPU has drained.
API_AVAILABLE(macos(26.0))
static void m4_teardown(PMDevice *d) {
    m4_sync(d, true);
    g_m4Device = NULL;
    for (int i = 0; i < PM_M4_FRAMES; i++) {
        for (int c = 0; c < d->m4ChunkCount[i]; c++) pm_release(d->m4Chunks[i][c]);
        pm_release(d->m4Alloc[i]);
        pm_release(d->m4UploadAlloc[i]);
        pm_release(d->m4Cb[i]);
        pm_release(d->m4UploadCb[i]);
        pm_release(d->m4TsHeap[i]);
        pm_release(d->m4QHeap[i]);
    }
    for (int i = 0; i < PM_PRESENT_SLOTS; i++) {
        pm_release(d->m4PresentAlloc[i]);
        pm_release(d->m4PresentCb[i]);
        pm_release(d->m4PresentConst[i]);
    }
    pm_release(d->m4Scratch);
    pm_release(d->m4Table);
    pm_release(d->m4PresentTable);
    pm_release(d->m4Event);
    pm_release(d->m4FrameEvent);
    pm_release(d->m4CompletionListener);
    CFRelease(d->m4CompletionQueue);
    pm_release(d->m4Residency);
    pm_release(d->m4Queue);
    pm_release(d->m4PresentQueue);
    free(d->m4Grave);
    free(d->m4Track.uses);
    d->m4Track.uses = NULL;
    CFRelease(d->m4Tracked);
    pthread_mutex_destroy(&d->m4Lock);
}

// Developer-only stage-boundary timestamps. Do not split or serialize encoders to collect samples.
PM_EXPORT int pm_profile_enable(PMDevice *d) {
    @autoreleasepool {
        if (d->m4) {
            // Metal 4: per-pass timestamps come from a counter heap per frame slot (see m4_ts_*). Clears and MetalFX's own
            // passes are not bracketed, so the bins carry render passes plus compute/blit encoders only.
            if (d->m4Profile) return 1;
            if (@available(macOS 26.0, *)) {
                for (int i = 0; i < PM_M4_FRAMES; i++) {
                    MTL4CounterHeapDescriptor *hd = [MTL4CounterHeapDescriptor new];
                    hd.type = MTL4CounterHeapTypeTimestamp;
                    hd.count = PM_M4_TS_ENTRIES;
                    NSError *error = nil;
                    id<MTL4CounterHeap> heap = [DEV_MTL(d) newCounterHeapWithDescriptor:hd error:&error];
                    if (!heap) {
                        NSLog(@"Pure Metal: Metal 4 pass timestamps unavailable: %@", error.localizedDescription);
                        for (int j = 0; j < i; j++) { pm_release(d->m4TsHeap[j]); d->m4TsHeap[j] = NULL; }
                        return 0;
                    }
                    heap.label = [NSString stringWithFormat:@"Pure Metal passes %d", i];
                    d->m4TsHeap[i] = pm_retain(heap);
                }
                d->m4TsFreq = [DEV_MTL(d) respondsToSelector:@selector(queryTimestampFrequency)] ? [DEV_MTL(d) queryTimestampFrequency] : 0;
                d->m4TsOpen = -1;
                d->m4TsPass = -1;
                d->m4Profile = 1;
                return 1;
            }
            return 0;
        }
        if (d->profileCounterSet) return 1;
        // This arm64 backend targets Apple GPUs. Resolved counter timestamps are nanoseconds,
        // unlike the raw device sampleTimestamps values, which can be Mach ticks.
        if (![DEV_MTL(d) supportsFamily:MTLGPUFamilyApple1]) return 0;
        if (![DEV_MTL(d) supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]) return 0;
        for (id<MTLCounterSet> set in DEV_MTL(d).counterSets) {
            if ([set.name isEqualToString:MTLCommonCounterSetTimestamp]) {
                d->profileCounterSet = pm_retain(set);
                return 1;
            }
        }
        return 0;
    }
}

PM_EXPORT uint64_t pm_take_profile_stat(PMDevice *d, int which) {
    return which >= 0 && which < 6 ? atomic_exchange(&d->profileStats[which], 0) : 0;
}

static id<MTLCounterSampleBuffer> profile_buffer(PMDevice *d, NSUInteger count) {
    if (!d->profileCounterSet || d->profileSamples >= 64) return nil;
    MTLCounterSampleBufferDescriptor *desc = [MTLCounterSampleBufferDescriptor new];
    desc.counterSet = PM_OBJ(id<MTLCounterSet>, d->profileCounterSet);
    desc.storageMode = MTLStorageModeShared;
    desc.sampleCount = count;
    id<MTLCounterSampleBuffer> buffer = [DEV_MTL(d) newCounterSampleBufferWithDescriptor:desc error:nil];
    if (buffer) d->profileSamples++;
    return buffer;
}

static void profile_completion(PMDevice *d, id<MTLCommandBuffer> cb, id<MTLCounterSampleBuffer> buffer, bool render) {
    if (!buffer) return;
    atomic_fetch_add(&d->handlers, 1);
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        @autoreleasepool {
            NSUInteger count = render ? 4 : 2;
            if (done.status == MTLCommandBufferStatusCompleted) {
                NSData *data = [buffer resolveCounterRange:NSMakeRange(0, count)];
                if (data.length >= count * sizeof(MTLCounterResultTimestamp)) {
                    const MTLCounterResultTimestamp *samples = data.bytes;
                    for (unsigned pair = 0; pair < (render ? 2U : 1U); pair++) {
                        uint64_t start = samples[pair * 2].timestamp, end = samples[pair * 2 + 1].timestamp;
                        unsigned bin = render ? pair : 2;
                        if (start && start != MTLCounterErrorValue && end != MTLCounterErrorValue && end >= start) {
                            uint64_t ns = end - start;
                            atomic_fetch_add(&d->profileStats[bin], ns);
                            atomic_fetch_add(&d->profileStats[bin + 3], 1);
                        }
                    }
                }
            }
            atomic_fetch_sub(&d->handlers, 1);
        }
    }];
}

static id<MTLCounterSampleBuffer> profile_render(PMDevice *d, MTLRenderPassDescriptor *rp) {
    id<MTLCounterSampleBuffer> buffer = profile_buffer(d, 4);
    if (buffer) {
        MTLRenderPassSampleBufferAttachmentDescriptor *a = rp.sampleBufferAttachments[0];
        a.sampleBuffer = buffer;
        a.startOfVertexSampleIndex = 0; a.endOfVertexSampleIndex = 1;
        a.startOfFragmentSampleIndex = 2; a.endOfFragmentSampleIndex = 3;
    }
    return buffer;
}

// Opt-in per-pass timing: 1 enabled, 0 counters unavailable. Implies the stage-boundary / Metal 4 counter-heap timestamps.
PM_EXPORT int pm_pass_timing_enable(PMDevice *d) {
    @autoreleasepool {
        if (!pm_profile_enable(d)) return 0;
        d->passTiming = 1;
        return 1;
    }
}

static bool pass_ts_valid(uint64_t t) { return t != 0 && t != MTLCounterErrorValue; }

// Completion of a command buffer: resolves its timed encoders into the per-key totals (and the vertex/fragment profile bins).
static void pass_time_resolve(PMDevice *d, PMPassSamples *ps, bool completed) {
    if (ps->used > 0) {
        NSUInteger n = (NSUInteger)ps->used * 4;
        NSData *data = completed ? [PM_OBJ(id<MTLCounterSampleBuffer>, ps->buffer) resolveCounterRange:NSMakeRange(0, n)] : nil;
        bool ok = data && data.length >= n * sizeof(MTLCounterResultTimestamp);
        const MTLCounterResultTimestamp *t = ok ? data.bytes : NULL;
        uint64_t dropped = 0, partial = 0;
        uint64_t prevEnd = 0; // end of the previous pass of this command buffer: a pass's own time starts no earlier (see spanNs below)
        pthread_mutex_lock(&d->passLock);
        uint64_t totals[PM_PASS_KEYS];
        bool seen[PM_PASS_KEYS];
        if (ps->shaderBench) {
            memset(totals, 0, sizeof(totals));
            memset(seen, 0, sizeof(seen));
        }
        if (ps->epoch == d->passEpoch) { // sets recorded before a reset (the warm-up) are not counted
            for (int i = 0; i < ps->used; i++) {
                int keyIndex = ps->key[i];
                if (!ok) {
                    if (ps->shaderBench && shader_pass_label(d->passKeys[keyIndex].name)) d->shaderBenchMissing = true;
                    dropped++;
                    continue;
                }
                uint64_t v0 = t[i * 4].timestamp, v1 = t[i * 4 + 1].timestamp, f0 = t[i * 4 + 2].timestamp, f1 = t[i * 4 + 3].timestamp;
                bool vOk = pass_ts_valid(v0) && pass_ts_valid(v1) && v1 >= v0;
                bool fOk = pass_ts_valid(f0) && pass_ts_valid(f1) && f1 >= f0;
                if (!vOk && !fOk) {
                    if (ps->shaderBench && shader_pass_label(d->passKeys[keyIndex].name)) d->shaderBenchMissing = true;
                    dropped++;
                    continue;
                }
                if (!vOk || !fOk) partial++;
                uint64_t vertex = vOk ? v1 - v0 : 0, fragment = fOk ? f1 - f0 : 0;
                uint64_t lo = UINT64_MAX, hi = 0;
                const uint64_t all[4] = { v0, v1, f0, f1 };
                for (int k = 0; k < 4; k++) {
                    if (!pass_ts_valid(all[k])) continue;
                    if (all[k] < lo) lo = all[k];
                    if (all[k] > hi) hi = all[k];
                }
                PMPassKey *key = &d->passKeys[keyIndex];
                key->count++;
                key->vertexNs += vertex;
                key->fragmentNs += fragment;
                // The vertex stage of a pass starts as soon as the GPU can schedule it, often while the previous pass is still running, so end - start would count that
                // wait as the pass's time (and read as cumulative over a chain of dependent passes). The span is the ATTRIBUTED time: end minus the later of the pass's
                // start and the previous pass's end in the same command buffer. Overlap goes to the earlier pass, so a pass that overlaps its predecessor reads low.
                uint64_t span = 0;
                if (hi > lo) {
                    uint64_t from = lo > prevEnd ? lo : prevEnd;
                    span = hi > from ? hi - from : 0;
                    key->spanNs += span;
                    if (hi > prevEnd) prevEnd = hi;
                }
                if (ps->shaderBench) {
                    totals[keyIndex] += span;
                    seen[keyIndex] = true;
                }
                if (vOk) { atomic_fetch_add(&d->profileStats[0], vertex); atomic_fetch_add(&d->profileStats[3], 1); }
                if (fOk) { atomic_fetch_add(&d->profileStats[1], fragment); atomic_fetch_add(&d->profileStats[4], 1); }
            }
            if (dropped) atomic_fetch_add(&d->passTimingDropped, dropped);
            if (partial) atomic_fetch_add(&d->passTimingPartial, partial);
        }
        if (ps->shaderBench) shader_bench_passes(d, totals, seen);
        pthread_mutex_unlock(&d->passLock);
    } else if (ps->shaderBench) {
        pthread_mutex_lock(&d->passLock);
        d->shaderBenchPending--;
        pthread_mutex_unlock(&d->passLock);
    }
    pm_release(ps->buffer);
    free(ps);
}

// The samples of the command buffer being recorded; a new buffer starts a new sample set whose completion handler resolves it.
static PMPassSamples *pass_samples_for(PMDevice *d, id<MTLCommandBuffer> cb) {
    if (d->passSamples && d->passSamplesCb == (__bridge void *)cb) return d->passSamples;
    static atomic_flag warned = ATOMIC_FLAG_INIT;
    MTLCounterSampleBufferDescriptor *desc = [MTLCounterSampleBufferDescriptor new];
    desc.counterSet = PM_OBJ(id<MTLCounterSet>, d->profileCounterSet);
    desc.storageMode = MTLStorageModeShared;
    desc.sampleCount = (NSUInteger)PM_PASS_MAX * 4;
    NSError *error = nil;
    id<MTLCounterSampleBuffer> buffer = [DEV_MTL(d) newCounterSampleBufferWithDescriptor:desc error:&error];
    PMPassSamples *ps = buffer ? calloc(1, sizeof(PMPassSamples)) : NULL;
    if (!ps) {
        if (!atomic_flag_test_and_set(&warned)) NSLog(@"Pure Metal: pass timing could not create a counter sample buffer (%@); passes go untimed", error.localizedDescription);
        atomic_fetch_add(&d->passTimingDropped, 1);
        return NULL;
    }
    ps->buffer = pm_retain(buffer);
    pthread_mutex_lock(&d->passLock);
    ps->epoch = d->passEpoch;
    ps->shaderBench = d->shaderBenchRecording;
    if (ps->shaderBench) d->shaderBenchPending++;
    pthread_mutex_unlock(&d->passLock);
    pm_release(d->passSamplesCb);
    d->passSamplesCb = pm_retain(cb);
    d->passSamples = ps;
    atomic_fetch_add(&d->handlers, 1);
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        @autoreleasepool {
            pass_time_resolve(d, ps, done.status == MTLCommandBufferStatusCompleted);
            atomic_fetch_sub(&d->handlers, 1);
        }
    }];
    return ps;
}

// Index of the entry for "label WxH[+d]" (render thread only inserts); the last entry collects overflow.
static int pass_time_key(PMDevice *d, const char *label, int width, int height, bool depth) {
    char name[72];
    char clean[48];
    const char *src = label && label[0] ? label : "pass";
    size_t n = 0;
    for (; src[n] && n < sizeof(clean) - 1; n++) {
        unsigned char c = (unsigned char)src[n];
        clean[n] = c < 32 || c == 127 || c == '|' ? '_' : (char)c;
    }
    clean[n] = 0;
    // Stable shader keys and a reserve for them when ordinary render pass sizes fill the table.
    bool shader = shader_pass_label(clean);
    if (shader) snprintf(name, sizeof(name), "%s", clean);
    else snprintf(name, sizeof(name), "%s %dx%d%s", clean, width, height, depth ? "+d" : "");
    int count = atomic_load(&d->passKeyCount);
    for (int i = 0; i < count; i++) if (strcmp(d->passKeys[i].name, name) == 0) return i;
    int limit = shader ? PM_TIMING_OVERFLOW : PM_PASS_KEYS - 33;
    if (count < limit) {
        snprintf(d->passKeys[count].name, sizeof(d->passKeys[count].name), "%s", name);
        atomic_store(&d->passKeyCount, count + 1);
        return count;
    }
    return PM_TIMING_OVERFLOW;
}

// Attaches this encoder's four stage-boundary samples to `rp`. Returns whether a sample slot was taken; if the encoder then fails
// to open, call pass_time_undo.
static bool pass_time_begin(PMDevice *d, id<MTLCommandBuffer> cb, MTLRenderPassDescriptor *rp, const char *label, int width, int height,
                            bool depth) {
    PMPassSamples *ps = cb ? pass_samples_for(d, cb) : NULL;
    if (!ps) {
        if (label) shader_bench_missing(d, label);
        return false;
    }
    if (ps->used >= PM_PASS_MAX) {
        atomic_fetch_add(&d->passTimingDropped, 1);
        if (label) shader_bench_missing(d, label);
        return false;
    }
    int slot = ps->used++;
    ps->key[slot] = (uint16_t)pass_time_key(d, label, width, height, depth);
    MTLRenderPassSampleBufferAttachmentDescriptor *a = rp.sampleBufferAttachments[0];
    a.sampleBuffer = PM_OBJ(id<MTLCounterSampleBuffer>, ps->buffer);
    NSUInteger base = (NSUInteger)slot * 4;
    a.startOfVertexSampleIndex = base;
    a.endOfVertexSampleIndex = base + 1;
    a.startOfFragmentSampleIndex = base + 2;
    a.endOfFragmentSampleIndex = base + 3;
    return true;
}

static void pass_time_undo(PMDevice *d) {
    if (d->passSamples && d->passSamples->used > 0) d->passSamples->used--;
}

// Writes "name\tcount\tvertexNs\tfragmentNs\tspanNs" lines for the keys seen since the last call and resets them. Returns the length.
// Each key is read and zeroed whole under the lock, so a count is never reported without its durations.
PM_EXPORT int pm_take_pass_timing(PMDevice *d, char *out, int cap) {
    int n = 0, count = atomic_load(&d->passKeyCount);
    pthread_mutex_lock(&d->passLock);
    for (int i = 0; i <= count; i++) {
        PMPassKey *k = &d->passKeys[i < count ? i : PM_TIMING_OVERFLOW];
        if (!k->count) continue;
        int w = snprintf(out + n, (size_t)(cap - n), "%s\t%llu\t%llu\t%llu\t%llu\n", k->name, (unsigned long long)k->count,
                         (unsigned long long)k->vertexNs, (unsigned long long)k->fragmentNs, (unsigned long long)k->spanNs);
        if (w < 0 || n + w >= cap) break; // no room: the entry stays for the next call
        n += w;
        k->count = k->vertexNs = k->fragmentNs = k->spanNs = 0;
    }
    pthread_mutex_unlock(&d->passLock);
    return n;
}

// Starts a new measurement: drops the totals and the dropped/partial counts, and makes command buffers recorded so far (the warm-up,
// still in flight) count for nothing when they complete. Call from the render thread, between frames.
PM_EXPORT void pm_pass_timing_reset(PMDevice *d) {
    pthread_mutex_lock(&d->passLock);
    d->passEpoch++;
    int count = atomic_load(&d->passKeyCount);
    for (int i = 0; i <= count; i++) {
        PMPassKey *k = &d->passKeys[i < count ? i : PM_TIMING_OVERFLOW];
        k->count = k->vertexNs = k->fragmentNs = k->spanNs = 0;
    }
    pthread_mutex_unlock(&d->passLock);
    atomic_store(&d->passTimingDropped, 0);
    atomic_store(&d->passTimingPartial, 0);
    d->passSamples = NULL; // a command buffer open across the reset gets a fresh set (and epoch) for its later passes
}

// which: 0 passes with no usable timestamps (or no sample buffer), 1 passes with only one of the vertex/fragment pairs usable.
PM_EXPORT uint64_t pm_take_pass_timing_dropped(PMDevice *d, int which) {
    return which == 1 ? atomic_exchange(&d->passTimingPartial, 0) : atomic_exchange(&d->passTimingDropped, 0);
}

// Arm/disarm at frame boundaries. Disarming leaves in-flight samples eligible; the drain reports when
// both the pass samples and the submit feedback are finished. A new window cannot overwrite pending data.
PM_EXPORT int pm_shader_bench_capture(PMDevice *d, int enabled) {
    if (!d || !d->passTiming) return 0;
    if (!enabled) {
        d->shaderBenchRecording = false;
        return 1;
    }
    pthread_mutex_lock(&d->passLock);
    if (!d->shaderBenchRows) d->shaderBenchRows = calloc(PM_SHADER_BENCH_ROWS, sizeof(PMShaderBenchRow));
    bool ok = d->shaderBenchRows && !d->shaderBenchPending && !d->shaderBenchCount;
    if (ok) {
        d->shaderBenchRecording = true;
        d->shaderBenchOverflow = false;
        d->shaderBenchMissing = false;
    }
    pthread_mutex_unlock(&d->passLock);
    return ok;
}

// A one-byte header is '0' when there are no pending callbacks or unread rows, otherwise '1'.
PM_EXPORT int pm_take_shader_bench(PMDevice *d, char *out, int cap) {
    pthread_mutex_lock(&d->passLock);
    if (d->shaderBenchOverflow || d->shaderBenchMissing) {
        int failure = d->shaderBenchOverflow ? -1 : -2;
        pthread_mutex_unlock(&d->passLock);
        return failure;
    }
    int length = 2;
    unsigned i = 0;
    for (; i < d->shaderBenchCount; i++) {
        PMShaderBenchRow row = d->shaderBenchRows[i];
        const char *label = row.key == PM_BENCH_FRAME ? "Frame GPU"
            : row.key == PM_BENCH_SHADERS ? "Shaders total" : d->passKeys[row.key].name;
        int n = snprintf(out + length, (size_t)(cap - length), "%s\t%llu\n", label, (unsigned long long)row.ns);
        if (n < 0 || n >= cap - length) break;
        length += n;
    }
    d->shaderBenchCount -= i;
    if (d->shaderBenchCount) {
        memmove(d->shaderBenchRows, d->shaderBenchRows + i, d->shaderBenchCount * sizeof(PMShaderBenchRow));
    }
    out[0] = d->shaderBenchPending || d->shaderBenchCount ? '1' : '0';
    out[1] = '\n';
    pthread_mutex_unlock(&d->passLock);
    return length;
}

PM_EXPORT int pm_probe_enable(PMDevice *d, const char *source) {
    @autoreleasepool {
        if (d->probeQuery) return 1;
        NSError *error = nil;
        id<MTLLibrary> lib = pm_new_library(d, [NSString stringWithUTF8String:source], nil, &error);
        if (!lib) return 0;
        id<MTLComputePipelineState> read = pm_new_compute_pipeline(d, lib, @"readDepth", &error);
        id<MTLComputePipelineState> reduce = pm_new_compute_pipeline(d, lib, @"reduceDepth", &error);
        id<MTLComputePipelineState> query = pm_new_compute_pipeline(d, lib, @"queryDepth", &error);
        if (!read || !reduce || !query) return 0;
        d->probeRead = pm_retain(read); d->probeReduce = pm_retain(reduce); d->probeQuery = pm_retain(query);
        return 1;
    }
}
PM_EXPORT uint64_t pm_take_probe_stat(PMDevice *d, int which) {
    return which >= 0 && which < 6 ? atomic_exchange(&d->probeStats[which], 0) : 0;
}
PM_EXPORT void pm_take_probe_stats(PMDevice *d, uint64_t *out) {
    // A completed probe is one observation; never split its query/hidden/span fields across JFR events.
    pthread_mutex_lock(&d->lock);
    for (unsigned i=0;i<6;i++) out[i]=atomic_exchange(&d->probeStats[i],0);
    pthread_mutex_unlock(&d->lock);
}
PM_EXPORT int pm_pass_probe_queries(PMDevice *d, const PMProbeQuery *queries, int count, int reverse) {
    if (!d->probeQuery || !d->render || !d->passDepth || count <= 0) return 0;
    id<MTLTexture> depth = PM_OBJ(id<MTLTexture>, d->passDepth);
    if (depth.textureType != MTLTextureType2D || depth.sampleCount != 1 || depth.pixelFormat != MTLPixelFormatDepth32Float
            || !(depth.usage & MTLTextureUsageShaderRead) || depth.storageMode == MTLStorageModeMemoryless
            || depth.width > 16384 || depth.height > 16384 || depth.width * depth.height > 16777216
            || depth.width != (NSUInteger)d->passWidth || depth.height != (NSUInteger)d->passHeight) return 0;
    unsigned accepted = d->probeSampledSubmit ? 0 : MIN((unsigned)count, 4096 - d->probeCount);
    if (d->probeCount && d->probeReverse != (uint32_t)(reverse != 0)) accepted=0;
    if (accepted && !d->probeCount) d->probeReverse=reverse != 0;
    memcpy(d->probeQueries + d->probeCount, queries, accepted * sizeof(PMProbeQuery));
    d->probeCount += accepted;
    atomic_fetch_add(&d->probeStats[2], (unsigned)count - accepted);
    return (int)accepted;
}
static id<MTLComputeCommandEncoder> probe_encoder(id<MTLCommandBuffer> cb, id<MTLCounterSampleBuffer> samples, NSUInteger start, NSUInteger end) {
    MTLComputePassDescriptor *pd = [MTLComputePassDescriptor new];
    if (samples) {
        pd.sampleBufferAttachments[0].sampleBuffer = samples;
        pd.sampleBufferAttachments[0].startOfEncoderSampleIndex = start;
        pd.sampleBufferAttachments[0].endOfEncoderSampleIndex = end;
    }
    return [cb computeCommandEncoderWithDescriptor:pd];
}

// Hands out a free pooled slot sized for this depth target, or NULL when every slot still belongs to a submit in flight. A slot is
// only picked while nothing on the GPU can touch it (busy is cleared by probe_finish), so its buffers are rewritten safely. The
// pyramid is recreated when the target size changed; the query and result buffers never change size.
static PMProbeSlot *probe_slot(PMDevice *d, uint32_t width, uint32_t height, uint32_t total) {
    for (int i = 0; i < PM_PROBE_SLOTS; i++) {
        PMProbeSlot *s = &d->probeSlots[i];
        if (atomic_load(&s->busy)) continue;
        if (!s->queries) {
            id<MTLBuffer> q = [DEV_MTL(d) newBufferWithLength:4096 * sizeof(PMProbeQuery) options:MTLResourceStorageModeShared];
            id<MTLBuffer> r = [DEV_MTL(d) newBufferWithLength:4096 * 4 options:MTLResourceStorageModeShared];
            if (!q || !r) return NULL;
            q.label = @"Pure Metal probe queries";
            r.label = @"Pure Metal probe results";
            s->queries = pm_retain(q);
            s->results = pm_retain(r);
        }
        if (!s->pyramid || s->width != width || s->height != height) {
            id<MTLBuffer> p = [DEV_MTL(d) newBufferWithLength:total * 4 options:MTLResourceStorageModePrivate];
            if (!p) return NULL;
            p.label = @"Pure Metal probe pyramid";
            pm_release(s->pyramid);
            s->pyramid = pm_retain(p);
            s->width = width;
            s->height = height;
        }
        if (!s->samples && d->profileCounterSet && !d->m4
                && [DEV_MTL(d) supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary]) {
            MTLCounterSampleBufferDescriptor *sd = [MTLCounterSampleBufferDescriptor new];
            sd.counterSet = PM_OBJ(id<MTLCounterSet>, d->profileCounterSet);
            sd.sampleCount = 2;
            sd.storageMode = MTLStorageModeShared;
            id<MTLCounterSampleBuffer> samples = [DEV_MTL(d) newCounterSampleBufferWithDescriptor:sd error:nil];
            if (samples) s->samples = pm_retain(samples);
        }
        atomic_store(&s->busy, 1);
        return s;
    }
    return NULL;
}

// The submit that carried the slot has finished on the GPU (ok) or failed: publish one observation and free the slot.
static void probe_finish(PMDevice *d, PMProbeSlot *s, bool ok) {
    if (!s) return;
    unsigned count = s->count;
    if (ok) {
        uint64_t hidden = 0, ns = 0, valid = 0;
        const uint32_t *values = PM_OBJ(id<MTLBuffer>, s->results).contents;
        for (unsigned i = 0; i < count; i++) hidden += values[i] != 0;
        if (s->samples) {
            NSData *resolved = [PM_OBJ(id<MTLCounterSampleBuffer>, s->samples) resolveCounterRange:NSMakeRange(0, 2)];
            if (resolved.length >= 2 * sizeof(MTLCounterResultTimestamp)) {
                const MTLCounterResultTimestamp *ticks = resolved.bytes;
                if (ticks[0].timestamp != MTLCounterErrorValue && ticks[1].timestamp != MTLCounterErrorValue
                        && ticks[0].timestamp > 0 && ticks[1].timestamp > ticks[0].timestamp) {
                    ns = ticks[1].timestamp - ticks[0].timestamp;
                    valid = 1;
                }
            }
        }
        pthread_mutex_lock(&d->lock);
        atomic_fetch_add(&d->probeStats[0], count);
        atomic_fetch_add(&d->probeStats[1], hidden);
        atomic_fetch_add(&d->probeStats[4], 1);
        atomic_fetch_add(&d->probeStats[3], ns);
        atomic_fetch_add(&d->probeStats[5], valid);
        pthread_mutex_unlock(&d->lock);
    } else {
        atomic_fetch_add(&d->probeStats[2], count);
    }
    atomic_store(&s->busy, 0);
}

static void encode_probe(PMDevice *d, void *depthPtr) {
    unsigned count = d->probeCount;
    if (!count) return;
    d->probeCount = 0;
    id<MTLTexture> depth = PM_OBJ(id<MTLTexture>, depthPtr);
    typedef struct { uint32_t width,height,count,levels,offsets[16],widths[16]; } Config;
    typedef struct { uint32_t source,destination,width,height,sourceWidth,sourceHeight; } Level;
    Config c = {.width=(uint32_t)depth.width,.height=(uint32_t)depth.height,.count=count,.levels=1};
    uint32_t width=c.width,height=c.height,total=width*height;c.widths[0]=width;
    while (width>1 || height>1) {
        width=(width+1)/2;height=(height+1)/2;
        c.offsets[c.levels]=total;c.widths[c.levels++]=width;total+=width*height;
    }
    PMProbeSlot *slot = probe_slot(d, c.width, c.height, total);
    if (!slot) { atomic_fetch_add(&d->probeStats[2],count);return; }
    slot->count = count;
    id<MTLBuffer> pyramid=PM_OBJ(id<MTLBuffer>,slot->pyramid),queries=PM_OBJ(id<MTLBuffer>,slot->queries),results=PM_OBJ(id<MTLBuffer>,slot->results);
    memcpy(queries.contents, d->probeQueries, count * sizeof(PMProbeQuery));
    id<MTLCommandBuffer> cb=PM_OBJ(id<MTLCommandBuffer>,d->cb);
    PM_IF_M4(d) {
        // One tracked compute encoder. The depth attachment was written by the pass that just ended (a write the tracker knows from
        // m4_attachment), so the first dispatch waits for it; the dispatches that follow depend on each other through the pyramid, which
        // only this encoder touches, so those are ordered by barriers inside it.
        id<MTL4ComputeCommandEncoder> e = m4_compute_encoder(d, (id<MTL4CommandBuffer>)cb, true, true, "compute probe");
        if (e) {
            if (!d->m4FullBarriers) m4_use(d, e, tex_key(depth), MTLStageDispatch, true, false, "probe depth");
            [e setArgumentTable:PM_OBJ(id<MTL4ArgumentTable>, d->m4Table)];
            #define PROBE_BARRIER() [e barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice]
            [e setComputePipelineState:PM_OBJ(id<MTLComputePipelineState>,d->probeRead)];
            m4_table_texture(d, 0, depth);
            m4_set_buffer(d, 0, pyramid, 0);
            m4_set_bytes(d, 1, &d->probeReverse, sizeof(d->probeReverse));
            [e dispatchThreads:MTLSizeMake(c.width,c.height,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
            width=c.width;height=c.height;
            for (uint32_t level=1;level<c.levels;level++) {
                Level l={c.offsets[level-1],c.offsets[level],(width+1)/2,(height+1)/2,width,height};
                PROBE_BARRIER();
                [e setComputePipelineState:PM_OBJ(id<MTLComputePipelineState>,d->probeReduce)];
                m4_set_buffer(d, 0, pyramid, 0);
                m4_set_bytes(d, 1, &l, sizeof(l));
                [e dispatchThreads:MTLSizeMake(l.width,l.height,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
                width=l.width;height=l.height;
            }
            PROBE_BARRIER();
            #undef PROBE_BARRIER
            [e setComputePipelineState:PM_OBJ(id<MTLComputePipelineState>,d->probeQuery)];
            m4_set_buffer(d, 0, pyramid, 0);
            m4_set_buffer(d, 1, queries, 0);
            m4_set_buffer(d, 2, results, 0);
            m4_set_bytes(d, 3, &c, sizeof(c));
            [e dispatchThreads:MTLSizeMake(count,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
            [e endEncoding];
        }
        if (!e) { atomic_store(&slot->busy, 0); atomic_fetch_add(&d->probeStats[2],count);return; }
        d->probeSampledSubmit=true;
        d->probeCur=slot;
        return;
    }
    {
        id<MTLCounterSampleBuffer> samples=slot->samples ? PM_OBJ(id<MTLCounterSampleBuffer>,slot->samples) : nil;
        id<MTLComputeCommandEncoder> e=probe_encoder(cb,samples,0,MTLCounterDontSample);
        [e setComputePipelineState:PM_OBJ(id<MTLComputePipelineState>,d->probeRead)];
        [e setTexture:depth atIndex:0];[e setBuffer:pyramid offset:0 atIndex:0];
        [e setBytes:&d->probeReverse length:sizeof(d->probeReverse) atIndex:1];
        [e dispatchThreads:MTLSizeMake(c.width,c.height,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];[e endEncoding];
        width=c.width;height=c.height;
        for (uint32_t level=1;level<c.levels;level++) {
            Level l={c.offsets[level-1],c.offsets[level],(width+1)/2,(height+1)/2,width,height};
            e=probe_encoder(cb,nil,0,0);[e setComputePipelineState:PM_OBJ(id<MTLComputePipelineState>,d->probeReduce)];
            [e setBuffer:pyramid offset:0 atIndex:0];[e setBytes:&l length:sizeof(l) atIndex:1];
            [e dispatchThreads:MTLSizeMake(l.width,l.height,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];[e endEncoding];
            width=l.width;height=l.height;
        }
        e=probe_encoder(cb,samples,MTLCounterDontSample,1);[e setComputePipelineState:PM_OBJ(id<MTLComputePipelineState>,d->probeQuery)];
        [e setBuffer:pyramid offset:0 atIndex:0];[e setBuffer:queries offset:0 atIndex:1];[e setBuffer:results offset:0 atIndex:2];
        [e setBytes:&c length:sizeof(c) atIndex:3];
        [e dispatchThreads:MTLSizeMake(count,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];[e endEncoding];
    }
    d->probeSampledSubmit=true;
    d->probeCur=slot;
}


/** NSProcessInfo.thermalState for Battery Saver: 0 nominal, 1 fair, 2 serious, 3 critical. A plain property read. */
PM_EXPORT int pm_power_state(void) {
    @autoreleasepool {
        return (int)[NSProcessInfo processInfo].thermalState & 3;
    }
}

/** Number of non-efficiency cores (e.g. Super + Performance) via hw.perflevelN, falling back to perflevel0. */
PM_EXPORT int pm_perf_core_count(void) {
    int32_t levels = 0;
    size_t size = sizeof(levels);
    if (sysctlbyname("hw.nperflevels", &levels, &size, NULL, 0) == 0 && levels > 0) {
        int total = 0;
        for (int i = 0; i < levels && i < 8; i++) {
            char nameKey[32], cpuKey[40], name[64];
            snprintf(nameKey, sizeof(nameKey), "hw.perflevel%d.name", i);
            size_t nameSize = sizeof(name);
            if (sysctlbyname(nameKey, name, &nameSize, NULL, 0) == 0 && strncmp(name, "Efficiency", 10) == 0) {
                continue;
            }
            snprintf(cpuKey, sizeof(cpuKey), "hw.perflevel%d.logicalcpu", i);
            int32_t count = 0;
            size_t countSize = sizeof(count);
            if (sysctlbyname(cpuKey, &count, &countSize, NULL, 0) == 0 && count > 0) {
                total += (int)count;
            }
        }
        if (total > 0) {
            return total;
        }
    }
    int32_t count = 0;
    size = sizeof(count);
    if (sysctlbyname("hw.perflevel0.logicalcpu", &count, &size, NULL, 0) == 0 && count > 0) {
        return (int)count;
    }
    return 0;
}

/** Sets the calling thread's macOS QoS class (0=default, 1=utility, 2=user-initiated, 3=user-interactive). Returns 0 on success. */
PM_EXPORT int pm_set_thread_qos(int level) {
    qos_class_t qos;
    switch (level) {
        case 1: qos = QOS_CLASS_UTILITY; break;
        case 2: qos = QOS_CLASS_USER_INITIATED; break;
        case 3: qos = QOS_CLASS_USER_INTERACTIVE; break;
        default: qos = QOS_CLASS_DEFAULT; break;
    }
    return pthread_set_qos_class_self_np(qos, 0);
}

PM_EXPORT int pm_device_check(char *nameOut, int cap) {
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) { pm_copy_string(@"no Metal device", nameOut, cap); return 0; }
        pm_copy_string(device.name, nameOut, cap);
        if (![device supportsFamily:MTLGPUFamilyApple7]) return 0;
        return 1;
    }
}

PM_EXPORT PMDevice *pm_device_create(int debugLabels, int metal4) {
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) return NULL;
        PMDevice *d = calloc(1, sizeof(PMDevice));
        if (!d) return NULL;
        const char *fold = getenv("PUREMETAL_DEPTH_CLEAR_FOLD");
        // On by default (exactly equal output, one fewer pass break per depth clear); PUREMETAL_DEPTH_CLEAR_FOLD=0 turns it off.
        d->foldDepthClears = !(fold && strcmp(fold, "0") == 0);
        const char *foldUp = getenv("PUREMETAL_UPSCALE_FOLD");
        d->foldUpscale = !(foldUp && strcmp(foldUp, "0") == 0);
        // On by default; -Dpuremetal.m4Pipelines=false builds pipelines on Metal 3 while keeping Metal 4 command encoding.
        d->m4Pipelines = true;
        // -Dpuremetal.m4BarrierLog starts its window at PM_M4_LOG_SKIP unless -Dpuremetal.m4BarrierLogSkip moves it (option 10).
        d->m4LogSkip = PM_M4_LOG_SKIP;
        id<MTLCommandQueue> queue = d ? [device newCommandQueueWithMaxCommandBufferCount:64] : nil;
        if (!queue) { free(d); return NULL; }
        d->device = pm_retain(device);
        d->queue = pm_retain(queue);
        d->debugLabels = debugLabels;
        pthread_mutex_init(&d->lock, NULL);
        pthread_mutex_init(&d->passLock, NULL);
        strcpy(d->passKeys[PM_TIMING_OVERFLOW].name, "(more passes)");
        pthread_mutex_init(&d->compilerLock, NULL);
        pthread_cond_init(&d->cond, NULL);
        atomic_store(&d->completed, 0);
        memset(d->doneMark, 0, sizeof(d->doneMark));
        atomic_store(&d->m4Done, 0);
        memset(d->m4DoneMark, 0, sizeof(d->m4DoneMark));
        if (metal4) {
            NSString *why = @"needs macOS 26 or newer";
            if (@available(macOS 26.0, *)) {
                why = nil;
                m4_setup(d, device, &why);
            }
            if (!d->m4) snprintf(d->m4Reason, sizeof(d->m4Reason), "%s", why ? why.UTF8String : "setup failed");
        }
        return d;
    }
}

// Runtime switches for the in-client A/B bench: 0 = depth clear fold, 1 = Metal 4 full barriers, 2 = Metal 4 fence at every frame
// start, 3 = Metal 4 completion from the frame's shared-event timeline, 4 = Metal 4 early uploads in their own command buffer,
// 5 = Metal 4 barriers that name only the stages that touch the resource (also enables 6), 6 = Metal 4 early-upload copies tracked like
// the frame's and committed together with the frame, 7 = Metal 4 pipeline compile path (0 = build libraries and pipelines on Metal 3 instead),
// 8 = Metal 4 render pass tile size, 9 = Metal 4 barrier/fence dump for N frames (diagnostics only, 0 = off),
// 10 = first frame that dump covers (diagnostics only, default PM_M4_LOG_SKIP)
// (set once at startup, before any frame).
PM_EXPORT void pm_set_option(PMDevice *d, int which, int value) {
    if (which == 0) d->foldDepthClears = value != 0;
    if (which == 1) d->m4FullBarriers = value != 0;
    if (which == 2) d->m4FrameFence = value != 0;
    if (which == 3) d->m4EventCompletion = value != 0;
    if (which == 4) d->m4EarlyUploads = value != 0;
    if (which == 5) d->m4PreciseBarriers = value != 0;
    if (which == 6) d->m4TrackedUploads = value != 0;
    if (which == 7) d->m4Pipelines = value != 0;
    if (which == 9) d->m4BarrierLog = value > 0 ? value : 0;
    if (which == 10) d->m4LogSkip = value > 0 ? (uint64_t)value : 0;
    if (which == 8) {
        // Metal reports no supported tile sizes, so only the documented ones are taken; anything else is ignored and logged once.
        if (value <= 0) {
            d->m4TileSize = 0;
        } else if (value == 16 || value == 32 || value == 64) {
            d->m4TileSize = (uint32_t)value;
        } else if (!d->m4TileWarned) {
            d->m4TileWarned = true;
            @autoreleasepool {
                NSLog(@"Pure Metal: ignoring -Dpuremetal.m4TileSize=%d (valid: 16, 32, 64)", value);
            }
        }
    }
}

PM_EXPORT void pm_device_name(PMDevice *d, char *out, int cap) {
    @autoreleasepool {
        pm_copy_string(DEV_MTL(d).name, out, cap);
    }
}
PM_EXPORT uint64_t pm_device_max_buffer_length(PMDevice *d) { return DEV_MTL(d).maxBufferLength; }
PM_EXPORT uint64_t pm_device_working_set(PMDevice *d) { return DEV_MTL(d).recommendedMaxWorkingSetSize; }
PM_EXPORT void pm_device_last_error(PMDevice *d, char *out, int cap) {
    if (!out || cap <= 0) return;
    pthread_mutex_lock(&d->lock);
    strncpy(out, d->error, (size_t)cap - 1);
    out[cap - 1] = 0;
    pthread_mutex_unlock(&d->lock);
}
PM_EXPORT int pm_device_failed(PMDevice *d) { return atomic_load(&d->failed); }

PM_EXPORT void pm_release(void *obj) {
    @autoreleasepool {
        if (!obj) return;
        if (g_m4Device && m4_released(obj)) return;
        CFRelease(obj);
    }
}

PM_EXPORT void pm_set_label(void *obj, const char *label) {
    @autoreleasepool {
        if (!obj || !label) return;
        id o = PM_OBJ(id, obj);
        if ([o respondsToSelector:@selector(setLabel:)]) [o setLabel:[NSString stringWithUTF8String:label]];
    }
}

static BOOL has_depth_aspect(MTLPixelFormat f) {
    return f == MTLPixelFormatDepth32Float || f == MTLPixelFormatDepth16Unorm || f == MTLPixelFormatDepth32Float_Stencil8;
}

static BOOL is_stencil_format(MTLPixelFormat f) {
    return f == MTLPixelFormatDepth32Float_Stencil8 || f == MTLPixelFormatStencil8;
}

// Depth/stencil store actions are left Unknown when a pass begins and decided here, when the pass ends.
static void set_depth_store(PMDevice *d, id<MTLRenderCommandEncoder> e, void *depth, MTLStoreAction action) {
    if (!depth) return;
    id<MTLTexture> t = PM_OBJ(id<MTLTexture>, depth);
    BOOL hasDepth = has_depth_aspect(t.pixelFormat);
    BOOL hasStencil = is_stencil_format(t.pixelFormat);
    if (hasDepth) [e setDepthStoreAction:action];
    // Never discard stencil when only depth is disposable (e.g. upscale/present); preserve stencil independently.
    if (hasStencil) [e setStencilStoreAction:MTLStoreActionStore];
    if (action == MTLStoreActionDontCare && hasDepth && !hasStencil) d->stats[5] -= t.allocatedSize;
}

static void set_color_store(PMDevice *d, id<MTLRenderCommandEncoder> e, void **colors, uint32_t discard) {
    for (NSUInteger i = 0; i < PM_MAX_COLOR; i++) {
        if (!colors[i]) continue;
        MTLStoreAction action = (discard & (1u << i)) ? MTLStoreActionDontCare : MTLStoreActionStore;
        [e setColorStoreAction:action atIndex:i];
        if (action == MTLStoreActionDontCare) d->stats[5] -= PM_OBJ(id<MTLTexture>, colors[i]).allocatedSize;
    }
}

static const char *trace_action(int a, int load) {
    if (load) return a == MTLLoadActionLoad ? "Load" : a == MTLLoadActionClear ? "Clear" : "DontCare";
    return a == MTLStoreActionStore ? "Store" : a == MTLStoreActionDontCare ? "DontCare" : a == MTLStoreActionUnknown ? "Unknown" : "Other";
}

static const char *trace_format(unsigned f) {
    switch (f) {
        case MTLPixelFormatBGRA8Unorm: return "BGRA8";
        case MTLPixelFormatBGRA8Unorm_sRGB: return "BGRA8s";
        case MTLPixelFormatRGBA8Unorm: return "RGBA8";
        case MTLPixelFormatRGBA8Unorm_sRGB: return "RGBA8s";
        case MTLPixelFormatRGBA16Float: return "RGBA16F";
        case MTLPixelFormatRGB10A2Unorm: return "RGB10A2";
        case MTLPixelFormatR8Unorm: return "R8";
        case MTLPixelFormatDepth32Float: return "D32";
        case MTLPixelFormatDepth32Float_Stencil8: return "D32S8";
        default: return "fmt?";
    }
}

static void trace_attachment(PMPassTrace *t, int kind, int idx, id<MTLTexture> tex, int load) {
    if (t->count >= PM_MAX_COLOR + 1) return;
    PMPassTraceAtt *a = &t->att[t->count++];
    a->kind = kind;
    a->idx = idx;
    a->format = (unsigned)tex.pixelFormat;
    a->width = (unsigned)tex.width;
    a->height = (unsigned)tex.height;
    a->bytes = tex.allocatedSize;
    a->load = load;
    a->name[0] = 0;
    if (tex.label) snprintf(a->name, sizeof(a->name), "%s", tex.label.UTF8String);
}

// Called when the parked encoder ends, with the store actions just applied.
static void trace_finish(PMDevice *d, uint32_t colorDiscard, MTLStoreAction depthStore) {
    if (!d->traceOn) return;
    PMPassTrace *t = &d->traceParked;
    if (!t->label[0]) return;
    char key[768];
    int n = snprintf(key, sizeof(key), "%s %dx%d%s", t->label, t->width, t->height, t->merged ? " (merged)" : "");
    for (int i = 0; i < t->count && n < (int)sizeof(key) - 200; i++) {
        PMPassTraceAtt *a = &t->att[i];
        int store = a->kind == 0 ? ((colorDiscard & (1u << a->idx)) ? MTLStoreActionDontCare : MTLStoreActionStore) : (int)depthStore;
        char id[4] = { a->kind ? 'D' : 'C', a->kind ? 0 : (char)('0' + a->idx), 0, 0 };
        n += snprintf(key + n, sizeof(key) - (size_t)n, " | %s %s %s %ux%u %.1fMB load=%s store=%s",
                      id, a->name[0] ? a->name : "-", trace_format(a->format), a->width, a->height, (double)a->bytes / 1e6,
                      trace_action(a->load, 1), trace_action(store, 0));
    }
    for (int i = 0; i < d->traceCount; i++) {
        if (strcmp(d->trace[i].key, key) == 0) { d->trace[i].count++; return; }
    }
    if (d->traceCount < PM_TRACE_ENTRIES) {
        snprintf(d->trace[d->traceCount].key, sizeof(d->trace[0].key), "%s", key);
        d->trace[d->traceCount++].count = 1;
    }
}

// Drains the per-pass trace as "count<TAB>key" lines. The first call turns tracing on.
PM_EXPORT int pm_take_pass_trace(PMDevice *d, char *out, int cap) {
    d->traceOn = 1;
    int n = 0;
    for (int i = 0; i < d->traceCount; i++) {
        int w = snprintf(out + n, (size_t)(cap - n), "%llu\t%s\n", (unsigned long long)d->trace[i].count, d->trace[i].key);
        if (w < 0 || n + w >= cap) break;
        n += w;
    }
    d->traceCount = 0;
    return n;
}

static void end_parked_actions(PMDevice *d, MTLStoreAction depthStore, uint32_t colorDiscard) {
    if (d->parked) {
        // The physical encoder ends here, so this is where its timestamp span closes: every logical pass merged into it is inside
        // that span. -Dpuremetal.profile only; nothing is written otherwise.
        PM_IF_M4(d) m4_ts_render_close(d, (id<MTL4RenderCommandEncoder>)PM_OBJ(id<MTLRenderCommandEncoder>, d->parked));
        // The opt-in probe reads depth after this encoder. Preserve it even if the next pass would clear it.
        if (d->probeCount) depthStore = MTLStoreActionStore;
        set_color_store(d, PM_OBJ(id<MTLRenderCommandEncoder>, d->parked), d->parkedColors, colorDiscard);
        set_depth_store(d, PM_OBJ(id<MTLRenderCommandEncoder>, d->parked), d->parkedDepth, depthStore);
        trace_finish(d, colorDiscard, d->parkedDepth ? depthStore : MTLStoreActionDontCare);
        // -Dpuremetal.m4PreciseBarriers: the fragment writes this encoder made to resources vertex shaders read are published
        // here, as this encoder ends, so a later pass's vertex work is ordered behind them without waiting for the queue.
        PM_IF_M4(d) m4_publish_fragment_writes(d, (id<MTL4CommandEncoder>)PM_OBJ(id<MTLRenderCommandEncoder>, d->parked), "pass end");
        [PM_OBJ(id<MTLRenderCommandEncoder>, d->parked) endEncoding];
        pm_release(d->parked);
        d->parked = NULL;
        encode_probe(d, d->parkedDepth);
    }
}

static void end_parked_store(PMDevice *d, MTLStoreAction depthStore) { end_parked_actions(d, depthStore, 0); }

static void end_parked(PMDevice *d) { end_parked_store(d, MTLStoreActionStore); }

static id<MTLCommandBuffer> new_cb(PMDevice *d, bool upload) {
    PM_IF_M4(d) return (id)m4_begin_cb(d, upload);
    return [PM_OBJ(id<MTLCommandQueue>, d->queue) commandBuffer];
}

static void set_error(PMDevice *d, NSString *msg);

static id<MTLCommandBuffer> raw_cb(PMDevice *d) {
    if (!d->cb) {
        id<MTLCommandBuffer> cb = new_cb(d, false);
        if (!cb && atomic_exchange(&d->cbWarned, 1) == 0) {
            // Nothing for this submit can be recorded without a command buffer. Metal 4 fails for a known reason (no allocator), but
            // Metal 3's would otherwise be invisible: a nil buffer looks exactly like an empty submit to pm_submit, which then has to
            // settle the index itself. Say so once, and leave an existing (more specific) error in place.
            NSLog(@"Pure Metal: could not create a frame command buffer; this submit records nothing");
            if (!atomic_load(&d->failed)) set_error(d, @"could not create a frame command buffer");
        }
        d->cb = pm_retain(cb);
        PM_ENC_COUNT(PM_ENC_CBS_CREATED, 1);
    }
    return PM_OBJ(id<MTLCommandBuffer>, d->cb);
}

static BOOL is_depth_format(MTLPixelFormat f) {
    return f == MTLPixelFormatDepth32Float || f == MTLPixelFormatDepth16Unorm || f == MTLPixelFormatDepth32Float_Stencil8;
}

// Encodes a clear of one level/slice as its own pass.
static void encode_clear(PMDevice *d, id<MTLTexture> t, NSUInteger level, NSUInteger slice, const float *color, double depth) {
    MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
    if (is_depth_format(t.pixelFormat)) {
        rp.depthAttachment.texture = t;
        rp.depthAttachment.level = level;
        rp.depthAttachment.slice = slice;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        rp.depthAttachment.clearDepth = depth;
        if (t.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
            rp.stencilAttachment.texture = t;
            rp.stencilAttachment.level = level;
            rp.stencilAttachment.slice = slice;
            // Preserve stencil when clearing depth (matches Vulkan's VK_IMAGE_ASPECT_DEPTH_BIT).
            rp.stencilAttachment.loadAction = MTLLoadActionLoad;
            rp.stencilAttachment.storeAction = MTLStoreActionStore;
        }
    } else {
        rp.colorAttachments[0].texture = t;
        rp.colorAttachments[0].level = level;
        rp.colorAttachments[0].slice = slice;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(color[0], color[1], color[2], color[3]);
    }
    id<MTLCommandBuffer> cb = raw_cb(d);
    bool timed = !d->m4 && d->passTiming && pass_time_begin(d, cb, rp, "clear", (int)t.width, (int)t.height, is_depth_format(t.pixelFormat));
    int m4Key = d->m4 && d->passTiming ? pass_time_key(d, "clear", (int)t.width, (int)t.height, is_depth_format(t.pixelFormat)) : -1;
    id<MTLCounterSampleBuffer> samples = d->passTiming ? nil : profile_render(d, rp);
    id<MTLRenderCommandEncoder> encoder = new_render_encoder_kind(d, cb, rp, 1, "clear", m4Key);
    if (!encoder && timed) pass_time_undo(d);
    if (encoder) {
        PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
        profile_completion(d, cb, samples, true);
        if (m4Key >= 0) { PM_IF_M4(d) m4_ts_render_close(d, (id<MTL4RenderCommandEncoder>)encoder); }
        [encoder endEncoding];
    }
}

static void drop_backdrop(PMDevice *d) {
    pm_release(d->bgDst);
    pm_release(d->bgSrc);
    d->bgDst = d->bgSrc = NULL;
    d->bgZeroAlpha = false;
    d->bgResolve = false;
}

static void drop_clear(PMDevice *d, int i) {
    pm_release(d->clears[i].texture);
    d->clears[i] = d->clears[--d->clearCount];
}

static void flush_backdrop(PMDevice *d);

// Encodes every pending clear, in the order they were requested.
static void flush_clears(PMDevice *d) {
    flush_backdrop(d);
    for (int i = 0; i < d->clearCount; i++) {
        PMPendingClear *c = &d->clears[i];
        encode_clear(d, PM_OBJ(id<MTLTexture>, c->texture), 0, 0, c->color, c->depth);
        pm_release(c->texture);
    }
    d->clearCount = 0;
}

// Attachments are views; a pending clear is keyed by the texture they view. Only single-level 2D textures are
// deferred, so any view of one covers all of it.
static void *root_texture(void *texture) {
    id<MTLTexture> t = PM_OBJ(id<MTLTexture>, texture);
    return t.parentTexture ? (__bridge void *)t.parentTexture : texture;
}

static int find_clear(PMDevice *d, void *texture) {
    texture = root_texture(texture);
    for (int i = 0; i < d->clearCount; i++) {
        if (d->clears[i].texture == texture) return i;
    }
    return -1;
}

// Everything that records into the command buffer goes through here, which keeps encoder order correct.
static id<MTLCommandBuffer> current_cb(PMDevice *d) {
    end_parked(d);
    flush_clears(d);
    return raw_cb(d);
}

static void end_blit(PMDevice *d) {
    if (d->blit) {
        [PM_OBJ(id<MTLBlitCommandEncoder>, d->blit) endEncoding];
        pm_release(d->blit);
        d->blit = NULL;
        d->blitHaz.count = 0;
    }
}

static id<MTLBlitCommandEncoder> new_blit_encoder(PMDevice *d, id<MTLCommandBuffer> cb, MTLBlitPassDescriptor *bp, bool upload) {
    PM_IF_M4(d) {
        // Metal 4 copies run on the compute encoder. The frame's copies are always tracked; the early-upload ones only with
        // -Dpuremetal.m4TrackedUploads or -Dpuremetal.m4PreciseBarriers (they otherwise wait for the whole queue, which serializes
        // consecutive frames).
        if (upload) return (id)m4_upload_encoder(d, (id<MTL4CommandBuffer>)cb, m4_uploads_tracked(d));
        return (id)m4_compute_encoder(d, (id<MTL4CommandBuffer>)cb, true, true, "blit");
    }
    return bp ? [cb blitCommandEncoderWithDescriptor:bp] : [cb blitCommandEncoder];
}

// Returns nil (and sets the device error) when no encoder can be created; callers must skip their copy.
static id<MTLBlitCommandEncoder> blit_encoder(PMDevice *d, int kind) {
    if (!d->blit) {
        bool wasParked = d->parked != NULL;
        id<MTLCommandBuffer> cb = current_cb(d);
        id<MTLCounterSampleBuffer> samples = profile_buffer(d, 2);
        MTLBlitPassDescriptor *bp = nil;
        if (samples) {
            bp = [MTLBlitPassDescriptor blitPassDescriptor];
            bp.sampleBufferAttachments[0].sampleBuffer = samples;
            bp.sampleBufferAttachments[0].startOfEncoderSampleIndex = 0;
            bp.sampleBufferAttachments[0].endOfEncoderSampleIndex = 1;
        }
        id<MTLBlitCommandEncoder> enc = cb ? new_blit_encoder(d, cb, bp, false) : nil;
        if (!enc) { set_error(d, @"could not create a blit command encoder"); return nil; }
        atomic_fetch_add(&d->encCounts[2], 1);
        profile_completion(d, cb, samples, false);
        d->stats[2]++;
        PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
        if (wasParked) { d->stats[3]++; d->stats[7 + kind]++; }
        d->blit = pm_retain(enc);
    }
    return PM_OBJ(id<MTLBlitCommandEncoder>, d->blit);
}

static void set_error(PMDevice *d, NSString *msg) {
    pthread_mutex_lock(&d->lock);
    pm_copy_string(msg, d->error, sizeof(d->error));
    pthread_mutex_unlock(&d->lock);
    atomic_store(&d->failed, 1);
}

// Commits `cb`; finished(start, end, failure) runs when the GPU is done with it (failure is the error text, nil on success).
static void commit_cb(PMDevice *d, id<MTLCommandBuffer> cb, void (^finished)(CFTimeInterval, CFTimeInterval, NSString *)) {
    PM_IF_M4(d) {
        m4_commit(d, (id<MTL4CommandBuffer>)cb, finished);
        return;
    }
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        @autoreleasepool {
            finished(done.GPUStartTime, done.GPUEndTime,
                     done.status == MTLCommandBufferStatusError ? (done.error ? done.error.localizedDescription : @"unknown GPU error") : nil);
        }
    }];
    [cb commit];
}

static void gpu_failed(PMDevice *d, NSString *failure) {
    pthread_mutex_lock(&d->lock);
    pm_copy_string(failure, d->error, sizeof(d->error));
    pthread_mutex_unlock(&d->lock);
    atomic_store(&d->failed, 1);
}

// Ends the early-upload encoder so its command buffer can be committed, and leaves that buffer in d->uploadCb for the caller. False
// when this frame recorded no early uploads.
static bool end_uploads(PMDevice *d) {
    if (!d->uploadCb) return false;
    PM_IF_M4(d) {
        bool orderedAll = false;
        if (d->m4UploadOrderAll) {
            // The tracker had no room for an upload's written resource, so order every later encoder on the queue behind this
            // buffer (a producer barrier: what the upload copied is visible to the frame's encoders).
            [PM_OBJ(id<MTL4ComputeCommandEncoder>, d->uploadBlit)
                barrierAfterStages:MTLStageBlit beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
            PM_ENC_COUNT(PM_ENC_BARRIERS, 1);
            if (d->m4BarrierLog) {
                // Logged in the barrier's own order: the upload's blit work finishes first, then the queue stages it holds back.
                m4_log_barrier(d, PM_OBJ(id<MTL4CommandEncoder>, d->uploadBlit), "producer", "end_uploads", "upload buffer",
                               NULL, MTLStageBlit, MTLStageAll, true);
            }
            d->m4UploadOrderAll = false;
            orderedAll = true;
        }
        // -Dpuremetal.m4PreciseBarriers: what these copies wrote is published to every render and dispatch stage here, at the
        // producer, instead of every later reader of an uploaded resource waiting for all the queue's blit work itself.
        if (d->m4PreciseBarriers) {
            uint32_t published = m4_publish_upload_writes(d, orderedAll);
            if (published && !orderedAll) {
                [PM_OBJ(id<MTL4ComputeCommandEncoder>, d->uploadBlit)
                    barrierAfterStages:(MTLStages)published
                     beforeQueueStages:MTLStageVertex | MTLStageFragment | MTLStageDispatch
                  visibilityOptions:MTL4VisibilityOptionDevice];
                PM_ENC_COUNT(PM_ENC_BARRIERS, 1);
                if (d->m4BarrierLog) {
                    m4_log_barrier(d, PM_OBJ(id<MTL4CommandEncoder>, d->uploadBlit), "producer", "end_uploads",
                                   "uploaded writes", NULL, (MTLStages)published,
                                   MTLStageVertex | MTLStageFragment | MTLStageDispatch, false);
                }
            }
        }
    }
    [PM_OBJ(id<MTLBlitCommandEncoder>, d->uploadBlit) endEncoding];
    pm_release(d->uploadBlit);
    d->uploadBlit = NULL;
    d->uploadHaz.count = 0;
    return true;
}

// --- Frame-level timestamp query pools (F3 GPU timer & Tracy calibration) ---

static void pm_query_pool_retain(PMQueryPool *p) {
    atomic_fetch_add_explicit(&p->refs, 1, memory_order_relaxed);
}

static void pm_query_pool_release(PMQueryPool *p) {
    if (!p) return;
    if (atomic_fetch_sub_explicit(&p->refs, 1, memory_order_acq_rel) == 1) {
        pthread_mutex_destroy(&p->lock);
        free(p->slots);
        free(p);
    }
}

PM_EXPORT void *pm_query_pool_create(int size) {
    if (size <= 0 || size > (1 << 20)) return NULL;
    PMQueryPool *p = calloc(1, sizeof(PMQueryPool));
    if (!p) return NULL;
    p->slots = calloc((size_t)size, sizeof(PMQuerySlot));
    if (!p->slots) { free(p); return NULL; }
    p->size = size;
    atomic_init(&p->refs, 1);
    pthread_mutex_init(&p->lock, NULL);
    return p;
}

PM_EXPORT void pm_query_pool_destroy(void *pool) {
    PMQueryPool *p = (PMQueryPool *)pool;
    if (!p) return;
    pthread_mutex_lock(&p->lock);
    p->closed = true;
    pthread_mutex_unlock(&p->lock);
    pm_query_pool_release(p);
}

PM_EXPORT int64_t pm_query_read(void *pool, int index) {
    PMQueryPool *p = (PMQueryPool *)pool;
    if (!p || index < 0 || index >= p->size) return -1;
    int64_t result = -1;
    pthread_mutex_lock(&p->lock);
    if (!p->closed && p->slots[index].ready) {
        result = (int64_t)p->slots[index].valueNs;
    }
    pthread_mutex_unlock(&p->lock);
    return result;
}

PM_EXPORT void pm_query_read_range(void *pool, int index, int count, int64_t *out) {
    if (!out || count <= 0) return;
    PMQueryPool *p = (PMQueryPool *)pool;
    if (!p || index < 0 || count > p->size - index) {
        for (int i = 0; i < count; i++) out[i] = -1;
        return;
    }
    pthread_mutex_lock(&p->lock);
    if (p->closed) {
        for (int i = 0; i < count; i++) out[i] = -1;
    } else {
        for (int i = 0; i < count; i++) {
            PMQuerySlot *s = &p->slots[index + i];
            out[i] = s->ready ? (int64_t)s->valueNs : -1;
        }
    }
    pthread_mutex_unlock(&p->lock);
}

PM_EXPORT uint64_t pm_sample_gpu_timestamp_ns(PMDevice *d) {
    if (!d) return 0;
    @autoreleasepool {
        id<MTLDevice> dev = DEV_MTL(d);
        if (![dev respondsToSelector:@selector(sampleTimestamps:gpuTimestamp:)]) return 0;
        MTLTimestamp cpuTs = 0, gpuTs = 0;
        [dev sampleTimestamps:&cpuTs gpuTimestamp:&gpuTs];
        if (gpuTs == 0) return 0;
        // Apple Silicon macOS 14+ returns nanoseconds; guard against raw Mach ticks if a driver reports unscaled ticks.
        uint64_t machTicks = mach_absolute_time();
        uint64_t machNs = pm_ticks_ns(machTicks);
        if (cpuTs > 0 && machTicks > 0 && machNs > 0) {
            uint64_t diffNs = cpuTs > machNs ? cpuTs - machNs : machNs - cpuTs;
            uint64_t diffTicks = cpuTs > machTicks ? cpuTs - machTicks : machTicks - cpuTs;
            if (diffTicks < diffNs) {
                return d->m4 ? m4_ticks_ns(d, gpuTs) : pm_ticks_ns(gpuTs);
            }
        }
        return (uint64_t)gpuTs;
    }
}

API_AVAILABLE(macos(26.0))
static bool m4_q_ensure_heaps(PMDevice *d) {
    if (d->m4QHeap[0]) return true;
    if (d->m4QInitFailed) return false;
    for (int i = 0; i < PM_M4_FRAMES; i++) {
        MTL4CounterHeapDescriptor *hd = [MTL4CounterHeapDescriptor new];
        hd.type = MTL4CounterHeapTypeTimestamp;
        hd.count = PM_M4_Q_ENTRIES;
        NSError *error = nil;
        id<MTL4CounterHeap> heap = [DEV_MTL(d) newCounterHeapWithDescriptor:hd error:&error];
        if (!heap) {
            for (int j = 0; j < i; j++) { pm_release(d->m4QHeap[j]); d->m4QHeap[j] = NULL; }
            d->m4QInitFailed = true;
            return false;
        }
        heap.label = [NSString stringWithFormat:@"Pure Metal query %d", i];
        d->m4QHeap[i] = pm_retain(heap);
    }
    return true;
}

API_AVAILABLE(macos(26.0))
static NSData *m4_q_resolve(PMDevice *d, int slot, int used) {
    if (slot < 0 || used <= 0 || !d->m4QHeap[slot]) return nil;
    NSData *data = [PM_OBJ(id<MTL4CounterHeap>, d->m4QHeap[slot]) resolveCounterRange:NSMakeRange(0, (NSUInteger)used)];
    if (!data || data.length < (NSUInteger)used * sizeof(MTL4TimestampHeapEntry)) return nil;
    return data;
}

API_AVAILABLE(macos(26.0))
static uint64_t m4_q_entry_ns(PMDevice *d, NSData *data, int idx) {
    if (!data || idx < 0) return 0;
    const MTL4TimestampHeapEntry *entries = data.bytes;
    uint64_t ticks = entries[idx].timestamp;
    return ticks ? m4_ticks_ns(d, ticks) : 0;
}

API_AVAILABLE(macos(26.0))
static void m4_q_invalidate_and_free_slot(PMDevice *d, int slot, int used) {
    if (slot < 0) return;
    if (used > 0 && d->m4QHeap[slot]) {
        [PM_OBJ(id<MTL4CounterHeap>, d->m4QHeap[slot]) invalidateCounterRange:NSMakeRange(0, (NSUInteger)used)];
    }
    atomic_store(&d->m4QBusy[slot], 0);
}

static void query_batch_release(PMQueryBatch *batch) {
    if (!batch) return;
    if (atomic_fetch_sub_explicit(&batch->refs, 1, memory_order_acq_rel) == 1) {
        pthread_mutex_destroy(&batch->lock);
        free(batch->items);
        free(batch);
    }
}

static PMQueryBatch *query_batch_take(PMDevice *d, uint64_t frame, bool hasCb) {
    int slot = (int)(frame % PM_M4_FRAMES);
    int m4Used = (d->m4 && hasCb) ? d->m4QUsed[slot] : 0;
    if (d->m4 && hasCb) d->m4QUsed[slot] = 0;
    if (d->pendingQueryCount <= 0 && m4Used <= 0) return NULL;
    PMQueryBatch *batch = calloc(1, sizeof(PMQueryBatch));
    if (!batch) {
        for (int i = 0; i < d->pendingQueryCount; i++) pm_query_pool_release(d->pendingQueries[i].pool);
        free(d->pendingQueries);
        d->pendingQueries = NULL;
        d->pendingQueryCount = 0;
        d->pendingQueryCap = 0;
        return NULL;
    }
    atomic_init(&batch->refs, 1);
    pthread_mutex_init(&batch->lock, NULL);
    batch->items = d->pendingQueries;
    batch->count = d->pendingQueryCount;
    d->pendingQueries = NULL;
    d->pendingQueryCount = 0;
    d->pendingQueryCap = 0;
    if (d->m4 && hasCb && m4Used > 0) {
        batch->m4Slot = slot;
        batch->m4Used = m4Used;
        bool allM4 = batch->count > 0;
        for (int i = 0; i < batch->count; i++) {
            if (batch->items[i].m4HeapIndex < 0) { allM4 = false; break; }
        }
        batch->allM4 = allM4;
        atomic_store(&d->m4QBusy[slot], 1);
    } else {
        batch->m4Slot = -1;
        batch->m4Used = 0;
        batch->allM4 = false;
    }
    return batch;
}

static void query_batch_finish(PMDevice *d, PMQueryBatch *batch, CFTimeInterval start, CFTimeInterval end, bool failed, bool allowFallback) {
    if (!batch) return;
    pthread_mutex_lock(&batch->lock);
    if (batch->done) {
        pthread_mutex_unlock(&batch->lock);
        return;
    }
    NSData *m4Data = nil;
    int m4Slot = batch->m4Slot;
    int m4Used = batch->m4Used;
    PM_IF_M4(d) {
        if (!failed && m4Slot >= 0 && m4Used > 0) {
            m4Data = m4_q_resolve(d, m4Slot, m4Used);
        }
    }
    if (!allowFallback) {
        // Shared-event early path: only commit if every item resolved cleanly from the Metal 4 counter heap.
        bool allResolved = false;
        PM_IF_M4(d) {
            if (m4Data && batch->count > 0) {
                allResolved = true;
                for (int i = 0; i < batch->count; i++) {
                    int idx = batch->items[i].m4HeapIndex;
                    if (idx < 0 || idx >= m4Used || m4_q_entry_ns(d, m4Data, idx) == 0) {
                        allResolved = false;
                        break;
                    }
                }
            }
        }
        if (!allResolved) {
            pthread_mutex_unlock(&batch->lock);
            return;
        }
    }
    uint64_t startNs = pm_sec_ns(start);
    uint64_t endNs = pm_sec_ns(end);
    if (endNs < startNs) endNs = startNs;
    if (!failed && startNs == 0) {
        uint64_t now = pm_now_ns();
        startNs = now;
        endNs = now;
    }
    for (int i = 0; i < batch->count; i++) {
        PMPendingQuery *q = &batch->items[i];
        PMQueryPool *p = q->pool;
        if (!failed) {
            uint64_t ts = 0;
            PM_IF_M4(d) {
                if (m4Data && q->m4HeapIndex >= 0 && q->m4HeapIndex < m4Used) {
                    ts = m4_q_entry_ns(d, m4Data, q->m4HeapIndex);
                }
            }
            if (ts == 0) {
                ts = q->isEnd ? endNs : startNs;
            }
            if (ts > 0) {
                pthread_mutex_lock(&p->lock);
                if (!p->closed && q->index < (uint32_t)p->size && p->slots[q->index].gen == q->gen) {
                    p->slots[q->index].valueNs = ts;
                    p->slots[q->index].ready = 1;
                }
                pthread_mutex_unlock(&p->lock);
            }
        }
        pm_query_pool_release(p);
    }
    PM_IF_M4(d) {
        m4_q_invalidate_and_free_slot(d, m4Slot, m4Used);
    }
    batch->done = true;
    pthread_mutex_unlock(&batch->lock);
}

// Returns 1 if recorded (or pool is closed), 0 if recording capacity/allocation failed (leaving slot state unchanged).
PM_EXPORT int pm_query_write(PMDevice *d, void *pool, int index, int inRenderPass) {
    PMQueryPool *p = (PMQueryPool *)pool;
    if (!d || !p || index < 0 || index >= p->size) return 0;
    @autoreleasepool {
        // Reserve pending-list capacity BEFORE bumping slot generation or writing into a Metal 4 counter heap.
        if (d->pendingQueryCount >= PM_QUERY_PENDING_MAX) return 0;
        if (d->pendingQueryCount == d->pendingQueryCap) {
            int newCap = d->pendingQueryCap ? d->pendingQueryCap * 2 : 16;
            if (newCap > PM_QUERY_PENDING_MAX) newCap = PM_QUERY_PENDING_MAX;
            PMPendingQuery *grown = realloc(d->pendingQueries, (size_t)newCap * sizeof(PMPendingQuery));
            if (!grown) return 0;
            d->pendingQueries = grown;
            d->pendingQueryCap = newCap;
        }

        pthread_mutex_lock(&p->lock);
        if (p->closed) {
            pthread_mutex_unlock(&p->lock);
            return 1;
        }
        uint64_t gen = ++p->slots[index].gen;
        p->slots[index].ready = 0;
        p->slots[index].valueNs = 0;
        pthread_mutex_unlock(&p->lock);

        bool hasWork = (d->cb != NULL) || (d->uploadCb != NULL) || (d->render != NULL) || (d->parked != NULL)
            || (d->blit != NULL) || (d->clearCount > 0) || (d->bgDst != NULL);
        // On Metal 3, animated-texture/chunk uploads during tick() can open blit/uploadCb before TimerQuery.beginProfile()
        // runs. Treat the first pre-render query of a submit as the start timestamp so begin/end don't collapse to GPUEndTime.
        uint8_t isEnd = (inRenderPass || (hasWork && (d->pendingQueryCount > 0 || d->frameRendered))) ? 1 : 0;
        int32_t m4HeapIndex = -1;

        PM_IF_M4(d) {
            if (m4_q_ensure_heaps(d)) {
                if (inRenderPass && d->render) {
                    int slot = (int)(d->m4Seq % PM_M4_FRAMES);
                    if (d->m4QUsed[slot] < PM_M4_Q_ENTRIES) {
                        int qIdx = d->m4QUsed[slot]++;
                        [PM_OBJ(id<MTL4RenderCommandEncoder>, d->render)
                            writeTimestampWithGranularity:MTL4TimestampGranularityPrecise
                                               afterStage:MTLRenderStageFragment
                                                 intoHeap:PM_OBJ(id<MTL4CounterHeap>, d->m4QHeap[slot])
                                                  atIndex:(NSUInteger)qIdx];
                        m4HeapIndex = qIdx;
                    }
                } else if (!inRenderPass) {
                    // Close open blit/parked encoders so the command-buffer timestamp orders strictly after prior GPU work.
                    end_parked(d);
                    end_blit(d);
                    id<MTLCommandBuffer> cb = current_cb(d);
                    if (cb) {
                        int slot = (int)(d->m4Seq % PM_M4_FRAMES);
                        if (d->m4QUsed[slot] < PM_M4_Q_ENTRIES) {
                            int qIdx = d->m4QUsed[slot]++;
                            [(id<MTL4CommandBuffer>)cb writeTimestampIntoHeap:PM_OBJ(id<MTL4CounterHeap>, d->m4QHeap[slot])
                                                                      atIndex:(NSUInteger)qIdx];
                            m4HeapIndex = qIdx;
                        }
                    }
                }
            }
        }

        pm_query_pool_retain(p);
        d->pendingQueries[d->pendingQueryCount++] = (PMPendingQuery){
            .pool = p,
            .index = (uint32_t)index,
            .gen = gen,
            .isEnd = isEnd,
            .m4HeapIndex = m4HeapIndex,
        };
        return 1;
    }
}

// Commits the early-upload command buffer on its own and releases it. With -Dpuremetal.m4TrackedUploads the frame commits it together
// with its own command buffer instead (m4_commit_buffers in pm_submit), so this path is then only taken by a frame that recorded nothing.
// `index` is the submit that only carries these uploads, marked finished when they are (0 when a frame's commit covers them).
static void commit_upload_cb(PMDevice *d, uint64_t index, PMQueryBatch *queries) {
    id<MTLCommandBuffer> ucb = PM_OBJ(id<MTLCommandBuffer>, d->uploadCb);
    atomic_fetch_add(&d->handlers, 1);
    commit_cb(d, ucb, ^(CFTimeInterval start, CFTimeInterval end, NSString *failure) {
        query_batch_finish(d, queries, start, end, failure != nil, true);
        query_batch_release(queries);
        CFTimeInterval gpu = end - start;
        if (gpu > 0) {
            atomic_fetch_add(&d->uploadGpuNs, (uint64_t)(gpu * 1e9));
            atomic_fetch_add(&d->uploadGpuCommands, 1);
        }
        if (failure) gpu_failed(d, failure);
        if (index != 0) {
            pthread_mutex_lock(&d->lock);
            submit_finished(d, index);
            pthread_cond_broadcast(&d->cond);
            pthread_mutex_unlock(&d->lock);
        }
        atomic_fetch_sub(&d->handlers, 1);
    });
    PM_ENC_COUNT(PM_ENC_CBS_COMMITTED, 1);
    PM_IF_M4(d) {
        // Without tracked uploads the frame's command buffer may hold no encoder (and so no barrier) to order it behind the uploads;
        // its completion must still prove they finished, because it is what frees their staging memory and allocator. The tracked
        // path does not need the event: both buffers are in one commit, and the frame's completion covers the uploads.
        if (!m4_uploads_tracked(d)) {
            d->m4UploadWait = ++d->m4EventValue;
            [PM_OBJ(id<MTL4CommandQueue>, d->m4Queue) signalEvent:PM_OBJ(id<MTLEvent>, d->m4Event) value:d->m4UploadWait];
        }
    }
    pm_release(d->uploadCb);
    d->uploadCb = NULL;
}

// Ends and commits the early-upload command buffer; the frame's is committed after it.
static void commit_uploads(PMDevice *d) {
    if (!end_uploads(d)) return;
    commit_upload_cb(d, 0, NULL);
}

PM_EXPORT void pm_submit(PMDevice *d, uint64_t index) {
    PM_ENC_SCOPE(PM_ENC_SUBMIT);
    d->recSubmit = index;
    @autoreleasepool {
        end_blit(d);
        // -Dpuremetal.m4TrackedUploads: the uploads go into the frame's own commit, ahead of its command buffer, instead of a commit of
        // their own that the frame waits for. A queue signal runs after everything committed before it, so that wait only ended once
        // the previous frame had finished on the GPU and consecutive frames could not overlap.
        bool paired = false;
        PM_IF_M4(d) paired = m4_uploads_tracked(d);
        // The early-upload encoder ends here, but its command buffer is not committed yet: the frame's command buffer is allocated
        // first, because whether it exists decides which commit owns this submit's index. Only the commit carrying the work may report
        // the index finished, or Java could recycle staging and source memory the GPU is still reading.
        bool uploads = end_uploads(d);
        id<MTLCommandBuffer> ucb = paired && uploads ? PM_OBJ(id<MTLCommandBuffer>, d->uploadCb) : NULL;
        id<MTLCommandBuffer> cb = current_cb(d);
        uint64_t frame = d->m4Seq;
        PMQueryBatch *queries = query_batch_take(d, frame, cb != nil);
        bool capture = cb && d->shaderBenchRecording && d->frameRendered;
        if (capture) {
            pthread_mutex_lock(&d->passLock);
            d->shaderBenchPending++;
            pthread_mutex_unlock(&d->passLock);
        }
        d->frameRendered = false;
        if (!cb) {
            // No frame command buffer to carry this submit's index, so its completion comes from whatever did run. Uploads committed
            // for this index were already sent to the GPU (unpaired: they are their own commit), so their callback has to mark it; only
            // a submit that committed nothing at all is finished right here. Without this the prefix would stall on the gap and every
            // later pm_wait would time out.
            if (uploads) {
                commit_upload_cb(d, index, queries);
            } else {
                query_batch_finish(d, queries, 0.0, 0.0, false, true);
                query_batch_release(queries);
                pthread_mutex_lock(&d->lock);
                submit_finished(d, index);
                pthread_cond_broadcast(&d->cond);
                pthread_mutex_unlock(&d->lock);
            }
            return;
        }
        // Unpaired uploads are a commit of their own, and commit order is execution order on the queue: they land ahead of the frame, so
        // the frame's completion covers them (index 0) instead of the uploads carrying this index.
        if (!paired && uploads) commit_upload_cb(d, 0, NULL);
        atomic_fetch_add(&d->handlers, 1);
        trace_ev(5, (int64_t)index, 0, 0);
        PMProbeSlot *probe = d->probeCur; // this submit's probe buffers are free again once its commit has finished
        d->probeCur = NULL;
        PM_IF_M4(d) {
            // No encoder is open any more: close the last pass timestamp span on the GPU timeline before the buffer ends, and hold
            // this slot until the feedback has resolved its heap (-Dpuremetal.profile only).
            m4_ts_span_close(d, (id<MTL4CommandBuffer>)cb);
            if (d->m4Profile && d->m4Ts[frame % PM_M4_FRAMES].used > 0) {
                atomic_store(&d->m4TsBusy[frame % PM_M4_FRAMES], 1);
            }
        }
        PM_IF_M4(d) {
            if (d->m4UploadWait) {
                [PM_OBJ(id<MTL4CommandQueue>, d->m4Queue) waitForEvent:PM_OBJ(id<MTLEvent>, d->m4Event) value:d->m4UploadWait];
                d->m4UploadWait = 0;
            }
        }
        void (^finished)(CFTimeInterval, CFTimeInterval, NSString *) = ^(CFTimeInterval start, CFTimeInterval end, NSString *failure) {
            trace_ev(4, (int64_t)index, (int64_t)pm_sec_ns(start), (int64_t)pm_sec_ns(end));
            trace_ev(15, (int64_t)index, (int64_t)frame, 0); // commit feedback arrived (Metal 4) / completion handler fired
            PM_IF_M4(d) m4_ts_finish(d, frame);
            query_batch_finish(d, queries, start, end, failure != nil, true);
            query_batch_release(queries);
            CFTimeInterval gpu = end - start;
            if (gpu > 0) {
                atomic_fetch_add(&d->gpuNs, (uint64_t)(gpu * 1e9));
                atomic_fetch_add(&d->gpuFrames, 1);
            }
            if (capture) {
                pthread_mutex_lock(&d->passLock);
                if (gpu > 0 && !failure) shader_bench_row(d, PM_BENCH_FRAME, (uint64_t)(gpu * 1e9));
                d->shaderBenchPending--;
                pthread_mutex_unlock(&d->passLock);
            }
            probe_finish(d, probe, failure == nil);
            if (failure) gpu_failed(d, failure);
            pthread_mutex_lock(&d->lock);
            // Feedback for one commit says nothing about the commits before it, so it marks only this index and lets the prefix walk
            // up what has really finished.
            submit_finished(d, index);
            // With the completion timeline the listener owns m4Done, because the shared event's value is a finished prefix. Without it
            // the feedback is all there is, and it is a prefix there too (the commit feedbacks are unordered like these).
            if (!d->m4EventCompletion || !d->m4FrameEvent) {
                done_mark(d->m4DoneMark, &d->m4Done, frame);
                done_advance(d->m4DoneMark, &d->m4Done);
            }
            pthread_cond_broadcast(&d->cond);
            pthread_mutex_unlock(&d->lock);
            atomic_fetch_sub(&d->handlers, 1);
        };
        PMQueryBatch *eventQueries = NULL;
        PM_IF_M4(d) {
            if (d->m4EventCompletion && d->m4FrameEvent && queries && queries->allM4) {
                eventQueries = queries;
                atomic_fetch_add_explicit(&eventQueries->refs, 1, memory_order_relaxed);
            }
        }
        if (ucb) {
            // One commit, the uploads first: the GPU runs them in that order, so every encoder of the frame sees the copies as earlier
            // work on the queue (its tracked barriers wait for Blit) while nothing makes the frame wait for them to finish. The frame's
            // completion is the one that frees their allocator, staging memory and deferred releases, so m4Done still only advances
            // past a frame once its uploads have run. The commit feedback covers both buffers, so the upload's GPU time is part of
            // the frame's span instead of a separate figure.
            PM_IF_M4(d) {
                m4_commit_buffers(d, (id<MTL4CommandBuffer>)ucb, (id<MTL4CommandBuffer>)cb, finished);
            }
            atomic_fetch_add(&d->uploadGpuCommands, 1);
            pm_release(d->uploadCb);
            d->uploadCb = NULL;
            PM_ENC_COUNT(PM_ENC_CBS_COMMITTED, 1);
        } else {
            commit_cb(d, cb, finished);
        }
        PM_IF_M4(d) {
            m4_flush_signals(d);
            m4_signal_frame(d, frame, index, eventQueries);
            atomic_fetch_add(&d->m4Seq, 1);
        }
        PM_ENC_COUNT(PM_ENC_CBS_COMMITTED, 1);
        pm_release(d->cb);
        d->cb = NULL;
        d->passSamples = NULL;
        pm_release(d->passSamplesCb);
        d->passSamplesCb = NULL;
        d->profileSamples = 0;
        d->probeSampledSubmit = false;
    }
}

PM_EXPORT uint64_t pm_completed(PMDevice *d) { return atomic_load(&d->completed); }

// GPU time and command buffer count since the last call (for the dev benchmark).
PM_EXPORT uint64_t pm_take_gpu_ns(PMDevice *d) { return atomic_exchange(&d->gpuNs, 0); }
PM_EXPORT uint64_t pm_take_upload_gpu_ns(PMDevice *d) { return atomic_exchange(&d->uploadGpuNs, 0); }
PM_EXPORT uint64_t pm_take_upload_gpu_commands(PMDevice *d) { return atomic_exchange(&d->uploadGpuCommands, 0); }
PM_EXPORT uint64_t pm_take_gpu_frames(PMDevice *d) { return atomic_exchange(&d->gpuFrames, 0); }
PM_EXPORT uint64_t pm_take_stat(PMDevice *d, int which) {
    // 28: fences at a frame boundary since the last call (Metal 4; the bench line that would print it per frame lives in
    // EncodeProfile, which reports the slots below). 29..34: encoders opened by kind (render, clear, frame blit, upload blit,
    // compute, present). 35, 36: nanoseconds spent blocked in the surface's frame-slot semaphore waits and how many of those
    // waits blocked at all. 37: Metal 4 timestamp samples dropped because a frame slot's heap was full.
    if (which == 28) return atomic_exchange(&d->m4FrameFences, 0);
    if (which >= 29 && which <= 34) return atomic_exchange(&d->encCounts[which - 29], 0);
    if (which == 35) return atomic_exchange(&d->surfaceWaitNs, 0);
    if (which == 36) return atomic_exchange(&d->surfaceWaitCount, 0);
    if (which == 37) return atomic_exchange(&d->m4TsDropped, 0);
    if (which == 38) return atomic_exchange(&d->drawableWaitMaxNs, 0);
    if (which == 39) return atomic_exchange(&d->layerConfigureMaxNs, 0);
    if (which >= 12) return atomic_exchange(&d->txDiagStats[which - 12], 0);
    uint64_t v = d->stats[which];
    d->stats[which] = 0;
    return v;
}

// Waits until submit `index` has completed. Returns 1 on completion, 0 on timeout.
PM_EXPORT int pm_wait(PMDevice *d, uint64_t index, int64_t timeoutNs) {
    if (atomic_load(&d->completed) >= index) return 1;
    if (timeoutNs == 0) return 0;
    struct timespec deadline;
    clock_gettime(CLOCK_REALTIME, &deadline);
    int64_t ns = timeoutNs < 0 ? (int64_t)3600 * 1000000000LL : timeoutNs;
    deadline.tv_sec += ns / 1000000000LL;
    deadline.tv_nsec += ns % 1000000000LL;
    if (deadline.tv_nsec >= 1000000000L) { deadline.tv_sec++; deadline.tv_nsec -= 1000000000L; }
    pthread_mutex_lock(&d->lock);
    int rc = 0;
    while (atomic_load(&d->completed) < index && rc == 0) rc = pthread_cond_timedwait(&d->cond, &d->lock, &deadline);
    pthread_mutex_unlock(&d->lock);
    return atomic_load(&d->completed) >= index;
}

// Shutdown recovery barrier: all previously submitted work on this queue finishes before Java frees scratch.
PM_EXPORT int pm_wait_idle(PMDevice *d) {
    @autoreleasepool {
        PM_IF_M4(d) {
            // A queue signal runs after everything committed before it.
            id<MTLSharedEvent> event = PM_OBJ(id<MTLSharedEvent>, d->m4Event);
            uint64_t value = ++d->m4EventValue;
            [PM_OBJ(id<MTL4CommandQueue>, d->m4Queue) signalEvent:event value:value];
            return [event waitUntilSignaledValue:value timeoutMS:5000] ? 1 : 0;
        }
        id<MTLCommandBuffer> marker = [PM_OBJ(id<MTLCommandQueue>, d->queue) commandBuffer];
        if (!marker) return 0;
        // Bounded so a stuck GPU cannot hang shutdown. The block captures only the semaphore, so a late signal is safe.
        dispatch_semaphore_t finished = dispatch_semaphore_create(0);
        [marker addCompletedHandler:^(id<MTLCommandBuffer> done) { dispatch_semaphore_signal(finished); }];
        [marker commit];
        if (dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) != 0) return 0;
        return marker.status == MTLCommandBufferStatusCompleted;
    }
}

PM_EXPORT void pm_device_destroy(PMDevice *d) {
    @autoreleasepool {
        end_blit(d);
        end_parked(d);
        commit_uploads(d);
        if (d->clearCount > 0 && !d->render) current_cb(d);
        if (d->render) {
            set_color_store(d, PM_OBJ(id<MTLRenderCommandEncoder>, d->render), d->passColors, 0);
            set_depth_store(d, PM_OBJ(id<MTLRenderCommandEncoder>, d->render), d->passDepth, MTLStoreActionStore);
            PM_IF_M4(d) m4_ts_render_close(d, (id<MTL4RenderCommandEncoder>)PM_OBJ(id<MTLRenderCommandEncoder>, d->render));
            PM_IF_M4(d) m4_publish_fragment_writes(d, (id<MTL4CommandEncoder>)PM_OBJ(id<MTLRenderCommandEncoder>, d->render), "device destroy");
            [PM_OBJ(id<MTLRenderCommandEncoder>, d->render) endEncoding];
            pm_release(d->render);
            d->render = NULL;
        }
        d->m4SignalCount = 0; // the surface that owned these events is already gone
        if (d->cb) {
            id<MTLCommandBuffer> cb = PM_OBJ(id<MTLCommandBuffer>, d->cb);
            if (d->m4) {
                PM_IF_M4(d) {
                    atomic_fetch_add(&d->handlers, 1);
                    m4_commit(d, (id<MTL4CommandBuffer>)cb, ^(CFTimeInterval start, CFTimeInterval end, NSString *failure) {
                        atomic_fetch_sub(&d->handlers, 1);
                    });
                }
            } else {
                // No unbounded wait here: the bounded wait on the last buffer below covers this one (same queue).
                [cb commit];
            }
            pm_release(d->cb);
            d->cb = NULL;
            d->passSamples = NULL;
            pm_release(d->passSamplesCb);
            d->passSamplesCb = NULL;
        }
        if (d->m4) {
            if (!pm_wait_idle(d)) {
                NSLog(@"Pure Metal: GPU did not go idle; leaking the device state");
                return;
            }
        } else {
            id<MTLCommandBuffer> last = [PM_OBJ(id<MTLCommandQueue>, d->queue) commandBuffer];
            if (!last) {
                NSLog(@"Pure Metal: GPU did not go idle; leaking the device state");
                return;
            }
            dispatch_semaphore_t finished = dispatch_semaphore_create(0);
            [last addCompletedHandler:^(id<MTLCommandBuffer> done) { dispatch_semaphore_signal(finished); }];
            [last commit];
            // Bounded like pm_wait_idle, so a stuck GPU cannot hang shutdown.
            if (dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) != 0) {
                NSLog(@"Pure Metal: GPU did not go idle; leaking the device state");
                return;
            }
        }
        // Completion handlers of earlier command buffers may still be running and touch this struct; wait for them,
        // and leak the struct rather than free it under one that never finishes.
        int drained = 0;
        for (int i = 0; i < 5000; i++) {
            if (atomic_load(&d->handlers) == 0) { drained = 1; break; }
            usleep(1000);
        }
        if (!drained) {
            NSLog(@"Pure Metal: GPU completion handlers did not finish; leaking the device state");
            return;
        }
        // Clears that were never flushed still retain their texture.
        for (int i = 0; i < d->clearCount; i++) pm_release(d->clears[i].texture);
        d->clearCount = 0;
        // Pending timestamp queries never submitted still retain their pool.
        for (int i = 0; i < d->pendingQueryCount; i++) pm_query_pool_release(d->pendingQueries[i].pool);
        free(d->pendingQueries);
        d->pendingQueries = NULL;
        d->pendingQueryCount = 0;
        d->pendingQueryCap = 0;
        pm_release(d->bgDst);
        pm_release(d->bgSrc);
        pm_release(d->mtl4Compiler);
        pm_release(d->upscaleDepthPipeline);
        pm_release(d->presentPipeline);
        pm_release(d->presentLibrary);
        pm_release(d->presentHdrPipeline);
        pm_release(d->presentHdrLibrary);
        pm_release(d->alphaZeroLibrary);
        for (int i = 0; i < 3; i++) {
            pm_release(d->alphaZeroPipelines[i]);
            pm_release(d->alphaZeroGradedPipelines[i]);
            pm_release(d->txAlphaClearPipelines[i]);
        }
        pm_release(d->alphaZeroDepthState);
        pm_release(d->depthClearLibrary);
        pm_release(d->depthClearPipeline);
        pm_release(d->depthClearState);
        pm_release(d->partialDepthLibrary);
        pm_release(d->partialDepthPipeline);
        pm_release(d->partialDepthState);
        pm_release(d->upscalePipeline);
        pm_release(d->upscaleSampler);
        pm_release(d->fxScaler);
        pm_release(d->fxOut);
        reset_temporal(d);
        pm_release(d->txLibrary);
        pm_release(d->txMotionPipeline);
        pm_release(d->txHandPipeline);
        pm_release(d->txHandCopyPipeline);
        pm_release(d->txCopyPipeline);
        pm_release(d->txMotionReactivePipeline);
        pm_release(d->txHandReactivePipeline);
        pm_release(d->txHandCopyReactivePipeline);
        pm_release(d->shLight);
        for (int f = 0; f < 2; f++) for (int g = 0; g < 4; g++) { pm_release(d->shLightPipeline[f][g]); d->shLightPipeline[f][g] = NULL; }
        pm_release(d->shLightLibrary);
        for (int f = 0; f < 2; f++) for (int df = 0; df < 2; df++) { pm_release(d->shSkyLightDepthPipe[f][df]); d->shSkyLightDepthPipe[f][df] = NULL; }
        for (int f = 0; f < 2; f++) for (int l = 0; l < 5; l++) for (int s = 0; s < 16; s++) { pm_release(d->shSkyFastPipe[f][l][s]); d->shSkyFastPipe[f][l][s] = NULL; }
        for (int i = 0; i < 8; i++) { pm_release(d->shSkyLut[i]); d->shSkyLut[i] = NULL; d->shSkyLutSub[i] = 0; }
        pm_release(d->shSkyDsLess); pm_release(d->shSkyDsGe); pm_release(d->shSkyFastLibrary);
        d->shLight = d->shLightLibrary = d->shSkyDsLess = d->shSkyDsGe = d->shSkyFastLibrary = NULL;
        for (int f = 0; f < 2; f++) { pm_release(d->shVoxPipeline[f]); d->shVoxPipeline[f] = NULL; }
        pm_release(d->shVoxLibrary);
        d->shVoxLibrary = NULL;
        for (int f = 0; f < 80; f++) { pm_release(d->shSunPipe[f]); d->shSunPipe[f] = NULL; }
        pm_release(d->shSunLibrary);
        d->shSunLibrary = NULL;
        sun_release_textures(d);
        ao_release_textures(d);
        cloud_release_all(d);
        water_release_targets(d);
        pm_release(d->waveGrid);
        d->waveGrid = NULL;
        pm_release(d->shWaterTile);
        d->shWaterTile = NULL;
        for (int f = 0; f < 28; f++) { pm_release(d->shWaterPipe[f]); d->shWaterPipe[f] = NULL; }
        pm_release(d->shWaterDepthState);
        d->shWaterDepthState = NULL;
        pm_release(d->shWaterLibrary);
        d->shWaterLibrary = NULL;
        for (int f = 0; f < 8; f++) { pm_release(d->shCloudPipe[f]); d->shCloudPipe[f] = NULL; }
        pm_release(d->shCloudLibrary);
        d->shCloudLibrary = NULL;
        atmos_release_all(d);
        pm_release(d->shResolvePipeline);
        pm_release(d->shResolveDepthPipeline);
        pm_release(d->shResolveLibrary);
        d->shResolvePipeline = d->shResolveDepthPipeline = d->shResolveLibrary = NULL;
        for (int wd = 0; wd < 2; wd++) for (int sp = 0; sp < 16; sp++) { pm_release(d->shGradeFastPipe[wd][sp]); d->shGradeFastPipe[wd][sp] = NULL; }
        pm_release(d->shGradeDitherTex);
        pm_release(d->shGradeFastLib);
        d->shGradeDitherTex = d->shGradeFastLib = NULL;
        pm_release(d->profileCounterSet);
        if (d->passSamples) {
            pm_release(d->passSamples->buffer);
            free(d->passSamples);
            d->passSamples = NULL;
        }
        pm_release(d->passSamplesCb);
        pm_release(d->byteCopyPipeline);
        pm_release(d->byteMovePipeline);
        pm_release(d->probeRead);
        pm_release(d->probeReduce);
        pm_release(d->probeQuery);
        for (int i = 0; i < PM_PROBE_SLOTS; i++) {
            pm_release(d->probeSlots[i].pyramid);
            pm_release(d->probeSlots[i].queries);
            pm_release(d->probeSlots[i].results);
            pm_release(d->probeSlots[i].samples);
        }
        PM_IF_M4(d) m4_teardown(d);
        pm_release(d->queue);
        pm_release(d->device);
        pthread_mutex_destroy(&d->lock);
        free(d->shaderBenchRows);
        pthread_mutex_destroy(&d->passLock);
        pthread_mutex_destroy(&d->compilerLock);
        pthread_cond_destroy(&d->cond);
        free(d);
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Resources.

PM_EXPORT void *pm_buffer_create(PMDevice *d, uint64_t size) {
    @autoreleasepool {
        id<MTLBuffer> b = [DEV_MTL(d) newBufferWithLength:(size ? size : 16) options:MTLResourceStorageModeShared];
        return pm_retain(b);
    }
}

PM_EXPORT void *pm_buffer_contents(void *buffer) {
    @autoreleasepool {
        return [PM_OBJ(id<MTLBuffer>, buffer) contents];
    }
}

// Bytes the device currently holds for every resource it has allocated (MTLDevice.currentAllocatedSize).
PM_EXPORT uint64_t pm_device_allocated_size(PMDevice *d) { return (uint64_t)DEV_MTL(d).currentAllocatedSize; }

// usage bits: 1 copy dst, 2 copy src, 4 sampled, 8 render target, 16 cubemap.
PM_EXPORT void *pm_texture_create(PMDevice *d, int format, int width, int height, int layers, int mips, int usage) {
    @autoreleasepool {
        MTLPixelFormat pf = pixel_format(format);
        if (pf == MTLPixelFormatInvalid) return NULL;
        MTLTextureDescriptor *desc = [MTLTextureDescriptor new];
        desc.pixelFormat = pf;
        desc.width = (NSUInteger)width;
        desc.height = (NSUInteger)height;
        desc.mipmapLevelCount = (NSUInteger)(mips > 0 ? mips : 1);
        desc.storageMode = MTLStorageModePrivate;
        if ((usage & 16) && layers == 6) {
            desc.textureType = MTLTextureTypeCube;
        } else if (layers > 1) {
            desc.textureType = MTLTextureType2DArray;
            desc.arrayLength = (NSUInteger)layers;
        } else {
            desc.textureType = MTLTextureType2D;
        }
        // No PixelFormatView: views keep the texture's own format, and that flag stops Apple GPUs from losslessly
        // compressing the texture (render targets especially).
        MTLTextureUsage u = MTLTextureUsageShaderRead;
        if (usage & 8) u |= MTLTextureUsageRenderTarget;
        desc.usage = u;
        return pm_retain([DEV_MTL(d) newTextureWithDescriptor:desc]);
    }
}

PM_EXPORT void *pm_texture_view(void *texture, int baseMip, int mips, int cube) {
    @autoreleasepool {
        id<MTLTexture> t = PM_OBJ(id<MTLTexture>, texture);
        MTLTextureType type = cube && t.textureType == MTLTextureTypeCube ? MTLTextureTypeCube : MTLTextureType2D;
        NSUInteger slices = type == MTLTextureTypeCube ? 6 : 1;
        if (baseMip == 0 && (NSUInteger)mips == t.mipmapLevelCount && type == t.textureType) {
            // An identical full-range view needs only its own retain, not another driver view object.
            return pm_retain(t);
        }
        id<MTLTexture> v = [t newTextureViewWithPixelFormat:t.pixelFormat textureType:type
                                                     levels:NSMakeRange((NSUInteger)baseMip, (NSUInteger)mips)
                                                     slices:NSMakeRange(0, slices)];
        return pm_retain(v);
    }
}

// Texel-buffer view of a buffer range, for UniformType.TEXEL_BUFFER.
PM_EXPORT void *pm_buffer_texture(void *buffer, uint64_t offset, uint64_t length, int format, int texelSize) {
    @autoreleasepool {
        MTLPixelFormat pf = pixel_format(format);
        if (pf == MTLPixelFormatInvalid || texelSize <= 0) return NULL;
        id<MTLBuffer> b = PM_OBJ(id<MTLBuffer>, buffer);
        NSUInteger texels = (NSUInteger)(length / (uint64_t)texelSize);
        if (!b || texels == 0 || offset > (uint64_t)b.length || length > (uint64_t)b.length - offset) return NULL;
        MTLTextureDescriptor *desc = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:pf width:texels
                                                                                 resourceOptions:b.resourceOptions
                                                                                           usage:MTLTextureUsageShaderRead];
        return pm_retain([b newTextureWithDescriptor:desc offset:(NSUInteger)offset bytesPerRow:texels * (NSUInteger)texelSize]);
    }
}

// address: 0 repeat, 1 clamp. filter: 0 nearest, 1 linear. mipFilter: 0 none, 1 nearest, 2 linear.
PM_EXPORT void *pm_sampler_create(PMDevice *d, int addressU, int addressV, int minFilter, int magFilter, int mipFilter,
                                  int maxAnisotropy, float maxLod) {
    @autoreleasepool {
        MTLSamplerDescriptor *desc = [MTLSamplerDescriptor new];
        desc.sAddressMode = addressU == 0 ? MTLSamplerAddressModeRepeat : MTLSamplerAddressModeClampToEdge;
        desc.tAddressMode = addressV == 0 ? MTLSamplerAddressModeRepeat : MTLSamplerAddressModeClampToEdge;
        desc.rAddressMode = desc.tAddressMode;
        desc.minFilter = minFilter ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        desc.magFilter = magFilter ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        desc.mipFilter = mipFilter == 0 ? MTLSamplerMipFilterNotMipmapped
                       : mipFilter == 1 ? MTLSamplerMipFilterNearest : MTLSamplerMipFilterLinear;
        desc.maxAnisotropy = (NSUInteger)(maxAnisotropy < 1 ? 1 : maxAnisotropy > 16 ? 16 : maxAnisotropy);
        desc.lodMinClamp = 0.0f;
        desc.lodMaxClamp = maxLod;
        desc.supportArgumentBuffers = d->m4 != 0; // argument tables bind samplers by resource ID
        return pm_retain([DEV_MTL(d) newSamplerStateWithDescriptor:desc]);
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Shaders and pipelines.

PM_EXPORT void *pm_library_create(PMDevice *d, const char *source, char *err, int errCap, int safeMath) {
    @autoreleasepool {
        MTLCompileOptions *opts = [MTLCompileOptions new];
        opts.languageVersion = MTLLanguageVersion3_0;
        // Keeps [[invariant]] positions bit-exact across pipelines (the frontend asks for this on Apple GPUs).
        opts.preserveInvariance = YES;
        // macOS 15 and newer: MTLMathModeRelaxed allows FMA contraction and reassociation (like MoltenVK and Apple's GL
        // driver) but keeps NaN and infinity behaviour. Safe is strict IEEE and noticeably slower on Apple GPUs.
        // Older macOS: the only switch is the legacy fastMathEnabled, which also lets the compiler assume no NaN or
        // infinity, so Pure Metal does not turn relaxed math on by default there (see FastTerrainMath).
        if (@available(macOS 15.0, *)) {
            opts.mathMode = safeMath ? MTLMathModeSafe : MTLMathModeRelaxed;
        } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            opts.fastMathEnabled = safeMath ? NO : YES;
#pragma clang diagnostic pop
        }
        NSError *error = nil;
        id<MTLLibrary> lib = pm_new_library(d, [NSString stringWithUTF8String:source], opts, &error);
        if (!lib) { pm_copy_string(error ? error.localizedDescription : @"unknown error", err, errCap); return NULL; }
        return pm_retain(lib);
    }
}

// Returns a retained MTLFunction; the function keeps its library alive, so callers may release the library.
PM_EXPORT void *pm_library_function(void *library, const char *name) {
    @autoreleasepool {
        id<MTLLibrary> lib = PM_OBJ(id<MTLLibrary>, library);
        NSString *fnName = [NSString stringWithUTF8String:name];
        id<MTLFunction> fn = [lib newFunctionWithName:fnName];
        // A function with function constants (the Shaders light pack constant in the patched terrain programs) cannot build a
        // pipeline until it is specialized, even when every constant is optional: specialize with no values, so each constant
        // takes its declared default (light packing off).
        bool needsSpec = fn && fn.functionConstantsDictionary.count > 0;
        if (needsSpec) {
            NSError *error = nil;
            id<MTLFunction> specialized = [lib newFunctionWithName:fnName constantValues:[MTLFunctionConstantValues new] error:&error];
            if (!specialized) {
                NSLog(@"Pure Metal: could not specialize %@ with default constants (%@)", fnName, error.localizedDescription);
                return NULL;
            }
            fn = specialized;
        }
        id<MTLFunction> tracked = pm_track_function(fn, lib, fnName, nil, nil);
        if (tracked && needsSpec) {
            NSMutableDictionary *info = objc_getAssociatedObject(tracked, &kFunctionInfoKey);
            info[@"spec"] = @YES;
        }
        return pm_retain(tracked);
    }
}

// Like pm_library_function, specializing one bool function constant (index, value).
PM_EXPORT void *pm_library_function_bool(void *library, const char *name, int index, int value) {
    @autoreleasepool {
        MTLFunctionConstantValues *values = [MTLFunctionConstantValues new];
        bool v = value != 0;
        [values setConstantValue:&v type:MTLDataTypeBool atIndex:(NSUInteger)index];
        NSError *error = nil;
        id<MTLLibrary> lib = PM_OBJ(id<MTLLibrary>, library);
        NSString *fnName = [NSString stringWithUTF8String:name];
        id<MTLFunction> fn = [lib newFunctionWithName:fnName constantValues:values error:&error];
        return fn ? pm_retain(pm_track_function(fn, lib, fnName, @(index), @(value))) : NULL;
    }
}

// desc layout (ints):
//  [0] topology code, [1] depth pixel format code (-1 none), [2] vertex buffer count, [3] attribute count,
//  [4] color target count, then per vertex buffer: slot, stride, stepRate (3 ints),
//  then per attribute: location, slot, offset, format (4 ints),
//  then per color target: format (-1 unused), writeMask, blendEnabled, srcColor, dstColor, colorOp,
//  srcAlpha, dstAlpha, alphaOp (9 ints).
PM_EXPORT void *pm_pipeline_create(PMDevice *d, void *vertexFn, void *fragmentFn, const int *desc, const char *label,
                                   char *err, int errCap) {
    @autoreleasepool {
        MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
        p.vertexFunction = PM_OBJ(id<MTLFunction>, vertexFn);
        p.fragmentFunction = fragmentFn ? PM_OBJ(id<MTLFunction>, fragmentFn) : nil;
        p.inputPrimitiveTopology = topology_class(desc[0]);
        if (desc[1] >= 0) {
            MTLPixelFormat df = pixel_format(desc[1]);
            if (has_depth_aspect(df)) p.depthAttachmentPixelFormat = df;
            if (is_stencil_format(df)) p.stencilAttachmentPixelFormat = df;
        }
        if (label) p.label = [NSString stringWithUTF8String:label];
        int vbCount = desc[2], attrCount = desc[3], colorCount = desc[4];
        const int *cursor = desc + 5;
        MTLVertexDescriptor *vd = [MTLVertexDescriptor vertexDescriptor];
        for (int i = 0; i < vbCount; i++, cursor += 3) {
            if (cursor[0] < 0 || PM_VERTEX_BUFFER_BASE + cursor[0] >= PM_MAX_VERTEX_SLOTS) {
                pm_copy_string([NSString stringWithFormat:@"vertex buffer index %d out of range", cursor[0]], err, errCap);
                return NULL;
            }
            MTLVertexBufferLayoutDescriptor *l = vd.layouts[(NSUInteger)(PM_VERTEX_BUFFER_BASE + cursor[0])];
            l.stride = (NSUInteger)cursor[1];
            if (cursor[2] > 0) { l.stepFunction = MTLVertexStepFunctionPerInstance; l.stepRate = (NSUInteger)cursor[2]; }
            else { l.stepFunction = MTLVertexStepFunctionPerVertex; l.stepRate = 1; }
        }
        for (int i = 0; i < attrCount; i++, cursor += 4) {
            if (cursor[0] < 0 || cursor[0] >= PM_MAX_VERTEX_SLOTS || cursor[1] < 0 || PM_VERTEX_BUFFER_BASE + cursor[1] >= PM_MAX_VERTEX_SLOTS || cursor[2] < 0) {
                pm_copy_string([NSString stringWithFormat:@"vertex attribute at location %d has an out-of-range index or offset", cursor[0]], err, errCap);
                return NULL;
            }
            if (cursor[3] < 0 || cursor[3] >= FORMAT_COUNT || VERTEX_FORMATS[cursor[3]] == MTLVertexFormatInvalid) {
                pm_copy_string([NSString stringWithFormat:@"unsupported vertex format %d at location %d", cursor[3], cursor[0]], err, errCap);
                return NULL;
            }
            MTLVertexAttributeDescriptor *a = vd.attributes[(NSUInteger)cursor[0]];
            a.bufferIndex = (NSUInteger)(PM_VERTEX_BUFFER_BASE + cursor[1]);
            a.offset = (NSUInteger)cursor[2];
            a.format = VERTEX_FORMATS[cursor[3]];
        }
        if (vbCount > 0) p.vertexDescriptor = vd;
        for (int i = 0; i < colorCount && i < PM_MAX_COLOR; i++, cursor += 9) {
            if (cursor[0] < 0) continue;
            MTLRenderPipelineColorAttachmentDescriptor *c = p.colorAttachments[(NSUInteger)i];
            c.pixelFormat = pixel_format(cursor[0]);
            MTLColorWriteMask mask = MTLColorWriteMaskNone;
            if (cursor[1] & 1) mask |= MTLColorWriteMaskRed;
            if (cursor[1] & 2) mask |= MTLColorWriteMaskGreen;
            if (cursor[1] & 4) mask |= MTLColorWriteMaskBlue;
            if (cursor[1] & 8) mask |= MTLColorWriteMaskAlpha;
            c.writeMask = mask;
            if (cursor[2]) {
                c.blendingEnabled = YES;
                c.sourceRGBBlendFactor = blend_factor(cursor[3]);
                c.destinationRGBBlendFactor = blend_factor(cursor[4]);
                c.rgbBlendOperation = blend_op(cursor[5]);
                c.sourceAlphaBlendFactor = blend_factor(cursor[6]);
                c.destinationAlphaBlendFactor = blend_factor(cursor[7]);
                c.alphaBlendOperation = blend_op(cursor[8]);
            }
        }
        NSError *error = nil;
        id<MTLRenderPipelineState> state = pm_new_render_pipeline(d, p, &error);
        if (!state) { pm_copy_string(error ? error.localizedDescription : @"unknown error", err, errCap); return NULL; }
        return pm_retain(state);
    }
}

static MTLStencilOperation stencil_op(int code) {
    static const MTLStencilOperation ops[] = {
        MTLStencilOperationKeep, MTLStencilOperationZero, MTLStencilOperationReplace,
        MTLStencilOperationIncrementClamp, MTLStencilOperationDecrementClamp, MTLStencilOperationInvert,
        MTLStencilOperationIncrementWrap, MTLStencilOperationDecrementWrap,
    };
    return (code >= 0 && code < 8) ? ops[code] : MTLStencilOperationKeep;
}

PM_EXPORT void *pm_depth_state_create(PMDevice *d, int enabled, int compare, int write) {
    @autoreleasepool {
        MTLDepthStencilDescriptor *desc = [MTLDepthStencilDescriptor new];
        desc.depthCompareFunction = enabled ? compare_fn(compare) : MTLCompareFunctionAlways;
        desc.depthWriteEnabled = enabled && write;
        return pm_retain([DEV_MTL(d) newDepthStencilStateWithDescriptor:desc]);
    }
}

PM_EXPORT void *pm_depth_stencil_state_create(PMDevice *d, int enabled, int compare, int write,
                                              int frontFail, int frontDepthFail, int frontPass, int frontCompare,
                                              int backFail, int backDepthFail, int backPass, int backCompare,
                                              int readMask, int writeMask) {
    @autoreleasepool {
        MTLDepthStencilDescriptor *desc = [MTLDepthStencilDescriptor new];
        desc.depthCompareFunction = enabled ? compare_fn(compare) : MTLCompareFunctionAlways;
        desc.depthWriteEnabled = enabled && write;
        MTLStencilDescriptor *front = [MTLStencilDescriptor new];
        front.stencilFailureOperation = stencil_op(frontFail);
        front.depthFailureOperation = stencil_op(frontDepthFail);
        front.depthStencilPassOperation = stencil_op(frontPass);
        front.stencilCompareFunction = compare_fn(frontCompare);
        front.readMask = (uint32_t)(readMask & 0xFF);
        front.writeMask = (uint32_t)(writeMask & 0xFF);
        desc.frontFaceStencil = front;
        MTLStencilDescriptor *back = [MTLStencilDescriptor new];
        back.stencilFailureOperation = stencil_op(backFail);
        back.depthFailureOperation = stencil_op(backDepthFail);
        back.depthStencilPassOperation = stencil_op(backPass);
        back.stencilCompareFunction = compare_fn(backCompare);
        back.readMask = (uint32_t)(readMask & 0xFF);
        back.writeMask = (uint32_t)(writeMask & 0xFF);
        desc.backFaceStencil = back;
        return pm_retain([DEV_MTL(d) newDepthStencilStateWithDescriptor:desc]);
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Copies (outside render passes, in call order).

static NSString *const BYTE_COPY_SHADER =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct ByteCopyParams { ulong srcOffset; ulong dstOffset; ulong size; uint stride; uint reverse; };\n"
     "kernel void pm_copy_bytes(const device uchar *src [[buffer(0)]],\n"
     "                          device uchar *dst [[buffer(1)]],\n"
     "                          constant ByteCopyParams &p [[buffer(2)]],\n"
     "                          uint gid [[thread_position_in_grid]]) {\n"
     "  for (ulong i = (ulong)gid; i < p.size; i += (ulong)p.stride) {\n"
     "    dst[p.dstOffset + i] = src[p.srcOffset + i];\n"
     "  }\n"
     "}\n"
     "// Same-buffer copy uses one read/write device buffer argument to obey MSL 5.2 non-aliasing rules.\n"
     "kernel void pm_move_bytes(device uchar *buf [[buffer(0)]],\n"
     "                          constant ByteCopyParams &p [[buffer(1)]],\n"
     "                          uint gid [[thread_position_in_grid]]) {\n"
     "  if (p.reverse != 0u) {\n"
     "    if (gid == 0u) {\n"
     "      for (ulong i = p.size; i > 0ul; i--) buf[p.dstOffset + i - 1ul] = buf[p.srcOffset + i - 1ul];\n"
     "    }\n"
     "    return;\n"
     "  }\n"
     "  for (ulong i = (ulong)gid; i < p.size; i += (ulong)p.stride) {\n"
     "    buf[p.dstOffset + i] = buf[p.srcOffset + i];\n"
     "  }\n"
     "}\n";

static int ensure_byte_copy_pipelines(PMDevice *d) {
    if (d->byteCopyPipeline && d->byteMovePipeline) return 1;
    NSError *error = nil;
    id<MTLLibrary> lib = pm_new_library(d, BYTE_COPY_SHADER, nil, &error);
    if (!lib) { set_error(d, error ? error.localizedDescription : @"could not compile byte copy shader"); return 0; }
    id<MTLComputePipelineState> copy = pm_new_compute_pipeline(d, lib, @"pm_copy_bytes", &error);
    if (!copy) { set_error(d, error ? error.localizedDescription : @"could not create byte copy pipeline"); return 0; }
    id<MTLComputePipelineState> move = pm_new_compute_pipeline(d, lib, @"pm_move_bytes", &error);
    if (!move) { set_error(d, error ? error.localizedDescription : @"could not create byte move pipeline"); return 0; }
    pm_release(d->byteCopyPipeline);
    pm_release(d->byteMovePipeline);
    d->byteCopyPipeline = pm_retain(copy);
    d->byteMovePipeline = pm_retain(move);
    return 1;
}

// GPU-ordered byte-exact buffer copy for offsets or sizes that are not 4-byte aligned (Metal blits on macOS require 4-byte alignment).
static void copy_buffer_bytes(PMDevice *d, void *src, uint64_t srcOffset, void *dst, uint64_t dstOffset, uint64_t size) {
    if (!ensure_byte_copy_pipelines(d)) return;
    end_blit(d);
    id<MTLCommandBuffer> cb = current_cb(d);
    if (!cb) return;
    bool same = src == dst;
    bool overlap = same && ((srcOffset <= dstOffset && dstOffset - srcOffset < size)
                            || (dstOffset < srcOffset && srcOffset - dstOffset < size));
    uint32_t reverse = overlap && dstOffset > srcOffset ? 1u : 0u;
    uint32_t threads = overlap ? 1u : (uint32_t)(size < 65536ULL ? size : 65536ULL);
    uint32_t tg = threads < 64u ? threads : 64u;
    struct { uint64_t srcOffset, dstOffset, size; uint32_t stride, reverse; } params = {
        srcOffset, dstOffset, size, threads, reverse
    };
    id<MTLComputePipelineState> pipeline = PM_OBJ(id<MTLComputePipelineState>, same ? d->byteMovePipeline : d->byteCopyPipeline);
    PM_IF_M4(d) {
        id<MTL4ComputeCommandEncoder> e = m4_compute_encoder(d, (id<MTL4CommandBuffer>)cb, true, true, "compute byte copy");
        if (!e) { set_error(d, @"could not create a byte copy encoder"); return; }
        if (!d->m4FullBarriers) {
            if (same) {
                m4_use(d, e, src, MTLStageDispatch, true, true, "byte copy");
            } else {
                m4_use(d, e, src, MTLStageDispatch, true, false, "byte copy source");
                m4_use(d, e, dst, MTLStageDispatch, false, true, "byte copy destination");
            }
        }
        [e setArgumentTable:PM_OBJ(id<MTL4ArgumentTable>, d->m4Table)];
        [e setComputePipelineState:pipeline];
        if (same) {
            m4_set_buffer(d, 0, PM_OBJ(id<MTLBuffer>, dst), 0);
            m4_set_bytes(d, 1, &params, sizeof(params));
        } else {
            m4_set_buffer(d, 0, PM_OBJ(id<MTLBuffer>, src), 0);
            m4_set_buffer(d, 1, PM_OBJ(id<MTLBuffer>, dst), 0);
            m4_set_bytes(d, 2, &params, sizeof(params));
        }
        [e dispatchThreads:MTLSizeMake(threads, 1, 1) threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
        [e endEncoding];
        atomic_fetch_add(&d->encCounts[4], 1);
        PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
        return;
    }
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    if (!e) { set_error(d, @"could not create a byte copy encoder"); return; }
    [e setComputePipelineState:pipeline];
    if (same) {
        [e setBuffer:PM_OBJ(id<MTLBuffer>, dst) offset:0 atIndex:0];
        [e setBytes:&params length:sizeof(params) atIndex:1];
    } else {
        [e setBuffer:PM_OBJ(id<MTLBuffer>, src) offset:0 atIndex:0];
        [e setBuffer:PM_OBJ(id<MTLBuffer>, dst) offset:0 atIndex:1];
        [e setBytes:&params length:sizeof(params) atIndex:2];
    }
    [e dispatchThreads:MTLSizeMake(threads, 1, 1) threadsPerThreadgroup:MTLSizeMake(tg, 1, 1)];
    [e endEncoding];
    atomic_fetch_add(&d->encCounts[4], 1);
    PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
}

PM_EXPORT void pm_copy_buffer(PMDevice *d, void *src, uint64_t srcOffset, void *dst, uint64_t dstOffset, uint64_t size) {
    PM_ENC_SCOPE(PM_ENC_COPY);
    @autoreleasepool {
        if (size == 0) return;
        if ((srcOffset & 3) || (dstOffset & 3) || (size & 3)) {
            copy_buffer_bytes(d, src, srcOffset, dst, dstOffset, size);
            return;
        }
        id<MTLBlitCommandEncoder> blit = blit_encoder(d, 0);
        if (!blit) return;
        PM_IF_M4(d) m4_blit_deps(d, &d->blitHaz, (id<MTL4ComputeCommandEncoder>)blit, src, dst, true);
        [blit copyFromBuffer:PM_OBJ(id<MTLBuffer>, src) sourceOffset:(NSUInteger)srcOffset
                               toBuffer:PM_OBJ(id<MTLBuffer>, dst) destinationOffset:(NSUInteger)dstOffset size:(NSUInteger)size];
    }
}

// Same as pm_copy_buffer, but ahead of everything recorded for this frame so far. Only valid when nothing recorded
// this frame uses `dst` (the Java side tracks that).
PM_EXPORT void pm_copy_buffer_early(PMDevice *d, void *src, uint64_t srcOffset, void *dst, uint64_t dstOffset, uint64_t size) {
    if (size == 0) return;
    // -Dpuremetal.m4EarlyUploads=false: the separate buffer waits for the whole queue before the frame can be committed. Fall
    // back to the frame's own command buffer, where the copy is ordered by the tracked barriers.
    if (d->m4 && !d->m4EarlyUploads) { pm_copy_buffer(d, src, srcOffset, dst, dstOffset, size); return; }
    PM_ENC_SCOPE(PM_ENC_COPY);
    @autoreleasepool {
        if (!d->uploadCb) {
            id<MTLCommandBuffer> ucb = new_cb(d, true);
            id<MTLBlitCommandEncoder> ub = ucb ? new_blit_encoder(d, ucb, nil, true) : nil;
            if (!ub) {
                if (ucb) { PM_IF_M4(d) [(id<MTL4CommandBuffer>)ucb endCommandBuffer]; }
                set_error(d, @"could not create an upload command buffer");
                return;
            }
            d->uploadCb = pm_retain(ucb);
            d->uploadBlit = pm_retain(ub);
            atomic_fetch_add(&d->encCounts[3], 1);
            PM_ENC_COUNT(PM_ENC_CBS_CREATED, 1);
            PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
        }
        PM_IF_M4(d) {
            if (m4_uploads_tracked(d)) {
                // A fence recorded in the frame's command buffer (MetalFX, an overflow, -Dpuremetal.m4FrameFence) forgot what the frames
                // still in flight touched. This upload is committed ahead of the whole frame buffer, so it runs before that fence and
                // cannot lean on it: wait for everything already on the queue (including a frame whose read of the destination the
                // fence forgot) before overwriting the destination. One barrier covers every copy after the fence, not just this one.
                if (d->m4UploadNeedsFull) {
                    [PM_OBJ(id<MTL4ComputeCommandEncoder>, d->uploadBlit)
                        barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
                    PM_ENC_COUNT(PM_ENC_BARRIERS, 1);
                    if (d->m4BarrierLog) {
                        m4_log_barrier(d, PM_OBJ(id<MTL4CommandEncoder>, d->uploadBlit), "consumer", "pm_copy_buffer_early",
                                       "upload destination", dst, MTLStageAll, MTLStageBlit, true);
                    }
                    d->m4UploadNeedsFull = false;
                }
                // The upload encoder goes through the tracker like a frame encoder: destination as a write, source as a read, so it
                // only waits for the earlier accesses to those resources (WAR against their readers, WAW against their writers, in
                // flight frames included) instead of for every stage of the previous frame. The serial advance taken when this
                // encoder was created is what turns these writes into prevW for the frame's encoders, as m4_early_use does.
                m4_blit_deps(d, &d->uploadHaz, PM_OBJ(id<MTL4ComputeCommandEncoder>, d->uploadBlit), src, dst, true);
                // -Dpuremetal.m4PreciseBarriers: end_uploads publishes this write for every later reader (m4_publish_upload_writes).
                m4_upload_written(d, dst);
            } else {
                m4_early_use(d, src, false);
                m4_early_use(d, dst, true);
                m4_blit_deps(d, &d->uploadHaz, PM_OBJ(id<MTL4ComputeCommandEncoder>, d->uploadBlit), src, dst, false);
            }
        }
        [PM_OBJ(id<MTLBlitCommandEncoder>, d->uploadBlit) copyFromBuffer:PM_OBJ(id<MTLBuffer>, src) sourceOffset:(NSUInteger)srcOffset
            toBuffer:PM_OBJ(id<MTLBuffer>, dst) destinationOffset:(NSUInteger)dstOffset size:(NSUInteger)size];
        d->stats[6]++;
    }
}

PM_EXPORT void pm_copy_buffer_to_texture(PMDevice *d, void *src, uint64_t offset, int bytesPerRow, int rows, void *dst,
                                         int mip, int slice, int x, int y, int width, int height) {
    PM_ENC_SCOPE(PM_ENC_COPY);
    @autoreleasepool {
        if (width <= 0 || height <= 0) return;
        id<MTLTexture> t = PM_OBJ(id<MTLTexture>, dst);
        MTLBlitOption opt = t.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone;
        id<MTLBlitCommandEncoder> blit = blit_encoder(d, 1);
        if (!blit) return;
        PM_IF_M4(d) m4_blit_deps(d, &d->blitHaz, (id<MTL4ComputeCommandEncoder>)blit, src, tex_key_ptr(dst), true);
        [blit copyFromBuffer:PM_OBJ(id<MTLBuffer>, src) sourceOffset:(NSUInteger)offset
                     sourceBytesPerRow:(NSUInteger)bytesPerRow sourceBytesPerImage:(NSUInteger)bytesPerRow * (NSUInteger)rows
                            sourceSize:MTLSizeMake((NSUInteger)width, (NSUInteger)height, 1)
                             toTexture:t destinationSlice:(NSUInteger)slice destinationLevel:(NSUInteger)mip
                     destinationOrigin:MTLOriginMake((NSUInteger)x, (NSUInteger)y, 0) options:opt];
    }
}

PM_EXPORT void pm_copy_texture_to_buffer(PMDevice *d, void *src, int mip, int slice, int x, int y, int width, int height,
                                         void *dst, uint64_t offset, int bytesPerRow) {
    PM_ENC_SCOPE(PM_ENC_COPY);
    @autoreleasepool {
        if (width <= 0 || height <= 0) return;
        id<MTLTexture> t = PM_OBJ(id<MTLTexture>, src);
        MTLBlitOption opt = t.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 ? MTLBlitOptionDepthFromDepthStencil : MTLBlitOptionNone;
        id<MTLBlitCommandEncoder> blit = blit_encoder(d, 2);
        if (!blit) return;
        PM_IF_M4(d) m4_blit_deps(d, &d->blitHaz, (id<MTL4ComputeCommandEncoder>)blit, tex_key_ptr(src), dst, true);
        [blit copyFromTexture:t sourceSlice:(NSUInteger)slice sourceLevel:(NSUInteger)mip
                            sourceOrigin:MTLOriginMake((NSUInteger)x, (NSUInteger)y, 0)
                              sourceSize:MTLSizeMake((NSUInteger)width, (NSUInteger)height, 1)
                                toBuffer:PM_OBJ(id<MTLBuffer>, dst) destinationOffset:(NSUInteger)offset
                  destinationBytesPerRow:(NSUInteger)bytesPerRow
                destinationBytesPerImage:(NSUInteger)bytesPerRow * (NSUInteger)height options:opt];
    }
}

PM_EXPORT void pm_copy_texture_to_texture(PMDevice *d, void *src, void *dst, int mip, int srcX, int srcY, int dstX, int dstY,
                                          int width, int height) {
    PM_ENC_SCOPE(PM_ENC_COPY);
    @autoreleasepool {
        if (width <= 0 || height <= 0) return;
        id<MTLBlitCommandEncoder> blit = blit_encoder(d, 3);
        if (!blit) return;
        PM_IF_M4(d) m4_blit_deps(d, &d->blitHaz, (id<MTL4ComputeCommandEncoder>)blit, tex_key_ptr(src), tex_key_ptr(dst), true);
        [blit copyFromTexture:PM_OBJ(id<MTLTexture>, src) sourceSlice:0 sourceLevel:(NSUInteger)mip
                            sourceOrigin:MTLOriginMake((NSUInteger)srcX, (NSUInteger)srcY, 0)
                              sourceSize:MTLSizeMake((NSUInteger)width, (NSUInteger)height, 1)
                               toTexture:PM_OBJ(id<MTLTexture>, dst) destinationSlice:0 destinationLevel:(NSUInteger)mip
                       destinationOrigin:MTLOriginMake((NSUInteger)dstX, (NSUInteger)dstY, 0)];
    }
}

// Clears every mip and slice of a texture with load-action passes. depth < 0 means "not a depth clear".
PM_EXPORT void pm_clear_texture(PMDevice *d, void *texture, float r, float g, float b, float a, double depth) {
    PM_ENC_SCOPE(PM_ENC_PASS);
    @autoreleasepool {
        end_blit(d);
        id<MTLTexture> t = PM_OBJ(id<MTLTexture>, texture);
        float color[4] = { r, g, b, a };
        if (t.textureType == MTLTextureType2D && t.mipmapLevelCount == 1) {
            if (d->bgDst && depth < 0.0 && !is_depth_format(t.pixelFormat) && !is_stencil_format(t.pixelFormat)
                    && root_texture(texture) == d->bgDst) drop_backdrop(d); // cleared over anyway
            // The pending stretch still has to read this texture as it is now; a clear queued first would be encoded ahead of it.
            if (d->bgDst && d->bgSrc && root_texture(d->bgSrc) == root_texture(texture)) flush_backdrop(d);
            // Deferred: folded into the next pass that attaches it, or encoded before anything else runs.
            int i = find_clear(d, texture);
            if (i < 0) {
                if (d->clearCount == PM_MAX_PENDING_CLEARS) current_cb(d);
                i = d->clearCount++;
                d->clears[i].texture = pm_retain(t);
            }
            memcpy(d->clears[i].color, color, sizeof(color));
            d->clears[i].depth = depth;
            return;
        }
        NSUInteger slices = t.textureType == MTLTextureTypeCube ? 6 : (t.arrayLength > 0 ? t.arrayLength : 1);
        current_cb(d);  // earlier pending clears first
        for (NSUInteger level = 0; level < t.mipmapLevelCount; level++) {
            for (NSUInteger slice = 0; slice < slices; slice++) {
                encode_clear(d, t, level, slice, color, depth);
            }
        }
    }
}

// NeoForge RenderPearl extension: clears the stencil aspect of a depth-stencil texture across every mip and slice.
PM_EXPORT void pm_clear_stencil(PMDevice *d, void *texture, int stencil) {
    PM_ENC_SCOPE(PM_ENC_PASS);
    @autoreleasepool {
        end_blit(d);
        id<MTLTexture> t = PM_OBJ(id<MTLTexture>, texture);
        if (!t || (t.pixelFormat != MTLPixelFormatDepth32Float_Stencil8 && t.pixelFormat != MTLPixelFormatStencil8)) return;
        NSUInteger slices = t.textureType == MTLTextureTypeCube ? 6 : (t.arrayLength > 0 ? t.arrayLength : 1);
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return;
        for (NSUInteger level = 0; level < t.mipmapLevelCount; level++) {
            for (NSUInteger slice = 0; slice < slices; slice++) {
                MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
                if (t.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
                    rp.depthAttachment.texture = t;
                    rp.depthAttachment.level = level;
                    rp.depthAttachment.slice = slice;
                    rp.depthAttachment.loadAction = MTLLoadActionLoad;
                    rp.depthAttachment.storeAction = MTLStoreActionStore;
                }
                rp.stencilAttachment.texture = t;
                rp.stencilAttachment.level = level;
                rp.stencilAttachment.slice = slice;
                rp.stencilAttachment.loadAction = MTLLoadActionClear;
                rp.stencilAttachment.storeAction = MTLStoreActionStore;
                rp.stencilAttachment.clearStencil = (uint32_t)(stencil & 0xFF);
                id<MTLRenderCommandEncoder> encoder = new_render_encoder_kind(d, cb, rp, 1, "clearStencil", -1);
                if (encoder) {
                    PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
                    [encoder endEncoding];
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Render passes.

#define REN(d) PM_OBJ(id<MTLRenderCommandEncoder>, (d)->render)

// Resource binding for every draw. Metal 3 sets the encoder's slots per stage (PM_STAGE_* mask); Metal 4 writes the argument table,
// which both stages read, so the mask is ignored there. The table is read when a draw is encoded, like encoder state.
// The Metal 4 stages a PM_STAGE_* mask makes a resource reachable to; callers that cannot name a single stage pass both.
API_AVAILABLE(macos(26.0))
static MTLStages pm_m4_stages(int stages) {
    MTLStages m = 0;
    if (stages & PM_STAGE_VERTEX) m |= MTLStageVertex;
    if (stages & PM_STAGE_FRAGMENT) m |= MTLStageFragment;
    return m ? m : (MTLStageVertex | MTLStageFragment);
}

static void bind_bytes(PMDevice *d, id<MTLRenderCommandEncoder> e, int stages, const void *data, NSUInteger length, NSUInteger index) {
    PM_IF_M4(d) { m4_set_bytes(d, index, data, length); return; }
    if (stages & PM_STAGE_VERTEX) [e setVertexBytes:data length:length atIndex:index];
    if (stages & PM_STAGE_FRAGMENT) [e setFragmentBytes:data length:length atIndex:index];
}

// `offsetOnly`: the stage already has this buffer bound, only the offset changes.
// `stages` is the binding's PM_STAGE_* mask, which on Metal 4 is also the set of stages the tracked barrier has to hold back.
static void bind_buffer(PMDevice *d, id<MTLRenderCommandEncoder> e, int stages, id<MTLBuffer> b, uint64_t offset, NSUInteger index, bool offsetOnly) {
    PM_IF_M4(d) { m4_read(d, e, (__bridge void *)b, pm_m4_stages(stages)); m4_set_buffer(d, index, b, offset); return; }
    if ((stages & PM_STAGE_VERTEX) && offsetOnly) [e setVertexBufferOffset:(NSUInteger)offset atIndex:index];
    else if (stages & PM_STAGE_VERTEX) [e setVertexBuffer:b offset:(NSUInteger)offset atIndex:index];
    if ((stages & PM_STAGE_FRAGMENT) && offsetOnly) [e setFragmentBufferOffset:(NSUInteger)offset atIndex:index];
    else if (stages & PM_STAGE_FRAGMENT) [e setFragmentBuffer:b offset:(NSUInteger)offset atIndex:index];
}

static void bind_texture(PMDevice *d, id<MTLRenderCommandEncoder> e, int stages, id<MTLTexture> t, NSUInteger index) {
    PM_IF_M4(d) {
        m4_read(d, e, tex_key(t), pm_m4_stages(stages));
        m4_table_texture(d, index, t);
        return;
    }
    if (stages & PM_STAGE_VERTEX) [e setVertexTexture:t atIndex:index];
    if (stages & PM_STAGE_FRAGMENT) [e setFragmentTexture:t atIndex:index];
}

static void bind_sampler(PMDevice *d, id<MTLRenderCommandEncoder> e, int stages, id<MTLSamplerState> s, NSUInteger index) {
    PM_IF_M4(d) { m4_table_sampler(d, index, s); return; }
    if (stages & PM_STAGE_VERTEX) [e setVertexSamplerState:s atIndex:index];
    if (stages & PM_STAGE_FRAGMENT) [e setFragmentSamplerState:s atIndex:index];
}

// No third-party shader code: a full-target triangle writes only depth, with all color writes disabled.
// Failures leave the parked encoder untouched and fall back to the ordinary load-action clear.
static bool fold_depth_clear(PMDevice *d, void **colors, void *depth, double value, int width, int height) {
    if (!d->foldDepthClears || !depth || !isfinite(value) || value < 0.0 || value > 1.0) return false;
    id<MTLTexture> dt = PM_OBJ(id<MTLTexture>, depth);
    if (dt.pixelFormat != MTLPixelFormatDepth32Float || dt.textureType != MTLTextureType2D
            || dt.sampleCount != 1 || width != (int)dt.width || height != (int)dt.height) return false;
    MTLPixelFormat formats[PM_MAX_COLOR] = {0};
    for (int i = 0; i < PM_MAX_COLOR; i++) {
        if (!colors[i]) continue;
        id<MTLTexture> t = PM_OBJ(id<MTLTexture>, colors[i]);
        if (t.textureType != MTLTextureType2D || t.sampleCount != 1
                || width != (int)t.width || height != (int)t.height) return false;
        formats[i] = t.pixelFormat;
    }
    NSError *error = nil;
    if (!d->depthClearLibrary) {
        NSString *source = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "vertex float4 pm_depth_clear(uint i [[vertex_id]], constant float &z [[buffer(0)]]) {"
            "float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)};return float4(p[i],z,1);}";
        id<MTLLibrary> lib = pm_new_library(d, source, nil, &error);
        if (!lib) return false;
        d->depthClearLibrary = pm_retain(lib);
        MTLDepthStencilDescriptor *ds = [MTLDepthStencilDescriptor new];
        ds.depthCompareFunction = MTLCompareFunctionAlways;
        ds.depthWriteEnabled = YES;
        d->depthClearState = pm_retain([DEV_MTL(d) newDepthStencilStateWithDescriptor:ds]);
    }
    if (!d->depthClearState) return false;
    if (!d->depthClearPipeline || memcmp(formats, d->depthClearFormats, sizeof(formats)) != 0) {
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [PM_OBJ(id<MTLLibrary>, d->depthClearLibrary) newFunctionWithName:@"pm_depth_clear"];
        pd.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
        for (int i = 0; i < PM_MAX_COLOR; i++) {
            pd.colorAttachments[i].pixelFormat = formats[i];
            pd.colorAttachments[i].writeMask = MTLColorWriteMaskNone;
        }
        id<MTLRenderPipelineState> pipeline = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:pd error:&error];
        if (!pipeline) return false;
        pm_release(d->depthClearPipeline);
        d->depthClearPipeline = pm_retain(pipeline);
        memcpy(d->depthClearFormats, formats, sizeof(formats));
    }
    id<MTLRenderCommandEncoder> enc = PM_OBJ(id<MTLRenderCommandEncoder>, d->parked);
    [enc setRenderPipelineState:PM_OBJ(id<MTLRenderPipelineState>, d->depthClearPipeline)];
    [enc setDepthStencilState:PM_OBJ(id<MTLDepthStencilState>, d->depthClearState)];
    [enc setViewport:(MTLViewport){0, 0, (double)width, (double)height, 0, 1}];
    [enc setScissorRect:(MTLScissorRect){0, 0, (NSUInteger)width, (NSUInteger)height}];
    [enc setCullMode:MTLCullModeNone];
    [enc setTriangleFillMode:MTLTriangleFillModeFill];
    [enc setDepthBias:0 slopeScale:0 clamp:0];
    float z = (float)value;
    bind_bytes(d, enc, PM_STAGE_VERTEX, &z, sizeof(z), 0);
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    return true;
}

// Clear a depth rectangle with a depth-only triangle. Stencil is loaded and preserved.
static bool partial_depth_clear(PMDevice *d, void *depth, double value, int width, int height,
                                int x, int y, int w, int h) {
    if (!isfinite(value)) return false;
    value = fmin(fmax(value, 0.0), 1.0);
    id<MTLTexture> t = PM_OBJ(id<MTLTexture>, depth);
    if (!is_depth_format(t.pixelFormat)
            || (t.textureType != MTLTextureType2D && t.textureType != MTLTextureTypeCube) || t.sampleCount != 1) return false;
    // The pass size comes from the caller; the rectangle must also fit this attachment.
    if ((NSUInteger)x + (NSUInteger)w > t.width || (NSUInteger)y + (NSUInteger)h > t.height) return false;
    NSError *error = nil;
    if (!d->partialDepthLibrary) {
        NSString *source = @"#include <metal_stdlib>\nusing namespace metal;\n"
            "vertex float4 pm_partial_depth(uint i [[vertex_id]], constant float &z [[buffer(0)]]) {"
            "float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)};return float4(p[i],z,1);}";
        id<MTLLibrary> lib = pm_new_library(d, source, nil, &error);
        if (!lib) return false;
        d->partialDepthLibrary = pm_retain(lib);
        MTLDepthStencilDescriptor *ds = [MTLDepthStencilDescriptor new];
        ds.depthCompareFunction = MTLCompareFunctionAlways;
        ds.depthWriteEnabled = YES;
        d->partialDepthState = pm_retain([DEV_MTL(d) newDepthStencilStateWithDescriptor:ds]);
    }
    if (!d->partialDepthState) return false;
    if (!d->partialDepthPipeline || d->partialDepthFormat != t.pixelFormat) {
        MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
        pd.vertexFunction = [PM_OBJ(id<MTLLibrary>, d->partialDepthLibrary) newFunctionWithName:@"pm_partial_depth"];
        pd.depthAttachmentPixelFormat = t.pixelFormat;
        if (t.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) pd.stencilAttachmentPixelFormat = t.pixelFormat;
        id<MTLRenderPipelineState> pipeline = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:pd error:&error];
        if (!pipeline) return false;
        pm_release(d->partialDepthPipeline);
        d->partialDepthPipeline = pm_retain(pipeline);
        d->partialDepthFormat = t.pixelFormat;
    }
    id<MTLCommandBuffer> cb = current_cb(d);
    MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
    rp.depthAttachment.texture = t;
    rp.depthAttachment.loadAction = MTLLoadActionLoad;
    rp.depthAttachment.storeAction = MTLStoreActionStore;
    if (t.pixelFormat == MTLPixelFormatDepth32Float_Stencil8) {
        rp.stencilAttachment.texture = t;
        rp.stencilAttachment.loadAction = MTLLoadActionLoad;
        rp.stencilAttachment.storeAction = MTLStoreActionStore;
    }
    id<MTLRenderCommandEncoder> enc = new_render_encoder_kind(d, cb, rp, 1, "partial depth clear", -1);
    if (!enc) return false;
    [enc setRenderPipelineState:PM_OBJ(id<MTLRenderPipelineState>, d->partialDepthPipeline)];
    [enc setDepthStencilState:PM_OBJ(id<MTLDepthStencilState>, d->partialDepthState)];
    [enc setViewport:(MTLViewport){0, 0, (double)width, (double)height, 0, 1}];
    [enc setScissorRect:(MTLScissorRect){(NSUInteger)x, (NSUInteger)y, (NSUInteger)w, (NSUInteger)h}];
    float z = (float)value;
    bind_bytes(d, enc, PM_STAGE_VERTEX, &z, sizeof(z), 0);
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];
    return true;
}

// Metal attachment clears ignore the render area. Clear a temporary texture in the attachment's own
// format, then copy only the requested rectangle. This preserves Metal's format conversion rules.
static bool partial_color_clear(PMDevice *d, void *destination, const float *color, int x, int y, int w, int h) {
    id<MTLTexture> target = PM_OBJ(id<MTLTexture>, destination);
    if ((target.textureType != MTLTextureType2D && target.textureType != MTLTextureTypeCube) || target.sampleCount != 1) return false;
    if ((NSUInteger)x + (NSUInteger)w > target.width || (NSUInteger)y + (NSUInteger)h > target.height) return false;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:target.pixelFormat
                                                                                  width:(NSUInteger)w height:(NSUInteger)h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget;
    void *temporary = pm_retain([DEV_MTL(d) newTextureWithDescriptor:td]);
    if (!temporary) return false;
    id<MTLCommandBuffer> cb = current_cb(d);
    MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
    rp.colorAttachments[0].texture = PM_OBJ(id<MTLTexture>, temporary);
    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    rp.colorAttachments[0].clearColor = MTLClearColorMake(color[0], color[1], color[2], color[3]);
    id<MTLRenderCommandEncoder> enc = new_render_encoder_kind(d, cb, rp, 1, "partial color clear", -1);
    if (!enc) { pm_release(temporary); return false; }
    [enc endEncoding];
    id<MTLBlitCommandEncoder> blit = blit_encoder(d, 3);
    if (!blit) { pm_release(temporary); return false; }
    PM_IF_M4(d) m4_blit_deps(d, &d->blitHaz, (id<MTL4ComputeCommandEncoder>)blit,
                             tex_key_ptr(temporary), tex_key_ptr(destination), true);
    [blit copyFromTexture:PM_OBJ(id<MTLTexture>, temporary) sourceSlice:0 sourceLevel:0
             sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake((NSUInteger)w, (NSUInteger)h, 1)
                toTexture:target destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake((NSUInteger)x, (NSUInteger)y, 0)];
    pm_release(temporary);
    end_blit(d);
    return !atomic_load(&d->failed);
}

static void diag_split_pass(PMDevice *d, const char *label, int width, int height, bool depth);

// colorLoad: 0 load, 1 clear, 2 old contents not needed (full-area DontCare), -1 unused attachment. depthLoad likewise, depthTex may be NULL.
PM_EXPORT int pm_pass_begin(PMDevice *d, int colorCount, void **colors, const int *colorLoad, const float *clearColors,
                            void *depth, int depthLoad, double clearDepth, int width, int height,
                            int sx, int sy, int sw, int sh, const char *label) {
    PM_ENC_SCOPE(PM_ENC_PASS);
    @autoreleasepool {
        d->frameRendered = true;
        end_blit(d);
        bool partial = sx != 0 || sy != 0 || sw != width || sh != height;
        bool hasClear = depth && depthLoad == 1;
        int loads[PM_MAX_COLOR];
        for (int i = 0; i < colorCount && i < PM_MAX_COLOR; i++) hasClear |= colors[i] && colorLoad[i] == 1;
        if (partial && hasClear) {
            if (sx < 0 || sy < 0 || sw < 0 || sh < 0 || sx > width || sy > height
                    || sw > width - sx || sh > height - sy) return 0;
            // Preserve earlier contents, deferred clears and parked passes before touching individual attachments.
            current_cb(d);
            if (colorCount > PM_MAX_COLOR) return 0;
            // An attachment whose partial clear is declined keeps its clear load action (a whole-attachment clear).
            bool fellBack = false;
            for (int i = 0; i < colorCount; i++) {
                loads[i] = colorLoad[i];
                if (colors[i] && loads[i] == 1) {
                    if (sw && sh && !partial_color_clear(d, colors[i], clearColors + i * 4, sx, sy, sw, sh)) { fellBack = true; continue; }
                    loads[i] = 0;
                }
            }
            if (depth && depthLoad == 1) {
                if (sw && sh && !partial_depth_clear(d, depth, clearDepth, width, height, sx, sy, sw, sh)) fellBack = true;
                else depthLoad = 0;
            }
            if (fellBack) {
                static atomic_flag loggedFallback = ATOMIC_FLAG_INIT;
                if (!atomic_flag_test_and_set(&loggedFallback))
                    NSLog(@"Pure Metal: a partial render-area clear was declined; clearing the whole attachment instead (further cases are not logged)");
            }
            colorLoad = loads;
        }
        if (d->txSpan) diag_split_pass(d, label, width, height, depth != NULL);
        void *usedColors[PM_MAX_COLOR] = { 0 };
        int clears = depth && depthLoad == 1;
        // Pending clears of this pass's attachments become its load actions.
        int foldColor[PM_MAX_COLOR] = { 0 };
        float foldColorValue[PM_MAX_COLOR][4];
        int foldDepth = 0;
        double foldDepthValue = 0.0;
        for (int i = 0; i < colorCount && i < PM_MAX_COLOR; i++) {
            if (colorLoad[i] < 0 || !colors[i]) continue;
            usedColors[i] = colors[i];
            clears |= colorLoad[i] == 1;
            int c = find_clear(d, colors[i]);
            if (c >= 0) {
                foldColor[i] = colorLoad[i] != 1;
                memcpy(foldColorValue[i], d->clears[c].color, sizeof(foldColorValue[i]));
                drop_clear(d, c);
                clears = 1;
            }
        }
        if (depth) {
            int c = find_clear(d, depth);
            if (c >= 0) {
                foldDepth = depthLoad != 1;
                foldDepthValue = d->clears[c].depth;
                drop_clear(d, c);
                clears = 1;
            }
        }
        // A pending temporal stretch of the one color target this pass loads becomes the pass's first draw: the target is
        // never stored and reloaded in between. Anything else (or any failure to set that up) flushes it as its own pass.
        void *backdropSrc = NULL;
        float backdropSharp = 0.0f;
        bool backdropZeroAlpha = false;
        bool backdropResolve = false;
        uint32_t backdropFrame = 0;
        float backdropAmp = 0.0f;
        int backdropColor = -1;
        if (d->bgDst && !d->parked) {
            int only = -1, used = 0;
            for (int i = 0; i < colorCount && i < PM_MAX_COLOR; i++) {
                if (!usedColors[i]) continue;
                used++;
                only = i;
            }
            id<MTLTexture> bt = used == 1 ? PM_OBJ(id<MTLTexture>, usedColors[only]) : nil;
            bool depthOk = !depth || (PM_OBJ(id<MTLTexture>, depth).pixelFormat == MTLPixelFormatDepth32Float
                    && PM_OBJ(id<MTLTexture>, depth).textureType == MTLTextureType2D && PM_OBJ(id<MTLTexture>, depth).sampleCount == 1);
            if (bt && only == 0 && colorLoad[only] == 0 && !foldColor[only] && root_texture(usedColors[only]) == d->bgDst
                    && bt.textureType == MTLTextureType2D && bt.sampleCount == 1
                    && width == (int)bt.width && height == (int)bt.height && depthOk
                    && (d->bgResolve
                        ? (depth ? ensure_shaders_resolve_depth_pipeline(d, bt.pixelFormat) : ensure_shaders_resolve_pipeline(d, bt.pixelFormat))
                        : (depth ? ensure_upscale_depth_pipeline(d, bt.pixelFormat) : ensure_upscale_pipeline(d, bt.pixelFormat)))) {
                backdropSrc = d->bgSrc;
                backdropResolve = d->bgResolve;
                backdropFrame = d->bgFrame;
                backdropAmp = d->bgAmp;
                d->bgResolve = false;
                backdropSharp = d->bgSharp;
                backdropZeroAlpha = d->bgZeroAlpha;
                d->bgSharp = 0.0f;
                d->bgZeroAlpha = false;
                backdropColor = only;
                d->bgSrc = NULL;
                pm_release(d->bgDst);
                d->bgDst = NULL;
            }
        }
        // Only depth may clear; same full-sized views, no intervening work and no pending observable clears.
        // Depth/stencil and stencil-only formats intentionally fall back so stencil state is never touched.
        bool onlyDepthClear = depth && (depthLoad == 1 || foldDepth)
                && has_depth_aspect(PM_OBJ(id<MTLTexture>, depth).pixelFormat)
                && !is_stencil_format(PM_OBJ(id<MTLTexture>, depth).pixelFormat);
        for (int i = 0; i < colorCount && i < PM_MAX_COLOR; i++)
            if (usedColors[i] && (colorLoad[i] == 1 || foldColor[i])) onlyDepthClear = false;
        if (d->parked && !d->passTiming && onlyDepthClear && d->clearCount == 0 && depth == d->parkedDepth
                && width == d->parkedWidth && height == d->parkedHeight
                && memcmp(usedColors, d->parkedColors, sizeof(usedColors)) == 0
                && fold_depth_clear(d, usedColors, depth, foldDepth ? foldDepthValue : clearDepth, width, height)) clears = 0;
        // Other pending clears must land before this pass (it may sample those textures), so no merging then.
        if (d->parked && !d->passTiming && !clears && d->clearCount == 0 && depth == d->parkedDepth && width == d->parkedWidth && height == d->parkedHeight
                && memcmp(usedColors, d->parkedColors, sizeof(usedColors)) == 0) {
            // Same attachments, nothing recorded in between and nothing to clear: keep drawing in the open encoder.
            d->stats[1]++;
            d->render = d->parked;
            d->parked = NULL;
            d->traceRender = d->traceParked;
            d->traceRender.merged++;
            d->stateSet = 0;
            // Also reset on a merged logical pass; its Java bindings start fresh.
            memset(&d->bindings, 0, sizeof(d->bindings));
            d->inlineValid = 0;
            id<MTLRenderCommandEncoder> enc = REN(d);
            [enc setViewport:(MTLViewport){ 0.0, 0.0, (double)width, (double)height, 0.0, 1.0 }];
            [enc setScissorRect:(MTLScissorRect){ (NSUInteger)sx, (NSUInteger)sy, (NSUInteger)sw, (NSUInteger)sh }];
            memcpy(d->passColors, usedColors, sizeof(usedColors));
            d->passDepth = depth;
            d->passWidth = width;
            d->passHeight = height;
            d->passViewport[0] = 0; d->passViewport[1] = 0; d->passViewport[2] = width; d->passViewport[3] = height;
            d->passScissor[0] = sx; d->passScissor[1] = sy; d->passScissor[2] = sw; d->passScissor[3] = sh;
            memcpy(d->passArea, d->passScissor, sizeof(d->passArea));
            d->indexBuffer = NULL;
            d->indexAddress = d->indexLength = 0;
            return 1;
        }
        // A full clear of the exact same color view makes the parked pass's store unnecessary.
        // Do not infer this from scissor/draw coverage, different views, or partial render dimensions.
        uint32_t colorDiscard = 0;
        if (d->parked) {
            for (int i = 0; i < colorCount && i < PM_MAX_COLOR; i++) {
                if (!usedColors[i] || usedColors[i] != d->parkedColors[i] || !(colorLoad[i] == 1 || foldColor[i])) continue;
                id<MTLTexture> t = PM_OBJ(id<MTLTexture>, usedColors[i]);
                if (t.textureType != MTLTextureType2D || t.sampleCount != 1
                        || width != (int)t.width || height != (int)t.height) continue;
                colorDiscard |= 1u << i;
            }
        }
        // The open pass's depth is about to be cleared by this one with nothing in between, so storing it is wasted.
        // Depth/stencil and stencil-only formats keep their store action so stencil contents are never discarded by a depth clear.
        bool depthDiscard = d->parked && depth && depth == d->parkedDepth && (foldDepth || depthLoad == 1)
                && has_depth_aspect(PM_OBJ(id<MTLTexture>, depth).pixelFormat)
                && !is_stencil_format(PM_OBJ(id<MTLTexture>, depth).pixelFormat);
        if (colorDiscard || depthDiscard) {
            end_parked_actions(d, depthDiscard ? MTLStoreActionDontCare : MTLStoreActionStore, colorDiscard);
        }
        memcpy(d->passColors, usedColors, sizeof(usedColors));
        d->passDepth = depth;
        d->passWidth = width;
        d->passHeight = height;
        MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
        for (int i = 0; i < colorCount && i < PM_MAX_COLOR; i++) {
            if (colorLoad[i] < 0 || !colors[i]) continue;
            MTLRenderPassColorAttachmentDescriptor *c = rp.colorAttachments[(NSUInteger)i];
            c.texture = PM_OBJ(id<MTLTexture>, colors[i]);
            c.loadAction = (colorLoad[i] == 1 || foldColor[i]) ? MTLLoadActionClear : colorLoad[i] == 2 ? MTLLoadActionDontCare : MTLLoadActionLoad;
            if (i == backdropColor) c.loadAction = MTLLoadActionDontCare;
            c.storeAction = MTLStoreActionUnknown;
            c.clearColor = foldColor[i]
                ? MTLClearColorMake(foldColorValue[i][0], foldColorValue[i][1], foldColorValue[i][2], foldColorValue[i][3])
                : MTLClearColorMake(clearColors[i * 4], clearColors[i * 4 + 1], clearColors[i * 4 + 2], clearColors[i * 4 + 3]);
        }
        if (depth) {
            id<MTLTexture> dt = PM_OBJ(id<MTLTexture>, depth);
            if (has_depth_aspect(dt.pixelFormat)) {
                rp.depthAttachment.texture = dt;
                rp.depthAttachment.loadAction = (depthLoad == 1 || foldDepth) ? MTLLoadActionClear : MTLLoadActionLoad;
                rp.depthAttachment.storeAction = MTLStoreActionUnknown;
                // Metal requires a finite clear depth in [0, 1], even with a Load action. NaN clears to the far plane.
                double descriptorDepth = foldDepth ? foldDepthValue : clearDepth;
                rp.depthAttachment.clearDepth = isfinite(descriptorDepth) ? fmin(fmax(descriptorDepth, 0.0), 1.0) : 1.0;
            }
            if (is_stencil_format(dt.pixelFormat)) {
                rp.stencilAttachment.texture = dt;
                rp.stencilAttachment.loadAction = MTLLoadActionLoad;
                rp.stencilAttachment.storeAction = MTLStoreActionUnknown;
            }
        }
        id<MTLCommandBuffer> cb = current_cb(d);
        // -Dpuremetal.passTiming: this logical pass is its own encoder (merging is off above) with its own samples.
        bool timed = !d->m4 && d->passTiming && pass_time_begin(d, cb, rp, label, width, height, depth != NULL);
        int m4Key = d->m4 && d->passTiming ? pass_time_key(d, label, width, height, depth != NULL) : -1;
        id<MTLCounterSampleBuffer> samples = d->passTiming ? nil : profile_render(d, rp);
        id<MTLRenderCommandEncoder> enc = new_render_encoder(d, cb, rp, label, m4Key);
        if (!enc) {
            if (timed) pass_time_undo(d);
            if (backdropSrc) { // keep the stretch pending: the next pass or the frame's end lands it
                d->bgSrc = backdropSrc;
                d->bgSharp = backdropSharp;
                d->bgZeroAlpha = backdropZeroAlpha;
                d->bgResolve = backdropResolve;
                d->bgFrame = backdropFrame;
                d->bgAmp = backdropAmp;
                d->bgDst = pm_retain(PM_OBJ(id<MTLTexture>, root_texture(colors[backdropColor])));
            }
            return 0;
        }
        profile_completion(d, cb, samples, true);
        d->stats[0]++;
        PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
        for (int i = 0; i < PM_MAX_COLOR; i++) {
            MTLRenderPassColorAttachmentDescriptor *c = rp.colorAttachments[(NSUInteger)i];
            if (!c.texture) continue;
            if (c.loadAction == MTLLoadActionLoad) d->stats[4] += c.texture.allocatedSize;
            d->stats[5] += c.texture.allocatedSize;
        }
        if (rp.depthAttachment.texture) {
            if (rp.depthAttachment.loadAction == MTLLoadActionLoad) d->stats[4] += rp.depthAttachment.texture.allocatedSize;
            d->stats[5] += rp.depthAttachment.texture.allocatedSize;
        }
        if (d->traceOn) {
            PMPassTrace *t = &d->traceRender;
            memset(t, 0, sizeof(*t));
            snprintf(t->label, sizeof(t->label), "%s", label && label[0] ? label : "pass");
            t->width = width;
            t->height = height;
            for (int i = 0; i < PM_MAX_COLOR; i++) {
                MTLRenderPassColorAttachmentDescriptor *c = rp.colorAttachments[(NSUInteger)i];
                if (c.texture) trace_attachment(t, 0, i, c.texture, (int)c.loadAction);
            }
            if (rp.depthAttachment.texture) trace_attachment(t, 1, 0, rp.depthAttachment.texture, (int)rp.depthAttachment.loadAction);
        }
        if (label && d->debugLabels) enc.label = [NSString stringWithUTF8String:label];
        if (backdropSrc) {
            draw_stretch(d, enc, PM_OBJ(id<MTLTexture>, backdropSrc), width, height, depth != NULL, backdropSharp, backdropZeroAlpha, backdropResolve, backdropFrame, backdropAmp);
            pm_release(backdropSrc);
        }
        MTLViewport vp = { 0.0, 0.0, (double)width, (double)height, 0.0, 1.0 };
        [enc setViewport:vp];
        [enc setScissorRect:(MTLScissorRect){ (NSUInteger)sx, (NSUInteger)sy, (NSUInteger)sw, (NSUInteger)sh }];
        // Vertex Y is flipped in the shaders, so pixels land exactly where Vulkan puts them; front faces are
        // therefore clockwise, matching VulkanRenderPipeline's frontFace(CLOCKWISE).
        [enc setFrontFacingWinding:MTLWindingClockwise];
        d->render = pm_retain(enc);
        d->passViewport[0] = 0; d->passViewport[1] = 0; d->passViewport[2] = width; d->passViewport[3] = height;
        d->passScissor[0] = sx; d->passScissor[1] = sy; d->passScissor[2] = sw; d->passScissor[3] = sh;
        memcpy(d->passArea, d->passScissor, sizeof(d->passArea));
        d->stateSet = 0;
        memset(&d->bindings, 0, sizeof(d->bindings));
        d->inlineValid = 0;
        d->indexBuffer = NULL;
        d->indexAddress = d->indexLength = 0;
        return 1;
    }
}

PM_EXPORT void pm_pass_end(PMDevice *d) {
    PM_ENC_SCOPE(PM_ENC_PASS);
    @autoreleasepool {
        // The pass timestamp span is not closed here: it belongs to the physical encoder and closes when that encoder ends
        // (end_parked_actions), so a pass merged into an open encoder stays inside the span.
        if (!d->render) return;
        end_parked(d);
        d->parked = d->render;
        memcpy(d->parkedColors, d->passColors, sizeof(d->passColors));
        d->traceParked = d->traceRender;
        d->parkedDepth = d->passDepth;
        d->parkedWidth = d->passWidth;
        d->parkedHeight = d->passHeight;
        d->render = NULL;
        d->indexBuffer = NULL;
        d->indexAddress = d->indexLength = 0;
        // Diagnostic queries belong to this logical pass. Do not merge later HUD/hand/depth-clear work into its snapshot.
        if (d->probeCount) end_parked(d);
    }
}

PM_EXPORT void pm_push_debug_group(PMDevice *d, const char *label) {
    PM_ENC_SCOPE(PM_ENC_PASS);
    @autoreleasepool {
        if (!d->debugLabels || !label) return;
        NSString *s = [NSString stringWithUTF8String:label];
        if (d->render) [REN(d) pushDebugGroup:s]; else [current_cb(d) pushDebugGroup:s];
    }
}

PM_EXPORT void pm_pop_debug_group(PMDevice *d) {
    PM_ENC_SCOPE(PM_ENC_PASS);
    @autoreleasepool {
        if (!d->debugLabels) return;
        if (d->render) [REN(d) popDebugGroup]; else [current_cb(d) popDebugGroup];
    }
}

PM_EXPORT void pm_pass_set_pipeline(PMDevice *d, void *pipeline, void *depthState, int cull, int wireframe,
                                    float depthBiasConstant, float depthBiasSlope) {
    PM_ENC_SCOPE(PM_ENC_PASS);
    @autoreleasepool {
        id<MTLRenderCommandEncoder> e = REN(d);
        if (d->bindings.pipeline != pipeline) {
            [e setRenderPipelineState:PM_OBJ(id<MTLRenderPipelineState>, pipeline)];
            d->bindings.pipeline = pipeline;
            // The argument table keeps what earlier pipelines had bound; the stage masks of those resources may now be different.
            d->bindings.stageMaskStale = true;
            // The reflection is read once per pipeline change here; the bind paths read the cached masks inline.
            PM_IF_M4(d) d->bindings.bindMaskKnown = d->m4PreciseBarriers && pm_pipeline_bind_mask(pipeline, &d->bindings.bindMask);
        }
        if (depthState && d->bindings.depth != depthState) {
            [e setDepthStencilState:PM_OBJ(id<MTLDepthStencilState>, depthState)];
            d->bindings.depth = depthState;
        }
        int c = cull != 0, w = wireframe != 0;
        if (!d->stateSet || d->cullSet != c) { [e setCullMode:c ? MTLCullModeBack : MTLCullModeNone]; d->cullSet = c; }
        if (!d->stateSet || d->wireSet != w) { [e setTriangleFillMode:w ? MTLTriangleFillModeLines : MTLTriangleFillModeFill]; d->wireSet = w; }
        if (!d->stateSet || d->biasSet[0] != depthBiasConstant || d->biasSet[1] != depthBiasSlope) {
            [e setDepthBias:depthBiasConstant slopeScale:depthBiasSlope clamp:0.0f];
            d->biasSet[0] = depthBiasConstant;
            d->biasSet[1] = depthBiasSlope;
        }
        d->stateSet = 1;
    }
}

PM_EXPORT void pm_pass_set_scissor(PMDevice *d, int x, int y, int w, int h) {
    PM_ENC_SCOPE(PM_ENC_PASS);
    @autoreleasepool {
        [REN(d) setScissorRect:(MTLScissorRect){ (NSUInteger)x, (NSUInteger)y, (NSUInteger)w, (NSUInteger)h }];
        d->passScissor[0] = x; d->passScissor[1] = y; d->passScissor[2] = w; d->passScissor[3] = h;
    }
}

PM_EXPORT void pm_pass_set_viewport(PMDevice *d, int x, int y, int w, int h) {
    PM_ENC_SCOPE(PM_ENC_PASS);
    @autoreleasepool {
        if (!d->render || w <= 0 || h <= 0) return;
        [REN(d) setViewport:(MTLViewport){ (double)x, (double)y, (double)w, (double)h, 0.0, 1.0 }];
        d->passViewport[0] = x; d->passViewport[1] = y; d->passViewport[2] = w; d->passViewport[3] = h;
    }
}

PM_EXPORT void pm_pass_set_stencil_ref(PMDevice *d, int ref) {
    PM_ENC_SCOPE(PM_ENC_PASS);
    @autoreleasepool {
        if (!d->render) return;
        [REN(d) setStencilReferenceValue:(uint32_t)(ref & 0xFF)];
    }
}

PM_EXPORT void pm_pass_set_vertex_buffer(PMDevice *d, int slot, void *buffer, uint64_t offset) {
    PM_ENC_SCOPE(PM_ENC_BIND);
    @autoreleasepool {
        if (slot < 0 || slot >= 8) { set_error(d, @"invalid vertex buffer slot"); return; }
        NSUInteger idx = (NSUInteger)(PM_VERTEX_BUFFER_BASE + slot);
        uint32_t bit = 1u << idx;
        PMBindingState *b = &d->bindings;
        if (!(b->vertexBufferSet & bit) || b->vertexBuffers[idx] != buffer || b->vertexOffsets[idx] != offset) {
            PM_ENC_COUNT(PM_ENC_BUFFER_BINDS, d->m4 ? 0 : 1);
            bind_buffer(d, REN(d), PM_STAGE_VERTEX, PM_OBJ(id<MTLBuffer>, buffer), offset, idx,
                        (b->vertexBufferSet & bit) && buffer && b->vertexBuffers[idx] == buffer);
            b->vertexBuffers[idx] = buffer;
            b->vertexOffsets[idx] = offset;
            b->vertexBufferSet |= bit;
        }
    }
}

PM_EXPORT void pm_pass_set_index_buffer(PMDevice *d, void *buffer, int is32) {
    PM_ENC_SCOPE(PM_ENC_BIND);
    @autoreleasepool {
        d->indexBuffer = buffer;
        d->indexType = is32 ? MTLIndexTypeUInt32 : MTLIndexTypeUInt16;
        PM_IF_M4(d) {
            id<MTLBuffer> ib = PM_OBJ(id<MTLBuffer>, buffer);
            d->indexAddress = ib.gpuAddress;
            d->indexLength = ib.length;
            if (d->render) m4_read(d, REN(d), buffer, MTLStageVertex); // indices are fetched for the vertex stage only
        }
    }
}

// kinds: 0 buffer (obj = MTLBuffer, offset), 1 texture (obj = MTLTexture), 2 sampler (obj = MTLSamplerState).
// Bound to both vertex and fragment stages at `index`.
//
// -Dpuremetal.m4PreciseBarriers: the stages a binding at this slot makes its resource reachable to, from the current pipeline's
// reflection (pm_pipeline_attach_mask). Anything the reflection does not describe - no pipeline set yet, a slot it does not name,
// a pipeline built without it - stays on both stages, so a hazard is never dropped on a guess.
static int m4_bind_stages(PMDevice *d, int kind, NSUInteger index) {
    int both = PM_STAGE_VERTEX | PM_STAGE_FRAGMENT;
    if (!d->m4 || !d->m4PreciseBarriers) return both;
    // Resolved when the pipeline was set, and after the caller's unchanged-slot check, so a bind that writes no table slot
    // never looks the reflection up at all.
    if (!d->bindings.bindMaskKnown) return both;
    int stages = kind == 1 ? d->bindings.bindMask.texture[index] : d->bindings.bindMask.buffer[index];
    return stages ? stages : both;
}

// The binding lines of the -Dpuremetal.m4BarrierLog dump: what the resource was bound as and the stages its barrier is for.
API_AVAILABLE(macos(26.0))
static void m4_log_bind(PMDevice *d, const char *kind, NSUInteger index, void *res, int stages) {
    if (!d->m4BarrierLog) return;
    uint64_t frame = atomic_load(&d->m4Seq);
    if (!m4_log_frame(d, frame)) return;
    char stagesText[16], resText[128];
    m4_log_stages(pm_m4_stages(stages), stagesText, sizeof(stagesText));
    m4_log_resource(d, res, resText, sizeof(resText));
    PMM4LogCtx *c = &pm_m4_log; // this thread's encoder; binds are recorded by the render thread only
    NSLog(@"Pure Metal m4 order: frame %llu encoder %d %s bind %s slot=%u stages=%s res=%s", (unsigned long long)frame,
          c->enc ? (int)c->index : -1, c->enc ? c->kind : "?", kind, (unsigned)index, stagesText, resText);
}

PM_EXPORT void pm_pass_bind(PMDevice *d, int count, const int *kinds, const int *indices, void **objs, const uint64_t *offsets) {
    PM_ENC_SCOPE(PM_ENC_BIND);
    @autoreleasepool {
        id<MTLRenderCommandEncoder> e = REN(d);
        for (int i = 0; i < count; i++) {
            int limit = kinds[i] == 0 ? PM_BUFFER_BINDINGS : kinds[i] == 1 ? PM_TEXTURE_BINDINGS : PM_SAMPLER_BINDINGS;
            if (kinds[i] < 0 || kinds[i] > 2 || indices[i] < 0 || indices[i] >= limit) {
                set_error(d, @"invalid resource binding kind or index"); return;
            }
            NSUInteger idx = (NSUInteger)indices[i];
            uint32_t bit = 1u << idx;
            PMBindingState *state = &d->bindings;
            switch (kinds[i]) {
                case 0: {
                    id<MTLBuffer> b = PM_OBJ(id<MTLBuffer>, objs[i]);
                    if (!(state->vertexBufferSet & bit) || state->vertexBuffers[idx] != objs[i] || state->vertexOffsets[idx] != offsets[i]) {
                        // Metal 4 has one table slot for both stages, so the first write is also what the fragment stage reads:
                        // the tracked barrier has to cover the stages of the pipeline's reflection for this slot.
                        int stages = d->m4 ? m4_bind_stages(d, 0, idx) : PM_STAGE_VERTEX;
                        PM_ENC_COUNT(PM_ENC_BUFFER_BINDS, d->m4 ? 0 : 1);
                        bind_buffer(d, e, stages, b, offsets[i], idx,
                                    (state->vertexBufferSet & bit) && b && state->vertexBuffers[idx] == objs[i]);
                        PM_IF_M4(d) m4_log_bind(d, "buffer", idx, objs[i], stages);
                        state->vertexBuffers[idx] = objs[i];
                        state->vertexOffsets[idx] = offsets[i];
                        state->vertexBufferSet |= bit;
                        // One table slot serves both stages: the write above also bound the fragment stage, which the Metal 3 path
                        // binds separately. The benchmark counts logical slot bindings, so neither side counts the second stage.
                        if (d->m4) {
                            state->fragmentBuffers[idx] = objs[i];
                            state->fragmentOffsets[idx] = offsets[i];
                            state->fragmentBufferSet |= bit;
                        }
                    }
                    if (!(state->fragmentBufferSet & bit) || state->fragmentBuffers[idx] != objs[i] || state->fragmentOffsets[idx] != offsets[i]) {
                        // Not counted: the vertex branch above already counted this logical slot, and Metal 4 covers both stages in
                        // one table write (which its own counter records).
                        bind_buffer(d, e, PM_STAGE_FRAGMENT, b, offsets[i], idx,
                                    (state->fragmentBufferSet & bit) && b && state->fragmentBuffers[idx] == objs[i]);
                        state->fragmentBuffers[idx] = objs[i];
                        state->fragmentOffsets[idx] = offsets[i];
                        state->fragmentBufferSet |= bit;
                    }
                    break;
                }
                case 1: {
                    if ((state->textureSet & bit) && state->textures[idx] == objs[i]) break;
                    int stages = d->m4 ? m4_bind_stages(d, 1, idx) : (PM_STAGE_VERTEX | PM_STAGE_FRAGMENT);
                    id<MTLTexture> t = PM_OBJ(id<MTLTexture>, objs[i]);
                    // One logical texture slot covers both stages, and Metal 4 records its single table write itself. The barrier
                    // it registers only names the stages the current pipeline's reflection reads the slot in (both if unknown).
                    PM_ENC_COUNT(PM_ENC_TEXTURE_BINDS, d->m4 ? 0 : 1);
                    bind_texture(d, e, stages, t, idx);
                    PM_IF_M4(d) m4_log_bind(d, "texture", idx, objs[i], stages);
                    state->textures[idx] = objs[i];
                    state->textureSet |= bit;
                    break;
                }
                default: {
                    if ((state->samplerSet & bit) && state->samplers[idx] == objs[i]) break;
                    id<MTLSamplerState> s = PM_OBJ(id<MTLSamplerState>, objs[i]);
                    PM_ENC_COUNT(PM_ENC_TEXTURE_BINDS, d->m4 ? 0 : 1);
                    bind_sampler(d, e, PM_STAGE_VERTEX | PM_STAGE_FRAGMENT, s, idx);
                    state->samplers[idx] = objs[i];
                    state->samplerSet |= bit;
                    break;
                }
            }
        }
    }
}

// -Dpuremetal.m4PreciseBarriers: re-registers the encoder's currently bound resources with the stage masks of the pipeline that
// is now set. Two cases need it: a bind recorded before any pipeline was set (registered for both stages by m4_bind_stages), and
// a slot whose bind was skipped because the same resource was already there while the pipeline changed (its old registration may
// not cover a stage the new pipeline reads). m4_use only emits barriers for stages the encoder has not waited for yet, so the
// extra registration costs a lookup and never a duplicate barrier; it runs once per pipeline change, at the next draw.
API_AVAILABLE(macos(26.0))
static void m4_resolve_bindings(PMDevice *d) {
    if (!d->m4 || !d->m4PreciseBarriers || !d->render || !d->bindings.stageMaskStale) return;
    PMBindingState *b = &d->bindings;
    b->stageMaskStale = false;
    const PMBindMask *mask = b->bindMaskKnown ? &b->bindMask : NULL;
    id<MTLRenderCommandEncoder> e = REN(d);
    for (NSUInteger i = 0; i < PM_BUFFER_BINDINGS; i++) {
        uint32_t bit = 1u << i;
        void *res;
        bool fragment = (b->fragmentBufferSet & bit) != 0;
        if (fragment) res = b->fragmentBuffers[i];
        else if (b->vertexBufferSet & bit) res = b->vertexBuffers[i];
        else continue;
        // The reflection covers the shader slots; a vertex-only attribute slot (never in fragmentBufferSet) falls back to the
        // vertex stage, which pm_pass_set_vertex_buffer already registers it for.
        int fallback = fragment || i < PM_VERTEX_BUFFER_BASE ? (PM_STAGE_VERTEX | PM_STAGE_FRAGMENT) : PM_STAGE_VERTEX;
        int stages = mask && mask->buffer[i] ? mask->buffer[i] : fallback;
        m4_read(d, e, res, pm_m4_stages(stages));
        if (d->m4BarrierLog) m4_log_bind(d, "bound buffer", i, res, stages);
    }
    for (NSUInteger i = 0; i < PM_TEXTURE_BINDINGS; i++) {
        uint32_t bit = 1u << i;
        if (!(b->textureSet & bit)) continue;
        // The tracker is keyed by the resource an access conflicts on, which bind_texture registers through tex_key: a view is
        // its root texture and a texel buffer its backing buffer. Registering the bound view itself would open a second entry
        // with no history, losing the barrier for this read and hiding it from later writes.
        void *res = tex_key_ptr(b->textures[i]);
        int stages = mask && mask->texture[i] ? mask->texture[i] : (PM_STAGE_VERTEX | PM_STAGE_FRAGMENT);
        m4_read(d, e, res, pm_m4_stages(stages));
        if (d->m4BarrierLog) m4_log_bind(d, "bound texture", i, res, stages);
    }
}

PM_EXPORT void pm_pass_set_bytes(PMDevice *d, const void *data, int length, int index) {
    PM_ENC_SCOPE(PM_ENC_BIND);
    @autoreleasepool {
        if (index < 0 || index >= PM_BUFFER_BINDINGS || length < 0 || length > 4096) {
            set_error(d, @"invalid inline buffer binding"); return;
        }
        uint32_t bit = 1u << index;
        if ((d->inlineValid & bit) && !(d->bindings.vertexBufferSet & bit) && !(d->bindings.fragmentBufferSet & bit)
                && d->inlineLengths[index] == length && (length == 0 || memcmp(d->inlineBytes[index], data, (size_t)length) == 0)) {
            return;
        }
        id<MTLRenderCommandEncoder> e = REN(d);
        PM_ENC_COUNT(PM_ENC_BUFFER_BINDS, d->m4 ? 0 : 1);
        bind_bytes(d, e, PM_STAGE_VERTEX | PM_STAGE_FRAGMENT, data, (NSUInteger)length, (NSUInteger)index);
        if (length > 0) memcpy(d->inlineBytes[index], data, (size_t)length);
        d->inlineLengths[index] = (uint16_t)length;
        d->inlineValid |= bit;
        // Inline bytes replace both buffer bindings. Compare contents so writes through the same address are detected.
        d->bindings.vertexBufferSet &= ~(1u << index);
        d->bindings.fragmentBufferSet &= ~(1u << index);
    }
}

PM_EXPORT void pm_pass_draw(PMDevice *d, int prim, int vertexCount, int instanceCount, int firstVertex, int firstInstance) {
    PM_ENC_SCOPE(PM_ENC_DRAW);
    @autoreleasepool {
        if (vertexCount <= 0 || instanceCount <= 0) return;
        PM_IF_M4(d) m4_resolve_bindings(d);
        PM_ENC_COUNT(PM_ENC_DRAWS, 1);
        [REN(d) drawPrimitives:primitive(prim) vertexStart:(NSUInteger)firstVertex vertexCount:(NSUInteger)vertexCount
                 instanceCount:(NSUInteger)instanceCount baseInstance:(NSUInteger)firstInstance];
    }
}

static inline void draw_indexed(PMDevice *d, id<MTLRenderCommandEncoder> e, MTLPrimitiveType p, int count, int instances,
                                uint64_t indexByteOffset, int baseVertex, int baseInstance) {
    if (count <= 0 || instances <= 0) return;
    PM_IF_M4(d) m4_resolve_bindings(d);
    PM_ENC_COUNT(PM_ENC_DRAWS, 1);
    PM_IF_M4(d) {
        [(id<MTL4RenderCommandEncoder>)e drawIndexedPrimitives:p indexCount:(NSUInteger)count indexType:d->indexType
                                                   indexBuffer:d->indexAddress + indexByteOffset
                                             indexBufferLength:d->indexLength - (NSUInteger)indexByteOffset
                                                 instanceCount:(NSUInteger)instances baseVertex:baseVertex
                                                  baseInstance:(NSUInteger)baseInstance];
        return;
    }
    [e drawIndexedPrimitives:p indexCount:(NSUInteger)count indexType:d->indexType
                 indexBuffer:PM_OBJ(id<MTLBuffer>, d->indexBuffer) indexBufferOffset:(NSUInteger)indexByteOffset
               instanceCount:(NSUInteger)instances baseVertex:baseVertex baseInstance:(NSUInteger)baseInstance];
}

static inline uint64_t index_size(PMDevice *d) { return d->indexType == MTLIndexTypeUInt32 ? 4 : 2; }

PM_EXPORT void pm_pass_draw_indexed(PMDevice *d, int prim, int indexCount, int instanceCount, int firstIndex, int vertexOffset,
                                    int firstInstance) {
    PM_ENC_SCOPE(PM_ENC_DRAW);
    @autoreleasepool {
        draw_indexed(d, REN(d), primitive(prim), indexCount, instanceCount, (uint64_t)firstIndex * index_size(d), vertexOffset, firstInstance);
    }
}

// Multi-draws: Metal has no multi-draw call, so each non-empty record is one draw. Each returns the number of draws issued.

// Interleaved {firstIndex, indexCount, vertexOffset} records (VkMultiDrawIndexedInfoEXT layout).
PM_EXPORT int pm_pass_multi_draw_indexed(PMDevice *d, int prim, const int *params, int drawCount, int instanceCount, int firstInstance) {
    PM_ENC_SCOPE(PM_ENC_DRAW);
    @autoreleasepool {
        if (instanceCount <= 0) return 0;
        id<MTLRenderCommandEncoder> e = REN(d);
        MTLPrimitiveType p = primitive(prim);
        uint64_t isz = index_size(d);
        int issued = 0;
        for (int i = 0; i < drawCount; i++) {
            const int *r = params + i * 3;
            if (r[1] <= 0) continue;
            draw_indexed(d, e, p, r[1], instanceCount, (uint64_t)r[0] * isz, r[2], firstInstance);
            issued++;
        }
        return issued;
    }
}

// Separate arrays: byte offsets into the index buffer, index counts, base vertices (GL multiDrawElementsBaseVertex).
PM_EXPORT int pm_pass_multi_draw_indexed_separate(PMDevice *d, int prim, const uint64_t *byteOffsets, const int *counts,
                                                  const int *baseVertices, int drawCount) {
    PM_ENC_SCOPE(PM_ENC_DRAW);
    @autoreleasepool {
        id<MTLRenderCommandEncoder> e = REN(d);
        MTLPrimitiveType p = primitive(prim);
        int issued = 0;
        for (int i = 0; i < drawCount; i++) {
            if (counts[i] <= 0) continue;
            draw_indexed(d, e, p, counts[i], 1, byteOffsets[i], baseVertices[i], 0);
            issued++;
        }
        return issued;
    }
}

// Interleaved {firstVertex, vertexCount} records (VkMultiDrawInfoEXT layout).
PM_EXPORT int pm_pass_multi_draw(PMDevice *d, int prim, const int *params, int drawCount, int instanceCount, int firstInstance) {
    PM_ENC_SCOPE(PM_ENC_DRAW);
    @autoreleasepool {
        if (instanceCount <= 0) return 0;
        id<MTLRenderCommandEncoder> e = REN(d);
        MTLPrimitiveType p = primitive(prim);
        int issued = 0;
        PM_IF_M4(d) m4_resolve_bindings(d);
        for (int i = 0; i < drawCount; i++) {
            const int *r = params + i * 2;
            if (r[1] <= 0) continue;
            [e drawPrimitives:p vertexStart:(NSUInteger)r[0] vertexCount:(NSUInteger)r[1]
                instanceCount:(NSUInteger)instanceCount baseInstance:(NSUInteger)firstInstance];
            issued++;
        }
        PM_ENC_COUNT(PM_ENC_DRAWS, issued);
        return issued;
    }
}

PM_EXPORT int pm_pass_multi_draw_separate(PMDevice *d, int prim, const int *firsts, const int *counts, int drawCount) {
    PM_ENC_SCOPE(PM_ENC_DRAW);
    @autoreleasepool {
        id<MTLRenderCommandEncoder> e = REN(d);
        MTLPrimitiveType p = primitive(prim);
        int issued = 0;
        PM_IF_M4(d) m4_resolve_bindings(d);
        for (int i = 0; i < drawCount; i++) {
            if (counts[i] <= 0) continue;
            [e drawPrimitives:p vertexStart:(NSUInteger)firsts[i] vertexCount:(NSUInteger)counts[i]];
            issued++;
        }
        PM_ENC_COUNT(PM_ENC_DRAWS, issued);
        return issued;
    }
}

// Metal's indirect argument structs share Vulkan's layouts (20 bytes indexed, 16 bytes non-indexed).
PM_EXPORT void pm_pass_draw_indexed_indirect(PMDevice *d, int prim, void *args, uint64_t offset, int drawCount) {
    PM_ENC_SCOPE(PM_ENC_DRAW);
    @autoreleasepool {
        id<MTLRenderCommandEncoder> e = REN(d);
        id<MTLBuffer> b = PM_OBJ(id<MTLBuffer>, args);
        MTLPrimitiveType p = primitive(prim);
        PM_IF_M4(d) m4_resolve_bindings(d);
        PM_ENC_COUNT(PM_ENC_DRAWS, drawCount);
        // The draw arguments are fetched for the draw as a whole, not by a shader stage: keep both stages.
        PM_IF_M4(d) m4_read(d, e, args, MTLStageVertex | MTLStageFragment);
        for (int i = 0; i < drawCount; i++) {
            PM_IF_M4(d) {
                [(id<MTL4RenderCommandEncoder>)e drawIndexedPrimitives:p indexType:d->indexType indexBuffer:d->indexAddress
                                                     indexBufferLength:d->indexLength
                                                        indirectBuffer:b.gpuAddress + offset + (uint64_t)i * 20];
                continue;
            }
            [e drawIndexedPrimitives:p indexType:d->indexType indexBuffer:PM_OBJ(id<MTLBuffer>, d->indexBuffer) indexBufferOffset:0
                      indirectBuffer:b indirectBufferOffset:(NSUInteger)(offset + (uint64_t)i * 20)];
        }
    }
}

PM_EXPORT void pm_pass_draw_indirect(PMDevice *d, int prim, void *args, uint64_t offset, int drawCount) {
    PM_ENC_SCOPE(PM_ENC_DRAW);
    @autoreleasepool {
        id<MTLRenderCommandEncoder> e = REN(d);
        id<MTLBuffer> b = PM_OBJ(id<MTLBuffer>, args);
        MTLPrimitiveType p = primitive(prim);
        PM_IF_M4(d) m4_resolve_bindings(d);
        PM_ENC_COUNT(PM_ENC_DRAWS, drawCount);
        // The draw arguments are fetched for the draw as a whole, not by a shader stage: keep both stages.
        PM_IF_M4(d) m4_read(d, e, args, MTLStageVertex | MTLStageFragment);
        for (int i = 0; i < drawCount; i++) {
            PM_IF_M4(d) {
                [(id<MTL4RenderCommandEncoder>)e drawPrimitives:p indirectBuffer:b.gpuAddress + offset + (uint64_t)i * 16];
                continue;
            }
            [e drawPrimitives:p indirectBuffer:b indirectBufferOffset:(NSUInteger)(offset + (uint64_t)i * 16)];
        }
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Surface (CAMetalLayer from SDL_Metal_GetLayer).

// Frames reach the screen without the render thread ever holding a drawable. The frame's command buffer copies
// the finished image into a staging slot and signals `event`; when the GPU gets there, a listener on `presentQueue`
// (a serial dispatch queue) takes a drawable, draws the newest finished slot into it and presents it from its own
// command queue. Holding a drawable across the frame's GPU work kept all three busy for ~50 ms each and capped the
// frames shown far below the frames rendered; writing it on the frame's queue stalled every later frame.
typedef struct {
    int enabled;                  // option on and vsync on
    uint64_t refreshNs;           // display refresh interval, 0 if unknown
    uint64_t pacingIntervalNs;    // target interval for scheduled presents (multiple of refreshNs), >= refreshNs
    uint64_t expectedIntervalNs;  // expected display interval under the active FPS limit, >= refreshNs
    uint64_t gen;                 // incremented on effective pacing/vsync/refresh/interval changes to drop stale shown callbacks
} PMPacingState;

typedef struct PMShownContext PMShownContext;
typedef struct PMSurface {
    void *layer;           // CAMetalLayer, borrowed from SDL's view
    PMDevice *device;
    PMShownContext *shownContext; // Metal 4 presented handlers can outlive the surface.
    void *dispatch;        // dispatch_queue_t (serial) the listener runs on, retained
    void *listener;        // MTLSharedEventListener, retained
    void *event;           // id<MTLSharedEvent>, retained
    void *presentQueue;    // id<MTLCommandQueue>, retained
    void *sdrPipeline;     // id<MTLRenderPipelineState>, retained, BGRA8Unorm SDR presenting
    void *hdrPipeline;     // id<MTLRenderPipelineState>, retained, RGBA16Float HDR presenting (lazy)
    _Atomic uint64_t targetSize; // packed drawable width/height, read by GPU completion callbacks
    uint64_t eventValue;   // last value signalled (render thread)
    int vsync;             // render thread
    int allowTearing;      // render thread, with vsync off: 1 never syncs, 0 always does, -1 (High Refresh Boost) syncs below 200 Hz
    // Layer settings requested by pm_surface_configure / pm_surface_set_hdr, applied on the present queue before the next drawable
    // is taken (the layer must not change while that queue is inside nextDrawable, and the render thread must not wait for it).
    pthread_mutex_t cfgLock;
    int cfgPending, cfgWidth, cfgHeight, cfgDisplaySync;
    int cfgHdr, cfgHdrPending;
    // HDR highlights (live-toggleable): when enabled the layer is a linear RGBA16Float extended-range surface and the
    // present pass boosts bright world pixels (where alpha < 1) up to slotHdrBoost (1.0 = SDR look). Set by pm_surface_set_hdr_boost.
    int hdr;
    atomic_uint hdrBoostBits;         // float bits of the boost target (from the potential headroom), 1.0f when off
    void *hdrWatcher;                 // PMHdrWatcher, retained (guarded by cfgLock); NULL when HDR is off
    atomic_int hdrLinear;             // the layer holds linear values in the display's own space (else sRGB passthrough); written by the present thread, read by it and by pm_surface_hdr_linear
    float appliedHeadroom;            // last contentsHeadroom committed to CAMetalLayer (0 = standard/untagged, present thread only)
    float hdrSmoothed;                // headroom the present pass uses: eases toward the watcher's value (present thread only)
    uint64_t hdrSmoothedNs;           // when hdrSmoothed was last updated, 0 = never
    void *staging[PM_PRESENT_SLOTS];          // id<MTLTexture>
    // The frame's own render target, retained, when it is presented without a staging copy (see pm_surface_blit).
    _Atomic(void *) direct[PM_PRESENT_SLOTS];
    uint64_t slotValue[PM_PRESENT_SLOTS];     // event value of the frame in each slot
    double slotTime[PM_PRESENT_SLOTS];        // CACurrentMediaTime() when the frame was submitted for presenting
    float slotHdrBoost[PM_PRESENT_SLOTS];     // boost cap snapshotted for this slot's frame in pm_surface_blit
    atomic_int slotBusy[PM_PRESENT_SLOTS];    // set until the slot's frame is presented or skipped
    void *slotsFree;                          // dispatch_semaphore_t counting free slots, retained
    // With vsync every frame is shown in order, so the game must not run ahead by more than this many frames
    // (letting it fill every slot measured ~114 ms of input latency at 60 Hz).
    void *vsyncDepth;                         // dispatch_semaphore_t, retained
    int slotVsync[PM_PRESENT_SLOTS];          // the slot holds a vsync frame (holds a vsyncDepth count)
    uint64_t slotPacingGen[PM_PRESENT_SLOTS]; // pacingState.gen captured when the frame was queued into the slot
    atomic_int pending;                       // listener callbacks not yet finished
    atomic_int shutdown;                      // set by pm_surface_destroy: callbacks release their slots without presenting
    // Mailbox pacing (vsync off): at most two presented frames wait to be shown. Until macOS reports one on screen,
    // a newer finished frame replaces the waiting one instead of queueing behind it (that queue added ~75 ms).
    PMPresentCredits shown;   // two generation-tagged presentation credits
    int waitingSlot;          // finished frame waiting for the screen, or -1 (present dispatch queue only)
    double lastPresent;       // CACurrentMediaTime() of the last present (present dispatch queue only)
    atomic_int onScreenPending;  // presented drawables whose presented handler has not run yet
    atomic_int presentsPending;  // present command buffers whose completion handler has not finished
    // Dev stats, read and reset by pm_surface_take_stats: [0] skipped (a newer frame was ready), [1] dropped (no free
    // slot), [2] presented, [3] shown on screen, [4] submit-to-shown sum in us.
    // [5] GPU time of the present command buffers in us, [6] their count (pm_surface_take_present_gpu).
    // [7] shown frames that followed the previous one by more than expectedIntervalNs + refresh/2 (a refresh slipped),
    // [8] shown frames compared (both need the refresh rate from pm_surface_set_pacing).
    atomic_uint_fast64_t stats[9];
    atomic_int statsEnabled;
    // Protected by cfgLock so the present thread snapshots a coherent (enabled, refreshNs, pacingIntervalNs,
    // expectedIntervalNs, gen) state and presented handlers only compare timestamps from the active generation.
    PMPacingState pacingState;
    uint64_t lastShownNs;         // presentedTime of the previous shown frame in pacingState.gen (guarded by cfgLock)
    uint64_t lastShownSeq;        // present sequence of lastShownNs in pacingState.gen (guarded by cfgLock)
    uint64_t skippedMask;         // bit k set => sequence (lastShownSeq + 1 + k) confirmed skipped with presentedTime <= 0 (cfgLock)
    uint64_t nextPresentSeq;      // monotonically assigned to each committed present (present dispatch queue only)
} PMSurface;

struct PMShownContext {
    pthread_mutex_t lock;
    PMSurface *surface; // guarded by lock
    atomic_uint refs;   // surface owner and one reference per registered handler
};

static void shown_context_release(PMShownContext *c) {
    if (atomic_fetch_sub(&c->refs, 1) == 1) {
        pthread_mutex_destroy(&c->lock);
        free(c);
    }
}

static NSString *const PRESENT_SHADER =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct V { float4 pos [[position]]; };\n"
     "vertex V pm_present_vs(uint vid [[vertex_id]]) {\n"
     "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
     "  V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;\n"
     "}\n"
     "fragment float4 pm_present_fs(V in [[stage_in]], texture2d<float> src [[texture(0)]], constant uint &h [[buffer(0)]]) {\n"
     "  uint2 c = uint2(in.pos.xy);\n"
     "  return float4(src.read(uint2(c.x, h - 1 - c.y)).rgb, 1.0);\n"
     "}\n";

// HDR highlights prototype. The drawable is RGBA16Float and tagged with the extended linear version of the current display's own
// colorspace (see PMHdrWatcher), so the frame's 8-bit values are decoded with the sRGB curve and nothing else: the colors stay
// display-native, as with the untagged BGRA8 layer, and only the transfer curve changes. When no such space can be made for the
// display, p.z is 0 and the shader passes the encoded values through untouched (untagged layer, no boost).
// The boost only touches pixels that are near clipping: white-ish light (the sun) and saturated orange or yellow at full
// strength (lava, fire, glowing blocks). Constants: HDR_WHITE_START and HDR_WARM_START are where each ramp begins (0 to 1),
// HDR_WARM_SAT the saturation a warm pixel needs. The warm mask needs red >= green >= blue and a hue past pure red (so green,
// cyan, blue, magenta and pure red are never boosted).
// p.x is the drawable height, p.y the boost target (1.0 = off), p.z 1 for linear output (p.w is unused).
// q.x is the screen's CURRENT EDR headroom. macOS only grants headroom once content above 1.0 is presented, so the target (p.y)
// comes from the potential headroom and can exceed what the screen offers right now (at rest it is 1.0). The boosted range is
// then rolled off toward lim = min(max(current, HDR_TRIGGER), cap): values up to a knee halfway between 1.0 and lim pass
// untouched, above it the segment [knee, cap] is mapped onto [knee, lim] with x / (1 + k x) (x = m - knee, k = (a - b) / (a b),
// a = cap - knee, b = lim - knee): slope 1 at the knee, monotonic, exactly lim at m = cap, and exactly the identity (k = 0)
// when limit >= cap. It is continuous in limit, cap and m, so no pop as headroom reaches the target or the menu fade moves cap.
// The result is applied as a whole scale so hue holds. The
// trigger keeps a little content above 1.0 even at headroom 1.0 (the system clamps it, which is the same as an SDR clip for these
// near-white pixels) so macOS has a reason to allocate headroom; once it does, the limit follows the current value up.
#define HDR_WHITE_START "0.92"
#define HDR_WARM_START "0.78"
#define HDR_WARM_END "0.90"
#define HDR_WARM_SAT "0.34"
#define HDR_TRIGGER "1.25"
// Shared world highlight weight (0..1): computed at the world/HUD boundary before HUD draws and stored in alpha as (1 - w),
// so subsequent HUD alpha blending (dstA = srcA + dstA*(1-srcA)) multiplies w by (1 - hudCoverage) and translucent HUD pixels
// over non-highlight world pixels can never create false highlights.
// Shaders phase 6 tone curve (P2b grading), per channel: the identity up to the knee (the toe and the midtones are exactly vanilla's), then a quadratic shoulder
// that reaches 1 with slope 0 at the white point 2 - knee (1.3): C1, monotonic, 0 stays 0, everything at or above the white point is exactly 1. Its inverse
// lets the HDR Highlights weight be taken from the pre-tonemap value in every pass that computes it (pm_hdr_world_weight_graded).
#define PM_GRADE_KNEE "0.70"
#define PM_GRADE_CURVE_FN \
    "float3 pm_grade_curve(float3 x) {\n" \
    "  const float k = " PM_GRADE_KNEE ";\n" \
    "  float3 t = clamp((x - k) * (0.5 / (1.0 - k)), 0.0, 1.0);\n" \
    "  return select(x, k + (1.0 - k) * (1.0 - (1.0 - t) * (1.0 - t)), x > k);\n" \
    "}\n" \
    "float3 pm_grade_uncurve(float3 y) {\n" \
    "  const float k = " PM_GRADE_KNEE ";\n" \
    "  float3 u = clamp((y - k) * (1.0 / (1.0 - k)), 0.0, 1.0);\n" \
    "  return select(y, k + 2.0 * (1.0 - k) * (1.0 - sqrt(1.0 - u)), y > k);\n" \
    "}\n"
#define PM_HDR_WORLD_WEIGHT_FN \
    "float pm_hdr_world_weight(float3 rgb) {\n" \
    "  float mx = max(rgb.r, max(rgb.g, rgb.b)), mn = min(rgb.r, min(rgb.g, rgb.b));\n" \
    "  float sat = (mx - mn) / max(mx, 1e-4);\n" \
    "  float luma = dot(rgb, float3(0.2126, 0.7152, 0.0722));\n" \
    "  float white = smoothstep(" HDR_WHITE_START ", 1.0, luma) * (1.0 - smoothstep(0.18, 0.38, sat));\n" \
    "  float t = (rgb.g - rgb.b) / max(rgb.r - rgb.b, 1e-4);\n" \
    "  float hue = smoothstep(-0.04, 0.0, rgb.r - rgb.g) * smoothstep(-0.02, 0.02, rgb.g - rgb.b) * smoothstep(0.08, 0.25, t);\n" \
    "  float warm = smoothstep(" HDR_WARM_START ", " HDR_WARM_END ", mx) * smoothstep(" HDR_WARM_SAT ", 0.55, sat) * hue;\n" \
    "  return max(white, warm);\n" \
    "}\n" \
    PM_GRADE_CURVE_FN \
    "float pm_hdr_world_weight_graded(float3 rgb) { return pm_hdr_world_weight(pm_grade_uncurve(rgb)); }\n"
// Appended to PRESENT_SHADER (same V and vertex function) only when the layer is HDR.
static NSString *const PRESENT_HDR_SHADER =
    @"float3 pm_srgb_decode(float3 c) {\n"
     "  return select(pow((c + 0.055) / 1.055, 2.4), c / 12.92, c <= 0.04045);\n"
     "}\n"
     "fragment float4 pm_present_hdr_fs(V in [[stage_in]], texture2d<float> src [[texture(0)]], constant float4 *pp [[buffer(0)]]) {\n"
     "  float4 p = pp[0], q = pp[1];\n"
     "  uint2 c = uint2(in.pos.xy);\n"
     "  float4 s = src.read(uint2(c.x, uint(p.x) - 1 - c.y));\n"
     "  float3 rgb = s.rgb;\n"
     "  if (p.z < 0.5) return float4(rgb, 1.0);\n"
     // Alpha holds (1 - worldWeight) written at the world/HUD boundary and attenuated by HUD alpha blending:
     // 1 - s.a == worldWeight * (1 - hudCoverage).
     "  float w = saturate(1.0 - s.a);\n"
     "  float cap = max(p.y, 1.0);\n"
     "  float3 lin = pm_srgb_decode(rgb);\n"
     "  float linMax = max(lin.r, max(lin.g, lin.b));\n"
     // Lift boosted warm/white pixels so their peak reaches cap (bounded <= cap for the roll-off and identity at cap == 1).
     "  float targetScale = min(cap / max(linMax, 0.50), cap * 1.45);\n"
     "  float3 outc = lin * mix(1.0, targetScale, w * saturate((cap - 1.0) * 4.0));\n"
     "  float limit = max(q.x, " HDR_TRIGGER ");\n"
     "  float m = max(outc.r, max(outc.g, outc.b));\n"
     "  float lim = min(limit, cap);\n"
     "  float knee = 1.0 + 0.5 * (lim - 1.0);\n"
     "  if (m > knee) {\n"
     "    float a = max(cap - knee, 1e-4), b = max(lim - knee, 1e-4);\n"
     "    float k = max(a - b, 0.0) / (a * b);\n"
     "    float x = m - knee;\n"
     "    outc *= (knee + x / (1.0 + k * x)) / m;\n"
     "  }\n"
     "  return float4(outc, 1.0);\n"
     "}\n";

static int ensure_present_pipeline(PMDevice *d, MTLPixelFormat format, char *err, int errCap) {
    bool isHdr = format == MTLPixelFormatRGBA16Float;
    void **libSlot = isHdr ? &d->presentHdrLibrary : &d->presentLibrary;
    void **pipeSlot = isHdr ? &d->presentHdrPipeline : &d->presentPipeline;
    if (*pipeSlot) return 1;
    NSError *error = nil;
    if (!*libSlot) {
        NSString *source = isHdr ? [PRESENT_SHADER stringByAppendingString:PRESENT_HDR_SHADER] : PRESENT_SHADER;
        id<MTLLibrary> lib = pm_new_library(d, source, nil, &error);
        if (!lib) { pm_copy_string(error.localizedDescription, err, errCap); return 0; }
        *libSlot = pm_retain(lib);
    }
    id<MTLLibrary> lib = PM_OBJ(id<MTLLibrary>, *libSlot);
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.label = isHdr ? @"Pure Metal present (HDR)" : @"Pure Metal present";
    p.vertexFunction = [lib newFunctionWithName:@"pm_present_vs"];
    p.fragmentFunction = [lib newFunctionWithName:isHdr ? @"pm_present_hdr_fs" : @"pm_present_fs"];
    p.colorAttachments[0].pixelFormat = format;
    id<MTLRenderPipelineState> state = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error];
    if (!state) { pm_copy_string(error.localizedDescription, err, errCap); return 0; }
    *pipeSlot = pm_retain(state);
    return 1;
}

static NSString *const ALPHA_ZERO_SHADER =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     PM_HDR_WORLD_WEIGHT_FN
     "struct V { float4 pos [[position]]; };\n"
     "vertex V pm_alpha_vs(uint vid [[vertex_id]]) {\n"
     "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
     "  V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;\n"
     "}\n"
     // Apple Silicon tile-memory framebuffer fetch: computes world highlight weight before HUD draws and stores (1 - w) in alpha.
     "fragment float4 pm_alpha_zero_fs(float4 cur [[color(0)]]) {\n"
     "  return float4(0.0, 0.0, 0.0, 1.0 - pm_hdr_world_weight(cur.rgb));\n"
     "}\n"
     // Shaders phase 6: the same weight from the pre-tonemap value (the world was graded by the P2b resolve this frame).
     "fragment float4 pm_alpha_zero_graded_fs(float4 cur [[color(0)]]) {\n"
     "  return float4(0.0, 0.0, 0.0, 1.0 - pm_hdr_world_weight_graded(cur.rgb));\n"
     "}\n"
     // Zeroes world target alpha in-pass after opaque draws so translucent draws accumulate coverage into alpha cleanly.
     "fragment float4 pm_zero_alpha_only_fs() {\n"
     "  return float4(0.0);\n"
     "}\n";

static int alpha_zero_depth_slot(MTLPixelFormat depthFormat) {
    if (depthFormat == MTLPixelFormatInvalid) return 0;
    if (depthFormat == MTLPixelFormatDepth32Float) return 1;
    if (depthFormat == MTLPixelFormatDepth32Float_Stencil8) return 2;
    return -1;
}

static id<MTLRenderPipelineState> ensure_alpha_write_pipeline(
    PMDevice *d, void **cache, MTLPixelFormat *cacheFormats,
    MTLPixelFormat colorFormat, MTLPixelFormat depthFormat, NSString *fragName, NSString *label, bool optional
) {
    int slot = alpha_zero_depth_slot(depthFormat);
    if (slot < 0) return nil;
    if (cache[slot] && cacheFormats[slot] == colorFormat) {
        return PM_OBJ(id<MTLRenderPipelineState>, cache[slot]);
    }
    NSError *error = nil;
    if (!d->alphaZeroLibrary) {
        id<MTLLibrary> lib = pm_new_library(d, ALPHA_ZERO_SHADER, nil, &error);
        if (!lib) {
            if (optional) NSLog(@"Pure Metal: %@ shaders failed to compile (%@)", label, error.localizedDescription);
            else set_error(d, error.localizedDescription);
            return nil;
        }
        d->alphaZeroLibrary = pm_retain(lib);
    }
    if (!d->alphaZeroDepthState) {
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = MTLCompareFunctionAlways;
        dd.depthWriteEnabled = NO;
        id<MTLDepthStencilState> ds = [DEV_MTL(d) newDepthStencilStateWithDescriptor:dd];
        if (!ds) return nil;
        d->alphaZeroDepthState = pm_retain(ds);
    }
    id<MTLLibrary> lib = PM_OBJ(id<MTLLibrary>, d->alphaZeroLibrary);
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.label = label;
    p.vertexFunction = [lib newFunctionWithName:@"pm_alpha_vs"];
    p.fragmentFunction = [lib newFunctionWithName:fragName];
    p.colorAttachments[0].pixelFormat = colorFormat;
    p.colorAttachments[0].writeMask = MTLColorWriteMaskAlpha;
    if (depthFormat != MTLPixelFormatInvalid) {
        p.depthAttachmentPixelFormat = depthFormat;
        if (depthFormat == MTLPixelFormatDepth32Float_Stencil8) p.stencilAttachmentPixelFormat = depthFormat;
    }
    id<MTLRenderPipelineState> state = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error];
    if (!state) {
        if (optional) NSLog(@"Pure Metal: %@ pipeline failed to build (%@)", label, error.localizedDescription);
        else set_error(d, error.localizedDescription);
        return nil;
    }
    pm_release(cache[slot]);
    cache[slot] = pm_retain(state);
    cacheFormats[slot] = colorFormat;
    return state;
}

static id<MTLRenderPipelineState> ensure_alpha_zero_pipeline(PMDevice *d, MTLPixelFormat colorFormat, MTLPixelFormat depthFormat) {
    return ensure_alpha_write_pipeline(
        d, d->alphaZeroPipelines, d->alphaZeroColorFormats,
        colorFormat, depthFormat, @"pm_alpha_zero_fs", @"Pure Metal HDR world mask", false
    );
}

static id<MTLRenderPipelineState> ensure_alpha_zero_graded_pipeline(PMDevice *d, MTLPixelFormat colorFormat, MTLPixelFormat depthFormat) {
    return ensure_alpha_write_pipeline(
        d, d->alphaZeroGradedPipelines, d->alphaZeroGradedColorFormats,
        colorFormat, depthFormat, @"pm_alpha_zero_graded_fs", @"Pure Metal HDR world mask (graded)", false
    );
}

static id<MTLRenderPipelineState> ensure_tx_alpha_clear_pipeline(PMDevice *d, MTLPixelFormat colorFormat, MTLPixelFormat depthFormat) {
    if (d->txAlphaClearFailed) return nil;
    id<MTLRenderPipelineState> state = ensure_alpha_write_pipeline(
        d, d->txAlphaClearPipelines, d->txAlphaClearColorFormats,
        colorFormat, depthFormat, @"pm_zero_alpha_only_fs", @"Pure Metal temporal opaque mark", true
    );
    // Optional: a build failure only turns the reactive mask off (zero mask), it is not retried every frame.
    if (!state && alpha_zero_depth_slot(depthFormat) >= 0) d->txAlphaClearFailed = 1;
    return state;
}

// Color formats whose alpha channel the reactive mark can clear and the reactive kernel can read back.
static bool tx_alpha_format(MTLPixelFormat f) {
    switch (f) {
        case MTLPixelFormatRGBA8Unorm: case MTLPixelFormatRGBA8Unorm_sRGB:
        case MTLPixelFormatBGRA8Unorm: case MTLPixelFormatBGRA8Unorm_sRGB:
        case MTLPixelFormatRGB10A2Unorm: case MTLPixelFormatBGR10A2Unorm:
        case MTLPixelFormatRGBA16Float: case MTLPixelFormatRGBA16Unorm: case MTLPixelFormatRGBA32Float:
            return true;
        default:
            return false;
    }
}

static bool same_texture_view(void *a, void *b) {
    if (a == b) return true;
    if (!a || !b || root_texture(a) != root_texture(b)) return false;
    id<MTLTexture> ta = PM_OBJ(id<MTLTexture>, a), tb = PM_OBJ(id<MTLTexture>, b);
    return ta.parentRelativeLevel == tb.parentRelativeLevel
        && ta.parentRelativeSlice == tb.parentRelativeSlice
        && ta.width == tb.width && ta.height == tb.height;
}

// HDR Highlights: called at the world/HUD boundary (FogRenderer.endFrame) so world highlight weight is computed from pre-HUD
// world RGB and stored in alpha as (1 - w) before GuiRenderer draws the 2D HUD and menus (whose alpha writes attenuate it).
// Zero extra passes when folded into the RenderScale upscale draw or drawn directly into the parked world render pass.
// `graded`: the Shaders P2b resolve graded the world this frame, so the weight is taken from the pre-tonemap value (pm_hdr_world_weight_graded) in whichever
// pass computes it (the folded upscale reads d->hdrGraded). pm_clear_alpha is the ungraded call.
PM_EXPORT void pm_clear_alpha_graded(PMDevice *d, void *colorView, int graded);
PM_EXPORT void pm_clear_alpha(PMDevice *d, void *colorView) {
    pm_clear_alpha_graded(d, colorView, 0);
}

PM_EXPORT void pm_clear_alpha_graded(PMDevice *d, void *colorView, int graded) {
    PM_ENC_SCOPE(PM_ENC_PASS);
    @autoreleasepool {
        if (!colorView || !d) return;
        d->hdrGraded = graded ? 1 : 0;
        if (d->bgDst && same_texture_view(d->bgDst, colorView)) {
            d->bgZeroAlpha = true;
            return;
        }
        id<MTLTexture> color = PM_OBJ(id<MTLTexture>, colorView);
        // Native 100% scale hot path: the world's last render pass is still parked on this exact subresource and full extent.
        if (!d->render && d->parked && d->parkedColors[0]
            && same_texture_view(d->parkedColors[0], colorView)
            && find_clear(d, colorView) < 0
            && d->parkedWidth == (int)color.width && d->parkedHeight == (int)color.height) {
            bool singleColor = true;
            for (int i = 1; i < PM_MAX_COLOR; i++) if (d->parkedColors[i]) { singleColor = false; break; }
            if (singleColor) {
                id<MTLTexture> c = PM_OBJ(id<MTLTexture>, d->parkedColors[0]);
                MTLPixelFormat dfmt = d->parkedDepth ? PM_OBJ(id<MTLTexture>, d->parkedDepth).pixelFormat : MTLPixelFormatInvalid;
                id<MTLRenderPipelineState> pipe = graded ? ensure_alpha_zero_graded_pipeline(d, c.pixelFormat, dfmt) : ensure_alpha_zero_pipeline(d, c.pixelFormat, dfmt);
                if (pipe) {
                    id<MTLRenderCommandEncoder> enc = PM_OBJ(id<MTLRenderCommandEncoder>, d->parked);
                    [enc setRenderPipelineState:pipe];
                    if (dfmt != MTLPixelFormatInvalid) [enc setDepthStencilState:PM_OBJ(id<MTLDepthStencilState>, d->alphaZeroDepthState)];
                    [enc setViewport:(MTLViewport){ 0.0, 0.0, (double)d->parkedWidth, (double)d->parkedHeight, 0.0, 1.0 }];
                    [enc setScissorRect:(MTLScissorRect){ 0, 0, (NSUInteger)d->parkedWidth, (NSUInteger)d->parkedHeight }];
                    [enc setCullMode:MTLCullModeNone];
                    [enc setTriangleFillMode:MTLTriangleFillModeFill];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    // Invalidate cached encoder state so a subsequent resumed pass re-binds its own pipeline/depth/fill state.
                    d->bindings.pipeline = NULL;
                    d->bindings.depth = NULL;
                    d->stateSet = 0;
                    return;
                }
            }
        }
        // Fallback (e.g. direct MetalFX Temporal, post-effect, or passTiming): alpha-only tile pass on colorView.
        end_parked(d);
        end_blit(d);
        id<MTLRenderPipelineState> pipe = graded ? ensure_alpha_zero_graded_pipeline(d, color.pixelFormat, MTLPixelFormatInvalid)
                                                 : ensure_alpha_zero_pipeline(d, color.pixelFormat, MTLPixelFormatInvalid);
        if (!pipe) return;
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return;
        MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
        rp.colorAttachments[0].texture = color;
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        bool timed = !d->m4 && d->passTiming && pass_time_begin(d, cb, rp, "Pure Metal HDR mask", (int)color.width, (int)color.height, false);
        int m4Key = d->m4 && d->passTiming ? pass_time_key(d, "Pure Metal HDR mask", (int)color.width, (int)color.height, false) : -1;
        id<MTLRenderCommandEncoder> enc = new_render_encoder(d, cb, rp, "Pure Metal HDR mask", m4Key);
        if (!enc && timed) pass_time_undo(d);
        if (!enc) return;
        enc.label = @"Pure Metal HDR mask";
        d->stats[0]++;
        PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
        d->stats[4] += color.allocatedSize;
        d->stats[5] += color.allocatedSize;
        [enc setRenderPipelineState:pipe];
        [enc setViewport:(MTLViewport){ 0.0, 0.0, (double)color.width, (double)color.height, 0.0, 1.0 }];
        [enc setScissorRect:(MTLScissorRect){ 0, 0, color.width, color.height }];
        [enc setCullMode:MTLCullModeNone];
        [enc setTriangleFillMode:MTLTriangleFillModeFill];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        PM_IF_M4(d) m4_ts_render_close(d, (id<MTL4RenderCommandEncoder>)enc);
        [enc endEncoding];
    }
}


// Full-screen pass that resamples `src` (bilinear) into the target, with optional contrast-adaptive sharpening:
// each pixel is pushed away from its four neighbours, less where it is already near black or white so edges do not ring.
static NSString *const UPSCALE_SHADER =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     PM_HDR_WORLD_WEIGHT_FN
     "struct V { float4 pos [[position]]; };\n"
     "vertex V pm_upscale_vs(uint vid [[vertex_id]]) {\n"
     "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
     "  V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;\n"
     "}\n"
     "fragment float4 pm_upscale_fs(V in [[stage_in]], texture2d<float> src [[texture(0)]], sampler smp [[sampler(0)]],\n"
     "                              constant float4 &p [[buffer(0)]]) {\n"
     "  float2 uv = in.pos.xy * p.xy;\n"
     "  float4 c = src.sample(smp, uv);\n"
     "  float3 rgb = c.rgb;\n"
     "  if (p.z > 0.0) {\n"
     "    float2 t = 1.0 / float2(src.get_width(), src.get_height());\n"
     "    float3 n = src.sample(smp, uv - float2(0.0, t.y)).rgb, s = src.sample(smp, uv + float2(0.0, t.y)).rgb;\n"
     "    float3 w = src.sample(smp, uv - float2(t.x, 0.0)).rgb, e = src.sample(smp, uv + float2(t.x, 0.0)).rgb;\n"
     "    float3 mn = min(rgb, min(min(n, s), min(w, e))), mx = max(rgb, max(max(n, s), max(w, e)));\n"
     "    float3 amp = sqrt(saturate(min(mn, 1.0 - mx) / max(mx, 1e-4)));\n"
     "    float3 k = -amp * mix(0.08, 0.2, p.z);\n"
     "    rgb = saturate((rgb + (n + s + w + e) * k) / (1.0 + 4.0 * k));\n"
     "  }\n"
     "  float a = p.w > 0.5 ? (1.0 - (p.w > 1.5 ? pm_hdr_world_weight_graded(rgb) : pm_hdr_world_weight(rgb))) : c.a;\n"
     "  return float4(rgb, a);\n"
     "}\n";

static int ensure_upscale_pipeline(PMDevice *d, MTLPixelFormat format) {
    if (d->upscalePipeline && d->upscaleFormat == format && d->upscaleSampler) return 1;
    NSError *error = nil;
    id<MTLLibrary> lib = pm_new_library(d, UPSCALE_SHADER, nil, &error);
    if (!lib) { set_error(d, error.localizedDescription); return 0; }
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.label = @"Pure Metal upscale";
    p.vertexFunction = [lib newFunctionWithName:@"pm_upscale_vs"];
    p.fragmentFunction = [lib newFunctionWithName:@"pm_upscale_fs"];
    p.colorAttachments[0].pixelFormat = format;
    id<MTLRenderPipelineState> state = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error];
    if (!state) { set_error(d, error.localizedDescription); return 0; }
    pm_release(d->upscalePipeline);
    d->upscalePipeline = pm_retain(state);
    d->upscaleFormat = format;
    if (!d->upscaleSampler) {
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = MTLSamplerMinMagFilterLinear;
        sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.supportArgumentBuffers = d->m4 != 0;
        id<MTLSamplerState> sampler = [DEV_MTL(d) newSamplerStateWithDescriptor:sd];
        if (!sampler) { set_error(d, @"could not create the upscale sampler"); return 0; }
        d->upscaleSampler = pm_retain(sampler);
    }
    return 1;
}

// The upscale pipeline for a pass that also has a Depth32Float attachment (the pass keeps its depth; this draw ignores it).
static int ensure_upscale_depth_pipeline(PMDevice *d, MTLPixelFormat format) {
    if (!ensure_upscale_pipeline(d, format)) return 0;
    if (d->upscaleDepthPipeline && d->upscaleDepthFormat == format) return 1;
    NSError *error = nil;
    id<MTLLibrary> lib = pm_new_library(d, UPSCALE_SHADER, nil, &error);
    if (!lib) { set_error(d, error.localizedDescription); return 0; }
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.label = @"Pure Metal upscale (depth pass)";
    p.vertexFunction = [lib newFunctionWithName:@"pm_upscale_vs"];
    p.fragmentFunction = [lib newFunctionWithName:@"pm_upscale_fs"];
    p.colorAttachments[0].pixelFormat = format;
    p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    id<MTLRenderPipelineState> state = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error];
    if (!state) { set_error(d, error.localizedDescription); return 0; }
    pm_release(d->upscaleDepthPipeline);
    d->upscaleDepthPipeline = pm_retain(state);
    d->upscaleDepthFormat = format;
    return 1;
}

// Forward declaration for fast FP16 graded resolve used in draw_stretch (defined next to pm_shaders_resolve_graded).
static bool draw_grade_fast(PMDevice *d, id<MTLRenderCommandEncoder> e, id<MTLTexture> src, int width, int height, bool withDepth, bool zeroAlpha,
                            uint32_t resolveFrame, float resolveAmp);

// Bilinear stretch of `src` over the whole of a `width`x`height` target; the pipeline must already exist.
static void draw_stretch(PMDevice *d, id<MTLRenderCommandEncoder> e, id<MTLTexture> src, int width, int height, bool withDepth, float sharpness, bool zeroAlpha,
                         bool resolve, uint32_t resolveFrame, float resolveAmp) {
    if (resolve) {
        if (d->shGradeOn && draw_grade_fast(d, e, src, width, height, withDepth, zeroAlpha, resolveFrame, resolveAmp)) return;
        // The Shaders P2b resolve of the RGBA16F world, folded into the pass that loads its 8-bit target (see pm_shaders_resolve).
        [e setRenderPipelineState:PM_OBJ(id<MTLRenderPipelineState>, withDepth ? d->shResolveDepthPipeline : d->shResolvePipeline)];
        [e setViewport:(MTLViewport){ 0.0, 0.0, (double)width, (double)height, 0.0, 1.0 }];
        [e setScissorRect:(MTLScissorRect){ 0, 0, (NSUInteger)width, (NSUInteger)height }];
        [e setCullMode:MTLCullModeNone];
        bind_texture(d, e, PM_STAGE_FRAGMENT, src, 0);
        uint32_t rp[4];
        memcpy(&rp[0], &resolveAmp, sizeof(float));
        rp[1] = resolveFrame;
        rp[2] = zeroAlpha ? 1u : 0u;
        rp[3] = d->shGradeOn ? 1u : 0u;
        bind_bytes(d, e, PM_STAGE_FRAGMENT, rp, sizeof(rp), 0);
        bind_bytes(d, e, PM_STAGE_FRAGMENT, d->shGrade, sizeof(d->shGrade), 1);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        return;
    }
    [e setRenderPipelineState:PM_OBJ(id<MTLRenderPipelineState>, withDepth ? d->upscaleDepthPipeline : d->upscalePipeline)];
    [e setViewport:(MTLViewport){ 0.0, 0.0, (double)width, (double)height, 0.0, 1.0 }];
    [e setScissorRect:(MTLScissorRect){ 0, 0, (NSUInteger)width, (NSUInteger)height }];
    [e setCullMode:MTLCullModeNone];
    bind_texture(d, e, PM_STAGE_FRAGMENT, src, 0);
    bind_sampler(d, e, PM_STAGE_FRAGMENT, PM_OBJ(id<MTLSamplerState>, d->upscaleSampler), 0);
    float params[4] = { 1.0f / (float)width, 1.0f / (float)height, sharpness, zeroAlpha ? (d->hdrGraded ? 2.0f : 1.0f) : 0.0f };
    bind_bytes(d, e, PM_STAGE_FRAGMENT, params, sizeof(params), 0);
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
}

// Encodes the pending stretch as a pass of its own (nothing folded it into a pass that loads the target).
static void flush_backdrop(PMDevice *d) {
    if (!d->bgDst) return;
    void *dstHandle = d->bgDst, *srcHandle = d->bgSrc;
    float sharp = d->bgSharp;
    bool zeroAlpha = d->bgZeroAlpha;
    bool resolve = d->bgResolve;
    uint32_t resolveFrame = d->bgFrame;
    float resolveAmp = d->bgAmp;
    d->bgDst = d->bgSrc = NULL;
    d->bgSharp = 0.0f;
    d->bgZeroAlpha = false;
    d->bgResolve = false;
    id<MTLTexture> dst = PM_OBJ(id<MTLTexture>, dstHandle);
    if (resolve ? ensure_shaders_resolve_pipeline(d, dst.pixelFormat) : ensure_upscale_pipeline(d, dst.pixelFormat)) {
        MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
        rp.colorAttachments[0].texture = dst;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLCommandBuffer> bcb = raw_cb(d);
        bool timed = !d->m4 && d->passTiming && pass_time_begin(d, bcb, rp, "Pure Metal upscale", (int)dst.width, (int)dst.height, false);
        int m4Key = d->m4 && d->passTiming ? pass_time_key(d, "Pure Metal upscale", (int)dst.width, (int)dst.height, false) : -1;
        id<MTLRenderCommandEncoder> e = new_render_encoder(d, bcb, rp, "Pure Metal upscale", m4Key);
        if (!e && timed) pass_time_undo(d);
        if (e) {
            e.label = @"Pure Metal upscale";
            d->stats[0]++;
            PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
            d->stats[5] += dst.allocatedSize;
            draw_stretch(d, e, PM_OBJ(id<MTLTexture>, srcHandle), (int)dst.width, (int)dst.height, false, sharp, zeroAlpha, resolve, resolveFrame, resolveAmp);
            PM_IF_M4(d) m4_ts_render_close(d, (id<MTL4RenderCommandEncoder>)e);
            [e endEncoding];
        } else if (resolve) {
            // A folded shaders resolve stays a soft failure like the own-pass one: this frame's world is lost, the device stays
            // healthy, and the next pm_shaders_resolve refuses so Java turns the HDR target off.
            d->shDeferredResolveFailed = 1;
            NSLog(@"Pure Metal: could not create the encoder for the folded shaders resolve; the HDR world target turns off");
        } else {
            set_error(d, @"could not create the upscale encoder");
        }
    }
    pm_release(dstHandle);
    pm_release(srcHandle);
}

// Keep MetalFX-only cleanup separate: bilinear rendering still needs the common upscale pipeline/sampler.
static void reset_metalfx(PMDevice *d) {
    @autoreleasepool {
        pm_release(d->fxScaler);
        pm_release(d->fxOut);
        d->fxScaler = NULL;
        d->fxOut = NULL;
        d->fxAllocFailed = 0;
    }
}

// Drops the temporal scaler and its textures (the compute pipelines are kept for the next use).
static void reset_temporal(PMDevice *d) {
    @autoreleasepool {
        pm_release(d->txScaler);
        pm_release(d->txColor);
        pm_release(d->txMotion);
        pm_release(d->txDepth);
        pm_release(d->txOut);
        pm_release(d->txExposure);
        pm_release(d->txReactive);
        d->txScaler = d->txColor = d->txMotion = d->txDepth = d->txOut = d->txExposure = d->txReactive = NULL;
        d->txPrepared = d->txDirect = d->txDynamic = d->txDynamicAttempted = d->txColorWrite = 0;
        d->txReactiveEnabled = d->txReactiveAttempted = 0;
        d->txSpan = 0;
        d->txCapW = d->txCapH = d->txOutW = d->txOutH = 0;
        d->txMinScale = d->txMaxScale = 0.0f;
    }
}

// Drop all inactive upscale state; pending command buffers retain the resources they encoded.
PM_EXPORT void pm_upscale_reset(PMDevice *d) {
    @autoreleasepool {
        reset_metalfx(d);
        reset_temporal(d);
        d->txAllocFailed = 0;
        d->txFailDynamic = 0;
        d->txFailReactive = 0;
        d->txReactiveUnsupported = 0;
        if (d->bgDst) current_cb(d); // encodes the pending stretch with the pipeline that is about to go
        pm_release(d->upscalePipeline);
        pm_release(d->upscaleDepthPipeline);
        pm_release(d->upscaleSampler);
        d->upscalePipeline = NULL;
        d->upscaleDepthPipeline = NULL;
        d->upscaleSampler = NULL;
    }
}

// The scalers come from the MTL4Compiler on the Metal 4 path (their encode call takes an MTL4CommandBuffer). The Base protocols carry
// every property both flavors share.
static id<MTLFXSpatialScalerBase> new_spatial_scaler(PMDevice *d, MTLFXSpatialScalerDescriptor *desc) {
    PM_IF_M4(d) return [desc newSpatialScalerWithDevice:DEV_MTL(d) compiler:PM_OBJ(id<MTL4Compiler>, d->mtl4Compiler)];
    return [desc newSpatialScalerWithDevice:DEV_MTL(d)];
}

static id<MTLFXTemporalScalerBase> new_temporal_scaler(PMDevice *d, MTLFXTemporalScalerDescriptor *desc) {
    PM_IF_M4(d) return [desc newTemporalScalerWithDevice:DEV_MTL(d) compiler:PM_OBJ(id<MTL4Compiler>, d->mtl4Compiler)];
    return [desc newTemporalScalerWithDevice:DEV_MTL(d)];
}

// The scaler encodes its own passes, which nothing orders behind the pass that produced its input in Metal 4: a fence encoder does
// (and another one orders what reads its output).
static void encode_scaler(PMDevice *d, id scaler, id<MTLCommandBuffer> cb, bool temporal) {
    PM_IF_M4(d) {
        id<MTL4CommandBuffer> cb4 = (id<MTL4CommandBuffer>)cb;
        m4_fence(d, cb4);
        if (temporal) [(id<MTL4FXTemporalScaler>)scaler encodeToCommandBuffer:cb4];
        else [(id<MTL4FXSpatialScaler>)scaler encodeToCommandBuffer:cb4];
        // What it wrote is not tracked: a second fence holds back everything that reads it, and starts a new epoch.
        if (!d->m4FullBarriers) m4_fence(d, cb4);
        return;
    }
    if (temporal) [(id<MTLFXTemporalScaler>)scaler encodeToCommandBuffer:cb];
    else [(id<MTLFXSpatialScaler>)scaler encodeToCommandBuffer:cb];
}

// MetalFX spatial upscale of `src` into d->fxOut (full size); returns that texture, or nil to fall back to bilinear.
static id<MTLTexture> metalfx_upscale(PMDevice *d, id<MTLCommandBuffer> cb, id<MTLTexture> src, id<MTLTexture> dst) {
    if (d->fxUnsupported) return nil;
    int sameKey = d->fxInW == src.width && d->fxInH == src.height && d->fxOutW == dst.width && d->fxOutH == dst.height
        && d->fxFormat == dst.pixelFormat && d->fxSrcFormat == src.pixelFormat;
    if (!d->fxScaler && d->fxAllocFailed && sameKey) return nil; // allocation failed for these sizes: bilinear until they change
    if (!d->fxScaler || !sameKey) {
        pm_release(d->fxScaler);
        pm_release(d->fxOut);
        d->fxScaler = NULL;
        d->fxOut = NULL;
        d->fxAllocFailed = 0;
        if (![MTLFXSpatialScalerDescriptor supportsDevice:DEV_MTL(d)]) { d->fxUnsupported = 1; return nil; }
        MTLFXSpatialScalerDescriptor *desc = [MTLFXSpatialScalerDescriptor new];
        desc.inputWidth = src.width;
        desc.inputHeight = src.height;
        desc.outputWidth = dst.width;
        desc.outputHeight = dst.height;
        desc.colorTextureFormat = src.pixelFormat;
        desc.outputTextureFormat = dst.pixelFormat;
        desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
        id<MTLFXSpatialScalerBase> scaler = new_spatial_scaler(d, desc);
        if (!scaler) { d->fxUnsupported = 1; return nil; }
        if ((src.usage & scaler.colorTextureUsage) != scaler.colorTextureUsage) {
            NSLog(@"Pure Metal: MetalFX needs input usage %lu, the world target has %lu; using bilinear",
                  (unsigned long)scaler.colorTextureUsage, (unsigned long)src.usage);
            d->fxUnsupported = 1;
            return nil;
        }
        // Its own output texture: the usage MetalFX writes with would keep the main target from being compressed.
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:dst.pixelFormat
                                                                                       width:dst.width height:dst.height mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = scaler.outputTextureUsage | MTLTextureUsageShaderRead;
        id<MTLTexture> out = [DEV_MTL(d) newTextureWithDescriptor:td];
        if (!out) {
            // Out of memory, not missing support: bilinear for these sizes, tried again when they change.
            NSLog(@"Pure Metal: could not allocate the MetalFX output texture; using bilinear");
            d->fxInW = src.width;
            d->fxInH = src.height;
            d->fxOutW = dst.width;
            d->fxOutH = dst.height;
            d->fxFormat = dst.pixelFormat;
            d->fxSrcFormat = src.pixelFormat;
            d->fxAllocFailed = 1;
            return nil;
        }
        out.label = @"Pure Metal MetalFX output";
        d->fxScaler = pm_retain(scaler);
        d->fxOut = pm_retain(out);
        d->fxInW = src.width;
        d->fxInH = src.height;
        d->fxOutW = dst.width;
        d->fxOutH = dst.height;
        d->fxFormat = dst.pixelFormat;
        d->fxSrcFormat = src.pixelFormat;
    }
    id<MTLFXSpatialScalerBase> scaler = PM_OBJ(id<MTLFXSpatialScalerBase>, d->fxScaler);
    id<MTLTexture> out = PM_OBJ(id<MTLTexture>, d->fxOut);
    scaler.colorTexture = src;
    scaler.inputContentWidth = src.width;
    scaler.inputContentHeight = src.height;
    scaler.outputTexture = out;
    encode_scaler(d, scaler, cb, false);
    // Encoding has captured these resources. The cached scaler must not own an old world texture between frames.
    scaler.colorTexture = nil;
    scaler.outputTexture = nil;
    return out;
}

// ---- MetalFX temporal upscaling -------------------------------------------------------------------------------------
// pm_temporal_prepare runs before the hand is drawn: it turns the world's depth into the scaler's motion vectors (camera
// motion only: each pixel is reprojected into the previous frame with the previous view-projection) and a depth copy.
// pm_temporal_upscale runs at the end of the world: it patches the hand's pixels (the hand clears the depth to 0 and
// draws on top, and is fixed on screen, so its motion is zero), then feeds the scaler.

static NSString *const TEMPORAL_SHADER =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct TxParams { float4x4 invCur; float4x4 prevVP; float4 camDelta; };\n"
     "inline float2 pm_tx_reproject(uint2 gid, float2 size, float d, constant TxParams &p) {\n"
     "  float2 uv = (float2(gid) + 0.5) / size;\n"
     "  float2 ndc = float2(uv.x * 2.0 - 1.0, uv.y * 2.0 - 1.0);\n"
     "  float4 rel = p.invCur * float4(ndc, d, 1.0);\n"
     "  float4 prev = float4(0.0);\n"
     "  if (d <= 0.0 || abs(rel.w) < 1e-6) {\n"
     "    // Sky (nothing at infinity to unproject): only the camera's rotation moves it, so reproject the view ray as a direction.\n"
     "    float4 nearPoint = p.invCur * float4(ndc, 1.0, 1.0);\n"
     "    if (abs(nearPoint.w) > 1e-6) prev = p.prevVP * float4(nearPoint.xyz / nearPoint.w, 0.0);\n"
     "  } else {\n"
     "    prev = p.prevVP * float4(rel.xyz / rel.w + p.camDelta.xyz, 1.0);\n"
     "  }\n"
     "  float2 mv = float2(0.0);\n"
     "  if (prev.w > 1e-5) {\n"
     "    float2 n = prev.xy / prev.w;\n"
     "    mv = clamp((float2(n.x * 0.5 + 0.5, n.y * 0.5 + 0.5) - uv) * size, -size, size);\n"
     "  }\n"
     "  return mv;\n"
     "}\n"
     "kernel void pm_tx_motion(texture2d<float, access::read> depth [[texture(0)]],\n"
     "                         texture2d<float, access::write> motion [[texture(1)]],\n"
     "                         texture2d<float, access::write> depthOut [[texture(2)]],\n"
     "                         constant TxParams &p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {\n"
     "  if (gid.x >= depth.get_width() || gid.y >= depth.get_height()) return;\n"
     "  float d = depth.read(gid).r;\n"
     "  motion.write(float4(pm_tx_reproject(gid, float2(depth.get_width(), depth.get_height()), d, p), 0.0, 0.0), gid);\n"
     "  depthOut.write(float4(d, 0.0, 0.0, 0.0), gid);\n"
     "}\n"
     "kernel void pm_tx_motion_reactive(texture2d<float, access::read> depth [[texture(0)]],\n"
     "                                  texture2d<float, access::write> motion [[texture(1)]],\n"
     "                                  texture2d<float, access::write> depthOut [[texture(2)]],\n"
     "                                  texture2d<float, access::read> colorIn [[texture(3)]],\n"
     "                                  texture2d<float, access::write> reactiveOut [[texture(5)]],\n"
     "                                  constant TxParams &p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {\n"
     "  if (gid.x >= depth.get_width() || gid.y >= depth.get_height()) return;\n"
     "  float d = depth.read(gid).r;\n"
     "  motion.write(float4(pm_tx_reproject(gid, float2(depth.get_width(), depth.get_height()), d, p), 0.0, 0.0), gid);\n"
     "  depthOut.write(float4(d, 0.0, 0.0, 0.0), gid);\n"
     "  float r = 0.0;\n"
     "  if (p.camDelta.w > 0.0) {\n"
     "    float a = saturate(colorIn.read(gid).a);\n"
     "    if (a > 0.001) r = saturate(sqrt(a) * p.camDelta.w);\n"
     "  }\n"
     "  reactiveOut.write(float4(r, 0.0, 0.0, 0.0), gid);\n"
     "}\n"
     "kernel void pm_tx_hand(texture2d<float, access::read> depth [[texture(0)]],\n"
     "                       texture2d<float, access::write> motion [[texture(1)]],\n"
     "                       texture2d<float, access::write> depthOut [[texture(2)]],\n"
     "                       uint2 gid [[thread_position_in_grid]]) {\n"
     "  if (gid.x >= depth.get_width() || gid.y >= depth.get_height()) return;\n"
     "  float d = depth.read(gid).r;\n"
     "  if (d > 0.0) {\n"
     "    motion.write(float4(0.0), gid);\n"
     "    depthOut.write(float4(d, 0.0, 0.0, 0.0), gid);\n"
     "  }\n"
     "}\n"
     "kernel void pm_tx_hand_reactive(texture2d<float, access::read> depth [[texture(0)]],\n"
     "                                texture2d<float, access::write> motion [[texture(1)]],\n"
     "                                texture2d<float, access::write> depthOut [[texture(2)]],\n"
     "                                texture2d<float, access::write> reactiveOut [[texture(5)]],\n"
     "                                uint2 gid [[thread_position_in_grid]]) {\n"
     "  if (gid.x >= depth.get_width() || gid.y >= depth.get_height()) return;\n"
     "  float d = depth.read(gid).r;\n"
     "  if (d > 0.0) {\n"
     "    motion.write(float4(0.0), gid);\n"
     "    depthOut.write(float4(d, 0.0, 0.0, 0.0), gid);\n"
     "    reactiveOut.write(float4(0.0), gid);\n"
     "  }\n"
     "}\n"
     "kernel void pm_tx_hand_copy(texture2d<float, access::read> depth [[texture(0)]],\n"
     "                            texture2d<float, access::write> motion [[texture(1)]],\n"
     "                            texture2d<float, access::write> depthOut [[texture(2)]],\n"
     "                            texture2d<float, access::read> colorIn [[texture(3)]],\n"
     "                            texture2d<float, access::write> colorOut [[texture(4)]],\n"
     "                            uint2 gid [[thread_position_in_grid]]) {\n"
     "  if (gid.x >= depth.get_width() || gid.y >= depth.get_height()) return;\n"
     "  float d = depth.read(gid).r;\n"
     "  if (d > 0.0) {\n"
     "    motion.write(float4(0.0), gid);\n"
     "    depthOut.write(float4(d, 0.0, 0.0, 0.0), gid);\n"
     "  }\n"
     "  colorOut.write(colorIn.read(gid), gid);\n"
     "}\n"
     "kernel void pm_tx_hand_copy_reactive(texture2d<float, access::read> depth [[texture(0)]],\n"
     "                                     texture2d<float, access::write> motion [[texture(1)]],\n"
     "                                     texture2d<float, access::write> depthOut [[texture(2)]],\n"
     "                                     texture2d<float, access::read> colorIn [[texture(3)]],\n"
     "                                     texture2d<float, access::write> colorOut [[texture(4)]],\n"
     "                                     texture2d<float, access::write> reactiveOut [[texture(5)]],\n"
     "                                     uint2 gid [[thread_position_in_grid]]) {\n"
     "  if (gid.x >= depth.get_width() || gid.y >= depth.get_height()) return;\n"
     "  float d = depth.read(gid).r;\n"
     "  if (d > 0.0) {\n"
     "    motion.write(float4(0.0), gid);\n"
     "    depthOut.write(float4(d, 0.0, 0.0, 0.0), gid);\n"
     "    reactiveOut.write(float4(0.0), gid);\n"
     "  }\n"
     "  colorOut.write(colorIn.read(gid), gid);\n"
     "}\n"
     "kernel void pm_tx_copy(texture2d<float, access::read> colorIn [[texture(0)]],\n"
     "                       texture2d<float, access::write> colorOut [[texture(1)]],\n"
     "                       uint2 gid [[thread_position_in_grid]]) {\n"
     "  if (gid.x >= colorIn.get_width() || gid.y >= colorIn.get_height()) return;\n"
     "  colorOut.write(colorIn.read(gid), gid);\n"
     "}\n";

// Called in-pass after opaque draws and before classic transparency (or at the end of Solid under OIT).
// Clears world target alpha to 0.0 using a fullscreen triangle in the active encoder so later translucent
// draws accumulate alpha coverage for MetalFX's reactive mask with zero pass splits. Returns 1 when marked.
PM_EXPORT int pm_temporal_mark_opaque(PMDevice *d, void *colorView) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        // Only once the current scaler takes a reactive mask: otherwise the clear is wasted (no mask, macOS < 14.4, fallback
        // scaler) and the first frame's pipeline build happens in pm_temporal_prepare next to the scaler creation instead.
        if (!d || !colorView || !d->render || !d->txReactiveEnabled || !d->txReactive || d->txAlphaClearFailed) return 0;
        if (!d->passColors[0] || !same_texture_view(d->passColors[0], colorView)) return 0;
        for (int i = 1; i < PM_MAX_COLOR; i++) if (d->passColors[i]) return 0;
        id<MTLTexture> color = PM_OBJ(id<MTLTexture>, colorView);
        if (d->passWidth != (int)color.width || d->passHeight != (int)color.height) return 0;
        if (color.sampleCount != 1 || !tx_alpha_format(color.pixelFormat)) return 0;
        if (d->passDepth && PM_OBJ(id<MTLTexture>, d->passDepth).sampleCount != 1) return 0;
        // Stay inside the pass's render area: pixels outside it are not this pass's to write.
        int ax = d->passArea[0], ay = d->passArea[1], aw = d->passArea[2], ah = d->passArea[3];
        if (ax < 0 || ay < 0 || aw <= 0 || ah <= 0 || ax >= d->passWidth || ay >= d->passHeight) return 0;
        if (aw > d->passWidth - ax) aw = d->passWidth - ax;
        if (ah > d->passHeight - ay) ah = d->passHeight - ay;
        MTLPixelFormat dfmt = d->passDepth ? PM_OBJ(id<MTLTexture>, d->passDepth).pixelFormat : MTLPixelFormatInvalid;
        id<MTLRenderPipelineState> pipe = ensure_tx_alpha_clear_pipeline(d, color.pixelFormat, dfmt);
        if (!pipe) return 0;
        void *prevPipe = d->bindings.pipeline;
        void *prevDepth = d->bindings.depth;
        int hadState = d->stateSet, prevCull = d->cullSet, prevWire = d->wireSet;
        int prevVp[4], prevSc[4];
        memcpy(prevVp, d->passViewport, sizeof(prevVp));
        memcpy(prevSc, d->passScissor, sizeof(prevSc));
        id<MTLRenderCommandEncoder> enc = REN(d);
        [enc setRenderPipelineState:pipe];
        if (dfmt != MTLPixelFormatInvalid) [enc setDepthStencilState:PM_OBJ(id<MTLDepthStencilState>, d->alphaZeroDepthState)];
        [enc setViewport:(MTLViewport){ 0.0, 0.0, (double)d->passWidth, (double)d->passHeight, 0.0, 1.0 }];
        [enc setScissorRect:(MTLScissorRect){ (NSUInteger)ax, (NSUInteger)ay, (NSUInteger)aw, (NSUInteger)ah }];
        [enc setCullMode:MTLCullModeNone];
        [enc setTriangleFillMode:MTLTriangleFillModeFill];
        [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        if (prevPipe) [enc setRenderPipelineState:PM_OBJ(id<MTLRenderPipelineState>, prevPipe)];
        else d->bindings.pipeline = NULL;
        if (dfmt != MTLPixelFormatInvalid) {
            if (prevDepth) [enc setDepthStencilState:PM_OBJ(id<MTLDepthStencilState>, prevDepth)];
            else d->bindings.depth = NULL;
        }
        if (hadState) {
            [enc setCullMode:prevCull ? MTLCullModeBack : MTLCullModeNone];
            [enc setTriangleFillMode:prevWire ? MTLTriangleFillModeLines : MTLTriangleFillModeFill];
        } else {
            d->stateSet = 0;
        }
        [enc setViewport:(MTLViewport){ (double)prevVp[0], (double)prevVp[1], (double)prevVp[2], (double)prevVp[3], 0.0, 1.0 }];
        int sx = prevSc[0] < 0 ? 0 : (prevSc[0] > d->passWidth ? d->passWidth : prevSc[0]);
        int sy = prevSc[1] < 0 ? 0 : (prevSc[1] > d->passHeight ? d->passHeight : prevSc[1]);
        int sw = prevSc[2] < 0 ? 0 : (prevSc[2] > d->passWidth - sx ? d->passWidth - sx : prevSc[2]);
        int sh = prevSc[3] < 0 ? 0 : (prevSc[3] > d->passHeight - sy ? d->passHeight - sy : prevSc[3]);
        [enc setScissorRect:(MTLScissorRect){ (NSUInteger)sx, (NSUInteger)sy, (NSUInteger)sw, (NSUInteger)sh }];
        return 1;
    }
}

PM_EXPORT int pm_temporal_supported(PMDevice *d) {
    @autoreleasepool {
        return !d->txUnsupported && [MTLFXTemporalScalerDescriptor supportsDevice:DEV_MTL(d)] ? 1 : 0;
    }
}

PM_EXPORT int pm_temporal_native_aa_supported(PMDevice *d) {
    @autoreleasepool {
        return d && !d->txUnsupported && !d->txNativeAaUnsupported
            && [MTLFXTemporalScalerDescriptor supportsDevice:DEV_MTL(d)] ? 1 : 0;
    }
}

static int ensure_temporal_pipelines(PMDevice *d) {
    bool base = d->txMotionPipeline && d->txHandPipeline && d->txHandCopyPipeline && d->txCopyPipeline;
    bool reactive = d->txMotionReactivePipeline && d->txHandReactivePipeline && d->txHandCopyReactivePipeline;
    if (base && (reactive || d->txReactivePipelinesFailed)) return 1;
    NSError *error = nil;
    id<MTLLibrary> lib = d->txLibrary ? PM_OBJ(id<MTLLibrary>, d->txLibrary) : pm_new_library(d, TEMPORAL_SHADER, nil, &error);
    if (!lib) { NSLog(@"Pure Metal: MetalFX temporal helper shaders failed to compile (%@); using bilinear", error.localizedDescription); return 0; }
    if (!base) {
        id<MTLComputePipelineState> motion = pm_new_compute_pipeline(d, lib, @"pm_tx_motion", &error);
        id<MTLComputePipelineState> hand = motion ? pm_new_compute_pipeline(d, lib, @"pm_tx_hand", &error) : nil;
        id<MTLComputePipelineState> handCopy = hand ? pm_new_compute_pipeline(d, lib, @"pm_tx_hand_copy", &error) : nil;
        id<MTLComputePipelineState> copy = handCopy ? pm_new_compute_pipeline(d, lib, @"pm_tx_copy", &error) : nil;
        if (!motion || !hand || !handCopy || !copy) {
            NSLog(@"Pure Metal: MetalFX temporal helper pipelines failed to build (%@); using bilinear", error.localizedDescription);
            return 0;
        }
        d->txMotionPipeline = pm_retain(motion);
        d->txHandPipeline = pm_retain(hand);
        d->txHandCopyPipeline = pm_retain(handCopy);
        d->txCopyPipeline = pm_retain(copy);
    }
    if (!d->txLibrary) d->txLibrary = pm_retain(lib);
    if (!reactive) {
        // The reactive kernels are optional: if they fail, Temporal runs without a reactive mask.
        id<MTLComputePipelineState> motionReactive = pm_new_compute_pipeline(d, lib, @"pm_tx_motion_reactive", &error);
        id<MTLComputePipelineState> handReactive = motionReactive ? pm_new_compute_pipeline(d, lib, @"pm_tx_hand_reactive", &error) : nil;
        id<MTLComputePipelineState> handCopyReactive = handReactive ? pm_new_compute_pipeline(d, lib, @"pm_tx_hand_copy_reactive", &error) : nil;
        if (!motionReactive || !handReactive || !handCopyReactive) {
            NSLog(@"Pure Metal: MetalFX temporal reactive pipelines failed to build (%@); the reactive mask is off", error.localizedDescription);
            d->txReactivePipelinesFailed = 1;
        } else {
            d->txMotionReactivePipeline = pm_retain(motionReactive);
            d->txHandReactivePipeline = pm_retain(handReactive);
            d->txHandCopyReactivePipeline = pm_retain(handCopyReactive);
        }
    }
    return 1;
}

static const char *pf_name(MTLPixelFormat f) {
    switch (f) {
        case MTLPixelFormatBGRA8Unorm: return "BGRA8Unorm";
        case MTLPixelFormatBGRA8Unorm_sRGB: return "BGRA8Unorm_sRGB";
        case MTLPixelFormatRGBA8Unorm: return "RGBA8Unorm";
        case MTLPixelFormatRGBA8Unorm_sRGB: return "RGBA8Unorm_sRGB";
        case MTLPixelFormatRGBA16Float: return "RGBA16Float";
        case MTLPixelFormatRGB10A2Unorm: return "RGB10A2Unorm";
        case MTLPixelFormatR8Unorm: return "R8Unorm";
        case MTLPixelFormatRG16Float: return "RG16Float";
        case MTLPixelFormatR32Float: return "R32Float";
        case MTLPixelFormatDepth32Float: return "Depth32Float";
        default: return "other";
    }
}

static bool temporal_reactive_supported(void) {
#if defined(__MAC_14_4)
    if (@available(macOS 14.4, *)) return true;
#endif
    return false;
}

static MTLTextureUsage temporal_reactive_usage(id<MTLFXTemporalScalerBase> scaler) {
#if defined(__MAC_27_0)
    if (@available(macOS 27.0, *)) return scaler.reactiveMaskTextureUsage;
#endif
#if defined(__MAC_14_4)
    if (@available(macOS 14.4, *)) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        return scaler.reactiveTextureUsage;
#pragma clang diagnostic pop
    }
#endif
    return MTLTextureUsageShaderRead;
}

static void set_desc_reactive(MTLFXTemporalScalerDescriptor *desc, BOOL enable) {
#if defined(__MAC_14_4)
    if (@available(macOS 14.4, *)) {
        desc.reactiveMaskTextureEnabled = enable;
        if (enable) desc.reactiveMaskTextureFormat = MTLPixelFormatR8Unorm;
    }
#endif
}

static void set_scaler_reactive(id<MTLFXTemporalScalerBase> scaler, id<MTLTexture> tex) {
#if defined(__MAC_14_4)
    if (@available(macOS 14.4, *)) {
        scaler.reactiveMaskTexture = tex;
    }
#endif
}

static id<MTLFXTemporalScalerBase> create_temporal_scaler_with_reactive(PMDevice *d, MTLFXTemporalScalerDescriptor *desc,
                                                                         int wantReactive, int *outReactive) {
    id<MTLFXTemporalScalerBase> scaler = nil;
    if (wantReactive) {
        set_desc_reactive(desc, YES);
        scaler = new_temporal_scaler(d, desc);
        if (scaler) {
            *outReactive = 1;
            return scaler;
        }
        set_desc_reactive(desc, NO);
    }
    *outReactive = 0;
    scaler = new_temporal_scaler(d, desc);
    // Reactive refused but plain Temporal works: later scaler creations (after resizes) skip the failing attempt.
    if (scaler && wantReactive) d->txReactiveUnsupported = 1;
    return scaler;
}

static id<MTLTexture> temporal_texture(PMDevice *d, MTLPixelFormat format, NSUInteger w, NSUInteger h, MTLTextureUsage required, NSString *label) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = required | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> t = [DEV_MTL(d) newTextureWithDescriptor:td];
    t.label = label;
    return t;
}

// (Re)creates the scaler and its textures for these texture specs. Returns 0 (and marks temporal unsupported) when they cannot be had.
static int ensure_temporal_spec(
    PMDevice *d, NSUInteger inW, NSUInteger inH, NSUInteger dstW, NSUInteger dstH,
    MTLPixelFormat colorFormat, MTLStorageMode colorStorage, MTLTextureUsage colorUsage,
    MTLPixelFormat outFormat, MTLStorageMode dstStorage, MTLTextureUsage dstUsage,
    float outScale, int allowDynamic, int allowReactive, bool speculative
) {
    int wantReactive = (allowReactive && temporal_reactive_supported() && !d->txReactiveUnsupported
                        && d->txMotionReactivePipeline && d->txHandReactivePipeline && d->txHandCopyReactivePipeline) ? 1 : 0;
    if (d->txScaler && d->txDstW == dstW && d->txDstH == dstH
            && d->txColorFormat == colorFormat && d->txOutFormat == outFormat && d->txOutScale == outScale
            && (d->txReactiveEnabled == wantReactive || (wantReactive && d->txReactiveAttempted && !d->txReactiveEnabled))) {
        if (d->txDynamic) {
            if (allowDynamic) {
                float sx = (float)d->txOutW / (float)inW;
                float sy = (float)d->txOutH / (float)inH;
                if (inW <= d->txCapW && inH <= d->txCapH
                        && inW <= d->txOutW && inH <= d->txOutH
                        && sx >= d->txMinScale && sx <= d->txMaxScale
                        && sy >= d->txMinScale && sy <= d->txMaxScale) {
                    d->txInW = inW;
                    d->txInH = inH;
                    return 1;
                }
            }
        } else if (d->txInW == inW && d->txInH == inH && (!allowDynamic || d->txDynamicAttempted)) {
            return 1;
        }
    }
    if (d->txAllocFailed && d->txFailDstW == dstW && d->txFailDstH == dstH
            && d->txFailColorFormat == colorFormat && d->txFailOutFormat == outFormat
            && d->txFailOutScale == outScale && d->txFailReactive == wantReactive) {
        if (d->txFailDynamic) {
            if (allowDynamic && inW <= d->txFailCapW && inH <= d->txFailCapH) return 0;
        } else if (d->txFailInW == inW && d->txFailInH == inH) {
            return 0;
        }
    }
    float clampedOut = outScale < 0.999f ? outScale : 1.0f;
    // Compute the scaler output size solely from dst + outScale so dynamic input steps keep the same output target.
    NSUInteger outW = dstW, outH = dstH;
    if (outScale < 0.999f) {
        outW = (NSUInteger)lroundf((float)dstW * outScale);
        outH = (NSUInteger)lroundf((float)dstH * outScale);
        if (outW < 1) outW = 1;
        if (outH < 1) outH = 1;
        if (outW > dstW) outW = dstW;
        if (outH > dstH) outH = dstH;
    }
    if (outW < inW || outH < inH) return 0; // downscale not supported: skipped, not unsupported
    bool isUnitScale = (outW == inW || outH == inH);
    if (isUnitScale && d->txNativeAaUnsupported) return 0;
    reset_temporal(d);
    reset_metalfx(d);
    if (![MTLFXTemporalScalerDescriptor supportsDevice:DEV_MTL(d)]) { d->txUnsupported = 1; return 0; }

    id<MTLFXTemporalScalerBase> scaler = nil;
    int dynamic = 0, reactive = 0;
    NSUInteger capW = inW, capH = inH;
    float minScale = 1.0f, maxScale = 1.0f;
    if (allowDynamic) {
        float devMin = [MTLFXTemporalScalerDescriptor supportedInputContentMinScaleForDevice:DEV_MTL(d)];
        float devMax = [MTLFXTemporalScalerDescriptor supportedInputContentMaxScaleForDevice:DEV_MTL(d)];
        // Auto Render Scale caps scaled frames at 85%; compute capacity from the full target just like RenderScale.scaled()
        // so odd sizes never diverge between Java and native rounding and warm returns never rebuild the scaler.
        NSUInteger defaultCapW = MAX((NSUInteger)1, (NSUInteger)lroundf((float)dstW * (0.85f * clampedOut)));
        NSUInteger defaultCapH = MAX((NSUInteger)1, (NSUInteger)lroundf((float)dstH * (0.85f * clampedOut)));
        NSUInteger dynCapW = inW <= defaultCapW ? defaultCapW : outW;
        NSUInteger dynCapH = inH <= defaultCapH ? defaultCapH : outH;
        if (dynCapW > outW) dynCapW = outW;
        if (dynCapH > outH) dynCapH = outH;
        float capMinS = fminf((float)outW / (float)dynCapW, (float)outH / (float)dynCapH);
        float minBound = fmaxf(devMin, 1.0f);
        float reqMin = fminf(capMinS, fmaxf(minBound, capMinS - 0.002f));
        if (reqMin < minBound) reqMin = minBound;
        float reqMax = fminf(devMax, 2.25f);
        NSUInteger maxAllowedW = (NSUInteger)floorf((float)outW / reqMin);
        NSUInteger maxAllowedH = (NSUInteger)floorf((float)outH / reqMin);
        if (dynCapW > maxAllowedW) dynCapW = maxAllowedW;
        if (dynCapH > maxAllowedH) dynCapH = maxAllowedH;
        float curSx = (float)outW / (float)inW;
        float curSy = (float)outH / (float)inH;
        if (devMax >= reqMin && reqMax >= reqMin && dynCapW >= inW && dynCapH >= inH
                && curSx >= reqMin && curSx <= reqMax && curSy >= reqMin && curSy <= reqMax) {
            MTLFXTemporalScalerDescriptor *desc = [MTLFXTemporalScalerDescriptor new];
            desc.inputWidth = dynCapW;
            desc.inputHeight = dynCapH;
            desc.outputWidth = outW;
            desc.outputHeight = outH;
            desc.colorTextureFormat = colorFormat;
            desc.depthTextureFormat = MTLPixelFormatR32Float;
            desc.motionTextureFormat = MTLPixelFormatRG16Float;
            desc.outputTextureFormat = outFormat;
            // The exposure is a constant 1 (the image is already display-referred), so there is nothing to meter.
            desc.autoExposureEnabled = NO;
            desc.inputContentPropertiesEnabled = YES;
            desc.inputContentMinScale = reqMin;
            desc.inputContentMaxScale = reqMax;
            scaler = create_temporal_scaler_with_reactive(d, desc, wantReactive, &reactive);
            if (scaler) {
                minScale = scaler.inputContentMinScale;
                maxScale = scaler.inputContentMaxScale;
                if (curSx >= minScale && curSx <= maxScale && curSy >= minScale && curSy <= maxScale) {
                    dynamic = 1;
                    capW = dynCapW;
                    capH = dynCapH;
                } else {
                    scaler = nil;
                    reactive = 0;
                }
            }
        }
    }
    if (!scaler) {
        MTLFXTemporalScalerDescriptor *desc = [MTLFXTemporalScalerDescriptor new];
        desc.inputWidth = inW;
        desc.inputHeight = inH;
        desc.outputWidth = outW;
        desc.outputHeight = outH;
        desc.colorTextureFormat = colorFormat;
        desc.depthTextureFormat = MTLPixelFormatR32Float;
        desc.motionTextureFormat = MTLPixelFormatRG16Float;
        desc.outputTextureFormat = outFormat;
        // The exposure is a constant 1 (the image is already display-referred), so there is nothing to meter.
        desc.autoExposureEnabled = NO;
        scaler = create_temporal_scaler_with_reactive(d, desc, wantReactive, &reactive);
        if (!scaler) {
            if (isUnitScale) {
                NSLog(@"Pure Metal: MetalFX temporal 1:1 anti-aliasing is not supported on this Mac/macOS; keeping native rendering at 100%%");
                d->txNativeAaUnsupported = 1;
            } else {
                d->txUnsupported = 1;
            }
            return 0;
        }
        capW = inW;
        capH = inH;
    }
    if (!dynamic && (colorUsage & scaler.colorTextureUsage) != scaler.colorTextureUsage) {
        NSLog(@"Pure Metal: MetalFX temporal needs input usage %lu, the world target has %lu; using bilinear",
              (unsigned long)scaler.colorTextureUsage, (unsigned long)colorUsage);
        d->txUnsupported = 1;
        return 0;
    }
    NSUInteger texW = capW, texH = capH;
    id<MTLTexture> color = nil;
    int colorWrite = 0;
    if (dynamic) {
        colorWrite = colorFormat != MTLPixelFormatRGBA8Unorm_sRGB
                  && colorFormat != MTLPixelFormatBGRA8Unorm_sRGB
                  && (colorUsage & MTLTextureUsageShaderRead);
        MTLTextureDescriptor *cd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:colorFormat width:texW height:texH mipmapped:NO];
        cd.storageMode = MTLStorageModePrivate;
        cd.usage = scaler.colorTextureUsage | MTLTextureUsageShaderRead | (colorWrite ? MTLTextureUsageShaderWrite : 0);
        color = [DEV_MTL(d) newTextureWithDescriptor:cd];
        color.label = @"Pure Metal temporal color";
    }
    id<MTLTexture> depth = temporal_texture(d, MTLPixelFormatR32Float, texW, texH, scaler.depthTextureUsage, @"Pure Metal temporal depth");
    id<MTLTexture> motion = temporal_texture(d, MTLPixelFormatRG16Float, texW, texH, scaler.motionTextureUsage, @"Pure Metal temporal motion");
    id<MTLTexture> reactiveTex = reactive
        ? temporal_texture(d, MTLPixelFormatR8Unorm, texW, texH, temporal_reactive_usage(scaler), @"Pure Metal temporal reactive")
        : nil;
    // When the full-size target can take the scaler's output itself, it is written directly (no extra texture, no copy pass).
    int direct = outW == dstW && outH == dstH && dstStorage == MTLStorageModePrivate && (dstUsage & scaler.outputTextureUsage) == scaler.outputTextureUsage;
    id<MTLTexture> out = direct ? nil : temporal_texture(d, outFormat, outW, outH, scaler.outputTextureUsage, @"Pure Metal temporal output");
    MTLTextureDescriptor *ed = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float width:1 height:1 mipmapped:NO];
    ed.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> exposure = [DEV_MTL(d) newTextureWithDescriptor:ed];
#ifdef PM_TEST_FAIL_INJECT
    if (pm_test_fail_temporal_alloc) depth = nil;
    if (pm_test_fail_temporal_reactive_alloc) reactiveTex = nil;
#endif
    if (reactive && !reactiveTex && !(dynamic && !color) && depth && motion && (direct || out) && exposure) {
        // Only the mask failed: plain Temporal for this spec instead of bilinear. txReactiveAttempted keeps the
        // non-reactive scaler accepted while reactive is still requested (cleared when the spec changes or resets).
        NSLog(@"Pure Metal: could not allocate the MetalFX temporal reactive mask; using Temporal without it");
        scaler = nil;
        int ok = ensure_temporal_spec(d, inW, inH, dstW, dstH, colorFormat, colorStorage, colorUsage,
                                      outFormat, dstStorage, dstUsage, outScale, allowDynamic, 0, speculative);
        if (ok) d->txReactiveAttempted = 1;
        else if (d->txAllocFailed) d->txFailReactive = wantReactive;
        return ok;
    }
    if ((dynamic && !color) || !depth || !motion || (reactive && !reactiveTex) || (!direct && !out) || !exposure) {
        // Out of memory, not missing support: skipped until sizes change (dynamic skips smaller Auto steps too) or reset.
        NSLog(@"Pure Metal: could not allocate the MetalFX temporal textures; skipping the temporal upscale");
        if (!speculative) {
            d->txFailDynamic = dynamic;
            d->txFailReactive = wantReactive;
            d->txFailInW = inW;
            d->txFailInH = inH;
            d->txFailCapW = texW;
            d->txFailCapH = texH;
            d->txFailDstW = dstW;
            d->txFailDstH = dstH;
            d->txFailColorFormat = colorFormat;
            d->txFailOutFormat = outFormat;
            d->txFailOutScale = outScale;
            d->txAllocFailed = 1;
        }
        return 0;
    }
    exposure.label = @"Pure Metal temporal exposure";
    uint16_t one = 0x3C00; // half-precision 1.0
    [exposure replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:&one bytesPerRow:sizeof(one)];
    d->txScaler = pm_retain(scaler);
    d->txScalerGen++;
    d->txColor = color ? pm_retain(color) : NULL;
    d->txDepth = pm_retain(depth);
    d->txMotion = pm_retain(motion);
    d->txReactive = reactiveTex ? pm_retain(reactiveTex) : NULL;
    d->txOut = out ? pm_retain(out) : NULL;
    d->txDirect = direct;
    d->txDynamic = dynamic;
    d->txDynamicAttempted = allowDynamic ? 1 : 0;
    d->txReactiveEnabled = reactive;
    d->txReactiveAttempted = wantReactive;
    d->txColorWrite = colorWrite;
    d->txExposure = pm_retain(exposure);
    d->txInW = inW;
    d->txInH = inH;
    d->txCapW = texW;
    d->txCapH = texH;
    d->txOutW = outW;
    d->txOutH = outH;
    d->txMinScale = minScale;
    d->txMaxScale = maxScale;
    d->txDstW = dstW;
    d->txDstH = dstH;
    d->txOutScale = outScale;
    d->txColorFormat = colorFormat;
    d->txOutFormat = outFormat;
    d->txAllocFailed = 0;
    d->txFailDynamic = 0;
    d->txFailReactive = 0;
    d->txFresh = 1;
    atomic_fetch_add(&d->txDiagStats[0], 1);
    const char *reactiveName = reactive ? pf_name(MTLPixelFormatR8Unorm) : "off";
    if (dynamic) {
        snprintf(d->txInfo, sizeof(d->txInfo),
                 "scaler in %lux%lu (dynamic cap %lux%lu scale %.2f..%.2f) color=%s depth=%s motion=%s reactive=%s -> out %lux%lu %s (%s, outScale=%.2f); "
                 "world target %s %lux%lu storage=%lu; main target %s %lux%lu storage=%lu usage=%lu",
                 (unsigned long)inW, (unsigned long)inH, (unsigned long)texW, (unsigned long)texH, minScale, maxScale,
                 pf_name(colorFormat), pf_name(MTLPixelFormatR32Float), pf_name(MTLPixelFormatRG16Float), reactiveName,
                 (unsigned long)outW, (unsigned long)outH, pf_name(outFormat),
                 direct ? "written straight into the main target" : "own texture + copy pass", outScale, pf_name(colorFormat),
                 (unsigned long)inW, (unsigned long)inH, (unsigned long)colorStorage, pf_name(outFormat),
                 (unsigned long)dstW, (unsigned long)dstH, (unsigned long)dstStorage, (unsigned long)dstUsage);
    } else {
        snprintf(d->txInfo, sizeof(d->txInfo),
                 "scaler in %lux%lu (static) color=%s depth=%s motion=%s reactive=%s -> out %lux%lu %s (%s, outScale=%.2f); world target %s %lux%lu storage=%lu; "
                 "main target %s %lux%lu storage=%lu usage=%lu",
                 (unsigned long)inW, (unsigned long)inH, pf_name(colorFormat), pf_name(MTLPixelFormatR32Float),
                 pf_name(MTLPixelFormatRG16Float), reactiveName, (unsigned long)outW, (unsigned long)outH, pf_name(outFormat),
                 direct ? "written straight into the main target" : "own texture + copy pass", outScale, pf_name(colorFormat),
                 (unsigned long)inW, (unsigned long)inH, (unsigned long)colorStorage, pf_name(outFormat),
                 (unsigned long)dstW, (unsigned long)dstH, (unsigned long)dstStorage, (unsigned long)dstUsage);
    }
    d->txInfoPending = 1;
    return 1;
}

static int ensure_temporal(PMDevice *d, id<MTLTexture> src, id<MTLTexture> dst, float outScale, int allowDynamic, int allowReactive) {
    return ensure_temporal_spec(
        d, src.width, src.height, dst.width, dst.height,
        src.pixelFormat, src.storageMode, src.usage,
        dst.pixelFormat, dst.storageMode, dst.usage, outScale, allowDynamic, allowReactive, false
    );
}

// Encodes once into an uncommitted throwaway command buffer so lazy first-encode graph setup runs during prewarm.
static void prime_temporal_scaler(PMDevice *d, id<MTLTexture> dst) {
    id<MTLFXTemporalScalerBase> s = PM_OBJ(id<MTLFXTemporalScalerBase>, d->txScaler);
    s.colorTexture = PM_OBJ(id<MTLTexture>, d->txColor);
    s.depthTexture = PM_OBJ(id<MTLTexture>, d->txDepth);
    s.motionTexture = PM_OBJ(id<MTLTexture>, d->txMotion);
    if (d->txReactive) set_scaler_reactive(s, PM_OBJ(id<MTLTexture>, d->txReactive));
    s.exposureTexture = PM_OBJ(id<MTLTexture>, d->txExposure);
    s.outputTexture = d->txDirect ? dst : PM_OBJ(id<MTLTexture>, d->txOut);
    s.inputContentWidth = d->txCapW;
    s.inputContentHeight = d->txCapH;
    s.jitterOffsetX = 0.0f;
    s.jitterOffsetY = 0.0f;
    s.motionVectorScaleX = 1.0f;
    s.motionVectorScaleY = 1.0f;
    s.preExposure = 1.0f;
    s.depthReversed = YES;
    s.reset = YES;
    bool encoded = false;
    PM_IF_M4(d) {
        id<MTL4CommandAllocator> alloc = [DEV_MTL(d) newCommandAllocator];
        id<MTL4CommandBuffer> cb4 = [DEV_MTL(d) newCommandBuffer];
        if (alloc && cb4) {
            [cb4 beginCommandBufferWithAllocator:alloc];
            [(id<MTL4FXTemporalScaler>)s encodeToCommandBuffer:cb4];
            [cb4 endCommandBuffer];
        }
        encoded = true;
    }
    if (!encoded) {
        id<MTLCommandBuffer> cb3 = [PM_OBJ(id<MTLCommandQueue>, d->queue) commandBuffer];
        if (cb3) {
            [(id<MTLFXTemporalScaler>)s encodeToCommandBuffer:cb3];
        }
    }
    s.colorTexture = nil;
    s.depthTexture = nil;
    s.motionTexture = nil;
    if (d->txReactive) set_scaler_reactive(s, nil);
    s.exposureTexture = nil;
    s.outputTexture = nil;
}

// Pre-builds the temporal helper pipelines, dynamic 85% Auto scaler, and (when indirect) stretch pipelines at 100%.
PM_EXPORT int pm_temporal_prewarm(PMDevice *d, void *srcView, void *dstView, float outScale, int reactive) {
    @autoreleasepool {
        if (!d || !srcView || !dstView || d->txUnsupported) return 0;
        if (!ensure_temporal_pipelines(d)) {
            d->txUnsupported = 1;
            return 0;
        }
        id<MTLTexture> src = PM_OBJ(id<MTLTexture>, srcView);
        id<MTLTexture> dst = PM_OBJ(id<MTLTexture>, dstView);
        float scale = outScale > 0.0f ? outScale : 1.0f;
        float clampedOut = scale < 0.999f ? scale : 1.0f;
        NSUInteger autoW = MAX((NSUInteger)1, (NSUInteger)lroundf((float)dst.width * (0.85f * clampedOut)));
        NSUInteger autoH = MAX((NSUInteger)1, (NSUInteger)lroundf((float)dst.height * (0.85f * clampedOut)));
        uint64_t prevGen = d->txScalerGen;
        if (!ensure_temporal_spec(
                d, autoW, autoH, dst.width, dst.height,
                src.pixelFormat, src.storageMode, src.usage,
                dst.pixelFormat, dst.storageMode, dst.usage, scale, 1, reactive != 0, true)) return 0;
        if (d->txReactiveEnabled) {
            (void)ensure_tx_alpha_clear_pipeline(d, src.pixelFormat, MTLPixelFormatDepth32Float);
            (void)ensure_tx_alpha_clear_pipeline(d, src.pixelFormat, MTLPixelFormatDepth32Float_Stencil8);
        }
        if (!d->txDirect && !ensure_upscale_depth_pipeline(d, dst.pixelFormat)) {
            reset_temporal(d);
            return 0;
        }
        if (d->txScaler && d->txScalerGen != prevGen && d->txColor && d->txDepth && d->txMotion
                && (!d->txReactiveEnabled || d->txReactive) && d->txExposure && (d->txDirect || d->txOut)) {
            prime_temporal_scaler(d, dst);
        }
        return 1;
    }
}

// Copies the description of the last scaler creation into `out` once; returns 1 when there was a new one.
PM_EXPORT int pm_temporal_info(PMDevice *d, char *out, int cap) {
    if (!out || cap <= 0 || !d->txInfoPending) return 0;
    d->txInfoPending = 0;
    strncpy(out, d->txInfo, (size_t)cap - 1);
    out[cap - 1] = 0;
    return 1;
}

// A compute encoder for the temporal helper passes: binds 2..6 textures and optional 36-float params.
static id<MTLComputeCommandEncoder> temporal_encoder(PMDevice *d, id<MTLCommandBuffer> cb, id<MTLTexture> t0, id<MTLTexture> t1,
                                                     id<MTLTexture> t2, id<MTLTexture> t3, id<MTLTexture> t4,
                                                     id<MTLTexture> t5, bool t5ReadModify, const float *params) {
    PM_IF_M4(d) {
        id<MTL4ComputeCommandEncoder> e = m4_compute_encoder(d, (id<MTL4CommandBuffer>)cb, true, true, "compute temporal");
        if (!e) return nil;
        if (!d->m4FullBarriers) {
            // t0 (and t3 if given) are read; t1 (and t2 when present) are motion/depth (or t1 alone is color write); t4 is color write; t5 is reactive write/update.
            m4_use(d, e, tex_key(t0), MTLStageDispatch, true, false, "temporal read");
            if (t1) m4_use(d, e, tex_key(t1), MTLStageDispatch, t2 != nil, true, "temporal write");
            if (t2) m4_use(d, e, tex_key(t2), MTLStageDispatch, true, true, "temporal motion/depth");
            if (t3) m4_use(d, e, tex_key(t3), MTLStageDispatch, true, false, "temporal color read");
            if (t4) m4_use(d, e, tex_key(t4), MTLStageDispatch, false, true, "temporal color write");
            if (t5) m4_use(d, e, tex_key(t5), MTLStageDispatch, t5ReadModify, true, "temporal reactive");
        }
        [e setArgumentTable:PM_OBJ(id<MTL4ArgumentTable>, d->m4Table)];
        m4_table_texture(d, 0, t0);
        if (t1) m4_table_texture(d, 1, t1);
        if (t2) m4_table_texture(d, 2, t2);
        if (t3) m4_table_texture(d, 3, t3);
        if (t4) m4_table_texture(d, 4, t4);
        if (t5) m4_table_texture(d, 5, t5);
        if (params) m4_set_bytes(d, 0, params, 36 * sizeof(float));
        atomic_fetch_add(&d->encCounts[4], 1);
        return (id)e;
    }
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    if (!e) return nil;
    atomic_fetch_add(&d->encCounts[4], 1);
    [e setTexture:t0 atIndex:0];
    if (t1) [e setTexture:t1 atIndex:1];
    if (t2) [e setTexture:t2 atIndex:2];
    if (t3) [e setTexture:t3 atIndex:3];
    if (t4) [e setTexture:t4 atIndex:4];
    if (t5) [e setTexture:t5 atIndex:5];
    if (params) [e setBytes:params length:36 * sizeof(float) atIndex:0];
    return e;
}

static void dispatch_temporal(id<MTLComputeCommandEncoder> e, id<MTLComputePipelineState> pipeline, NSUInteger w, NSUInteger h) {
    [e setComputePipelineState:pipeline];
    [e dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
}

// ---------------------------------------------------------------------------------------------------------------
// Shaders phase 2, P1 light pass. P0 (the patched opaque terrain programs, see LightPackShaderPatch) packs the light of every opaque terrain
// pixel into the world color's alpha: alpha = ((sky4 << 3) | block3) / 255, always below 128/255, where block3 = 7 means block light 14..15
// (emissive) and 0..6 stand for round(block * 6 / 13). A terrain pixel with any other alpha holds "no light data": entities, sky (cleared to alpha 0,
// which is why the geometry mask below is needed), unpatched programs, a terrain fragment of any alpha is packed (mipmapped cutout has averaged alpha below 1).
// This pass decodes a pixel as packed when it has geometry (depth > 0, reverse Z, cleared to 0) and alpha < 0.5, writes
// the light texture for every pixel, and restores alpha to exactly 1.0 for every packed pixel, because the opaque stage has no blending and the
// fragment alpha is 1.0 for nearly every opaque pixel (partial alpha in the solid layer is a documented limitation, docs/SHADERS.md): 1.0 is what the target held before. Every other pixel keeps
// its bits.
//
// It is a render pass of its own (not compute): the world color textures have no shader write usage (that would cost them lossless
// compression), but a render pass can read the framebuffer ([[color(0)]]) and write only the alpha channel. Attachments: color 0 (the world,
// Load / Store, write mask alpha only, or all channels for the debug view) and color 1 (the light texture, DontCare / Store). The depth is read as
// a texture in the fragment stage, so the pass carries no depth attachment and costs the world no depth load or store.
// Both entry points run on Metal 3 and Metal 4: the attachments get their barriers from the pass descriptor (m4_attachment), the depth read from
// bind_texture (m4_read), and the encoder is the same kind every fullscreen pass uses.
// Shaders phase 6: the analytic sky. The parameter block (PMSkyParams, filled per frame by visual/SkyModel.java; the byte layout is shared and checked on
// both sides): the camera relative inverse view-projection of the level draw (camera rule: ShaderPasses.effectiveViewProjection), then vec4 rows
//   size (render width, height), sun (direction, corona strength), moon (direction, corona strength), zenith (zenith color: vanilla's sky color times a tint
//   plus a floor, horizon band k), fog (vanilla fog = clear color, sunset band alpha), gold, pink, belt (the three sunset layers: color, strength),
//   sunCol (corona color, brightness), moonCol (moon halo color, weather desaturation), lobes (sun corona lobe weights at g 0.90, 0.76, 0.55, horizon cut),
//   misc (xy: unit sun azimuth, z: aurora strength or, negative, minus the rainbow strength, w: aurora clock),
// and a 64 bin table over the view elevation (u = 0.5 + 0.5 sign(s) sqrt(|s|), s = sin(elevation)): per bin the sky profile (Rayleigh + Mie single scattering
// relative to the zenith, computed on the CPU from the sun or moon elevation) and the Mie profile (the corona brightness by elevation).
// pm_sky_color(dir, k) is the reusable sky function (later: water reflections, cloud lighting): the zenith color shaped by the profile, blended to the fog
// color toward the horizon exactly like vanilla's sky disc fog (band k = 16 / sky fog end), plus the sun and moon corona, the sunset band (gold low and near
// the sun, peach-pink wider, a pink belt opposite the sun), then the weather desaturation toward a cool grey. Every term is a smooth function of the direction (no per pixel switch), the horizon is continuous (fog weight 1 at and
// below it), and the result is finite for finite parameters.
// (PMSkyParams is declared next to PMShFrame, before PMDevice.)

// Aurora nights (Aurora.java): faint green curtains with a violet fringe over the northern sky, added to the visible sky only. a is 0 on most nights
// (a uniform branch, nothing runs), t the real time clock in seconds. Two swaying ribbons on a flattened dome, broken into slow vertical rays.
#define PM_AURORA_FN \
    "float pm_aur_h(float x) { return fract(sin(x * 127.1) * 43758.5453); }\n" \
    "float pm_aur_n(float x) { float i = floor(x), f = x - i; f = f * f * (3.0 - 2.0 * f); return mix(pm_aur_h(i), pm_aur_h(i + 1.0), f); }\n" \
    "float3 pm_aurora(float3 dir, float a, float t) {\n" \
    "  float e = dir.y;\n" \
    "  if (e <= 0.01) return float3(0.0);\n" \
    "  float2 p = dir.xz * (1.0 / (e + 0.25));\n" \
    "  float x = p.x, y = -p.y;\n" \
    /* Curtains: a sharp bright lower edge (d > 0, toward the horizon) and a long glow above it (d < 0). */ \
    "  float d1 = y - (0.6 + 0.9 * pm_aur_n(x * 0.35 + t * 0.020) + 0.25 * sin(x * 0.9 + t * 0.05));\n" \
    "  float d2 = y - (1.7 + 0.9 * pm_aur_n(x * 0.28 - t * 0.015 + 17.0));\n" \
    "  float d3 = y - (-0.2 + 0.7 * pm_aur_n(x * 0.22 + t * 0.010 + 41.0));\n" \
    "  float b1 = d1 > 0.0 ? exp(-d1 * d1 * 14.0) : exp(d1 * 1.6);\n" \
    "  float b2 = d2 > 0.0 ? exp(-d2 * d2 * 12.0) : exp(d2 * 1.8);\n" \
    "  float b3 = d3 > 0.0 ? exp(-d3 * d3 * 10.0) : exp(d3 * 2.2);\n" \
    "  float rays = 0.25 + 0.75 * pm_aur_n(x * 7.0 + t * 0.12) * (0.55 + 0.45 * pm_aur_n(x * 2.3 - t * 0.05 + 5.0));\n" \
    "  float pulse = 0.8 + 0.2 * sin(t * 0.3 + x * 0.7);\n" \
    "  float fade = smoothstep(0.01, 0.10, e) * (1.0 - 0.5 * smoothstep(0.7, 0.98, e));\n" \
    /* Green at the lower edge, violet in the glow above it. */ \
    "  float g = b1 + 0.7 * b2 + 0.5 * b3;\n" \
    "  float top = saturate(1.0 - exp(min(d1, 0.0) * 1.2));\n" \
    "  float3 col = mix(float3(0.12, 1.0, 0.42), float3(0.55, 0.18, 0.85), 0.75 * top);\n" \
    "  return col * (g * rays * pulse * fade * a * 0.30);\n" \
    "}\n" \
    /* Rainbow after rain (Rainbow.java, the same slot as the aurora with a negative sign), shaped like a real one: a saturated full spectrum primary bow */ \
    /* at 40.4..42.5 degrees around the antisolar point (violet inside, red outside), a secondary at about 51..54 with reversed colors at a third of the */ \
    /* strength, the sky inside the primary a little brighter and the band between the bows a little darker (Alexander's band). Scaled by the sky's own */ \
    /* luminance, faded at the horizon. Exactly 0 outside 22..57 degrees. */ \
    "float3 pm_rb_hue(float h) { float hue = (1.0 - h) * 0.76; return saturate(abs(fract(hue + float3(1.0, 0.6666667, 0.3333333)) * 6.0 - 3.0) - 1.0); }\n" \
    "float3 pm_rainbow(float3 dir, float3 sun, float a, float3 sky) {\n" \
    "  if (dir.y <= 0.0) return float3(0.0);\n" \
    "  float ang = acos(clamp(-dot(dir, sun), -1.0, 1.0)) * 57.29578;\n" \
    "  if (ang < 22.0 || ang > 57.0) return float3(0.0);\n" \
    "  float h1 = (ang - 40.4) * (1.0 / 2.1);\n" \
    "  float w1 = smoothstep(-0.25, 0.15, h1) * (1.0 - smoothstep(0.85, 1.20, h1));\n" \
    "  float h2 = (53.8 - ang) * (1.0 / 3.2);\n" \
    "  float w2 = smoothstep(-0.25, 0.15, h2) * (1.0 - smoothstep(0.85, 1.20, h2));\n" \
    "  float lum = max(dot(sky, float3(0.2126, 0.7152, 0.0722)), 0.0);\n" \
    "  float3 bows = pm_rb_hue(saturate(h1)) * w1 + pm_rb_hue(saturate(h2)) * (w2 * 0.33);\n" \
    "  float inside = smoothstep(22.0, 39.0, ang) * (1.0 - smoothstep(39.4, 40.6, ang));\n" \
    "  float band = smoothstep(42.4, 43.6, ang) * (1.0 - smoothstep(49.4, 50.6, ang));\n" \
    "  float fade = a * smoothstep(0.0, 0.10, dir.y);\n" \
    "  return (bows * (0.70 * lum) + sky * (0.10 * inside - 0.12 * band)) * fade;\n" \
    "}\n"
#define PM_SKY_FN \
    "struct PMSky { float4x4 invViewProj; float4 size; float4 sun; float4 moon; float4 zenith; float4 fog; float4 gold; float4 pink; float4 belt; float4 sunCol;\n" \
    "  float4 moonCol; float4 lobes; float4 misc;\n" \
    "  float4 lut[128]; };\n" \
    "bool pm_sky_finite(float3 v) { return all((as_type<uint3>(v) & 0x7f800000u) != 0x7f800000u); }\n" \
    /* Direction of the pixel's view ray (world axes, camera relative): two points of the ray, z 1 (near, reverse Z) and 0.5. */ \
    "float3 pm_sky_view_dir(float2 pix, constant PMSky &k) {\n" \
    "  float2 ndc = pix / k.size.xy * 2.0 - 1.0;\n" \
    "  float4 a = k.invViewProj * float4(ndc, 1.0, 1.0), b = k.invViewProj * float4(ndc, 0.5, 1.0);\n" \
    "  float3 d = b.xyz / b.w - a.xyz / a.w;\n" \
    "  return d * rsqrt(max(dot(d, d), 1e-30));\n" \
    "}\n" \
    /* Normalized Henyey-Greenstein shape: 1 toward the body, falling off with the angle (g sets the width). */ \
    /* ((1 - g)^2 / q)^1.5 written with one rsqrt (no divide, no sqrt: the library uses safe math, where those are slow). */ \
    "float pm_sky_lobe(float c, float g) { float r = rsqrt(max(1.0 + g * g - 2.0 * g * c, 1e-6)); float a = 1.0 - g; return a * a * a * r * r * r; }\n" \
    /* smoothstep with a constant reciprocal width (safe math keeps smoothstep's divide). */ \
    "float pm_sky_ramp(float x, float e0, float inv) { float t = clamp((x - e0) * inv, 0.0, 1.0); return t * t * (3.0 - 2.0 * t); }\n" \
    /* The view ray from the two points the vertex stage interpolates (z 1 and 0.5 of the inverse view projection, homogeneous, both linear in the screen): */ \
    /* b/b.w - a/a.w without the per pixel divides. Exact for any matrix; pm_sky_view_dir is the per pixel form. */ \
    "float3 pm_sky_ray(float4 a, float4 b) {\n" \
    "  float3 d = (b.xyz * a.w - a.xyz * b.w) * sign(a.w * b.w);\n" \
    "  return d * rsqrt(max(dot(d, d), 1e-30));\n" \
    "}\n" \
    "float3 pm_sky_color(float3 dir, constant PMSky &k) {\n" \
    "  float s = clamp(dir.y, -1.0, 1.0);\n" \
    "  float fi = clamp((0.5 + 0.5 * sign(s) * sqrt(abs(s))) * 63.0, 0.0, 63.0);\n" \
    "  int i0 = min(int(fi), 62);\n" \
    "  float f = fi - float(i0);\n" \
    "  float3 prof = mix(k.lut[2 * i0].rgb, k.lut[2 * i0 + 2].rgb, f);\n" \
    "  float3 mie = mix(k.lut[2 * i0 + 1].rgb, k.lut[2 * i0 + 3].rgb, f);\n" \
    /* Vanilla's sky disc fog, made smooth: weight min(1, k / s) becomes x / (1 + x^4)^(1/4), 1 at and below the horizon. */ \
    /* x / (1 + x^4)^(1/4) with x = k / s is k / (s^4 + k^4)^(1/4): no divide. */ \
    "  float s2 = s * s, k2 = k.zenith.w * k.zenith.w;\n" \
    "  float fogW = s > 0.0 ? min(k.zenith.w * rsqrt(sqrt(s2 * s2 + k2 * k2)), 1.0) : 1.0;\n" \
    "  float3 c = mix(k.zenith.rgb * prof, k.fog.rgb, fogW);\n" \
    /* The corona, the moon halo and the gold layer start at the horizon (0 just below it): there the sky is exactly the fog color, like the fogged far */ \
    /* terrain it meets (no seam); they rise over about 6 degrees, like a glow set behind the horizon. */ \
    "  float above = pm_sky_ramp(s, -0.005, 1.0 / 0.11);\n" \
    /* The terms below are skipped as a whole when their strength is 0 this frame (uniform branches, no divergence). */ \
    "  if (k.sun.w > 0.0) {\n" \
    "    float cs = dot(dir, k.sun.xyz);\n" \
    "    float lob = k.lobes.x * pm_sky_lobe(cs, 0.90) + k.lobes.y * pm_sky_lobe(cs, 0.76) + k.lobes.z * pm_sky_lobe(cs, 0.55);\n" \
    "    c += k.sunCol.rgb * mie * (lob * k.sun.w * above * (1.0 - k.lobes.w * fogW));\n" \
    "  }\n" \
    "  if (k.moon.w > 0.0) {\n" \
    "    float cm = dot(dir, k.moon.xyz);\n" \
    "    c += k.moonCol.rgb * ((0.6 * pm_sky_lobe(cm, 0.92) + 0.4 * pm_sky_lobe(cm, 0.70)) * k.moon.w * above);\n" \
    "  }\n" \
    /* The sunset band (fog.w: its alpha this frame), smooth in elevation: gold exp2(-15 s) close to the sun's azimuth (exp(2.6 (a - 1))), peach-pink */ \
    /* (exp2(-10 s) - exp2(-25 s), normalized to 1 at its peak, s 0.09; 0.2 at s 0.4, so the upper sky stays the mauve-blue zenith) wide in azimuth */ \
    /* (exp(1.3 (a - 1))), and the pink belt opposite the sun at the */ \
    /* same height. All three are 0 at the horizon. Exponentials as exp2. */ \
    "  if (k.fog.w > 0.0) {\n" \
    "    float2 hz = dir.xz * rsqrt(max(dot(dir.xz, dir.xz), 1e-12));\n" \
    "    float ca = dot(hz, k.misc.xy) - 1.0;\n" \
    "    float sp = max(s, 0.0);\n" \
    /* One exp2 per term: e5 = 2^(-5 s), and its powers 10, 15, 25. */ \
    "    float e5 = exp2(-5.0 * sp), e10 = e5 * e5, e15 = e10 * e5;\n" \
    "    float band = (e10 - e15 * e10) * 3.07;\n" \
    "    float azP = exp2(1.8755203 * ca);\n" \
    "    c = mix(c, k.pink.rgb, clamp(k.fog.w * k.pink.w * band * azP, 0.0, 1.0));\n" \
    "    c = mix(c, k.belt.rgb, clamp(k.fog.w * k.belt.w * band * (1.0 - azP), 0.0, 1.0));\n" \
    "    c = mix(c, k.gold.rgb, clamp(k.fog.w * k.gold.w * e15 * above * (azP * azP), 0.0, 1.0));\n" \
    "  }\n" \
    /* Weather desaturation (toward a cool grey) and thunder darkening fade out with the fog weight: the horizon stays the fog color. */ \
    "  float sw = 1.0 - fogW;\n" \
    "  if (k.moonCol.w > 0.0) c = mix(c, dot(c, float3(0.2126, 0.7152, 0.0722)) * float3(0.93, 0.98, 1.08), k.moonCol.w * sw);\n" \
    "  return max(c * (1.0 + (k.sunCol.w - 1.0) * sw), 0.0);\n" \
    "}\n"

static NSString *const SHADERS_LIGHT_SHADER =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct V { float4 pos [[position]]; };\n"
     "struct O { float4 color [[color(0)]]; uint4 light [[color(1)]]; };\n"
     "vertex V pm_sh_light_vs(uint vid [[vertex_id]]) {\n"
     "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
     "  V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;\n"
     "}\n"
     "O pm_sh_light_core(float4 pos, float4 dst, float z, bool debug) {\n"
     "  float a = dst.a;\n"
     "  bool packed = z > 0.0 && a >= 0.0 && a < 0.5;\n"
     "  uint code = packed ? uint(a * 255.0 + 0.5) : 0u;\n"
     "  uint sky = code >> 3u;\n"
     "  uint b3 = code & 7u;\n"
     "  uint blk = b3 == 7u ? 15u : (b3 * 13u + 3u) / 6u;\n"
     "  O o;\n"
     "  float3 rgb = dst.rgb;\n"
     "  if (debug) {\n"
     "    rgb = packed ? clamp(float3(0.0, 0.25, 1.0) * (float(sky) / 15.0) + float3(1.0, 0.5, 0.0) * (float(blk) / 15.0), 0.0, 1.0) : float3(1.0, 0.0, 1.0);\n"
     "  }\n"
     "  o.color = float4(rgb, packed ? 1.0 : a);\n"
     "  o.light = packed ? uint4(sky, blk, 0u, 0u) : uint4(255u, 255u, 0u, 0u);\n"
     "  return o;\n"
     "}\n"
     "fragment O pm_sh_light_fs(V in [[stage_in]], float4 dst [[color(0)]], texture2d<float, access::read> depth [[texture(0)]]) {\n"
     "  return pm_sh_light_core(in.pos, dst, depth.read(uint2(in.pos.xy)).r, false);\n"
     "}\n"
     "fragment O pm_sh_light_debug_fs(V in [[stage_in]], float4 dst [[color(0)]], texture2d<float, access::read> depth [[texture(0)]]) {\n"
     "  return pm_sh_light_core(in.pos, dst, depth.read(uint2(in.pos.xy)).r, true);\n"
     "}\n"
     PM_SKY_FN
     PM_AURORA_FN
     // Phase 6: the light pass with the analytic sky folded in (its load and store of the world color are paid anyway). Sky pixels (depth exactly 0, the
     // clear value) get the sky plus what vanilla added over its clear color there (sun, moon, stars, the dark disc; the sky disc and the sunrise fan are not
     // drawn while this runs, SkyRendererSkyMixin), so out = sky + (pixel - clear). pm_sky_view (F3+K "view sky") paints the bare sky on every pixel.
     "constant bool pm_sky_view [[function_constant(21)]];\n"
     "struct VS { float4 pos [[position]]; float4 a [[center_no_perspective]]; float4 b [[center_no_perspective]]; };\n"
     "vertex VS pm_sh_light_sky_vs(uint vid [[vertex_id]], constant PMSky &k [[buffer(0)]]) {\n"
     "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
     "  VS o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);\n"
     // The game's ndc has pixel row 0 at y -1 (pm_sky_view_dir): clip y flipped.
     "  float2 ndc = float2(o.pos.x, -o.pos.y);\n"
     "  o.a = k.invViewProj * float4(ndc, 1.0, 1.0); o.b = k.invViewProj * float4(ndc, 0.5, 1.0);\n"
     "  return o;\n"
     "}\n"
     "fragment O pm_sh_light_sky_fs(VS in [[stage_in]], float4 dst [[color(0)]], texture2d<float, access::read> depth [[texture(0)]], constant PMSky &k [[buffer(0)]]) {\n"
     "  float z = depth.read(uint2(in.pos.xy)).r;\n"
     "  O o = pm_sh_light_core(in.pos, dst, z, false);\n"
     "  if (pm_sky_view || !(z > 0.0)) {\n"
     "    float3 dir = pm_sky_ray(in.a, in.b);\n"
     "    float3 sky = pm_sky_color(dir, k);\n"
     "    if (k.misc.z > 0.0) sky += pm_aurora(dir, k.misc.z, k.misc.w);\n"
     "    else if (k.misc.z < 0.0) sky += pm_rainbow(dir, k.sun.xyz, -k.misc.z, sky);\n"
     "    float3 rgb = max(pm_sky_view ? sky : sky + (dst.rgb - k.fog.rgb), 0.0);\n"
     "    o.color.rgb = pm_sky_finite(rgb) ? rgb : dst.rgb;\n"
     "  }\n"
     "  return o;\n"
     "}\n";

static BOOL temporal_depth_ok(MTLPixelFormat f);
static MTLCompileOptions *shaders_safe_options(void);
static MTLCompileOptions *shaders_sun_options(void);

// Fast sky shader (compiled with fast math; bit-level NaN/Inf guard kept):
// 1. 1D elevation LUT (256x3 RGBA16F, updated per frame on CPU into a shared 8-slot ring) removes per-pixel dynamic indexing of the 2 KB constant LUT,
//    pow/rsqrt/sqrt/exp2 elevation math, and horizon fog weight.
// 2. Linear ray identity in the vertex stage: b.xyz * a.w - a.xyz * b.w = 0.5 * (a.xyz * c2.w - c2.xyz * a.w), exactly linear in NDC -> 1 float3 interpolator.
// 3. Function constants specialize out inactive sun/moon/sunset/weather branches.
// 4. Hardware Early-Z depth test (z = 0.0): Draw 1 (Less, depth > 0) decodes light on terrain pixels only (Alpha write mask, no sky registers, no depth read);
//    Draw 2 (GreaterEqual, depth <= 0) draws sky on sky pixels only (RGB write mask, light attachment pre-cleared to 255 in tile memory).
// 5. Sky-only mode (flags bit 3, Low / no light consumers) drops colorAttachments[1] and Draw 1 completely, or draws in-pass (pm_shaders_sky_inpass).
typedef struct {
    float invVP[16];
    float sun[4];      // xyz = sun dir, w = sun.w
    float moon[4];     // xyz = moon dir, w = moon.w
    float fog[4];      // rgb = fog, w = fog.w (sunset alpha)
    float pink[4];     // rgb = pink, w = moonCol.w (desat)
    float belt[4];     // rgb = belt, w = sunCol.w (brightness)
    float gold[4];     // rgb = gold, w = 0
    float moonCol[4];  // rgb = moonCol, w = 0
    float lobes[4];    // pre-scaled by (1 - g)^3
    float az[4];       // xy = unit sun azimuth, z = aurora strength (> 0) or minus the rainbow strength (< 0), w = aurora clock (s)
} PMFastSkyU;

static NSString *const SHADERS_SKY_FAST_SHADER =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct PMFastSkyU {\n"
     "  float4x4 invVP; float4 sun; float4 moon; float4 fog; float4 pink; float4 belt; float4 gold; float4 moonCol; float4 lobes; float4 az;\n"
     "};\n"
     "constant bool pm_fs_sun [[function_constant(0)]];\n"
     "constant bool pm_fs_moon [[function_constant(1)]];\n"
     "constant bool pm_fs_sunset [[function_constant(2)]];\n"
     "constant bool pm_fs_weather [[function_constant(3)]];\n"
     "struct V { float4 pos [[position]]; };\n"
     "struct VS { float4 pos [[position]]; float3 ray [[center_no_perspective]]; };\n"
     "struct O { float4 color [[color(0)]]; uint4 light [[color(1)]]; };\n"
     "vertex V pm_fs_light_vs(uint vid [[vertex_id]]) {\n"
     "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
     "  V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;\n"
     "}\n"
     "vertex VS pm_fs_sky_vs(uint vid [[vertex_id]], constant PMFastSkyU &u [[buffer(0)]]) {\n"
     "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
     "  VS o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);\n"
     "  float2 ndc = float2(o.pos.x, -o.pos.y);\n"
     "  float4 a = u.invVP * float4(ndc, 1.0, 1.0);\n"
     "  float4 c2 = u.invVP[2];\n"
     "  float4 ac = u.invVP * float4(0.0, 0.0, 1.0, 1.0);\n"
     "  float4 bc = ac - 0.5 * c2;\n"
     "  float sgn = (ac.w * bc.w) < 0.0 ? -1.0 : 1.0;\n"
     "  o.ray = (a.xyz * c2.w - c2.xyz * a.w) * sgn;\n"
     "  return o;\n"
     "}\n"
     PM_AURORA_FN
     "inline bool pm_fs_fin3(float3 v) { return all((as_type<uint3>(v) & 0x7f800000u) != 0x7f800000u); }\n"
     "inline float pm_fs_lobe(float c, float g2p1, float g2) {\n"
     "  float r = rsqrt(max(g2p1 - g2 * c, 1e-6));\n"
     "  return r * r * r;\n"
     "}\n"
     "inline float3 pm_fs_eval(float3 dir, constant PMFastSkyU &u, texture2d<half> lut) {\n"
     "  constexpr sampler s1(coord::normalized, address::clamp_to_edge, filter::linear);\n"
     "  float s = clamp(dir.y, -1.0, 1.0);\n"
     "  float uu = (sqrt(max(s + 0.005, 0.0) * (1.0 / 1.005)) * 255.0 + 0.5) * (1.0 / 256.0);\n"
     "  half4 r0 = lut.sample(s1, float2(uu, 0.5 / 3.0));\n"
     "  float3 c = float3(r0.rgb);\n"
     "  if (pm_fs_sun || pm_fs_moon) {\n"
     "    half4 r1 = lut.sample(s1, float2(uu, 1.5 / 3.0));\n"
     "    if (pm_fs_sun) {\n"
     "      float cs = dot(dir, u.sun.xyz);\n"
     "      float lob = u.lobes.x * pm_fs_lobe(cs, 1.81, 1.80) + u.lobes.y * pm_fs_lobe(cs, 1.5776, 1.52) + u.lobes.z * pm_fs_lobe(cs, 1.3025, 1.10);\n"
     "      c += float3(r1.rgb) * lob;\n"
     "    }\n"
     "    if (pm_fs_moon) {\n"
     "      float cm = dot(dir, u.moon.xyz);\n"
     "      float ml = (0.6 * 0.000512) * pm_fs_lobe(cm, 1.8464, 1.84) + (0.4 * 0.027) * pm_fs_lobe(cm, 1.49, 1.40);\n"
     "      c += u.moonCol.rgb * (ml * float(r1.a));\n"
     "    }\n"
     "  }\n"
     "  if (pm_fs_sunset || pm_fs_weather) {\n"
     "    half4 r2 = lut.sample(s1, float2(uu, 2.5 / 3.0));\n"
     "    if (pm_fs_sunset) {\n"
     "      float2 hz = dir.xz * rsqrt(max(dot(dir.xz, dir.xz), 1e-12));\n"
     "      float ca = dot(hz, u.az.xy) - 1.0;\n"
     "      float azP = exp2(1.8755203 * ca);\n"
     "      c = mix(c, u.pink.rgb, saturate(float(r2.r) * azP));\n"
     "      c = mix(c, u.belt.rgb, saturate(float(r2.g) * (1.0 - azP)));\n"
     "      c = mix(c, u.gold.rgb, saturate(float(r2.b) * (azP * azP)));\n"
     "    }\n"
     "    if (pm_fs_weather) {\n"
     "      float sw = float(r0.a);\n"
     "      if (u.pink.w > 0.0) c = mix(c, dot(c, float3(0.2126, 0.7152, 0.0722)) * float3(0.93, 0.98, 1.08), u.pink.w * sw);\n"
     "      c *= float(r2.a);\n"
     "    }\n"
     "  }\n"
     "  if (u.az.z > 0.0) c += pm_aurora(dir, u.az.z, u.az.w);\n"
     "  else if (u.az.z < 0.0) c += pm_rainbow(dir, u.sun.xyz, -u.az.z, c);\n"
     "  return max(c, 0.0);\n"
     "}\n"
     "fragment O pm_fs_light_sky_1draw(VS in [[stage_in]], float4 dst [[color(0)]], texture2d<float, access::read> depth [[texture(0)]],\n"
     "                                 texture2d<half> lut [[texture(1)]], constant PMFastSkyU &u [[buffer(0)]]) {\n"
     "  float z = depth.read(uint2(in.pos.xy)).r;\n"
     "  float a = dst.a;\n"
     "  bool packed = z > 0.0 && a >= 0.0 && a < 0.5;\n"
     "  uint code = packed ? uint(a * 255.0 + 0.5) : 0u;\n"
     "  uint sky = code >> 3u;\n"
     "  uint b3 = code & 7u;\n"
     "  uint blk = b3 == 7u ? 15u : (b3 * 13u + 3u) / 6u;\n"
     "  O o;\n"
     "  o.color = float4(dst.rgb, packed ? 1.0 : a);\n"
     "  o.light = packed ? uint4(sky, blk, 0u, 0u) : uint4(255u, 255u, 0u, 0u);\n"
     "  if (!(z > 0.0)) {\n"
     "    float3 dir = in.ray * rsqrt(max(dot(in.ray, in.ray), 1e-30));\n"
     "    float3 sc = pm_fs_eval(dir, u, lut);\n"
     "    float3 rgb = max(sc + (dst.rgb - u.fog.rgb), 0.0);\n"
     "    o.color.rgb = pm_fs_fin3(rgb) ? rgb : dst.rgb;\n"
     "  }\n"
     "  return o;\n"
     "}\n"
     "fragment O pm_fs_light_depth(V in [[stage_in]], float4 dst [[color(0)]]) {\n"
     "  float a = dst.a;\n"
     "  bool packed = a >= 0.0 && a < 0.5;\n"
     "  uint code = packed ? uint(a * 255.0 + 0.5) : 0u;\n"
     "  uint sky = code >> 3u;\n"
     "  uint b3 = code & 7u;\n"
     "  uint blk = b3 == 7u ? 15u : (b3 * 13u + 3u) / 6u;\n"
     "  O o;\n"
     "  o.color = float4(dst.rgb, packed ? 1.0 : a);\n"
     "  o.light = packed ? uint4(sky, blk, 0u, 0u) : uint4(255u, 255u, 0u, 0u);\n"
     "  return o;\n"
     "}\n"
     "fragment float4 pm_fs_sky_only(VS in [[stage_in]], float4 dst [[color(0)]], texture2d<half> lut [[texture(1)]], constant PMFastSkyU &u [[buffer(0)]]) {\n"
     "  float3 dir = in.ray * rsqrt(max(dot(in.ray, in.ray), 1e-30));\n"
     "  float3 sc = pm_fs_eval(dir, u, lut);\n"
     "  float3 rgb = max(sc + (dst.rgb - u.fog.rgb), 0.0);\n"
     "  return float4(pm_fs_fin3(rgb) ? rgb : dst.rgb, dst.a);\n"
     "}\n";

static inline float sky_rampf(float x, float e0, float inv) {
    float t = (x - e0) * inv;
    if (t < 0.0f) t = 0.0f; else if (t > 1.0f) t = 1.0f;
    return t * t * (3.0f - 2.0f * t);
}

static inline uint16_t sky_f2h(float f) { _Float16 h = (_Float16)f; uint16_t b; memcpy(&b, &h, 2); return b; }

static void sky_fill_lut_cpu(const PMSkyParams *k, uint16_t *dst) {
    for (int i = 0; i < 256; i++) {
        float t = (float)i / 255.0f;
        float s = -0.005f + 1.005f * t * t;
        if (s > 1.0f) s = 1.0f;
        float fi = (0.5f + 0.5f * (s >= 0.0f ? 1.0f : -1.0f) * sqrtf(fabsf(s))) * 63.0f;
        if (fi < 0.0f) fi = 0.0f; else if (fi > 63.0f) fi = 63.0f;
        int i0 = (int)fi; if (i0 > 62) i0 = 62;
        float f = fi - (float)i0;
        float prof[3], mie[3];
        for (int c = 0; c < 3; c++) {
            float p0 = k->lut[2 * i0][c], p1 = k->lut[2 * i0 + 2][c];
            float m0 = k->lut[2 * i0 + 1][c], m1 = k->lut[2 * i0 + 3][c];
            prof[c] = p0 + (p1 - p0) * f;
            mie[c] = m0 + (m1 - m0) * f;
        }
        float s2 = s * s, k2 = k->zenith[3] * k->zenith[3];
        float fogW = s > 0.0f ? fminf(k->zenith[3] / sqrtf(sqrtf(s2 * s2 + k2 * k2)), 1.0f) : 1.0f;
        float above = sky_rampf(s, -0.005f, 1.0f / 0.11f);
        float sw = 1.0f - fogW;
        uint16_t *r0 = dst + (0 * 256 + i) * 4;
        for (int c = 0; c < 3; c++) {
            float base = k->zenith[c] * prof[c];
            r0[c] = sky_f2h(base + (k->fog[c] - base) * fogW);
        }
        r0[3] = sky_f2h(sw);
        uint16_t *r1 = dst + (1 * 256 + i) * 4;
        float sunMul = k->sun[3] * above * (1.0f - k->lobes[3] * fogW);
        for (int c = 0; c < 3; c++) r1[c] = sky_f2h(k->sunCol[c] * mie[c] * sunMul);
        r1[3] = sky_f2h(k->moon[3] * above);
        uint16_t *r2 = dst + (2 * 256 + i) * 4;
        float sp = s > 0.0f ? s : 0.0f;
        float e5 = exp2f(-5.0f * sp), e10 = e5 * e5, e15 = e10 * e5;
        float band = (e10 - e15 * e10) * 3.07f;
        r2[0] = sky_f2h(k->fog[3] * k->pink[3] * band);
        r2[1] = sky_f2h(k->fog[3] * k->belt[3] * band);
        r2[2] = sky_f2h(k->fog[3] * k->gold[3] * e15 * above);
        r2[3] = sky_f2h(1.0f + (k->sunCol[3] - 1.0f) * sw);
    }
}

static int sky_fill_fast_u(const PMSkyParams *k, PMFastSkyU *u) {
    memcpy(u->invVP, k->invViewProj, 64);
    memcpy(u->sun, k->sun, 16);
    memcpy(u->moon, k->moon, 16);
    memcpy(u->fog, k->fog, 16);
    u->pink[0] = k->pink[0]; u->pink[1] = k->pink[1]; u->pink[2] = k->pink[2]; u->pink[3] = k->moonCol[3];
    u->belt[0] = k->belt[0]; u->belt[1] = k->belt[1]; u->belt[2] = k->belt[2]; u->belt[3] = k->sunCol[3];
    u->gold[0] = k->gold[0]; u->gold[1] = k->gold[1]; u->gold[2] = k->gold[2]; u->gold[3] = 0.0f;
    memcpy(u->moonCol, k->moonCol, 16);
    u->lobes[0] = k->lobes[0] * (0.10f * 0.10f * 0.10f);
    u->lobes[1] = k->lobes[1] * (0.24f * 0.24f * 0.24f);
    u->lobes[2] = k->lobes[2] * (0.45f * 0.45f * 0.45f);
    u->lobes[3] = 0.0f;
    u->az[0] = k->misc[0]; u->az[1] = k->misc[1]; u->az[2] = k->misc[2]; u->az[3] = k->misc[3];
    int spec = 0;
    if (k->sun[3] > 0.0f) spec |= 1;
    if (k->moon[3] > 0.0f) spec |= 2;
    if (k->fog[3] > 0.0f) spec |= 4;
    if (k->moonCol[3] > 0.0f || k->sunCol[3] != 1.0f) spec |= 8;
    return spec;
}

static id<MTLLibrary> ensure_sky_fast_library(PMDevice *d) {
    if (d->shSkyFastLibrary) return PM_OBJ(id<MTLLibrary>, d->shSkyFastLibrary);
    if (d->shSkyFastLibFailed) return nil;
    NSError *error = nil;
    id<MTLLibrary> lib = pm_new_library(d, SHADERS_SKY_FAST_SHADER, shaders_sun_options(), &error);
    if (!lib) {
        d->shSkyFastLibFailed = 1;
        return nil;
    }
    d->shSkyFastLibrary = pm_retain(lib);
    return lib;
}

static int ensure_sky_depth_states(PMDevice *d) {
    if (!d->shSkyDsLess) {
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = MTLCompareFunctionLess;
        dd.depthWriteEnabled = NO;
        id<MTLDepthStencilState> s = [DEV_MTL(d) newDepthStencilStateWithDescriptor:dd];
        if (!s) return 0;
        d->shSkyDsLess = pm_retain(s);
    }
    if (!d->shSkyDsGe) {
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = MTLCompareFunctionGreaterEqual;
        dd.depthWriteEnabled = NO;
        id<MTLDepthStencilState> s = [DEV_MTL(d) newDepthStencilStateWithDescriptor:dd];
        if (!s) return 0;
        d->shSkyDsGe = pm_retain(s);
    }
    return 1;
}

// The sky LUT is written by the CPU, so a slot must never be written while a submit that reads it can still be running on the GPU. Each slot remembers the
// submit that last read it and is written again only once pm_completed has reached that index (the Java side keeps at most 4 submits in flight, but several
// sky draws may share one submit, so the ring is guarded by completion, not by that cap). When no slot is free a one-off texture is used instead; it is
// released at once, which the command buffer (Metal 3) or the graveyard (Metal 4) defers past its last use.
static id<MTLTexture> ensure_sky_lut_upload(PMDevice *d, const PMSkyParams *k) {
    if (d->shSkyLutFailed) return nil;
    uint64_t done = atomic_load(&d->completed);
    uint64_t cur = d->recSubmit + 1;
    int idx = -1;
    for (int n = 0; n < 8; n++) {
        int i = (d->shSkyLutIdx + n) & 7;
        if (d->shSkyLutSub[i] <= done) { idx = i; break; }
    }
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:256 height:3 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    uint16_t lutData[256 * 3 * 4];
    sky_fill_lut_cpu(k, lutData);
    if (idx < 0) {
        id<MTLTexture> t = [DEV_MTL(d) newTextureWithDescriptor:td];
        if (!t) { d->shSkyLutFailed = 1; return nil; }
        t.label = @"Pure Metal sky lut (overflow)";
        [t replaceRegion:MTLRegionMake2D(0, 0, 256, 3) mipmapLevel:0 withBytes:lutData bytesPerRow:256 * 8];
        pm_release(pm_retain(t));
        return t;
    }
    d->shSkyLutIdx = (idx + 1) & 7;
    if (!d->shSkyLut[idx]) {
        id<MTLTexture> t = [DEV_MTL(d) newTextureWithDescriptor:td];
        if (!t) { d->shSkyLutFailed = 1; return nil; }
        t.label = @"Pure Metal sky lut";
        d->shSkyLut[idx] = pm_retain(t);
    }
    id<MTLTexture> t = PM_OBJ(id<MTLTexture>, d->shSkyLut[idx]);
    [t replaceRegion:MTLRegionMake2D(0, 0, 256, 3) mipmapLevel:0 withBytes:lutData bytesPerRow:256 * 8];
    d->shSkyLutSub[idx] = cur;
    return t;
}

static id<MTLRenderPipelineState> ensure_sky_light_depth_pipeline(PMDevice *d, MTLPixelFormat colorFmt, MTLPixelFormat depthFmt) {
    int f = colorFmt == MTLPixelFormatRGBA16Float ? 1 : 0;
    int df = depthFmt == MTLPixelFormatDepth32Float_Stencil8 ? 1 : 0;
    if (d->shSkyLightDepthPipe[f][df]) return PM_OBJ(id<MTLRenderPipelineState>, d->shSkyLightDepthPipe[f][df]);
    if (d->shSkyLightDepthFailed[f][df]) return nil;
    id<MTLLibrary> lib = ensure_sky_fast_library(d);
    if (!lib) { d->shSkyLightDepthFailed[f][df] = 1; return nil; }
    NSError *error = nil;
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.label = @"Pure Metal shaders light (early-z)";
    p.vertexFunction = [lib newFunctionWithName:@"pm_fs_light_vs"];
    p.fragmentFunction = [lib newFunctionWithName:@"pm_fs_light_depth"];
    p.colorAttachments[0].pixelFormat = colorFmt;
    p.colorAttachments[0].writeMask = MTLColorWriteMaskAlpha;
    p.colorAttachments[1].pixelFormat = MTLPixelFormatRG8Uint;
    p.depthAttachmentPixelFormat = depthFmt;
    if (df) p.stencilAttachmentPixelFormat = depthFmt;
    id<MTLRenderPipelineState> st = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error];
    if (!st) { d->shSkyLightDepthFailed[f][df] = 1; return nil; }
    d->shSkyLightDepthPipe[f][df] = pm_retain(st);
    return st;
}

// layout: 0 = 1draw (color+light, depth tex), 1 = 2draw+D32, 2 = 2draw+D32S8, 3 = skyOnly+D32, 4 = skyOnly+D32S8.
static id<MTLRenderPipelineState> ensure_sky_fast_pipeline(PMDevice *d, MTLPixelFormat colorFmt, int layout, int spec) {
    int f = colorFmt == MTLPixelFormatRGBA16Float ? 1 : 0;
    if (d->shSkyFastPipe[f][layout][spec]) return PM_OBJ(id<MTLRenderPipelineState>, d->shSkyFastPipe[f][layout][spec]);
    if (d->shSkyFastFailed[f][layout][spec]) return nil;
    id<MTLLibrary> lib = ensure_sky_fast_library(d);
    if (!lib) { d->shSkyFastFailed[f][layout][spec] = 1; return nil; }
    NSError *error = nil;
    MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
    bool hasSun = (spec & 1) != 0, hasMoon = (spec & 2) != 0, hasSunset = (spec & 4) != 0, hasWeather = (spec & 8) != 0;
    [cv setConstantValue:&hasSun type:MTLDataTypeBool atIndex:0];
    [cv setConstantValue:&hasMoon type:MTLDataTypeBool atIndex:1];
    [cv setConstantValue:&hasSunset type:MTLDataTypeBool atIndex:2];
    [cv setConstantValue:&hasWeather type:MTLDataTypeBool atIndex:3];
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.label = @"Pure Metal sky (fast)";
    p.vertexFunction = [lib newFunctionWithName:@"pm_fs_sky_vs"];
    p.fragmentFunction = [lib newFunctionWithName:layout == 0 ? @"pm_fs_light_sky_1draw" : @"pm_fs_sky_only" constantValues:cv error:&error];
    p.colorAttachments[0].pixelFormat = colorFmt;
    p.colorAttachments[0].writeMask = layout == 0 ? MTLColorWriteMaskAll : (MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue);
    if (layout <= 2) {
        p.colorAttachments[1].pixelFormat = MTLPixelFormatRG8Uint;
        if (layout >= 1) p.colorAttachments[1].writeMask = MTLColorWriteMaskNone;
    }
    if (layout == 1 || layout == 3) {
        p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    } else if (layout == 2 || layout == 4) {
        p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
        p.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    }
    id<MTLRenderPipelineState> st = p.fragmentFunction ? [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error] : nil;
    if (!st) { d->shSkyFastFailed[f][layout][spec] = 1; return nil; }
    d->shSkyFastPipe[f][layout][spec] = pm_retain(st);
    return st;
}

static void shaders_skip(PMDevice *d, const char *why) {
    if (d->shSkipLogged) return;
    d->shSkipLogged = 1;
    NSLog(@"Pure Metal: the shaders light pass is skipped: %s (logged once)", why);
}

// The light pass pipeline for a world color format (RGBA8Unorm or RGBA16Float) and mode (0 plain, 1 debug view, 2 sky, 3 sky view); built once. Returns nil
// on failure (not retried). Every fragment function is made with the library's function constant set (the API validation in the game requires it).
static id<MTLRenderPipelineState> ensure_shaders_light_pipeline(PMDevice *d, MTLPixelFormat format, int mode) {
    int f = format == MTLPixelFormatRGBA16Float ? 1 : 0, g = mode & 3;
    if (d->shLightPipeline[f][g]) return PM_OBJ(id<MTLRenderPipelineState>, d->shLightPipeline[f][g]);
    if (d->shPipelineFailed[f][g]) return nil;
    NSError *error = nil;
    if (!d->shLightLibrary) {
        id<MTLLibrary> lib = pm_new_library(d, SHADERS_LIGHT_SHADER, shaders_safe_options(), &error);
        if (!lib) {
            d->shPipelineFailed[f][g] = 1;
            NSLog(@"Pure Metal: the shaders light shader failed to compile (%@); the light pass is skipped", error.localizedDescription);
            return nil;
        }
        d->shLightLibrary = pm_retain(lib);
    }
    id<MTLLibrary> lib = PM_OBJ(id<MTLLibrary>, d->shLightLibrary);
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.label = g == 1 ? @"Pure Metal shaders light (debug)" : g >= 2 ? @"Pure Metal sky" : @"Pure Metal shaders light";
    p.vertexFunction = [lib newFunctionWithName:g >= 2 ? @"pm_sh_light_sky_vs" : @"pm_sh_light_vs"];
    MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
    bool skyView = g == 3;
    [cv setConstantValue:&skyView type:MTLDataTypeBool atIndex:21];
    p.fragmentFunction = [lib newFunctionWithName:g == 1 ? @"pm_sh_light_debug_fs" : g >= 2 ? @"pm_sh_light_sky_fs" : @"pm_sh_light_fs" constantValues:cv error:&error];
    p.colorAttachments[0].pixelFormat = format;
    // Only the alpha channel is written (the framebuffer read gives the rest back unchanged); the debug view and the sky replace the color too.
    p.colorAttachments[0].writeMask = g == 0 ? MTLColorWriteMaskAlpha : MTLColorWriteMaskAll;
    p.colorAttachments[1].pixelFormat = MTLPixelFormatRG8Uint;
    id<MTLRenderPipelineState> state = p.fragmentFunction ? [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error] : nil;
    if (!state) {
        d->shPipelineFailed[f][g] = 1;
        NSLog(@"Pure Metal: the shaders light pipeline failed to build (%@); the light pass is skipped", error.localizedDescription);
        return nil;
    }
    d->shLightPipeline[f][g] = pm_retain(state);
    return state;
}

// Frees the sun targets only (shadows turned off while Shaders stays on); the deferred release of pm_release keeps in-flight frames safe.
PM_EXPORT void pm_shaders_sun_release(PMDevice *d) {
    if (!d) return;
    sun_release_textures(d);
    ao_release_textures(d);
    d->shSunFailW = d->shSunFailH = 0;
}

PM_EXPORT void pm_shaders_light_release(PMDevice *d) {
    if (!d) return;
    pm_release(d->shLight);
    d->shLight = NULL;
    d->shLightW = d->shLightH = 0;
    d->shFailW = d->shFailH = 0;
    for (int i = 0; i < 8; i++) { pm_release(d->shSkyLut[i]); d->shSkyLut[i] = NULL; d->shSkyLutSub[i] = 0; }
    d->shSkyLutFailed = 0;
    sun_release_textures(d);
    ao_release_textures(d);
    cloud_release_targets(d);
    pm_release(d->shCloudShadowMap);
    d->shCloudShadowMap = NULL;
    d->shSunFailW = d->shSunFailH = 0;
    water_release_targets(d);
    atmos_release_targets(d);
}

// Stages the phase 6 sky parameter block (PMSkyParams) for the next pm_shaders_light_pass with flags bit 1 (or pm_shaders_sky_inpass). Refused (0, nothing staged)
// for a wrong size or a non-finite value. The block is used by one sky pass only.
PM_EXPORT int pm_shaders_sky_params(PMDevice *d, const void *params, int bytes) {
    if (!d) return 0;
    d->shSkyValid = 0;
    if (!params || bytes != (int)sizeof(PMSkyParams)) return 0;
    const uint32_t *w = (const uint32_t *)params;
    for (size_t i = 0; i < sizeof(PMSkyParams) / 4; i++) {
        if ((w[i] & 0x7f800000u) == 0x7f800000u) return 0;
    }
    memcpy(&d->shSky, params, sizeof(PMSkyParams));
    d->shSkyValid = 1;
    return 1;
}

// Low / light-free classic path: draws the analytic sky directly inside the already-open world render pass using hardware Early-Z (GreaterEqual at z = 0.0,
// depthWriteEnabled = NO, RGB write mask), avoiding the render pass split and all color/depth load/store traffic. Returns 1 when encoded, 0 when not applicable
// (leaves d->shSkyValid intact so the caller can fall back to pm_shaders_light_pass).
PM_EXPORT int pm_shaders_sky_inpass(PMDevice *d, int flags) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!d || !d->render || !d->passColors[0] || !d->passDepth || !d->shSkyValid) return 0;
        if (flags & (1 | 4)) return 0; // debug or sky view uses the full pass
        for (int i = 1; i < PM_MAX_COLOR; i++) if (d->passColors[i]) return 0;
        id<MTLTexture> color = PM_OBJ(id<MTLTexture>, d->passColors[0]);
        id<MTLTexture> depth = PM_OBJ(id<MTLTexture>, d->passDepth);
        if (color.sampleCount != 1 || depth.sampleCount != 1 || color.width != depth.width || color.height != depth.height
                || d->passWidth != (int)color.width || d->passHeight != (int)color.height
                || (color.pixelFormat != MTLPixelFormatRGBA8Unorm && color.pixelFormat != MTLPixelFormatRGBA16Float)
                || !temporal_depth_ok(depth.pixelFormat)
                || d->shSky.size[0] != (float)color.width || d->shSky.size[1] != (float)color.height) return 0;
        int ax = d->passArea[0], ay = d->passArea[1], aw = d->passArea[2], ah = d->passArea[3];
        if (ax < 0 || ay < 0 || aw <= 0 || ah <= 0 || ax >= d->passWidth || ay >= d->passHeight) return 0;
        if (aw > d->passWidth - ax) aw = d->passWidth - ax;
        if (ah > d->passHeight - ay) ah = d->passHeight - ay;
        PMFastSkyU fu;
        int spec = sky_fill_fast_u(&d->shSky, &fu);
        int df = depth.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 ? 1 : 0;
        id<MTLRenderPipelineState> pipe = ensure_sky_fast_pipeline(d, color.pixelFormat, 3 + df, spec);
        if (!pipe || !ensure_sky_depth_states(d)) return 0;
        id<MTLTexture> lut = ensure_sky_lut_upload(d, &d->shSky);
        if (!lut) return 0;
        d->shSkyValid = 0;
        d->shCloudFresh = 0;
        d->shLightFresh = 0;
        d->shSkyDrawn = 1;
        id<MTLRenderCommandEncoder> e = REN(d);
        [e setRenderPipelineState:pipe];
        [e setDepthStencilState:PM_OBJ(id<MTLDepthStencilState>, d->shSkyDsGe)];
        [e setViewport:(MTLViewport){ 0.0, 0.0, (double)d->passWidth, (double)d->passHeight, 0.0, 1.0 }];
        [e setScissorRect:(MTLScissorRect){ (NSUInteger)ax, (NSUInteger)ay, (NSUInteger)aw, (NSUInteger)ah }];
        [e setCullMode:MTLCullModeNone];
        [e setTriangleFillMode:MTLTriangleFillModeFill];
        bind_texture(d, e, PM_STAGE_FRAGMENT, lut, 1);
        bind_bytes(d, e, PM_STAGE_VERTEX | PM_STAGE_FRAGMENT, &fu, sizeof(fu), 0);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        memset(&d->bindings, 0, sizeof(d->bindings));
        d->stateSet = 0;
        d->inlineValid = 0;
        [e setViewport:(MTLViewport){ (double)d->passViewport[0], (double)d->passViewport[1], (double)d->passViewport[2], (double)d->passViewport[3], 0.0, 1.0 }];
        int sx = d->passScissor[0] < 0 ? 0 : (d->passScissor[0] > d->passWidth ? d->passWidth : d->passScissor[0]);
        int sy = d->passScissor[1] < 0 ? 0 : (d->passScissor[1] > d->passHeight ? d->passHeight : d->passScissor[1]);
        int sw = d->passScissor[2] < 0 ? 0 : (d->passScissor[2] > d->passWidth - sx ? d->passWidth - sx : d->passScissor[2]);
        int sh = d->passScissor[3] < 0 ? 0 : (d->passScissor[3] > d->passHeight - sy ? d->passHeight - sy : d->passScissor[3]);
        [e setScissorRect:(MTLScissorRect){ (NSUInteger)sx, (NSUInteger)sy, (NSUInteger)sw, (NSUInteger)sh }];
        return 1;
    }
}

// Runs the P1 light pass over the world: `colorView` (RGBA8Unorm or RGBA16Float render target, its alpha holds the packed light) is loaded and
// stored with only its alpha written (all channels for flags bit 0, the debug view), `depthView` (Depth32Float or Depth32Float_Stencil8, same size)
// is read as a texture (or used as a read-only depth attachment for Early-Z when render-target usage is present). flags bit 3 (8): sky-only mode (no light
// consumers, skips shLight allocation/write and terrain decode). Called between pm_pass_end and the pass's reopening (Load on every attachment), or standalone.
// Returns 1 when the pass was encoded, 0 when it was skipped.
PM_EXPORT int pm_shaders_light_pass(PMDevice *d, void *colorView, void *depthView, int flags) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!d || !colorView || !depthView) return 0;
        d->shCloudFresh = 0; // phase 9: a new frame's P1; the clouds mark their history again when they run after this pass
        id<MTLTexture> color = PM_OBJ(id<MTLTexture>, colorView);
        id<MTLTexture> depth = PM_OBJ(id<MTLTexture>, depthView);
        // Same depth contract as pm_temporal_prepare: readable as a plain depth plane, never memoryless, one sample.
        if (!temporal_depth_ok(depth.pixelFormat) || !(depth.usage & MTLTextureUsageShaderRead)
                || depth.storageMode == MTLStorageModeMemoryless || depth.sampleCount != 1 || depth.textureType != MTLTextureType2D) {
            shaders_skip(d, "the depth texture is not shader-readable depth");
            return 0;
        }
        if (color.sampleCount != 1 || color.textureType != MTLTextureType2D || color.width != depth.width || color.height != depth.height
                || (color.pixelFormat != MTLPixelFormatRGBA8Unorm && color.pixelFormat != MTLPixelFormatRGBA16Float)
                || !(color.usage & MTLTextureUsageRenderTarget) || color.storageMode == MTLStorageModeMemoryless) {
            shaders_skip(d, "the color attachment is not a single-sample RGBA8 or RGBA16F render target of the depth's size");
            return 0;
        }
        int debug = (flags & 1) ? 1 : 0;
        int skyView = (flags & 4) ? 1 : 0;
        // Phase 6: flags bit 1 folds the analytic sky into this pass (bit 2: the sky view), with the block staged by pm_shaders_sky_params. Without a valid
        // block, or if the sky pipeline fails, the plain light pass runs (the caller then sees the sky as not drawn: pm_shaders_light_pass returns 1 only).
        int sky = !debug && (flags & 2) && d->shSkyValid && d->shSky.size[0] == (float)color.width && d->shSky.size[1] == (float)color.height;
        d->shSkyValid = 0;
        bool canDepthAttach = (depth.usage & MTLTextureUsageRenderTarget) != 0;
        int df = depth.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 ? 1 : 0;
        bool skyOnly = sky && !skyView && (flags & 8) != 0 && canDepthAttach;

        // Try the fast 1D-LUT + Early-Z path for production sky (not debug, not skyView).
        PMFastSkyU fu;
        int fastMode = 0; // 0 = legacy, 1 = skyOnly EZ, 2 = light+sky 2-draw EZ, 3 = light+sky 1-draw fast, 4 = plain light EZ
        id<MTLRenderPipelineState> fastSkyPipe = nil, fastLightPipe = nil;
        id<MTLTexture> skyLut = nil;
        if (sky && !skyView) {
            int spec = sky_fill_fast_u(&d->shSky, &fu);
            skyLut = ensure_sky_lut_upload(d, &d->shSky);
            if (skyLut && skyOnly && ensure_sky_depth_states(d)) {
                fastSkyPipe = ensure_sky_fast_pipeline(d, color.pixelFormat, 3 + df, spec);
                if (fastSkyPipe) fastMode = 1;
            }
            if (!fastMode && skyLut && canDepthAttach && ensure_sky_depth_states(d)) {
                fastLightPipe = ensure_sky_light_depth_pipeline(d, color.pixelFormat, depth.pixelFormat);
                fastSkyPipe = ensure_sky_fast_pipeline(d, color.pixelFormat, 1 + df, spec);
                if (fastLightPipe && fastSkyPipe) fastMode = 2;
            }
            if (!fastMode && skyLut) {
                fastSkyPipe = ensure_sky_fast_pipeline(d, color.pixelFormat, 0, spec);
                if (fastSkyPipe) fastMode = 3;
            }
        }

        id<MTLRenderPipelineState> pipe = nil;
        if (!fastMode) {
            pipe = sky ? ensure_shaders_light_pipeline(d, color.pixelFormat, skyView ? 3 : 2) : nil;
            if (!pipe) sky = 0;
            if (!pipe) pipe = ensure_shaders_light_pipeline(d, color.pixelFormat, debug);
            if (!pipe) return 0;
        }
        d->shSkyDrawn = 0;
        bool needLightTex = (fastMode != 1);
        if (needLightTex) {
            // The light texture: allocated on first use, reallocated when the size changes. pm_release defers the old one past any frame still
            // using it (Metal 4) and Metal 3 command buffers retain what their encoders were given.
            if (d->shLight && d->shLightW == depth.width && d->shLightH == depth.height) {
                d->shFailW = d->shFailH = 0;
            } else {
                if (d->shFailW == depth.width && d->shFailH == depth.height) return 0;
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG8Uint
                                                                                              width:depth.width height:depth.height mipmapped:NO];
                td.storageMode = MTLStorageModePrivate;
                td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
                id<MTLTexture> fresh = [DEV_MTL(d) newTextureWithDescriptor:td];
                if (!fresh) {
                    d->shFailW = depth.width;
                    d->shFailH = depth.height;
                    NSLog(@"Pure Metal: could not allocate the shaders light texture (%lux%lu); the light pass is skipped at this size",
                          (unsigned long)depth.width, (unsigned long)depth.height);
                    return 0;
                }
                fresh.label = @"Pure Metal shaders light";
                pm_release(d->shLight);
                d->shLight = pm_retain(fresh);
                d->shLightW = depth.width;
                d->shLightH = depth.height;
                d->shFailW = d->shFailH = 0;
            }
        }
        double begin = CACurrentMediaTime();
        // The same steps every fullscreen pass takes: the parked pass ends with its normal store actions (end_parked inside current_cb: store actions,
        // Metal 4 publish, timestamps, traces), deferred clears flush, and the encoder opens in the frame's command buffer.
        end_blit(d);
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return 0;
        MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
        rp.colorAttachments[0].texture = color;
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        bool useDepthAttach = (fastMode == 1 || fastMode == 2 || fastMode == 4);
        if (needLightTex) {
            rp.colorAttachments[1].texture = PM_OBJ(id<MTLTexture>, d->shLight);
            if (useDepthAttach) {
                rp.colorAttachments[1].loadAction = MTLLoadActionClear;
                rp.colorAttachments[1].clearColor = MTLClearColorMake(255.0, 255.0, 0.0, 0.0);
            } else {
                rp.colorAttachments[1].loadAction = MTLLoadActionDontCare;
            }
            rp.colorAttachments[1].storeAction = MTLStoreActionStore;
        }
        if (useDepthAttach) {
            rp.depthAttachment.texture = depth;
            rp.depthAttachment.loadAction = MTLLoadActionLoad;
            rp.depthAttachment.storeAction = MTLStoreActionStore;
            if (df) {
                rp.stencilAttachment.texture = depth;
                rp.stencilAttachment.loadAction = MTLLoadActionLoad;
                rp.stencilAttachment.storeAction = MTLStoreActionStore;
            }
        }
        const char *label = sky ? "Pure Metal sky" : "Pure Metal shaders light";
        bool timed = !d->m4 && d->passTiming && pass_time_begin(d, cb, rp, label, (int)color.width, (int)color.height, false);
        int m4Key = d->m4 && d->passTiming ? pass_time_key(d, label, (int)color.width, (int)color.height, false) : -1;
        id<MTLRenderCommandEncoder> e = new_render_encoder(d, cb, rp, label, m4Key);
        if (!e && timed) pass_time_undo(d);
        if (!e) {
            shaders_skip(d, "the render encoder could not be created");
            return 0;
        }
        e.label = sky ? @"Pure Metal sky" : @"Pure Metal shaders light";
        d->stats[0]++;
        PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
        d->stats[5] += color.allocatedSize;
        [e setViewport:(MTLViewport){ 0.0, 0.0, (double)color.width, (double)color.height, 0.0, 1.0 }];
        [e setScissorRect:(MTLScissorRect){ 0, 0, color.width, color.height }];
        [e setCullMode:MTLCullModeNone];
        if (fastMode == 1) {
            [e setRenderPipelineState:fastSkyPipe];
            [e setDepthStencilState:PM_OBJ(id<MTLDepthStencilState>, d->shSkyDsGe)];
            bind_texture(d, e, PM_STAGE_FRAGMENT, skyLut, 1);
            bind_bytes(d, e, PM_STAGE_VERTEX | PM_STAGE_FRAGMENT, &fu, sizeof(fu), 0);
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        } else if (fastMode == 2) {
            [e setRenderPipelineState:fastLightPipe];
            [e setDepthStencilState:PM_OBJ(id<MTLDepthStencilState>, d->shSkyDsLess)];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [e setRenderPipelineState:fastSkyPipe];
            [e setDepthStencilState:PM_OBJ(id<MTLDepthStencilState>, d->shSkyDsGe)];
            bind_texture(d, e, PM_STAGE_FRAGMENT, skyLut, 1);
            bind_bytes(d, e, PM_STAGE_VERTEX | PM_STAGE_FRAGMENT, &fu, sizeof(fu), 0);
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        } else if (fastMode == 3) {
            [e setRenderPipelineState:fastSkyPipe];
            bind_texture(d, e, PM_STAGE_FRAGMENT, depth, 0);
            bind_texture(d, e, PM_STAGE_FRAGMENT, skyLut, 1);
            bind_bytes(d, e, PM_STAGE_VERTEX | PM_STAGE_FRAGMENT, &fu, sizeof(fu), 0);
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        } else if (fastMode == 4) {
            [e setRenderPipelineState:fastLightPipe];
            [e setDepthStencilState:PM_OBJ(id<MTLDepthStencilState>, d->shSkyDsLess)];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        } else {
            [e setRenderPipelineState:pipe];
            bind_texture(d, e, PM_STAGE_FRAGMENT, depth, 0);
            if (sky) bind_bytes(d, e, PM_STAGE_VERTEX | PM_STAGE_FRAGMENT, &d->shSky, sizeof(PMSkyParams), 0);
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        }
        PM_IF_M4(d) m4_ts_render_close(d, (id<MTL4RenderCommandEncoder>)e);
        [e endEncoding];
        d->shSkyDrawn = sky;
        d->shLightFresh = needLightTex ? 1 : 0; // phase 9: the bloom and haze read this frame's light data
        // Debug mode only (device labels on): one line per second, never per frame.
        if (d->debugLabels) {
            d->shProbes++;
            d->shEncodeNs += (uint64_t)((CACurrentMediaTime() - begin) * 1e9);
            uint64_t nowMs = (uint64_t)(CACurrentMediaTime() * 1000.0);
            if (nowMs - d->shLoggedMs >= 1000) {
                if (d->shLoggedMs) {
                    NSLog(@"Pure Metal shaders segment: %llu light passes, %.3f ms CPU encode each (%lux%lu)", (unsigned long long)d->shProbes,
                          (double)d->shEncodeNs / 1e6 / (double)d->shProbes, (unsigned long)depth.width, (unsigned long)depth.height);
                }
                d->shLoggedMs = nowMs;
                d->shProbes = 0;
                d->shEncodeNs = 0;
            }
        }
        return 1;
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Shaders phase 3: the voxel volume. Generic native pieces only (the Java side owns what the textures hold): private single-channel 3D
// textures, a batched buffer-to-3D-texture copy on the frame's blit encoder (Metal 3 blit encoder, Metal 4 tracked compute encoder), and
// the debug view that ray marches the volume (replaces the world color in P1; -Dpuremetal.shadersDebug=voxels / voxeldiff).

// kind: 0 R8Uint, 1 R16Uint, 3 RGBA8Unorm (block light slices). depth 0 makes a 2D texture of that format (the heightmap), anything else a 3D one. Private storage, shader read only;
// the contents are undefined until written (the Java side zeroes them first).
PM_EXPORT void *pm_texture3d_create(PMDevice *d, int kind, int width, int height, int depth) {
    @autoreleasepool {
        if (!d || width <= 0 || height <= 0 || depth < 0 || width > 2048 || height > 2048 || depth > 2048) return NULL;
        MTLPixelFormat pf = kind == 0 ? MTLPixelFormatR8Uint : kind == 1 ? MTLPixelFormatR16Uint : kind == 3 && !depth ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatInvalid;
        if (pf == MTLPixelFormatInvalid) return NULL;
        MTLTextureDescriptor *desc = [MTLTextureDescriptor new];
        desc.textureType = depth ? MTLTextureType3D : MTLTextureType2D;
        desc.pixelFormat = pf;
        desc.width = (NSUInteger)width;
        desc.height = (NSUInteger)height;
        desc.depth = depth ? (NSUInteger)depth : 1;
        desc.mipmapLevelCount = 1;
        desc.storageMode = MTLStorageModePrivate;
        desc.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> t = [DEV_MTL(d) newTextureWithDescriptor:desc];
        if (!t) return NULL;
        t.label = @"Pure Metal voxels";
        return pm_retain(t);
    }
}

typedef struct {
    uint64_t srcOffset;
    uint32_t bytesPerRow, bytesPerImage;
    uint32_t x, y, z, w, h, d;
    uint32_t pad;
} PMCopy3D;
_Static_assert(sizeof(PMCopy3D) == 48, "PMCopy3D layout is shared with the Java side");

// Copies `count` boxes of `src` (a shared buffer) into the 3D (or 2D: z 0, depth 1) texture `dst` with one blit encoder use. The boxes must not overlap each other
// (one barrier-free batch: overlapping copies of one batch have no defined order); a second call for the same texture is ordered after this one.
// Validated before anything is encoded: returns the number of copies encoded, 0 when the batch was refused (nothing encoded).
PM_EXPORT int pm_copy_buffer_to_texture3d_batch(PMDevice *d, void *src, const PMCopy3D *copies, int count, void *dst) {
    PM_ENC_SCOPE(PM_ENC_COPY);
    @autoreleasepool {
        if (!d || !src || !dst || !copies || count <= 0) return 0;
        id<MTLBuffer> buffer = PM_OBJ(id<MTLBuffer>, src);
        id<MTLTexture> t = PM_OBJ(id<MTLTexture>, dst);
        if ((t.textureType != MTLTextureType3D && t.textureType != MTLTextureType2D) || t.mipmapLevelCount != 1) return 0;
        uint64_t bpp = t.pixelFormat == MTLPixelFormatR16Uint ? 2 : t.pixelFormat == MTLPixelFormatR8Uint ? 1 : t.pixelFormat == MTLPixelFormatRGBA8Unorm ? 4 : 0;
        if (!bpp) return 0;
        for (int i = 0; i < count; i++) {
            const PMCopy3D *c = &copies[i];
            if (c->w == 0 || c->h == 0 || c->d == 0) return 0;
            if ((uint64_t)c->x + c->w > t.width || (uint64_t)c->y + c->h > t.height || (uint64_t)c->z + c->d > t.depth) return 0;
            if (c->srcOffset % bpp || c->bytesPerRow < c->w * bpp || c->bytesPerImage < (uint64_t)c->bytesPerRow * c->h) return 0;
            // Overflow-safe source range: a negative Java offset arrives as a huge unsigned value and must not wrap into range.
            uint64_t len = (uint64_t)buffer.length, imgs, rows, span, end;
            if (c->srcOffset > len) return 0;
            if (__builtin_mul_overflow((uint64_t)(c->d - 1), (uint64_t)c->bytesPerImage, &imgs)) return 0;
            if (__builtin_mul_overflow((uint64_t)(c->h - 1), (uint64_t)c->bytesPerRow, &rows)) return 0;
            if (__builtin_add_overflow(imgs, rows, &span) || __builtin_add_overflow(span, (uint64_t)c->w * bpp, &span)) return 0;
            if (__builtin_add_overflow(c->srcOffset, span, &end) || end > len) return 0;
        }
        id<MTLBlitCommandEncoder> blit = blit_encoder(d, 1);
        if (!blit) return 0;
        PM_IF_M4(d) m4_blit_deps(d, &d->blitHaz, (id<MTL4ComputeCommandEncoder>)blit, src, tex_key_ptr(dst), true);
        for (int i = 0; i < count; i++) {
            const PMCopy3D *c = &copies[i];
            [blit copyFromBuffer:buffer sourceOffset:(NSUInteger)c->srcOffset sourceBytesPerRow:c->bytesPerRow sourceBytesPerImage:c->bytesPerImage
                      sourceSize:MTLSizeMake(c->w, c->h, c->d) toTexture:t destinationSlice:0 destinationLevel:0
               destinationOrigin:MTLOriginMake(c->x, c->y, c->z)];
        }
        return count;
    }
}

// Parameters of the debug view; the layout is shared with VoxP in the shader below and with the Java side (VoxelDebug).
#define PM_VOX_BOX_BYTES (64 * 3 * 6)
typedef struct {
    float invProj[16];     // inverse of the effective camera-relative view-projection (column-major)
    float rot[12];         // reserved, zero
    float camFrac[4];      // camera position minus its floor, xyz
    int32_t camBlock[4];   // floor of the camera position, xyz
    int32_t winMin[4];     // x: window min block x, y: volume min block y, z: window min block z
    uint32_t dims[4];      // x: width, y: height, z: mode (1 voxels, 2 voxeldiff), w: max march distance in blocks
    uint32_t filled[8];    // bit (cz & 15) * 16 + (cx & 15): the column of chunk (cx, cz) holds a filled snapshot
    uint8_t boxes[PM_VOX_BOX_BYTES]; // shape id * 3 + box: min xyz, max xyz in 1/16 block
} PMVoxDebugParams;
_Static_assert(sizeof(PMVoxDebugParams) == 64 + 48 + 16 + 16 + 16 + 16 + 32 + PM_VOX_BOX_BYTES, "PMVoxDebugParams layout is shared with the shader");

// Stringifies MSL source written inline (no // comments, no # directives, no string or character literals inside).
#define PM_MSL(...) @#__VA_ARGS__
// The debug shader unprojects with invProj = inverse of the EFFECTIVE camera-relative view-projection (level projection with bobbing, hurt tilt, nausea and
// jitter, times the view rotation), so an unprojected point is a camera-relative world position; the ray runs through the near plane point and a second point.
static NSString *const SHADERS_VOXEL_SHADER = @"#include <metal_stdlib>\nusing namespace metal;\n" PM_MSL(
struct VoxV { float4 pos [[position]]; };
struct VoxP {
    float4x4 invProj;
    float4 rot0; float4 rot1; float4 rot2;
    float4 camFrac;
    int4 camBlock;
    int4 winMin;
    uint4 dims;
    uint filled[8];
    uchar boxes[1152];
};
struct VoxHit { bool hit; bool unknown; float t; float tBeg; float tEnd; float3 n; uint id; };
vertex VoxV pm_sh_vox_vs(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    VoxV o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;
}
uint vox_read(texture3d<uint, access::read> vol, constant VoxP &p, int3 w) {
    uint tx = as_type<uint>(p.winMin.x + w.x) & 255u;
    uint tz = as_type<uint>(p.winMin.z + w.z) & 255u;
    return vol.read(uint3(tx, tz, uint(w.y))).x;
}
bool vox_filled(constant VoxP &p, int lx, int lz) {
    uint ix = (as_type<uint>(p.winMin.x >> 4) + uint(lx >> 4)) & 15u;
    uint iz = (as_type<uint>(p.winMin.z >> 4) + uint(lz >> 4)) & 15u;
    uint bit = iz * 16u + ix;
    return ((p.filled[bit >> 5] >> (bit & 31u)) & 1u) != 0u;
}
bool vox_box_hit(constant VoxP &p, uint id, float3 ro, float3 inv, float3 dd, float tLo, float tEntry, float3 nIn, thread float &tHit, thread float3 &nHit) {
    bool found = false;
    float best = 1.0e30;
    for (uint i = 0u; i < 3u; i++) {
        uint base = (id * 3u + i) * 6u;
        float3 mn = float3(float(p.boxes[base]), float(p.boxes[base + 1u]), float(p.boxes[base + 2u])) * 0.0625;
        float3 mx = float3(float(p.boxes[base + 3u]), float(p.boxes[base + 4u]), float(p.boxes[base + 5u])) * 0.0625;
        if (any(mx <= mn)) continue;
        float3 t0 = (mn - ro) * inv;
        float3 t1 = (mx - ro) * inv;
        float3 lo = min(t0, t1);
        float3 hi = max(t0, t1);
        float tn = max(max(lo.x, lo.y), lo.z);
        float tf = min(min(hi.x, hi.y), hi.z);
        if (tn <= tf && tf >= tLo && tn > tEntry) {
            float th = max(tn, tLo);
            if (th < best) {
                best = th;
                float3 n = nIn;
                if (tn > tLo) {
                    if (lo.x >= lo.y && lo.x >= lo.z) n = float3(-sign(dd.x), 0.0, 0.0);
                    else if (lo.y >= lo.z) n = float3(0.0, -sign(dd.y), 0.0);
                    else n = float3(0.0, 0.0, -sign(dd.z));
                }
                nHit = n;
                found = true;
            }
        }
    }
    tHit = best;
    return found;
}
VoxHit vox_trace_ex(constant VoxP &p, texture3d<uint, access::read> vol, texture3d<uint, access::read> coarse, float3 o, float3 d, float tMax, uint flags, float tMin) {
    VoxHit r; r.hit = false; r.unknown = false; r.t = tMax; r.tBeg = 0.0; r.tEnd = 0.0; r.n = float3(0.0, 1.0, 0.0); r.id = 0u;
    float3 dd = select(d, float3(1.0e-8), abs(d) < 1.0e-8);
    float3 inv = 1.0 / dd;
    float3 ta = (float3(0.0) - o) * inv;
    float3 tb = (float3(256.0, 384.0, 256.0) - o) * inv;
    float tIn = max(max(min(ta.x, tb.x), min(ta.y, tb.y)), max(min(ta.z, tb.z), 0.0));
    float tOut = min(min(max(ta.x, tb.x), max(ta.y, tb.y)), min(max(ta.z, tb.z), tMax));
    r.tBeg = tIn;
    r.tEnd = tOut;
    if (tIn >= tOut) return r;
    float t = tIn;
    float3 pe = o + dd * t;
    int3 cc = clamp(int3(floor(pe * 0.125)), int3(0), int3(31, 47, 31));
    bool3 pos = dd > 0.0;
    int3 stp = select(int3(-1), int3(1), pos);
    float3 tNext = (float3(cc + select(int3(0), int3(1), pos)) * 8.0 - o) * inv;
    float3 tDelta = abs(8.0 * inv);
    float3 nrm = float3(0.0, 1.0, 0.0);
    for (int i = 0; i < 200; i++) {
        if (cc.x < 0 || cc.x > 31 || cc.z < 0 || cc.z > 31 || cc.y < 0 || cc.y > 47) break;
        float tExit = min(min(tNext.x, tNext.y), tNext.z);
        bool known = vox_filled(p, cc.x * 8, cc.z * 8);
        if (!known) {
            if ((flags & 2u) == 0u) { r.hit = true; r.unknown = true; r.t = t; r.n = nrm; return r; }
            r.unknown = true;
        }
        uint cx = as_type<uint>((p.winMin.x >> 3) + cc.x) & 31u;
        uint cz = as_type<uint>((p.winMin.z >> 3) + cc.z) & 31u;
        if (known && coarse.read(uint3(cx, cz, uint(cc.y))).x != 0u) {
            float tLim = min(tExit, tOut);
            float3 pf = o + dd * t;
            int3 lo = cc * 8;
            int3 v = clamp(int3(floor(pf)), lo, lo + 7);
            float3 tn2 = (float3(v + select(int3(0), int3(1), pos)) - o) * inv;
            float3 td2 = abs(inv);
            float tv = t;
            float3 nv = nrm;
            for (int j = 0; j < 40; j++) {
                uint id = vox_read(vol, p, v);
                if (id != 0u) {
                    if (id <= 2u || id >= 64u) {
                        if (tv >= tMin) {
                            r.hit = true; r.t = tv; r.n = nv; r.id = id; return r;
                        }
                    } else {
                        float th; float3 nh;
                        if (vox_box_hit(p, id, o - float3(v), inv, dd, tv, tMin, nv, th, nh)) {
                            r.hit = true; r.t = th; r.n = nh; r.id = id; return r;
                        }
                    }
                }
                float tex = min(min(tn2.x, tn2.y), tn2.z);
                if (tex >= tLim) break;
                if (tn2.x <= tn2.y && tn2.x <= tn2.z) { v.x += stp.x; tv = tn2.x; tn2.x += td2.x; nv = float3(-float(stp.x), 0.0, 0.0); }
                else if (tn2.y <= tn2.z) { v.y += stp.y; tv = tn2.y; tn2.y += td2.y; nv = float3(0.0, -float(stp.y), 0.0); }
                else { v.z += stp.z; tv = tn2.z; tn2.z += td2.z; nv = float3(0.0, 0.0, -float(stp.z)); }
                if (any(v < lo) || any(v > lo + 7)) break;
            }
        }
        if (tExit >= tOut) break;
        if (tNext.x <= tNext.y && tNext.x <= tNext.z) { cc.x += stp.x; t = tNext.x; tNext.x += tDelta.x; nrm = float3(-float(stp.x), 0.0, 0.0); }
        else if (tNext.y <= tNext.z) { cc.y += stp.y; t = tNext.y; tNext.y += tDelta.y; nrm = float3(0.0, -float(stp.y), 0.0); }
        else { cc.z += stp.z; t = tNext.z; tNext.z += tDelta.z; nrm = float3(0.0, 0.0, -float(stp.z)); }
    }
    return r;
}
VoxHit vox_trace(constant VoxP &p, texture3d<uint, access::read> vol, texture3d<uint, access::read> coarse, float3 o, float3 d, float tMax) {
    return vox_trace_ex(p, vol, coarse, o, d, tMax, 0u, -1.0e30);
}
float3 vox_class_color(uint id) {
    if (id == 1u) return float3(0.72, 0.72, 0.72);
    if (id == 2u || id >= 64u) return float3(0.25, 0.65, 0.2);
    if (id <= 10u) return float3(0.95, 0.55 + 0.04 * float(id - 3u), 0.15);
    if (id == 11u) return float3(0.2, 0.8, 0.85);
    if (id <= 27u) return float3(0.75, 0.3, 0.8);
    if (id <= 41u) return float3(0.5, 0.25, 0.95);
    if (id <= 57u) return float3(0.6, 0.4, 0.2);
    if (id <= 61u) return float3(0.5, 0.7, 1.0);
    return float3(1.0, 0.5, 0.65);
}
fragment float4 pm_sh_vox_fs(VoxV in [[stage_in]], float4 dst [[color(0)]],
                             texture2d<float, access::read> depth [[texture(0)]],
                             texture3d<uint, access::read> vol [[texture(1)]],
                             texture3d<uint, access::read> coarse [[texture(2)]],
                             constant VoxP &p [[buffer(0)]]) {
    float2 pix = in.pos.xy;
    float2 ndc = float2(pix.x / float(p.dims.x) * 2.0 - 1.0, pix.y / float(p.dims.y) * 2.0 - 1.0);
    float4 ha = p.invProj * float4(ndc, 1.0, 1.0);
    float4 hb = p.invProj * float4(ndc, 0.5, 1.0);
    float3 pa = ha.xyz / ha.w;
    float3 dw = normalize(hb.xyz / hb.w - pa);
    float3 o = float3(p.camBlock.xyz - p.winMin.xyz) + p.camFrac.xyz + pa;
    float tMax = float(p.dims.w);
    VoxHit r = vox_trace(p, vol, coarse, o, dw, tMax);
    float3 sun = normalize(float3(0.4, 0.8, 0.45));
    if (p.dims.z == 1u) {
        float3 sky = mix(float3(0.62, 0.74, 0.92), float3(0.28, 0.5, 0.9), saturate(dw.y));
        if (!r.hit) return float4(sky, dst.a);
        float ndl = 0.35 + 0.65 * max(dot(r.n, sun), 0.0);
        float3 base = r.unknown ? float3(0.35, 0.0, 0.35) : vox_class_color(r.id);
        return float4(base * ndl, dst.a);
    }
    float z = depth.read(uint2(pix)).x;
    bool geo = z > 0.0;
    float dist = 1.0e9;
    if (geo) {
        float4 hd = p.invProj * float4(ndc, z, 1.0);
        dist = length(hd.xyz / hd.w - pa);
    }
    float3 orig = dst.rgb;
    if (!geo) {
        if (r.hit && !r.unknown) return float4(mix(orig, float3(1.0, 0.0, 0.0), 0.6), dst.a);
        return dst;
    }
    if (r.unknown && r.t <= dist) return float4(mix(orig, float3(0.35, 0.0, 0.35), 0.6), dst.a);
    if (r.hit) {
        float diff = r.t - dist;
        if (abs(diff) <= 1.0) return float4(mix(orig, float3(0.0, 1.0, 0.0), 0.35), dst.a);
        if (diff < 0.0) return float4(mix(orig, float3(1.0, 0.0, 0.0), 0.7), dst.a);
        return float4(mix(orig, float3(0.0, 0.2, 1.0), 0.7), dst.a);
    }
    if (dist <= r.tEnd) return float4(mix(orig, float3(1.0, 1.0, 0.0), 0.7), dst.a);
    return dst;
}
);

static id<MTLRenderPipelineState> ensure_shaders_vox_pipeline(PMDevice *d, MTLPixelFormat format) {
    int f = format == MTLPixelFormatRGBA16Float ? 1 : 0;
    if (d->shVoxPipeline[f]) return PM_OBJ(id<MTLRenderPipelineState>, d->shVoxPipeline[f]);
    if (d->shVoxFailed[f]) return nil;
    NSError *error = nil;
    if (!d->shVoxLibrary) {
        id<MTLLibrary> lib = pm_new_library(d, SHADERS_VOXEL_SHADER, shaders_safe_options(), &error);
        if (!lib) {
            d->shVoxFailed[f] = 1;
            NSLog(@"Pure Metal: the voxel debug shader failed to compile (%@); the voxel debug view is off", error.localizedDescription);
            return nil;
        }
        d->shVoxLibrary = pm_retain(lib);
    }
    id<MTLLibrary> lib = PM_OBJ(id<MTLLibrary>, d->shVoxLibrary);
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.label = @"Pure Metal voxel debug";
    p.vertexFunction = [lib newFunctionWithName:@"pm_sh_vox_vs"];
    p.fragmentFunction = [lib newFunctionWithName:@"pm_sh_vox_fs"];
    p.colorAttachments[0].pixelFormat = format;
    id<MTLRenderPipelineState> state = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error];
    if (!state) {
        d->shVoxFailed[f] = 1;
        NSLog(@"Pure Metal: the voxel debug pipeline failed to build (%@); the voxel debug view is off", error.localizedDescription);
        return nil;
    }
    d->shVoxPipeline[f] = pm_retain(state);
    return state;
}

// The voxel debug view: one fullscreen pass over the world color (loaded, all channels replaced or tinted) that marches the volume and
// coarse grid per pixel. Same contract as pm_shaders_light_pass (between pm_pass_end and the pass's reopening, or standalone); `params` is a
// PMVoxDebugParams. Returns 1 when encoded, 0 when skipped (nothing encoded).
PM_EXPORT int pm_shaders_voxel_debug(PMDevice *d, void *colorView, void *depthView, void *volume, void *coarse, const void *params, int paramBytes) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!d || !colorView || !depthView || !volume || !coarse || !params || paramBytes != (int)sizeof(PMVoxDebugParams)) return 0;
        id<MTLTexture> color = PM_OBJ(id<MTLTexture>, colorView);
        id<MTLTexture> depth = PM_OBJ(id<MTLTexture>, depthView);
        id<MTLTexture> vol = PM_OBJ(id<MTLTexture>, volume);
        id<MTLTexture> crs = PM_OBJ(id<MTLTexture>, coarse);
        if (!temporal_depth_ok(depth.pixelFormat) || !(depth.usage & MTLTextureUsageShaderRead) || depth.storageMode == MTLStorageModeMemoryless
                || depth.sampleCount != 1 || depth.textureType != MTLTextureType2D) {
            return 0;
        }
        if (color.sampleCount != 1 || color.textureType != MTLTextureType2D || color.width != depth.width || color.height != depth.height
                || (color.pixelFormat != MTLPixelFormatRGBA8Unorm && color.pixelFormat != MTLPixelFormatRGBA16Float)
                || !(color.usage & MTLTextureUsageRenderTarget) || color.storageMode == MTLStorageModeMemoryless) {
            return 0;
        }
        if (vol.textureType != MTLTextureType3D || vol.pixelFormat != MTLPixelFormatR8Uint || vol.width != 256 || vol.height != 256 || vol.depth != 384
                || crs.textureType != MTLTextureType3D || crs.pixelFormat != MTLPixelFormatR8Uint || crs.width != 32 || crs.height != 32 || crs.depth != 48) {
            return 0;
        }
        id<MTLRenderPipelineState> pipe = ensure_shaders_vox_pipeline(d, color.pixelFormat);
        if (!pipe) return 0;
        end_blit(d);
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return 0;
        MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
        rp.colorAttachments[0].texture = color;
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        bool timed = !d->m4 && d->passTiming && pass_time_begin(d, cb, rp, "Pure Metal voxel debug", (int)color.width, (int)color.height, false);
        int m4Key = d->m4 && d->passTiming ? pass_time_key(d, "Pure Metal voxel debug", (int)color.width, (int)color.height, false) : -1;
        id<MTLRenderCommandEncoder> e = new_render_encoder(d, cb, rp, "Pure Metal voxel debug", m4Key);
        if (!e && timed) pass_time_undo(d);
        if (!e) return 0;
        e.label = @"Pure Metal voxel debug";
        d->stats[0]++;
        PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
        d->stats[5] += color.allocatedSize;
        [e setRenderPipelineState:pipe];
        [e setViewport:(MTLViewport){ 0.0, 0.0, (double)color.width, (double)color.height, 0.0, 1.0 }];
        [e setScissorRect:(MTLScissorRect){ 0, 0, color.width, color.height }];
        [e setCullMode:MTLCullModeNone];
        bind_texture(d, e, PM_STAGE_FRAGMENT, depth, 0);
        bind_texture(d, e, PM_STAGE_FRAGMENT, vol, 1);
        bind_texture(d, e, PM_STAGE_FRAGMENT, crs, 2);
        bind_bytes(d, e, PM_STAGE_FRAGMENT, params, sizeof(PMVoxDebugParams), 0);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        PM_IF_M4(d) m4_ts_render_close(d, (id<MTL4RenderCommandEncoder>)e);
        [e endEncoding];
        return 1;
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Shaders phase 4b: sun shadows and the relight. Three kinds of fullscreen pass after the P1 light pass (pm_shaders_sun_pass):
//   trace   half resolution, one RGBA8Uint texel per half pixel: the shadow ray of the full resolution pixel 2h (visibility, blocker distance, face id, leaf bit, sky
//           light). The face id is the stable class of the surface (axis face from the depth normal, snapped; plant when the voxel under the surface is empty; entity
//           when the pixel has no light data), so no per pixel normal ever toggles. Leaves are tested against their real texture alpha (16 x 16 bit masks) on the entry
//           and exit faces of the leaf voxel only. Contact shadows: a short depth march, soft, near the camera.
//   filter  1 or 2 passes (Medium, High): contact hardening disc filter at half resolution, radius from the blocker distance, edge stopped by face id, plane distance and
//           sky light.
//   temporal (after the filter) the filtered visibility of each texel blended with its reprojected history (pm_sh_sun_temporal_fs, sun_temporal_encode).
//   relight full resolution: the four nearest half resolution texels (plane matched, the best one gives the face id) and the ratio R applied on top of the framebuffer
//           (sky ambient + bounce + sun, divided by the vanilla face shade, blended by block light dominance from a CPU table). No lightmap evaluation.
// The sun parameter block (SunP) is PMSunParams below and SunPass.java; the voxel block (VoxP) is the one of the voxel debug view.
static NSString *const SHADERS_SUN_SHADER = PM_MSL(
struct SunP {
    float4x4 viewProj;
    float4x4 invViewProj;
    float4 light;
    float4 lightColor;
    float4 amb;
    float4 shape;
    float4 pen;
    float4 fog;
    float4 cfg;
    int4 hMin;
    uint4 dims;
    float4 fogColor;
    float4 res;
    float4 jit;
    uint4 lut[64];
    uint4 masks[64];
};
struct SunV { float4 pos [[position]]; };
// Specialization (speed round): set only for the game's own settings (ensure_sun_pipeline), never for debug views or test flags; unset, every value is read from
// the parameter block as before. sun_fc_taps: filter taps (12 or 16; the loop is unrolled, its reciprocal stays the runtime one: bit identical). sun_fc_ao: the
// relight is the game's (debug view 0, all flags) with AO on or off; its constant folding moves a few values by one RGBA16F step (24 of 16 million channels in the
// realistic benchmark, no 8-bit step).
constant uint sun_fc_taps [[function_constant(11)]];
constant bool sun_fc_ao [[function_constant(12)]];
constant uint sun_taps_c = is_function_constant_defined(sun_fc_taps) ? sun_fc_taps : 0u;
constant bool sun_spec_c = is_function_constant_defined(sun_fc_ao);
constant bool sun_ao_c = sun_spec_c ? sun_fc_ao : false;
// sun_fc_dbg: the trace may read the debug flag 8 (the isolation key's leaf face fixes off). Set only on the debug trace pipelines (ensure_sun_pipeline spec 3, chosen
// when the flag is sent); the production trace has it undefined, so the test and its branches fold away.
constant bool sun_fc_dbg [[function_constant(13)]];
constant bool sun_dbg_c = is_function_constant_defined(sun_fc_dbg) ? sun_fc_dbg : false;
// Phase 7: sun_fc_cloud multiplies the direct light by the cloud shadow map (texture 9, lookup block at buffer 3). Set only on the specialized relight pipelines
// (ensure_sun_pipeline spec 5 and 6) chosen while the cloud shadow map of this frame exists; undefined everywhere else, so those pipelines are unchanged.
constant bool sun_fc_cloud [[function_constant(14)]];
constant bool sun_cloud_c = is_function_constant_defined(sun_fc_cloud) ? sun_fc_cloud : false;
struct CloudShP { float4 origin; float4 dir; };
// The cloud shadow factor of a camera-relative point: the map holds the cloud transmittance along the light from the plane of the cloud base (world locked texels),
// so the point is carried along the light to that plane (points above it look up straight above); the map fades out over its outer eighth. Multiplies the direct light.
float sun_cloud_shadow(constant CloudShP &cs, texture2d<float> m, float3 p) {
    constexpr sampler ls(coord::normalized, address::clamp_to_edge, filter::linear);
    float t = max((cs.dir.w - p.y) / max(cs.dir.y, 0.03), 0.0);
    float2 uv = (p.xz + cs.dir.xz * t - cs.origin.xy) * cs.origin.z;
    float tr = m.sample(ls, uv).x;
    float2 e = abs(uv - 0.5) * 2.0;
    float edge = 1.0 - smoothstep(0.75, 1.0, max(e.x, e.y));
    float r = 1.0 - cs.origin.w * (1.0 - saturate(tr)) * edge;
    return (as_type<uint>(r) & 0x7fffffffu) < 0x3f800001u ? r : 1.0; // NaN or out of range: no shadow
}
vertex SunV pm_sh_sun_vs(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    SunV o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;
}
bool sun_depth_ok(float z) { return as_type<uint>(z) - 1u < 0x3f800000u; }
bool sun_below(float x, uint lim) { return (as_type<uint>(x) & 0x7fffffffu) < lim; }
bool sun_above(float x, uint lo) { return as_type<uint>(x) - lo < 0x7f800000u - lo; }
float sun_pid(float3 vb) { return float((int(floor(vb.x)) & 31) + (int(floor(vb.z)) & 31) * 32); }
struct Surf { float3 p; float w; bool ok; };
Surf sun_surf(constant SunP &s, texture2d<float, access::read> depth, int2 c) {
    Surf r; r.p = float3(0.0); r.w = 1.0; r.ok = false;
    if (c.x < 0 || c.y < 0 || c.x >= int(s.dims.x) || c.y >= int(s.dims.y)) return r;
    float z = depth.read(uint2(c)).x;
    if (!sun_depth_ok(z)) return r;
    float2 ndc = (float2(c) + 0.5) * float2(1.0 / float(s.dims.x), 1.0 / float(s.dims.y)) * 2.0 - 1.0;
    float4 h = s.invViewProj * float4(ndc, z, 1.0);
    if (!sun_above(h.w, 0x33d6bf95u)) return r;
    float ww = 1.0 / h.w;
    float3 pp = h.xyz * ww;
    if (!(sun_below(ww, 0x47c35000u) && sun_below(pp.x, 0x47c35000u) && sun_below(pp.y, 0x47c35000u) && sun_below(pp.z, 0x47c35000u))) return r;
    r.p = pp; r.w = ww; r.ok = true;
    return r;
}
// MetalFX Temporal: the offset from c0 (on a flat face with normal n) to where the UNjittered ray of pixel c meets that face's plane. The level is drawn with
// a sub-pixel jitter that changes every frame; tracing from the jittered point lets a shadow edge flip lit/shadowed per frame on the coarse shadow grid,
// which MetalFX cannot settle. Zero when there is no jitter or the ray is near grazing.
float3 sun_unjitter(constant SunP &s, float z, int2 c, float3 p0, float3 n) {
    if (s.jit.x == 0.0 && s.jit.y == 0.0) return float3(0.0);
    float2 ndc = (float2(c) + 0.5) * float2(1.0 / float(s.dims.x), 1.0 / float(s.dims.y)) * 2.0 - 1.0 + s.jit.xy;
    float4 h0 = s.invViewProj * float4(ndc, z, 1.0);
    float4 h1 = s.invViewProj * float4(ndc, z < 0.5 ? z + 0.25 : z - 0.25, 1.0);
    if (!sun_above(h0.w, 0x33d6bf95u) || !sun_above(h1.w, 0x33d6bf95u)) return float3(0.0);
    float3 q0 = h0.xyz / h0.w;
    float3 dir = q0 - h1.xyz / h1.w;
    float dn = dot(dir, n);
    if (abs(dn) < 1.0e-3 * length(dir)) return float3(0.0);
    float3 d = q0 + dir * (dot(p0 - q0, n) / dn) - p0;
    float lim = 0.02 * length(p0) + 0.01;
    return all(isfinite(d)) && dot(d, d) < lim * lim ? d : float3(0.0);
}
Surf sun_surf_h(float4 base, float4 col2, texture2d<float, access::read> depth, int2 c, int2 dims) {
    Surf r; r.p = float3(0.0); r.w = 1.0; r.ok = false;
    if (c.x < 0 || c.y < 0 || c.x >= dims.x || c.y >= dims.y) return r;
    float z = depth.read(uint2(c)).x;
    if (!sun_depth_ok(z)) return r;
    float4 h = base + col2 * z;
    if (!sun_above(h.w, 0x33d6bf95u)) return r;
    float ww = 1.0 / h.w;
    float3 pp = h.xyz * ww;
    if (!(sun_below(ww, 0x47c35000u) && sun_below(pp.x, 0x47c35000u) && sun_below(pp.y, 0x47c35000u) && sun_below(pp.z, 0x47c35000u))) return r;
    r.p = pp; r.w = ww; r.ok = true;
    return r;
}
float3 sun_normal_raw(constant SunP &s, texture2d<float, access::read> depth, int2 c, Surf c0) {
    int2 dims = int2(int(s.dims.x), int(s.dims.y));
    float2 invD = float2(1.0 / float(s.dims.x), 1.0 / float(s.dims.y));
    float2 ndc = (float2(c) + 0.5) * invD * 2.0 - 1.0;
    float4 base = s.invViewProj * float4(ndc, 0.0, 1.0);
    float4 dxh = s.invViewProj[0] * (2.0 * invD.x);
    float4 dyh = s.invViewProj[1] * (2.0 * invD.y);
    float4 c2 = s.invViewProj[2];
    Surf l = sun_surf_h(base - dxh, c2, depth, c + int2(-1, 0), dims);
    Surf r = sun_surf_h(base + dxh, c2, depth, c + int2(1, 0), dims);
    Surf u = sun_surf_h(base - dyh, c2, depth, c + int2(0, -1), dims);
    Surf d = sun_surf_h(base + dyh, c2, depth, c + int2(0, 1), dims);
    float dl = l.ok ? abs(l.w - c0.w) : 1.0e9;
    float dr = r.ok ? abs(r.w - c0.w) : 1.0e9;
    float du = u.ok ? abs(u.w - c0.w) : 1.0e9;
    float dd = d.ok ? abs(d.w - c0.w) : 1.0e9;
    float3 view = -normalize(c0.p);
    if (min(dl, dr) > 1.0e8 || min(du, dd) > 1.0e8) return view;
    float3 dx = dr < dl ? r.p - c0.p : c0.p - l.p;
    float3 dy = dd < du ? d.p - c0.p : c0.p - u.p;
    float3 n = cross(dx, dy);
    float len = length(n);
    if (!(len > 1.0e-12)) return view;
    n = n / len;
    if (dot(n, view) < 0.0) n = -n;
    return n;
}
float3 sun_face_n(uint face) {
    if (face == 0u) return float3(1.0, 0.0, 0.0);
    if (face == 1u) return float3(-1.0, 0.0, 0.0);
    if (face == 2u) return float3(0.0, 1.0, 0.0);
    if (face == 3u) return float3(0.0, -1.0, 0.0);
    if (face == 4u) return float3(0.0, 0.0, 1.0);
    if (face == 5u) return float3(0.0, 0.0, -1.0);
    return float3(0.0, 1.0, 0.0);
}
float sun_face_shade(uint face) {
    if (face <= 1u) return 0.6;
    if (face == 2u) return 1.0;
    if (face == 3u) return 0.5;
    if (face <= 5u) return 0.8;
    return 1.0;
}
bool sun_is_leaf(uint id) { return id == 2u || (id >= 64u && id != 255u); }
uint sun_probe(constant VoxP &p, texture3d<uint, access::read> vol, float3 q) {
    int3 v = int3(floor(q));
    if (v.x < 0 || v.y < 0 || v.z < 0 || v.x > 255 || v.y > 383 || v.z > 255) return 255u;
    if (!vox_filled(p, v.x, v.z)) return 255u;
    return vox_read(vol, p, v);
}
uint sun_voxel_id(constant VoxP &p, texture3d<uint, access::read> vol, float3 q) {
    uint id = sun_probe(p, vol, q);
    return id == 255u ? 0u : id;
}
struct SunCls { float3 n; uint face; bool leaf; };
// Leaves are full cubes whose faces lie on whole block planes, so the face a leaf pixel shows follows from its own position: the coordinate nearest a whole block,
// the normal toward the camera, confirmed by a leaf voxel right behind it. World locked and exact per pixel, unlike the depth normal across cutout holes (which flips
// between faces, or misses the leaf voxel and reads as a plant, as the camera moves). Returns face 8 when the pixel is not on a leaf face.
// Near a block edge two planes qualify (the position's error can make the perpendicular plane look nearer than the rendered face): then the face with no leaf or solid
// block right in front of it wins (the rendered one; the other would put the receiver in the neighbouring leaf, whose trace skips it and counts the real receiver).
uint sun_leaf_face(constant VoxP &p, texture3d<uint, access::read> vol, float3 vb, float3 P, float w) {
    float3 fr = abs(vb - round(vb));
    uint a0 = (fr.x <= fr.y && fr.x <= fr.z) ? 0u : ((fr.y <= fr.z) ? 1u : 2u);
    uint a1 = a0 == 0u ? (fr.y <= fr.z ? 1u : 2u) : (a0 == 1u ? (fr.x <= fr.z ? 0u : 2u) : (fr.x <= fr.y ? 0u : 1u));
    float tight = 0.004 + 0.0005 * w;
    float tol = 0.08 + 0.0005 * w;
    float e = 0.02 + 0.0006 * w;
    float eWave = 0.10 + 0.0006 * w;
    // A solid non-leaf block sitting right on its own integer face (e.g. a log touching leaves) must never be claimed as a waving leaf.
    if (fr[a0] <= tight) {
        uint fe0 = a0 * 2u + (P[a0] < 0.0 ? 0u : 1u);
        if (sun_probe(p, vol, vb - sun_face_n(fe0) * e) == 1u) return 8u;
    }
    bool edge = fr[a1] <= tol;
    uint best = 8u;
    for (uint i = 0u; i < 2u; i++) {
        uint ax = i == 0u ? a0 : a1;
        if (fr[ax] > tol) break;
        uint fe = ax * 2u + (P[ax] < 0.0 ? 0u : 1u);
        float3 n = sun_face_n(fe);
        uint bid = sun_probe(p, vol, vb - n * e);
        if (!sun_is_leaf(bid) && !(bid == 0u && sun_is_leaf(sun_probe(p, vol, vb - n * eWave)))) continue;
        if (!edge) return fe;
        if (best == 8u) best = fe;
        uint fid = sun_probe(p, vol, vb + n * eWave);
        if (!sun_is_leaf(fid) && fid != 1u) return fe;
    }
    return best;
}
// The trace origin of a leaf receiver, world locked: on its face plane, the two in-plane coordinates snapped to the centre of a grid cell at least twice the shadow
// texel's footprint (1/16 block close up, the leaf texture's own texel; up to one block far away), so every pixel and texel of a cell traces the same ray and a far
// canopy's light does not move with the camera.
float3 sun_leaf_anchor(float3 vb, uint face, float fp) {
    float g = exp2(clamp(ceil(log2(max(fp * 2.0, 0.0625))), -4.0, 0.0));
    float3 q = (floor(vb / g) + 0.5) * g;
    uint ax = face >> 1;
    return float3(ax == 0u ? vb.x : q.x, ax == 1u ? vb.y : q.y, ax == 2u ? vb.z : q.z);
}
// Far foliage (beyond about 16 to 32 blocks): the light of a leaf pixel does not depend on the face it shows. Through cutout holes a far pixel sees top, side,
// bottom and inner faces of leaf blocks (fancy leaves keep the faces between leaves), a per pixel mix that the relight turned into brightness noise. The fade runs
// over the full resolution pixel footprint in leaf texels: from 0.2 (a one texel hole spans 5 pixels; a Medium shadow texel 0.8 leaf texel) to 0.4 (a hole spans
// 2.5 pixels, a Medium shadow texel 1.6 leaf texels: holes and the faces behind them are no longer resolved by the shadow grid). 16.5 to 33 blocks at 2940 x 1846,
// fovy 70; nearer at lower render scales.
float sun_far_t(constant SunP &s, float w) {
    return smoothstep(0.2, 0.4, w * 16.0 / max(s.pen.y * s.res.x, 1.0e-3));
}
// The leaf block a far pixel is lit as: the leaf block its surface belongs to, found along the view ray (the surface lies on a face of the block it shows,
// whichever face that is: no normal), then back along the ray to the front block of that run of leaf blocks, so a pixel that sees an inner face through
// a cutout hole takes the block of the canopy surface in front of it (at most 6 blocks back). False when no leaf voxel lies right behind the surface.
// Beyond the voxel window (8 chunks around the camera chunk, about 128 to 140 blocks ahead) or in a column not fed yet the voxels are unknown: there the
// heightmap decides (MOTION_BLOCKING_NO_LEAVES, so leaves never raise it): a surface more than one block above it is foliage (canopies, and the plants, crops and
// flowers standing on the ground), its block the one right behind the surface. Before this the far path ended at the window edge and every far tree beyond it kept the per face light.
bool sun_far_leaf_block(constant VoxP &p, constant SunP &s, texture3d<uint, access::read> vol, texture2d<uint, access::read> hmap, float3 vb, float3 P, float w,
                        thread int3 &blk) {
    float3 d = P * rsqrt(max(dot(P, P), 1.0e-12));
    float e = 0.03 + 0.0008 * w;
    float3 q = vb + d * e;
    uint id = sun_probe(p, vol, q);
    if (id == 255u) {
        int bx = int(floor(q.x)) + p.winMin.x;
        int bz = int(floor(q.z)) + p.winMin.z;
        int ix = bx - s.hMin.x;
        int iz = bz - s.hMin.z;
        if (s.hMin.y == 0 || ix < 0 || ix >= 512 || iz < 0 || iz >= 512) return false;
        uint raw = hmap.read(uint2(as_type<uint>(bx) & 511u, as_type<uint>(bz) & 511u)).x & 0x7fffu;
        // raw - 1 is the top face of the highest block: foliage is everything above the ground surface (canopies, and the cross plants, crops and flowers that
        // stand on it: a ground pixel's own point lies below the top face).
        if (raw == 0u || q.y < float(raw) - 0.99) return false;
        blk = int3(floor(q));
        return true;
    }
    if (id == 26u || id == 27u) {
        // Upright plants (26) keep their single unified class-70 base-center trace at every distance; flat cover (27) keeps ground shading.
        return false;
    }
    if (id != 0u && !sun_is_leaf(id)) {
        // A solid block right behind: the ground or a trunk, unless the surface is a leaf face whose view ray leaves the leaf block at once into the solid
        // block (a grazing pixel at the edge next to a log): the block behind the face plane nearest the surface decides.
        float3 fp = abs(vb - round(vb));
        uint ax = (fp.x <= fp.y && fp.x <= fp.z) ? 0u : (fp.y <= fp.z ? 1u : 2u);
        float3 q2 = vb;
        q2[ax] += (d[ax] >= 0.0 ? 1.0 : -1.0) * (0.02 + 0.0006 * w);
        if (!sun_is_leaf(sun_probe(p, vol, q2))) return false;
        q = q2;
        id = 2u;
    }
    if (!sun_is_leaf(id)) {
        q = vb + d * min(3.0 * e, 0.45);
        if (!sun_is_leaf(sun_probe(p, vol, q))) {
            // A silhouette edge seen at a grazing angle (the view ray leaves the block through a side): the exact leaf face test decides.
            uint lf = sun_leaf_face(p, vol, vb, P, w);
            if (lf >= 6u) return false;
            q = vb - sun_face_n(lf) * (0.02 + 0.0006 * w);
        }
    }
    int3 v = int3(floor(q));
    // Toward the camera (direction -d) through the leaf run.
    float3 dd = select(-d, float3(1.0e-8), abs(d) < 1.0e-8);
    float3 inv = 1.0 / dd;
    int3 stp = select(int3(-1), int3(1), dd > 0.0);
    float3 tn = (float3(v + select(int3(0), int3(1), dd > 0.0)) - q) * inv;
    float3 tdl = abs(inv);
    for (int i = 0; i < 6; i++) {
        int3 nv = v;
        if (tn.x <= tn.y && tn.x <= tn.z) { nv.x += stp.x; tn.x += tdl.x; }
        else if (tn.y <= tn.z) { nv.y += stp.y; tn.y += tdl.y; }
        else { nv.z += stp.z; tn.z += tdl.z; }
        if (!sun_is_leaf(sun_probe(p, vol, float3(nv) + 0.5))) break;
        v = nv;
    }
    blk = v;
    return true;
}
// Block key of a far leaf texel (td.x): negative, so it never matches a plant's sun_pid (0..1023); every integer down to -2048 is exact in half float. Blocks
// alias every 16 along x and z and every 8 along y, far beyond the 4 x 4 texels a pixel searches.
float sun_far_key(int3 b) { return -1.0 - float((b.x & 15) + (b.z & 15) * 16 + (b.y & 7) * 256); }
// The second channel of a far leaf texel: the distance of its block's centre from the camera, the same for every pixel of the block (a pixel's own depth can be
// up to 6 blocks deeper, see sun_far_leaf_block). Blocks with the same key are at least 8 apart along the view ray when their texels are neighbours, so the key
// match also checks this distance (2 blocks).
float sun_far_dist(int3 b, float3 camVb) { return length(float3(b) + 0.5 - camVb); }
// The world locked trace origin of a far leaf block: the centre of its camera facing face that is most exposed (projected area toward the camera; a face against
// another leaf or solid block counts 5 %), from the view direction to the block centre, so every texel of the block traces the same ray. N returns that face's normal.
float3 sun_far_anchor(constant VoxP &p, texture3d<uint, access::read> vol, int3 blk, float3 camVb, thread float3 &N) {
    float3 c = float3(blk) + 0.5;
    float3 V = c - camVb;
    float best = -1.0;
    uint ba = 1u;
    for (uint ax = 0u; ax < 3u; ax++) {
        float3 o = float3(0.0);
        o[ax] = V[ax] < 0.0 ? 1.0 : -1.0;
        uint id = sun_probe(p, vol, c + o);
        float sc = abs(V[ax]) * ((sun_is_leaf(id) || id == 1u) ? 0.05 : 1.0);
        if (sc > best) { best = sc; ba = ax; }
    }
    N = float3(0.0);
    N[ba] = V[ba] < 0.0 ? 1.0 : -1.0;
    return c + N * 0.5;
}
// True when vb lies inside an upright plant voxel (id 26) and away from the solid floor/wall/ceiling planes bordering that cell:
// keeps thin 1-pixel grass blades classified as plants (face 6) even when depth normals or half-res texels hit the ground behind them.
bool sun_is_plant_pix(constant VoxP &p, texture3d<uint, access::read> vol, float3 vb, float w) {
    if (sun_probe(p, vol, vb) != 26u) return false;
    float eps = 0.02 + 0.0008 * w;
    float3 fr = vb - floor(vb);
    if (fr.x < eps || fr.x > 1.0 - eps || fr.z < eps || fr.z > 1.0 - eps) return false;
    if (fr.y > 1.0 - eps && sun_probe(p, vol, vb + float3(0.0, 0.04, 0.0)) != 26u) return false;
    return fr.y > eps || sun_probe(p, vol, vb - float3(0.0, 0.04, 0.0)) == 26u;
}
// The receiver class from the depth normal (after the exact leaf face test failed): axis face, then the voxel behind it decides (leaf, plant, ground cover). The trace
// and the relight both use it, so a pixel is a leaf in both or in neither (an inset leaf model off the whole block plane included).
SunCls sun_classify_normal(constant VoxP &p, constant SunP &s, texture2d<float, access::read> depth, texture3d<uint, access::read> vol, int2 f, Surf c0, bool has, float3 vb) {
    SunCls r;
    r.leaf = false;
    if (has && sun_is_plant_pix(p, vol, vb, c0.w)) { r.n = float3(0.0, 1.0, 0.0); r.face = 6u; return r; }
    float3 raw = sun_normal_raw(s, depth, f, c0);
    if (!has) { r.n = raw; r.face = 7u; return r; }
    float3 a = abs(raw);
    uint face = (a.x >= a.y && a.x >= a.z) ? (raw.x >= 0.0 ? 0u : 1u) : ((a.y >= a.z) ? (raw.y >= 0.0 ? 2u : 3u) : (raw.z >= 0.0 ? 4u : 5u));
    float3 an = sun_face_n(face);
    uint id = sun_probe(p, vol, vb - an * (0.02 + 0.0006 * c0.w));
    if (id == 0u && max(a.x, max(a.y, a.z)) >= 0.92) {
        // Waving leaf face displaced outward into the adjacent air cell (especially at high Wind Strength): confirm the leaf voxel behind it.
        uint id2 = sun_probe(p, vol, vb - an * (0.14 + 0.0006 * c0.w));
        if (sun_is_leaf(id2)) id = id2;
    }
    r.leaf = sun_is_leaf(id);
    // Empty at the surface: a plant. Except when the pixel's own normal is axis aligned (leaf litter, petals, flat cutouts lying on the ground, a vine on a wall): those are flat
    // surfaces and keep their face, so they take the visibility of the ground under them (a tuft's crossed quads never read as axis aligned).
    // Block ids decide first: 26 upright plant (plant lighting), 27 flat ground cover (shades like the ground), both empty for every shadow trace.
    if (id == 26u) { face = 6u; an = float3(0.0, 1.0, 0.0); }
    else if (id == 27u) { face = 2u; an = float3(0.0, 1.0, 0.0); }
    else if (id == 0u && max(a.x, max(a.y, a.z)) < 0.92) { face = 6u; an = float3(0.0, 1.0, 0.0); }
    r.n = an;
    r.face = face;
    return r;
}
// A displaced cube face can be closer to a perpendicular block plane than to its own. At a resolved
// edge, use the rendered surface orientation to choose the plane. Keep the voxel test across cutout holes.
uint sun_receiver_leaf_face(constant VoxP &p, constant SunP &s, texture2d<float, access::read> depth,
                            texture3d<uint, access::read> vol, int2 f, Surf c0, float3 vb) {
    uint face = sun_leaf_face(p, vol, vb, c0.p, c0.w);
    if ((uint(s.cfg.x + 0.5) & 16u) == 0u || sun_far_t(s, c0.w) > 0.0) return face;
    float3 dist = abs(vb - round(vb));
    float tol = 0.08 + 0.0005 * c0.w;
    bool3 near = dist <= tol;
    if (!((near.x && near.y) || (near.x && near.z) || (near.y && near.z))) return face;
    // At a crease the closest-depth horizontal and vertical neighbours can belong to
    // different faces. Instead test whether each candidate axis coordinate continues
    // on at least one side in each screen direction.
    Surf l = sun_surf(s, depth, f - int2(1, 0)), r = sun_surf(s, depth, f + int2(1, 0));
    Surf up = sun_surf(s, depth, f - int2(0, 1)), d = sun_surf(s, depth, f + int2(0, 1));
    float3 dx = min(l.ok ? abs(l.p - c0.p) : float3(1e4), r.ok ? abs(r.p - c0.p) : float3(1e4));
    float3 dy = min(up.ok ? abs(up.p - c0.p) : float3(1e4), d.ok ? abs(d.p - c0.p) : float3(1e4));
    float3 err = select(float3(1e4), max(dx, dy), near);
    uint ax = err.x <= err.y && err.x <= err.z ? 0u : (err.y <= err.z ? 1u : 2u);
    if (err[ax] > 0.0002 + 0.1 * c0.w / max(s.pen.y * s.res.x, 1.0)) return face;
    uint rendered = ax * 2u + (c0.p[ax] < 0.0 ? 0u : 1u);
    if (rendered == face) return face;
    float3 inside = vb;
    inside[ax] = round(vb[ax]) - sun_face_n(rendered)[ax] * 0.02;
    uint id = sun_probe(p, vol, inside);
    if (sun_is_leaf(id)) return rendered;
    if (id != 0u) return 8u;
    // The displaced texel may also overhang the original cube tangentially. Check only the cells
    // touching this face plane within the displacement band, including the diagonal at a corner.
    uint u = (ax + 1u) % 3u, v = (ax + 2u) % 3u;
    float3 q = inside;
    if (near[u]) {
        q[u] = 2.0 * round(vb[u]) - vb[u];
        if (sun_is_leaf(sun_probe(p, vol, q))) return rendered;
    }
    if (near[v]) {
        q[v] = 2.0 * round(vb[v]) - vb[v];
        if (sun_is_leaf(sun_probe(p, vol, q))) return rendered;
        if (near[u]) {
            q[u] = vb[u];
            if (sun_is_leaf(sun_probe(p, vol, q))) return rendered;
        }
    }
    return face;
}
SunCls sun_classify(constant VoxP &p, constant SunP &s, texture2d<float, access::read> depth, texture3d<uint, access::read> vol, int2 f, Surf c0, bool has, float3 vb, bool exact) {
    if (has && exact) { // false only with flag 8 on the debug trace: the in-game isolation key's leaf face fixes off
        uint lf = sun_receiver_leaf_face(p, s, depth, vol, f, c0, vb);
        if (lf < 6u) { SunCls r; r.n = sun_face_n(lf); r.face = lf; r.leaf = true; return r; }
    }
    return sun_classify_normal(p, s, depth, vol, f, c0, has, vb);
}
bool sun_mbit(constant SunP &s, uint slot, int x, int y) {
    uint word = uint(y) >> 1;
    uint bits = s.masks[slot * 2u + (word >> 2)][word & 3u];
    return ((bits >> (((uint(y) & 1u) << 4) + uint(x))) & 1u) != 0u;
}
// Coverage of a leaf texture at a point of an entry or exit plane: the texel (0 or 1) close up, the average of an aligned 2x2 or 4x4 block of texels when the footprint
// of a shadow texel at this distance spans several texels (fp in blocks), so distant leaves give a stable soft coverage instead of aliased texel noise.
float sun_leaf_cov(constant SunP &s, uint id, float3 f, uint axis, float fp) {
    float3 g = clamp(f, 0.0, 0.9999);
    float u = g.x;
    float v = g.z;
    if (axis == 0u) { u = g.z; v = min(1.0 - g.y, 0.9999); }
    else if (axis == 2u) { u = g.x; v = min(1.0 - g.y, 0.9999); }
    int ix = int(u * 16.0);
    int iy = int(v * 16.0);
    uint slot = id == 2u ? 0u : ((id - 63u) & 31u);
    float c0 = sun_mbit(s, slot, ix, iy) ? 1.0 : 0.0;
    float cells = fp * 16.0;
    if (s.res.y < 0.5 || cells < 0.9) return c0;
    int B = cells < 4.0 ? 2 : 4;
    int bx = (ix / B) * B;
    int by = (iy / B) * B;
    // Two bit rows per word: one popcount over a 2x2 block, two over a 4x4 block (same sums as testing the texels one by one).
    uint wd = uint(by) >> 1;
    uint msk = B == 2 ? 0x00030003u : 0x000f000fu;
    uint cnt = popcount((s.masks[slot * 2u + (wd >> 2)][wd & 3u] >> uint(bx)) & msk);
    if (B == 4) { uint wd1 = wd + 1u; cnt += popcount((s.masks[slot * 2u + (wd1 >> 2)][wd1 & 3u] >> uint(bx)) & msk); }
    float sum = float(cnt);
    return mix(c0, sum / float(B * B), smoothstep(0.9, 2.0, cells));
}
struct SunHit { bool hit; bool leaf; float t; float trans; };
SunHit sun_vox_trace(constant VoxP &p, constant SunP &s, texture3d<uint, access::read> vol, texture3d<uint, access::read> coarse, float3 o, float3 d, float tMax, float tMin,
                     thread float &tBeg, thread float &tEnd, float fpBase) {
    SunHit r; r.hit = false; r.leaf = false; r.t = tMax; r.trans = 1.0;
    float trans = 1.0;
    bool haveLeaf = false;
    float leafT = tMax;
    float3 dd = select(d, float3(1.0e-8), abs(d) < 1.0e-8);
    float3 inv = 1.0 / dd;
    float3 ta = (float3(0.0) - o) * inv;
    float3 tb = (float3(256.0, 384.0, 256.0) - o) * inv;
    float tIn = max(max(min(ta.x, tb.x), min(ta.y, tb.y)), max(min(ta.z, tb.z), 0.0));
    float tOut = min(min(max(ta.x, tb.x), max(ta.y, tb.y)), min(max(ta.z, tb.z), tMax));
    tBeg = tIn;
    tEnd = tOut;
    if (tIn >= tOut) return r;
    float t = tIn;
    float3 pe = o + dd * t;
    int3 cc = clamp(int3(floor(pe * 0.125)), int3(0), int3(31, 47, 31));
    bool3 pos = dd > 0.0;
    int3 stp = select(int3(-1), int3(1), pos);
    float3 tNext = (float3(cc + select(int3(0), int3(1), pos)) * 8.0 - o) * inv;
    float3 tDelta = abs(8.0 * inv);
    uint nax = 1u; // axis of the plane the ray last crossed (only leaves need it: which two coordinates address the texture)
    for (int i = 0; i < 200; i++) {
        if (cc.x < 0 || cc.x > 31 || cc.z < 0 || cc.z > 31 || cc.y < 0 || cc.y > 47) break;
        float tExit = min(min(tNext.x, tNext.y), tNext.z);
        bool known = vox_filled(p, cc.x * 8, cc.z * 8);
        uint cx = as_type<uint>((p.winMin.x >> 3) + cc.x) & 31u;
        uint cz = as_type<uint>((p.winMin.z >> 3) + cc.z) & 31u;
        if (known && coarse.read(uint3(cx, cz, uint(cc.y))).x != 0u) {
            float tLim = min(tExit, tOut);
            float3 pf = o + dd * t;
            int3 lo = cc * 8;
            int3 v = clamp(int3(floor(pf)), lo, lo + 7);
            float3 tn2 = (float3(v + select(int3(0), int3(1), pos)) - o) * inv;
            float3 td2 = abs(inv);
            float tv = t;
            uint av = nax;
            for (int j = 0; j < 40; j++) {
                uint id = vox_read(vol, p, v);
                if (id != 0u && id != 26u && id != 27u) {
                    if (id == 1u) {
                        if (tv >= tMin) { r.hit = true; r.t = tv; return r; }
                    } else if (id == 2u || id >= 64u) {
                        float tex = min(min(tn2.x, tn2.y), tn2.z);
                        if (tv >= tMin && trans > 0.001) { // below 0.001 further leaves cannot change the 8 bit visibility
                            float cv = sun_leaf_cov(s, id, o + dd * tv - float3(v), av, fpBase + tv * s.pen.x * 0.3);
                            if (cv > 0.0) { trans *= 1.0 - cv; if (!haveLeaf && cv > 0.02) { haveLeaf = true; leafT = tv; } }
                        }
                        if (tex > tMin + 0.002 && tex <= tOut && trans > 0.001) {
                            uint ae = (tn2.x <= tn2.y && tn2.x <= tn2.z) ? 0u : ((tn2.y <= tn2.z) ? 1u : 2u);
                            float cv = sun_leaf_cov(s, id, o + dd * tex - float3(v), ae, fpBase + tex * s.pen.x * 0.3);
                            if (cv > 0.0) { trans *= 1.0 - cv; if (!haveLeaf && cv > 0.02) { haveLeaf = true; leafT = tex; } }
                        }
                    } else {
                        float th; float3 nh;
                        if (vox_box_hit(p, id, o - float3(v), inv, dd, tv, tMin, float3(0.0), th, nh)) { r.hit = true; r.t = th; return r; } // the hit normal is not used
                    }
                }
                float tex2 = min(min(tn2.x, tn2.y), tn2.z);
                if (tex2 >= tLim) break;
                if (tn2.x <= tn2.y && tn2.x <= tn2.z) { v.x += stp.x; tv = tn2.x; tn2.x += td2.x; av = 0u; }
                else if (tn2.y <= tn2.z) { v.y += stp.y; tv = tn2.y; tn2.y += td2.y; av = 1u; }
                else { v.z += stp.z; tv = tn2.z; tn2.z += td2.z; av = 2u; }
                if (any(v < lo) || any(v > lo + 7)) break;
            }
        }
        if (tExit >= tOut) break;
        if (tNext.x <= tNext.y && tNext.x <= tNext.z) { cc.x += stp.x; t = tNext.x; tNext.x += tDelta.x; nax = 0u; }
        else if (tNext.y <= tNext.z) { cc.y += stp.y; t = tNext.y; tNext.y += tDelta.y; nax = 1u; }
        else { cc.z += stp.z; t = tNext.z; tNext.z += tDelta.z; nax = 2u; }
    }
    if (haveLeaf) { r.hit = true; r.leaf = true; r.t = leafT; r.trans = trans; }
    return r;
}
float sun_height(constant VoxP &p, constant SunP &s, texture2d<uint, access::read> hmap, float3 o, float3 d, float t0, float t1) {
    float t = t0;
    for (int i = 0; i < 112 && t < t1; i++) {
        float3 q = o + d * t;
        if (q.y > max(s.res.z, 384.0)) break;
        int bx = int(floor(q.x)) + p.winMin.x;
        int bz = int(floor(q.z)) + p.winMin.z;
        int ix = bx - s.hMin.x;
        int iz = bz - s.hMin.z;
        if (ix < 0 || ix >= 512 || iz < 0 || iz >= 512) break;
        uint raw = hmap.read(uint2(as_type<uint>(bx) & 511u, as_type<uint>(bz) & 511u)).x & 0x7fffu;
        if (raw > 0u && q.y < float(raw) - 1.35) return t;
        t += max(1.5, 0.03 * t);
    }
    return -1.0;
}
// The near part of the heightmap walk for a receiver beyond the volume: every column the ray crosses (the first 12), tested at the ray's lowest point in it, so a
// terraced hillside beyond the voxel window shades like the same hillside inside it (the coarse walk above skips its first 2.5 + 0.02 x distance blocks and lets
// rays pass 1.35 below a column's top, which lit every tread of a far stair-stepped slope once the camera window moved past it). tol: how far below a column's
// top the ray may pass, the receiver's own depth below its column's top (slabs, paths and snow layers: the stored top is the whole block). Returns the hit t or
// -1; tReach is where the walk stopped.
float sun_height_near(constant VoxP &p, constant SunP &s, texture2d<uint, access::read> hmap, float3 o, float3 d, float t1, float tol, thread float &tReach) {
    int cx = int(floor(o.x));
    int cz = int(floor(o.z));
    float dx = abs(d.x) < 1.0e-6 ? 1.0e-6 : d.x;
    float dz = abs(d.z) < 1.0e-6 ? 1.0e-6 : d.z;
    int sx = dx > 0.0 ? 1 : -1;
    int sz = dz > 0.0 ? 1 : -1;
    float tx = (float(cx + (sx > 0 ? 1 : 0)) - o.x) / dx;
    float tz = (float(cz + (sz > 0 ? 1 : 0)) - o.z) / dz;
    float ddx = abs(1.0 / dx);
    float ddz = abs(1.0 / dz);
    float t = 0.0;
    tReach = t1;
    for (int i = 0; i < 12; i++) {
        if (t >= t1) return -1.0;
        float tOut = min(tx, tz);
        float y = o.y + d.y * (d.y >= 0.0 ? t : min(tOut, t1));
        int bx = cx + p.winMin.x;
        int bz = cz + p.winMin.z;
        int ix = bx - s.hMin.x;
        int iz = bz - s.hMin.z;
        if (ix < 0 || ix >= 512 || iz < 0 || iz >= 512) return -1.0;
        uint raw = hmap.read(uint2(as_type<uint>(bx) & 511u, as_type<uint>(bz) & 511u)).x & 0x7fffu;
        if (raw > 0u && y < float(raw) - 1.0 - tol) return t;
        t = tOut;
        if (tx < tz) { cx += sx; tx += ddx; } else { cz += sz; tz += ddz; }
    }
    tReach = t;
    return -1.0;
}
float2 sun_shadow(constant VoxP &p, constant SunP &s, texture3d<uint, access::read> vol, texture3d<uint, access::read> coarse, texture2d<uint, access::read> hmap,
                  float3 vb, float3 N, float3 L, float dist, bool leaf) {
    float3 inside = vb - N * 0.02;
    float3 o0 = vb + N * (0.015 + 0.0006 * dist) + L * (0.005 + 0.0003 * dist);
    float tMin = 0.004;
    if (leaf) {
        if (!sun_is_leaf(sun_probe(p, vol, inside))) {
            // A waving leaf face displaced outward into the adjacent air cell: step back into the leaf voxel so tMin skips itself instead of self-shadowing.
            float3 deep = vb - N * 0.14;
            if (sun_is_leaf(sun_probe(p, vol, deep))) inside = deep;
        }
        o0 = inside;
        float3 dd = select(L, float3(1.0e-8), abs(L) < 1.0e-8);
        float3 inv = 1.0 / dd;
        int3 vv = int3(floor(inside));
        float3 tn = (float3(vv + select(int3(0), int3(1), dd > 0.0)) - inside) * inv;
        tMin = min(min(tn.x, tn.y), tn.z) - 1.0e-3;
    }
    // Two caps: the voxel volume ends at its own highest block, the 512 wide heightmap (hills beyond the volume) at its own, higher one.
    float hTopV = float(s.hMin.w);
    float hTopH = max(s.res.z, hTopV);
    if (o0.y >= hTopH) return float2(1.0, 0.0);
    float tMaxH = min(4096.0, (hTopH - o0.y) / max(L.y, 1.0e-3));
    float tMax = o0.y >= hTopV ? 0.0 : min(4096.0, (hTopV - o0.y) / max(L.y, 1.0e-3));
    float tBeg = 0.0; float tEnd = 0.0;
    SunHit r; r.hit = false; r.leaf = false; r.t = tMax; r.trans = 1.0;
    if (tMax > 0.0) r = sun_vox_trace(p, s, vol, coarse, o0, L, tMax, tMin, tBeg, tEnd, dist / max(s.pen.y, 1.0e-3));
    if (r.hit && !r.leaf) return float2(0.0, max(r.t, 0.05));
    if (s.hMin.y != 0) {
        float ts = 2.5 + 0.02 * dist;
        bool crosses = tBeg < tEnd;
        float hT = -1.0;
        // A receiver beyond the volume (or whose ray reaches it later) at or near its column's top: the exact column walk first, then the coarse one.
        float nearTol = 2.0;
        if (!crosses || tBeg > 0.0) {
            int bx = int(floor(o0.x)) + p.winMin.x;
            int bz = int(floor(o0.z)) + p.winMin.z;
            int ix = bx - s.hMin.x;
            int iz = bz - s.hMin.z;
            if (ix >= 0 && ix < 512 && iz >= 0 && iz < 512) {
                uint raw0 = hmap.read(uint2(as_type<uint>(bx) & 511u, as_type<uint>(bz) & 511u)).x & 0x7fffu;
                if (raw0 > 0u) nearTol = max(float(raw0) - 1.0 - o0.y, 0.0) + 0.01;
            }
        }
        if (nearTol <= 1.02) {
            float tR = 0.0;
            float tLim = crosses ? min(tBeg, tMaxH) : tMaxH;
            hT = sun_height_near(p, s, hmap, o0, L, tLim, nearTol, tR);
            if (hT < 0.0 && tR < tLim) hT = sun_height(p, s, hmap, o0, L, tR, tLim);
            if (hT < 0.0 && crosses) hT = sun_height(p, s, hmap, o0, L, max(tEnd, ts), tMaxH);
        } else if (!crosses) {
            hT = sun_height(p, s, hmap, o0, L, ts, tMaxH);
        } else {
            if (tBeg > ts) hT = sun_height(p, s, hmap, o0, L, ts, min(tBeg, tMaxH));
            if (hT < 0.0) hT = sun_height(p, s, hmap, o0, L, max(tEnd, ts), tMaxH);
        }
        if (hT >= 0.0) return float2(0.0, max(hT, 0.05));
    }
    if (r.hit) return float2(mix(s.shape.z, 1.0, r.trans), max(r.t, 0.05));
    return float2(1.0, 0.0);
}
float sun_contact(constant SunP &s, constant VoxP &p, texture2d<float, access::read> depth, texture2d<uint, access::read> light, texture3d<uint, access::read> vol,
                  float3 P, float3 N, float3 L, float3 vbase) {
    float occ = 0.0;
    for (int i = 0; i < 8; i++) {
        float sd = (float(i) + 0.5) * 0.0625 + 0.03;
        float3 q = P + N * 0.02 + L * sd;
        float4 cq = s.viewProj * float4(q, 1.0);
        if (!sun_above(cq.w, 0x3d4cccccu + 1u)) break;
        float2 ndc = cq.xy / cq.w;
        if (!(sun_below(ndc.x, 0x3f800000u) && sun_below(ndc.y, 0x3f800000u))) break;
        int2 pix = min(int2((ndc * 0.5 + 0.5) * float2(float(s.dims.x), float(s.dims.y))), int2(int(s.dims.x), int(s.dims.y)) - 1);
        float z = depth.read(uint2(pix)).x;
        if (!sun_depth_ok(z)) continue;
        float2 pn = (float2(pix) + 0.5) / float2(float(s.dims.x), float(s.dims.y)) * 2.0 - 1.0;
        float hw = s.invViewProj[0][3] * pn.x + s.invViewProj[1][3] * pn.y + s.invViewProj[2][3] * z + s.invViewProj[3][3];
        if (!sun_above(hw, 0x33d6bf95u)) continue;
        float dW = cq.w - 1.0 / hw;
        float thr = 0.03 + 0.04 * sd;
        float pen = smoothstep(thr, thr + 0.05 + 0.05 * sd, dW) * (1.0 - smoothstep(0.25, 0.5, dW));
        if (pen <= 0.0) continue;
        if (light.read(uint2(pix)).x != 255u) continue; // only entities cast contact shadows: terrain is traced exactly, plants must not smudge themselves or the ground
        Surf o = sun_surf(s, depth, pix);
        if (!o.ok) continue;
        float above = smoothstep(0.03, 0.12, dot(o.p - P, N));
        if (above <= 0.0) continue;
        occ = max(occ, pen * above * saturate(1.2 - sd * 1.1));
    }
    return occ;
}
uint4 sun_pack(float vis, float blocker, uint face, bool leaf, bool has, uint sky, float occ) {
    uint bq = blocker <= 0.0 ? 0u : uint(clamp(blocker * (1.0 / 16.0), 1.0 / 255.0, 1.0) * 255.0 + 0.5);
    uint z = face | (leaf ? 8u : 0u) | (has ? 32u : 0u) | 64u;
    uint ow = uint(saturate(occ) * 15.0 + 0.5);
    return uint4(uint(saturate(vis) * 255.0 + 0.5), bq, z, (has ? (sky & 15u) : 15u) | (ow << 4));
}
float sun_lin_fog(float d, float a, float b) { return d <= a ? 0.0 : (d >= b ? 1.0 : (d - a) / (b - a)); }
struct SunTraceOut { uint4 a [[color(0)]]; float2 d [[color(1)]]; };
// The trace of shadow texel h. c0o, clo, ldo return the traced pixel's surface, class and light (c0o.ok false: no geometry) for the AO variant below.
SunTraceOut sun_trace_core(int2 h, texture2d<float, access::read> depth, texture2d<uint, access::read> light, texture3d<uint, access::read> vol,
                           texture3d<uint, access::read> coarse, texture2d<uint, access::read> hmap, constant VoxP &p, constant SunP &s,
                           thread Surf &c0o, thread SunCls &clo, thread uint2 &ldo) {
    int2 f = min(h * int(s.res.x), int2(int(s.dims.x), int(s.dims.y)) - 1);
    SunTraceOut res; res.a = uint4(0u); res.d = float2(0.0);
    Surf c0 = sun_surf(s, depth, f);
    c0o = c0;
    if (!c0.ok) return res;
    uint2 ld = light.read(uint2(f)).xy;
    ldo = ld;
    bool has = ld.x != 255u;
    float3 vb = float3(p.camBlock.xyz - p.winMin.xyz) + p.camFrac.xyz + c0.p;
    bool exact = !sun_dbg_c || (uint(s.cfg.x + 0.5) & 8u) == 0u; // the debug flag 8 exists only in the debug trace (folded away in production)
    // Far foliage: one visibility per cube leaf block (sun_far_anchor), faded in over sun_far_t; beyond the fade the texel is stored as class 6 + leaf with its block key.
    float tFar = 0.0;
    int3 fblk = int3(0);
    if (has && exact) {
        tFar = sun_far_t(s, c0.w);
        if (tFar > 0.0 && !sun_far_leaf_block(p, s, vol, hmap, vb, c0.p, c0.w, fblk)) tFar = 0.0;
    }
    bool farOnly = tFar >= 0.999;
    SunCls cl;
    if (farOnly) { cl.n = float3(0.0, 1.0, 0.0); cl.face = 2u; cl.leaf = true; } // no face needed (the AO of far foliage is faded out in the relight)
    else cl = sun_classify(p, s, depth, vol, f, c0, has, vb, exact);
    clo = cl;
    uint flags = uint(s.cfg.x + 0.5);
    float3 L = s.light.xyz;
    float ndl = dot(cl.n, L);
    bool foliage = cl.leaf || cl.face == 6u || tFar > 0.0;
    bool receives = (flags & 1u) != 0u && (!has || ld.x > 4u) && (foliage || ndl > (cl.face == 7u ? -0.15 : 0.0));
    // A back-facing solid face (ndl <= 0) is in self-shadow (vis 0), not sunlit (vis 1), so a thin grass blade or silhouette
    // falling back to its visibility in the relight never steals fake sunlight from an untraced wall behind it.
    float vis = (!receives && (flags & 1u) != 0u && (!has || ld.x > 4u)) ? 0.0 : 1.0;
    float blocker = 0.0;
    float occ = 0.0;
    if (receives) {
        // A plant (cross model, face 6) takes ONE visibility per block, traced from the block's base centre: all its pixels agree (no smudges, no shimmer).
        float3 vbS;
        float3 nS = cl.n;
        // The voxel trace must skip the receiver's own block. The deformed surface can
        // cross into an adjacent leaf, where testing only the material would skip the blocker.
        float3 leafPos = vb;
        if (cl.leaf && cl.face < 6u && exact && !farOnly && (flags & 16u) != 0u) {
            uint axis = cl.face >> 1;
            float plane = round(vb[axis]);
            if (abs(plane - vb[axis]) <= 0.08 + 0.0005 * c0.w) {
                float3 onPlane = vb;
                onPlane[axis] = plane;
                if (sun_is_leaf(sun_probe(p, vol, onPlane - cl.n * 0.02))) leafPos = onPlane;
            }
        }
        if (tFar > 0.0) {
            // Far foliage (cube leaf blocks only): the block's own world locked origin; in the fade the origin slides from the pixel's own (leaf face anchor) to it.
            float3 nF;
            float3 aF = sun_far_anchor(p, vol, fblk, vb - c0.p, nF);
            vbS = farOnly ? aF : mix(cl.leaf ? sun_leaf_anchor(leafPos, cl.face, c0.w / max(s.pen.y, 1.0e-3)) : vb, aF, tFar);
            if (tFar >= 0.5) nS = nF;
        } else {
            vbS = cl.face == 6u ? float3(floor(vb.x) + 0.5, floor(vb.y) + 0.08, floor(vb.z) + 0.5) : (cl.leaf && exact ? sun_leaf_anchor(leafPos, cl.face, c0.w / max(s.pen.y, 1.0e-3)) : vb);
            if (cl.face < 6u && !cl.leaf) {
                // Kept only when the moved origin is open air in front of the face: at a wall foot or an inner corner the plane point can sit inside the
                // neighbouring block, and a trace from there would read a jitter dependent dark line.
                float3 vbU = vb + sun_unjitter(s, depth.read(uint2(f)).x, f, c0.p, cl.n);
                if (vox_read(vol, p, int3(floor(vbU + cl.n * 0.02))) != 1u) vbS = vbU;
            }
        }
        float2 sh = sun_shadow(p, s, vol, coarse, hmap, vbS, nS, L, c0.w, cl.leaf || tFar > 0.0);
        vis = sh.x;
        blocker = sh.y;
        if (cl.face == 6u && tFar <= 0.0) {
            // Tufts must not flip as a shadow edge crosses the block centre: the second trace sits half a block toward the sun, the pair gives a three level soft edge.
            float3 vbS2 = vbS + float3(L.x, 0.0, L.z) * (0.5 / max(length(L.xz), 0.3));
            int3 cell2 = int3(floor(vbS2));
            // The second origin must not start inside a solid block (a wall beside the tuft toward the sun): that ray would walk out of it and read 50 % at the wall foot.
            if (cell2.y >= 0 && cell2.y < 384 && vox_read(vol, p, cell2) != 1u) {
                float2 sh2 = sun_shadow(p, s, vol, coarse, hmap, vbS2, cl.n, L, c0.w, false);
                vis = 0.5 * (vis + sh2.x);
                blocker = max(blocker, sh2.y);
            }
        }
        if ((flags & 2u) != 0u && cl.face != 6u && !cl.leaf && tFar <= 0.0 && c0.w < 24.0) {
            // Contact shadows are applied after the filter (the relight multiplies them in), so they never double the edge of the filtered voxel shadow.
            occ = sun_contact(s, p, depth, light, vol, c0.p, cl.n, L, vb) * (1.0 - smoothstep(16.0, 24.0, c0.w));
        }
    }
    if (farOnly) {
        res.a = sun_pack(vis, blocker, 6u, true, has, ld.x, 0.0);
        res.d = float2(sun_far_key(fblk), sun_far_dist(fblk, vb - c0.p));
        return res;
    }
    res.a = sun_pack(vis, blocker, cl.face, cl.leaf, has, ld.x, occ);
    uint ax = cl.face >> 1;
    res.d = float2(cl.face < 6u ? (ax == 0u ? c0.p.x : (ax == 1u ? c0.p.y : c0.p.z)) : (cl.face == 6u ? sun_pid(vb) : c0.w), c0.w);
    return res;
}
fragment SunTraceOut pm_sh_sun_trace_fs(SunV in [[stage_in]], texture2d<float, access::read> depth [[texture(0)]], texture2d<uint, access::read> light [[texture(1)]],
                                  texture3d<uint, access::read> vol [[texture(2)]], texture3d<uint, access::read> coarse [[texture(3)]],
                                  texture2d<uint, access::read> hmap [[texture(4)]], constant VoxP &p [[buffer(0)]], constant SunP &s [[buffer(1)]]) {
    Surf c0; SunCls cl; uint2 ld;
    return sun_trace_core(int2(in.pos.xy), depth, light, vol, coarse, hmap, p, s, c0, cl, ld);
}
float sun_radius_px(constant SunP &s, uint bq, float dist) {
    if (bq == 0u) return 0.0;
    float b = float(bq) * (16.0 / 255.0);
    float wr = clamp(b * s.pen.x, 0.03, 0.5);
    return clamp(wr * s.pen.y / max(dist, 0.5), 0.5, s.pen.z);
}
float sun_ign(float2 q) { return fract(52.9829189 * fract(dot(q, float2(0.06711056, 0.00583715)))); }
constant float2 sun_golden[256] = {
    float2(1.00000, 0.00000), float2(-0.73737, 0.67549), float2(0.08743, -0.99617), float2(0.60844, 0.79360), float2(-0.98471, -0.17418), float2(0.84376, -0.53673), float2(-0.25960, 0.96572), float2(-0.46091, -0.88745), float2(0.93932, 0.34304), float2(-0.92435, 0.38156), float2(0.42385, -0.90573), float2(0.29928, 0.95416), float2(-0.86521, -0.50141), float2(0.97668, -0.21472), float2(-0.57513, 0.81806), float2(-0.12851, -0.99171), float2(0.76465, 0.64445), float2(-0.99915, 0.04132), float2(0.70883, -0.70538), float2(-0.04619, 0.99893), float2(-0.64071, -0.76778), float2(0.99107, 0.13335), float2(-0.82086, 0.57113), float2(0.21948, -0.97562), float2(0.49718, 0.86765), float2(-0.95269, -0.30393), float2(0.90779, -0.41942), float2(-0.38606, 0.92247), float2(-0.33845, -0.94098), float2(0.88519, 0.46523), float2(-0.96697, 0.25489), float2(0.54084, -0.84113),
    float2(0.95807, 0.28652), float2(-0.90000, 0.43589), float2(0.36919, -0.92935), float2(0.35554, 0.93466), float2(-0.89352, -0.44902), float2(0.96216, -0.27247), float2(-0.52542, 0.85084), float2(-0.18731, -0.98230), float2(0.80165, 0.59779), float2(-0.99492, 0.10071), float2(0.66559, -0.74632), float2(0.01334, 0.99991), float2(-0.68527, -0.72829), float2(0.99725, 0.07412), float2(-0.78541, 0.61897), float2(0.16103, -0.98695), float2(0.54794, 0.83652), float2(-0.96909, -0.24669), float2(0.88122, -0.47271), float2(-0.33047, 0.94382), float2(-0.39386, -0.91917), float2(0.91131, 0.41172), float2(-0.95009, 0.31199), float2(0.48982, -0.87183), float2(0.22773, 0.97372), float2(-0.82566, -0.56416), float2(0.98990, -0.14173), float2(-0.63419, 0.77318), float2(-0.05465, -0.99851), float2(0.71478, 0.69935), float2(-0.99946, -0.03286), float2(0.75917, -0.65090),
    float2(0.83581, 0.54902), float2(-0.98716, 0.15975), float2(0.61999, -0.78461), float2(0.07283, 0.99734), float2(-0.72740, -0.68621), float2(0.99989, 0.01464), float2(-0.74718, 0.66462), float2(0.10200, -0.99478), float2(0.59676, 0.80242), float2(-0.98206, -0.18858), float2(0.85152, -0.52432), float2(-0.27371, 0.96181), float2(-0.44787, -0.89410), float2(0.93420, 0.35675), float2(-0.92983, 0.36798), float2(0.43706, -0.89943), float2(0.28528, 0.95844), float2(-0.85778, -0.51402), float2(0.97971, -0.20040), float2(-0.58704, 0.80956), float2(-0.11398, -0.99348), float2(0.75513, 0.65557), float2(-0.99964, 0.02669), float2(0.71908, -0.69493), float2(-0.06081, 0.99815), float2(-0.62940, -0.77708), float2(0.98901, 0.14784), float2(-0.82913, 0.55905), float2(0.23374, -0.97230), float2(0.48443, 0.87483), float2(-0.94814, -0.31785), float2(0.91383, -0.40609),
    float2(0.64346, 0.76548), float2(-0.99154, -0.12980), float2(0.81881, -0.57407), float2(-0.21598, 0.97640), float2(-0.50029, -0.86586), float2(0.95378, 0.30052), float2(-0.90628, 0.42267), float2(0.38275, -0.92385), float2(0.34182, 0.93976), float2(-0.88685, -0.46206), float2(0.96605, -0.25835), float2(-0.53782, 0.84306), float2(-0.17291, -0.98494), float2(0.79281, 0.60947), float2(-0.99628, 0.08614), float2(0.67644, -0.73649), float2(-0.00130, 1.00000), float2(-0.67453, -0.73824), float2(0.99606, 0.08872), float2(-0.79439, 0.60741), float2(0.17546, -0.98449), float2(0.53563, 0.84445), float2(-0.96538, -0.26086), float2(0.88804, -0.45976), float2(-0.34426, 0.93888), float2(-0.38036, -0.92484), float2(0.90518, 0.42502), float2(-0.95455, 0.29805), float2(0.50253, -0.86456), float2(0.21345, 0.97695), float2(-0.81732, -0.57619), float2(0.99187, -0.12723),
    float2(0.39715, 0.91775), float2(-0.91278, -0.40845), float2(0.94896, -0.31539), float2(-0.48669, 0.87357), float2(-0.23122, -0.97290), float2(0.82768, 0.56120), float2(-0.98939, 0.14528), float2(0.63141, -0.77545), float2(0.05822, 0.99830), float2(-0.71728, -0.69679), float2(0.99957, 0.02928), float2(-0.75683, 0.65361), float2(0.11655, -0.99318), float2(0.58494, 0.81107), float2(-0.97919, -0.20294), float2(0.85911, -0.51180), float2(-0.28777, 0.95770), float2(-0.43473, -0.90056), float2(0.92888, 0.37039), float2(-0.93512, 0.35433), float2(0.45018, -0.89294), float2(0.27122, 0.96252), float2(-0.85016, -0.52652), float2(0.98254, -0.18603), float2(-0.59883, 0.80087), float2(-0.09942, -0.99505), float2(0.74545, 0.66656), float2(-0.99993, 0.01205), float2(0.72918, -0.68433), float2(-0.07542, 0.99715), float2(-0.61796, -0.78621), float2(0.98674, 0.16230),
    float2(0.11754, 0.99307), float2(-0.75748, -0.65286), float2(0.99954, -0.03027), float2(-0.71659, 0.69750), float2(0.05723, -0.99836), float2(0.63218, 0.77482), float2(-0.98953, -0.14430), float2(0.82712, -0.56202), float2(-0.23026, 0.97313), float2(-0.48756, -0.87309), float2(0.94927, 0.31445), float2(-0.91237, 0.40936), float2(0.39624, -0.91815), float2(0.32803, 0.94467), float2(-0.87999, -0.47499), float2(0.96973, -0.24418), float2(-0.55011, 0.83510), float2(-0.15847, -0.98736), float2(0.78380, 0.62101), float2(-0.99744, 0.07154), float2(0.68715, -0.72651), float2(-0.01593, 0.99987), float2(-0.66365, -0.74804), float2(0.99465, 0.10329), float2(-0.80320, 0.59572), float2(0.18985, -0.98181), float2(0.52321, 0.85220), float2(-0.96146, -0.27496), float2(0.89468, -0.44671), float2(-0.35796, 0.93374), float2(-0.36678, -0.93031), float2(0.89887, 0.43823),
    float2(-0.17193, 0.98511), float2(-0.53866, -0.84253), float2(0.96631, 0.25739), float2(-0.88639, 0.46294), float2(0.34089, -0.94010), float2(0.38367, 0.92347), float2(-0.90670, -0.42177), float2(0.95348, -0.30147), float2(-0.49943, 0.86636), float2(-0.21695, -0.97618), float2(0.81938, 0.57326), float2(-0.99141, 0.13078), float2(0.64270, -0.76612), float2(0.04360, 0.99905), float2(-0.70700, -0.70721), float2(0.99904, 0.04391), float2(-0.76632, 0.64246), float2(0.13108, -0.99137), float2(0.57301, 0.81955), float2(-0.97612, -0.21725), float2(0.86651, -0.49916), float2(-0.30176, 0.95339), float2(-0.42150, -0.90683), float2(0.92335, 0.38395), float2(-0.94021, 0.34060), float2(0.46320, -0.88625), float2(0.25710, 0.96638), float2(-0.84236, -0.53891), float2(0.98516, -0.17163), float2(-0.61049, 0.79202), float2(-0.08484, -0.99639), float2(0.73562, 0.67740),
    float2(-0.44698, 0.89454), float2(-0.27467, -0.96154), float2(0.85204, 0.52347), float2(-0.98187, 0.18955), float2(0.59596, -0.80301), float2(0.10299, 0.99468), float2(-0.74784, -0.66388), float2(0.99988, -0.01563), float2(-0.72672, 0.68693), float2(0.07184, -0.99742), float2(0.62077, 0.78399), float2(-0.98732, -0.15877), float2(0.83526, -0.54985), float2(-0.24448, 0.96966), float2(-0.47472, -0.88014), float2(0.94457, 0.32831), float2(-0.91827, 0.39596), float2(0.40964, -0.91225), float2(0.31416, 0.94937), float2(-0.87294, -0.48782), float2(0.97320, -0.22996), float2(-0.56227, 0.82695), float2(-0.14400, -0.98958), float2(0.77463, 0.63242), float2(-0.99838, 0.05693), float2(0.69772, -0.71637), float2(-0.03057, 0.99953), float2(-0.65263, -0.75767), float2(0.99303, 0.11784), float2(-0.81183, 0.58389), float2(0.20420, -0.97893), float2(0.51068, 0.85977)
};
fragment uint4 pm_sh_sun_filter_fs(SunV in [[stage_in]], texture2d<uint, access::read> src [[texture(0)]], texture2d<float, access::read> td [[texture(1)]],
                                   constant SunP &s [[buffer(0)]], constant uint &passIndex [[buffer(1)]]) {
    int2 h = int2(in.pos.xy);
    uint4 c = src.read(uint2(h));
    if ((c.z & 64u) == 0u) return c;
    float2 cd = td.read(uint2(h)).xy;
    float dist = max(cd.y, 0.01);
    float rScale = passIndex == 0u ? 1.0 : 0.55;
    uint face = c.z & 7u;
    float rc = sun_radius_px(s, c.y, dist) * rScale;
    float rSearch = clamp(0.5 * s.pen.y / max(dist, 0.5), 0.5, s.pen.z) * rScale;
    float tol = face < 6u ? 0.03 + 0.006 * dist : 0.12 + 0.02 * dist;
    if ((c.z & 8u) != 0u && face < 6u) tol = min(tol, 0.45); // leaf layers one block apart stay apart
    float sumV = float(c.x);
    float sumW = 1.0;
    uint maxB = c.y;
    int2 lim = int2(int(s.dims.z), int(s.dims.w));
    uint tapsP = uint(s.pen.w + 0.5);
    uint taps = sun_taps_c != 0u ? sun_taps_c : tapsP; // equal (the native side specializes only on the value it sends)
    uint rotIdx = uint(sun_ign(float2(h) + float(passIndex) * 37.0) * 8.0) & 7u;
    float invTaps = 1.0 / float(tapsP);
    for (uint k = 0u; k < taps; k++) {
        float rk = sqrt((float(k) + 0.5) * invTaps);
        float2 offf = sun_golden[rotIdx * 32u + (k & 31u)] * (rk * rSearch);
        int2 off = int2(round(offf));
        int2 t = clamp(h + off, int2(0), lim - 1);
        if (off.x == 0 && off.y == 0) continue;
        uint4 u = src.read(uint2(t));
        if ((u.z & 64u) == 0u) continue;
        float d = rk * rSearch;
        float rt = sun_radius_px(s, u.y, dist) * rScale;
        float gate = saturate(max(rc, rt) - d + 0.5);
        if (gate <= 0.0) continue;
        if ((u.z & 15u) != (c.z & 15u)) continue;
        float w = gate * exp(-abs(float(c.w & 15u) - float(u.w & 15u)) * 0.35);
        float2 tdv = float2(0.0);
        if (face == 6u || u.x != c.x) tdv = td.read(uint2(t)).xy;
        if (face == 6u && tdv.x != cd.x) continue; // another block's tuft
        if (u.x != c.x) {
            float pd = face < 6u ? abs(tdv.x - cd.x) : abs(tdv.y - cd.y) * 0.5;
            w *= exp(-(pd * pd) / (tol * tol));
        }
        sumV += float(u.x) * w;
        sumW += w;
        if (w > 0.02) maxB = max(maxB, u.y);
    }
    uint4 o = c;
    o.x = uint(clamp(sumV / sumW, 0.0, 255.0) + 0.5);
    o.y = maxB;
    return o;
}
// ---- Sun temporal: the filtered visibility of each shadow texel blended with its reprojected history (shimmer of sub-texel detail while the camera moves) ----
// SunTP: prevVP the previous frame's camera relative view-projection (jitter included, like SunP.viewProj); delta.xyz this camera minus the previous one
// (world), delta.w and k.w the previous frame's clip-space jitter (SunP.jit.xy); k.x blend weight of the current value, k.y 1 when the history is valid,
// k.z clamp margin.
// History texel (R32Uint): visibility x 2047 in bits 0..10, bit 11 a receiver texel (else nothing to reuse), bits 12..15 the class key (face | leaf), bits
// 16..31 the view depth of the traced pixel as a half float.
// A texel takes the history of the point it traced, bilinear over the four history texels around its reprojection that have its class and a view depth within
// 2 % + 0.1 block; the result is clamped to the min/max of the current visibility of the same class in its 3 x 3 neighbourhood (plus a margin), so a moving
// shadow or a disocclusion takes the current value at once. Entities (no light data) and texels without a usable history keep the current value.
// The point is rebuilt from the view depth the trace stored (no depth read) on the UNjittered ray of the texel's pixel centre: under MetalFX Temporal that
// point is the same every frame on a still camera, so the history is read at whole texels (no blur that changes with the jitter); the previous frame's
// position is moved back by its own jitter (the texels of every frame stand for unjittered pixel centres). Far foliage (class 14) stores another distance
// and reads the depth.
struct SunTP { float4x4 prevVP; float4 delta; float4 k; };
struct SunTempOut { uint4 a [[color(0)]]; uint h [[color(1)]]; };
uint sun_hist_pack(float v, uint key, float w) {
    return uint(saturate(v) * 2047.0 + 0.5) | 2048u | (key << 12) | (uint(as_type<ushort>(half(clamp(w, 0.0, 60000.0)))) << 16);
}
fragment SunTempOut pm_sh_sun_temporal_fs(SunV in [[stage_in]], texture2d<uint, access::read> src [[texture(0)]], texture2d<float, access::read> td [[texture(1)]],
                                          texture2d<uint, access::read> hist [[texture(2)]], texture2d<float, access::read> depth [[texture(3)]],
                                          constant SunP &s [[buffer(0)]], constant SunTP &t [[buffer(1)]]) {
    int2 h = int2(in.pos.xy);
    uint4 c = src.read(uint2(h));
    SunTempOut o;
    o.a = c;
    o.h = 0u;
    if ((c.z & 96u) != 96u) return o; // no geometry, or an entity (moves on its own)
    uint key = c.z & 15u;
    float v = float(c.x) * (1.0 / 255.0);
    int2 f = min(h * int(s.res.x), int2(int(s.dims.x), int(s.dims.y)) - 1);
    float w = td.read(uint2(h)).y;
    if (key == 14u) {
        Surf c0 = sun_surf(s, depth, f);
        if (!c0.ok) return o;
        w = c0.w;
    }
    if (!(w > 0.01 && w < 60000.0)) return o;
    o.h = sun_hist_pack(v, key, w);
    if (t.k.y < 0.5) return o;
    float2 ndc = (float2(f) + 0.5) * float2(1.0 / float(s.dims.x), 1.0 / float(s.dims.y)) * 2.0 - 1.0 + s.jit.xy;
    float4 h1 = s.invViewProj * float4(ndc, 0.25, 1.0);
    float4 h2 = s.invViewProj * float4(ndc, 0.75, 1.0);
    if (!sun_above(h1.w, 0x33d6bf95u) || !sun_above(h2.w, 0x33d6bf95u)) return o;
    float w1 = 1.0 / h1.w, w2 = 1.0 / h2.w;
    if (!(abs(w2 - w1) > 1.0e-6)) return o;
    float3 pu = mix(h1.xyz * w1, h2.xyz * w2, (w - w1) / (w2 - w1));
    float4 pc = t.prevVP * float4(pu + t.delta.xyz, 1.0);
    if (!(pc.w > 0.05) || !all(isfinite(pc))) return o;
    float2 lim = float2(float(s.dims.z), float(s.dims.w));
    float2 ndcPrev = pc.xy / pc.w - float2(t.delta.w, t.k.w);
    float2 q = ((ndcPrev * 0.5 + 0.5) * float2(float(s.dims.x), float(s.dims.y)) - 0.5) / s.res.x; // texel h traced the pixel centre h x div + 0.5
    if (!(all(q > float2(-1.0)) && all(q < lim))) return o;
    float2 b = floor(q);
    float2 fr = q - b;
    float tol = 0.02 * pc.w + 0.1;
    float sv = 0.0, sw = 0.0;
    for (uint i = 0u; i < 4u; i++) {
        int2 tt = int2(b) + int2(int(i & 1u), int(i >> 1));
        if (tt.x < 0 || tt.y < 0 || tt.x >= int(s.dims.z) || tt.y >= int(s.dims.w)) continue;
        uint hv = hist.read(uint2(tt)).x;
        if ((hv & 2048u) == 0u || ((hv >> 12) & 15u) != key || abs(float(as_type<half>(ushort(hv >> 16))) - pc.w) > tol) continue;
        float wgt = ((i & 1u) != 0u ? fr.x : 1.0 - fr.x) * ((i >> 1) != 0u ? fr.y : 1.0 - fr.y) + 1.0e-4;
        sv += float(hv & 2047u) * (1.0 / 2047.0) * wgt;
        sw += wgt;
    }
    if (!(sw > 0.05)) return o;
    float hc = sv / sw;
    // The clamp box always holds [v - margin, v + margin]: a history that close needs no neighbourhood (most texels: steady light or shadow).
    if (abs(hc - v) > t.k.z) {
    float lo = v, hi = v;
    int2 hl = int2(int(s.dims.z), int(s.dims.w)) - 1;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            if (dx == 0 && dy == 0) continue;
            uint4 u = src.read(uint2(clamp(h + int2(dx, dy), int2(0), hl)));
            if ((u.z & 15u) != key || (u.z & 64u) == 0u) continue;
            float uv = float(u.x) * (1.0 / 255.0);
            lo = min(lo, uv);
            hi = max(hi, uv);
        }
    }
    hc = clamp(hc, lo - t.k.z, hi + t.k.z);
    }
    float a = mix(1.0, t.k.x, saturate(sw));
    float nv = saturate(mix(hc, v, a));
    o.h = sun_hist_pack(nv, key, w);
    o.a.x = uint(nv * 255.0 + 0.5);
    return o;
}
// ---- Phase 5: ground truth ambient occlusion (GTAO), half resolution, before the relight, which applies it to the ambient term only ----
// AO depth texel (R32Float): the view depth w of the nearest pixel of the 2x2 block, its low 3 mantissa bits replaced (relative error 1e-6): bits 0..1 which pixel of the
// block, bit 2 "not an occluder" (plants). 0 = nothing there (sky). AO flags texel (R8Uint): face 0..7 | leaf 8 | receiver 16 | valid 32. AO value texel (R32Uint):
// AO x 1023 in bits 0..9, the 6 flag bits, and in bits 16..31 the receiver's plane key as a half float: the coordinate along the face axis for flat faces, the view
// depth for plants and leaves (blur and upsample compare surfaces with it and never reconstruct positions).
struct AoP {
    float4 r0;
    float4 r1;
    float4 r2;
    float4 c;
    float4 k;
    float4 q;
    uint4 dims;
    float4 e;
};
float ao_w(float z) { return as_type<float>(as_type<uint>(z) & ~7u); }
float2 ao_pix(constant AoP &a, int2 h, float z) {
    uint i = as_type<uint>(z) & 3u;
    int D = int(a.e.w + 0.5);
    return float2(h * D + int2(int(i & 1u), int(i >> 1)) * (D >> 1)) + 0.5;
}
// Camera relative position of the full resolution pixel centre `pix` at view depth w: the rows x, y and w of the effective view-projection solved for the position
// (exact under bobbing, nausea and jitter: the camera rule, no other camera data).
float3 ao_pos(constant AoP &a, float2 pix, float w) {
    float3 v = float3(pix * a.q.xy - 1.0, 1.0);
    return w * float3(dot(a.r0.xyz, v), dot(a.r1.xyz, v), dot(a.r2.xyz, v)) - a.c.xyz;
}
uint ao_pack(float v, uint f, float key) {
    return uint(saturate(v) * 1023.0 + 0.5) | ((f & 63u) << 10) | (uint(as_type<ushort>(half(clamp(key, -60000.0, 60000.0)))) << 16);
}
float ao_key_of(uint u) { return float(as_type<half>(ushort(u >> 16))); }
// View depth tolerance between two AO samples of one surface (blur, upsample): about a third of the AO radius plus depth precision.
float ao_tol_w(float w) { return 0.4 + 0.03 * w; }
float ao_key(float3 P, float w, uint fl) {
    uint face = fl & 7u;
    if (face >= 6u || (fl & 8u) != 0u) return w;
    uint ax = face >> 1;
    return ax == 0u ? P.x : (ax == 1u ? P.y : P.z);
}
// The AO downsample runs inside the sun trace (same grid: half resolution at High, quarter at Medium; the depth reads and the classification of the traced pixel are
// shared): of the four pixels h x D + {0, D/2}^2 the nearest is kept (thin foreground occluders survive), classified like the trace (axis face from the stable depth
// normal, plant and leaf from the voxel behind the surface; the trace's own class is reused when the nearest is the traced pixel). Receivers: terrain with light data,
// not emissive (block light 15); caves included.
struct SunTraceAoOut { uint4 a [[color(0)]]; float2 d [[color(1)]]; float z [[color(2)]]; uint f [[color(3)]]; };
struct SunAoDownOut { float z [[color(0)]]; uint f [[color(1)]]; };
// The AO downsample of texel h on a grid of D full pixels: c0, cl and ld describe the pixel h x D (clamped like the trace) and are replaced when another of the four wins.
SunAoDownOut sun_ao_down(int2 h, int D, Surf c0, SunCls cl, uint2 ld, texture2d<float, access::read> depth, texture2d<uint, access::read> light,
                         texture3d<uint, access::read> vol, constant VoxP &p, constant SunP &s) {
    SunAoDownOut o; o.z = 0.0; o.f = 0u;
    int hs = D >> 1;
    float bw = 3.0e38;
    uint bi = 4u;
    float3 bq = float3(0.0); // ndc xy and depth of the nearest
    for (uint k = 0u; k < 4u; k++) {
        int2 c = h * D + int2(int(k & 1u), int(k >> 1)) * hs;
        if (c.x >= int(s.dims.x) || c.y >= int(s.dims.y)) continue;
        float w;
        float3 q = float3(0.0);
        if (k == 0u) {
            if (!c0.ok) continue;
            w = c0.w;
        } else {
            float z = depth.read(uint2(c)).x;
            if (!sun_depth_ok(z)) continue;
            float2 pn = (float2(c) + 0.5) / float2(float(s.dims.x), float(s.dims.y)) * 2.0 - 1.0;
            float hw = s.invViewProj[0][3] * pn.x + s.invViewProj[1][3] * pn.y + s.invViewProj[2][3] * z + s.invViewProj[3][3];
            if (!sun_above(hw, 0x33d6bf95u)) continue;
            w = 1.0 / hw;
            q = float3(pn, z);
        }
        if (w < bw) { bw = w; bi = k; bq = q; }
    }
    if (bi == 4u) return o;
    // The traced pixel stays the representative (its class is reused) when the nearest of the four lies on the traced pixel's own face plane (the depth slope of one
    // plane, however steep at grazing angles) or is nearer by less than a small world margin (capped: a fence or leaf edge one block in front of a far floor always
    // wins, so thin foreground occluders never drop out of the horizon samples as they cross the grid).
    if (bi != 0u && c0.ok) {
        float3 bp = (s.invViewProj * float4(bq, 1.0)).xyz * bw;
        bool samePlane = cl.face < 6u && !cl.leaf && abs(dot(bp - c0.p, sun_face_n(cl.face))) <= 0.02 + 0.002 * c0.w;
        if (samePlane || bw > c0.w - min(0.02 + 0.03 * c0.w, 0.25)) bi = 0u;
    }
    if (bi != 0u) {
        int2 f = h * D + int2(int(bi & 1u), int(bi >> 1)) * hs;
        c0 = sun_surf(s, depth, f);
        if (!c0.ok) return o;
        ld = light.read(uint2(f)).xy;
        float3 vb = float3(p.camBlock.xyz - p.winMin.xyz) + p.camFrac.xyz + c0.p;
        cl = sun_classify(p, s, depth, vol, f, c0, ld.x != 255u, vb, !sun_dbg_c || (uint(s.cfg.x + 0.5) & 8u) == 0u);
    }
    bool has = ld.x != 255u;
    bool plant = has && cl.face == 6u;
    bool recv = has && ld.y < 15u; // caves (sky light 4 or less) included: the relight applies AO to vanilla's own non-block light there
    o.z = as_type<float>((as_type<uint>(max(c0.w, 1.0e-3)) & ~7u) | bi | (plant ? 4u : 0u));
    o.f = cl.face | (cl.leaf ? 8u : 0u) | (recv ? 16u : 0u) | 32u;
    return o;
}
fragment SunTraceAoOut pm_sh_sun_trace_ao_fs(SunV in [[stage_in]], texture2d<float, access::read> depth [[texture(0)]], texture2d<uint, access::read> light [[texture(1)]],
                                  texture3d<uint, access::read> vol [[texture(2)]], texture3d<uint, access::read> coarse [[texture(3)]],
                                  texture2d<uint, access::read> hmap [[texture(4)]], constant VoxP &p [[buffer(0)]], constant SunP &s [[buffer(1)]]) {
    int2 h = int2(in.pos.xy);
    Surf c0; SunCls cl; uint2 ld = uint2(255u, 0u);
    c0.ok = false;
    SunTraceOut t = sun_trace_core(h, depth, light, vol, coarse, hmap, p, s, c0, cl, ld);
    SunTraceAoOut o; o.a = t.a; o.d = t.d;
    SunAoDownOut a = sun_ao_down(h, int(s.res.x), c0, cl, ld, depth, light, vol, p, s);
    o.z = a.z; o.f = a.f;
    return o;
}
// The AO downsample as its own pass, for an AO grid coarser than the sun's (High and Ultra: sun on half resolution, AO on the quarter grid). `D` is the AO divisor;
// the representative pixel h x D is classified here (the trace does not visit it).
fragment SunAoDownOut pm_sh_ao_down_fs(SunV in [[stage_in]], texture2d<float, access::read> depth [[texture(0)]], texture2d<uint, access::read> light [[texture(1)]],
                                       texture3d<uint, access::read> vol [[texture(2)]], constant VoxP &p [[buffer(0)]], constant SunP &s [[buffer(1)]],
                                       constant uint &D [[buffer(2)]]) {
    int2 h = int2(in.pos.xy);
    int2 f = min(h * int(D), int2(int(s.dims.x), int(s.dims.y)) - 1);
    Surf c0 = sun_surf(s, depth, f);
    SunCls cl; cl.n = float3(0.0, 1.0, 0.0); cl.face = 7u; cl.leaf = false;
    uint2 ld = uint2(255u, 0u);
    if (c0.ok) {
        ld = light.read(uint2(f)).xy;
        float3 vb = float3(p.camBlock.xyz - p.winMin.xyz) + p.camFrac.xyz + c0.p;
        cl = sun_classify(p, s, depth, vol, f, c0, ld.x != 255u, vb, !sun_dbg_c || (uint(s.cfg.x + 0.5) & 8u) == 0u);
    }
    return sun_ao_down(h, int(D), c0, cl, ld, depth, light, vol, p, s);
}
// GTAO (horizon based, cosine weighted, normalized by the unoccluded integral so open ground is exactly 1). Fixed directions and step offsets from a 3x3 screen pattern:
// the 3x3 box of the blur holds every pattern element exactly once wherever it sits, so the blurred result is a full stratified estimate with no noise to crawl.
// Samples below the receiver's tangent plane (plus a small angle) never occlude (no self occlusion on flat ground at grazing angles); samples beyond the world radius
// are ignored; a visible surface within the radius behind an occluder decays the horizon (thickness: a thin pole does not occlude a whole wall).
fragment uint pm_sh_ao_fs(SunV in [[stage_in]], texture2d<float, access::read> az [[texture(0)]], texture2d<uint, access::read> af [[texture(1)]],
                          constant AoP &a [[buffer(2)]]) {
    int2 h = int2(in.pos.xy);
    uint fl = af.read(uint2(h)).x;
    if ((fl & 16u) == 0u) return ao_pack(1.0, fl, 0.0);
    float zc = az.read(uint2(h)).x;
    float w = ao_w(zc);
    float3 P = ao_pos(a, ao_pix(a, h, zc), w);
    float key = ao_key(P, w, fl);
    float3 N = sun_face_n(fl & 7u);
    float rUn = a.c.w * a.k.x / w;
    float3 V = normalize(-P);
    // Fade out where the AO radius covers too few texels: far away, and on surfaces seen at a grazing angle, where the radius foreshortened along the view spans
    // less than about two texels (a far floor: one pixel row is more than half a block deep there, and its AO would crawl with sub-pixel camera motion).
    float fade = smoothstep(4.0, 8.0, rUn) * smoothstep(1.0, 2.0, rUn * abs(dot(N, V)));
    if (fade <= 0.0) return ao_pack(1.0, fl, key);
    float rPx = min(rUn, a.k.y);
    float rW = a.c.w * (rPx / rUn);
    float rot = float(uint(h.x) % 3u) * (1.0 / 3.0);
    float off = (float(uint(h.y) % 3u) + 0.5) * (1.0 / 3.0);
    int slices = int(a.q.z + 0.5);
    int steps = int(a.q.w + 0.5);
    int2 lim = int2(a.dims.zw);
    float visSum = 0.0;
    float refSum = 0.0;
    for (int i = 0; i < slices; i++) {
        float phi = M_PI_F * (float(i) + rot) / float(slices);
        float2 d2 = float2(cos(phi), sin(phi));
        float3 dq = float3(d2 * a.q.xy, 0.0);
        float3 T = float3(dot(a.r0.xyz, dq), dot(a.r1.xyz, dq), dot(a.r2.xyz, dq));
        float3 od = T - dot(T, V) * V;
        float odl = length(od);
        if (!(odl > 1.0e-7)) continue;
        od = od / odl;
        float3 ax = cross(od, V);
        float3 pn = N - ax * dot(N, ax);
        float pl = length(pn);
        if (!(pl > 1.0e-4)) continue;
        float cn = saturate(dot(pn, V) / pl);
        float n = (dot(od, pn) >= 0.0 ? 1.0 : -1.0) * acos(cn);
        float hc0 = 0.0;
        float hc1 = 0.0;
        for (int sd = 0; sd < 2; sd++) {
            float lo = cos(n + (sd == 0 ? M_PI_2_F : -M_PI_2_F));
            float hc = lo;
            float sg = sd == 0 ? 1.0 : -1.0;
            for (int j = 0; j < steps; j++) {
                float sj = (float(j) + off) / float(steps);
                float t = 1.0 + (rPx - 1.0) * sj;
                int2 st = int2(floor(float2(h) + 0.5 + d2 * (t * sg)));
                if (st.x < 0 || st.y < 0 || st.x >= lim.x || st.y >= lim.y) break;
                float zs = az.read(uint2(st)).x;
                uint zb = as_type<uint>(zs);
                if (zb == 0u || (zb & 4u) != 0u) continue;
                float3 dl = ao_pos(a, ao_pix(a, st, zs), ao_w(zs)) - P;
                float dist = length(dl);
                if (!(dist < rW && dist > 1.0e-5)) continue;
                float shc = lo;
                if (dot(dl, N) > 0.03 * dist + 0.0005 * w) shc = mix(lo, dot(dl, V) / dist, saturate((rW - dist) / (0.25 * rW)));
                hc = shc > hc ? shc : mix(hc, shc, a.e.z);
            }
            if (sd == 0) hc0 = hc; else hc1 = hc;
        }
        float h0 = n + max(-acos(clamp(hc1, -1.0, 1.0)) - n, -M_PI_2_F);
        float h1 = n + min(acos(clamp(hc0, -1.0, 1.0)) - n, M_PI_2_F);
        float sn = sin(n);
        visSum += pl * 0.25 * ((cn + 2.0 * h0 * sn - cos(2.0 * h0 - n)) + (cn + 2.0 * h1 * sn - cos(2.0 * h1 - n)));
        refSum += pl * (cn + n * sn);
    }
    float vis = refSum > 1.0e-4 ? visSum / refSum : 1.0;
    if (!sun_below(vis, 0x3f800001u)) vis = 1.0; // NaN, infinity or above 1
    vis = max(vis, 0.0);
    return ao_pack(mix(1.0, vis, fade), fl, key);
}
// Depth and normal aware 3x3 blur (half resolution): only receivers of the same face class on the same plane (flat faces) or at the same depth (plants, leaves).
fragment uint pm_sh_ao_blur_fs(SunV in [[stage_in]], texture2d<uint, access::read> src [[texture(0)]], texture2d<float, access::read> az [[texture(1)]],
                               constant AoP &a [[buffer(2)]]) {
    int2 h = int2(in.pos.xy);
    uint c = src.read(uint2(h)).x;
    uint fl = (c >> 10) & 63u;
    if ((fl & 16u) == 0u) return c;
    float key = ao_key_of(c);
    float w = ao_w(az.read(uint2(h)).x);
    float tol = (fl & 7u) >= 6u || (fl & 8u) != 0u ? 0.2 + 0.03 * w : 0.05 + 0.01 * w;
    float tolW = ao_tol_w(w);
    int2 lim = int2(a.dims.zw);
    float sum = float(c & 1023u);
    float sw = 1.0;
    for (int k = 0; k < 9; k++) {
        if (k == 4) continue;
        int2 t = h + int2(k % 3 - 1, k / 3 - 1);
        if (t.x < 0 || t.y < 0 || t.x >= lim.x || t.y >= lim.y) continue;
        uint u = src.read(uint2(t)).x;
        if (((u >> 10) & 31u) != (fl & 31u)) continue; // receivers of the same face and leaf class
        float q = (ao_key_of(u) - key) / tol;
        float qw = (ao_w(az.read(uint2(t)).x) - w) / tolW; // same plane AND near: a grazing plane spans many blocks between two texels
        float wt = exp(-(q * q + qw * qw));
        sum += float(u & 1023u) * wt;
        sw += wt;
    }
    return (c & 0xfffffc00u) | uint(saturate(sum / sw * (1.0 / 1023.0)) * 1023.0 + 0.5);
}
// Joint bilateral upsample for one full resolution pixel: the 4 nearest AO texels weighted bilinearly and by surface match (same face on the same plane; plants and
// leaves: same class at the same depth). As that match weakens (a gap between grass blades, a thin silhouette, the edge of a moving mob) the 12 texels around join in
// continuously, weighted by screen distance and a tighter surface test, and the result fades continuously to 1 (no AO) as the total match vanishes: no switch, no pop.
// AO is never taken from another surface.
float ao_upsample(constant AoP &a, texture2d<uint> ap, texture2d<float> az, int2 f, Surf c0, uint face, bool leaf) {
    float2 hp = (float2(f) + 0.5) / a.e.w - 0.5;
    int2 h0 = int2(floor(hp));
    float2 fr = hp - float2(h0);
    uint cls = leaf ? 8u : face;
    uint ax = face >> 1;
    float key = cls < 6u ? (ax == 0u ? c0.p.x : (ax == 1u ? c0.p.y : c0.p.z)) : c0.w;
    float tol = cls < 6u ? 0.05 + 0.01 * c0.w : 0.2 + 0.03 * c0.w;
    int2 lim = int2(a.dims.zw);
    float sum = 0.0;
    float sw = 0.0;
    // One gather for the 2x2 footprint (x: (0, 1), y: (1, 1), z: (1, 0), w: (0, 0) relative to h0); clamped at the borders by the sampler.
    constexpr sampler g(coord::normalized, address::clamp_to_edge, filter::nearest);
    float2 gc = (float2(h0) + 1.0) / float2(lim);
    uint4 q4 = ap.gather(g, gc);
    float4 z4 = az.gather(g, gc);
    float4 bw = float4((1.0 - fr.x) * fr.y, fr.x * fr.y, fr.x * (1.0 - fr.y), (1.0 - fr.x) * (1.0 - fr.y)) + 1.0e-3;
    uint4 uf = (q4 >> 10) & 31u;
    bool4 ok = (uf & 16u) != 0u && (cls < 6u ? (uf & 15u) == cls : (cls == 8u ? (uf & 8u) != 0u : (uf & 15u) == 6u));
    float4 qd = (float4(as_type<half4>(ushort4(q4 >> 16))) - key) / tol;
    float4 qw = (as_type<float4>(as_type<uint4>(z4) & ~7u) - c0.w) / ao_tol_w(c0.w);
    float4 wt = select(float4(0.0), bw * exp(-(qd * qd + qw * qw)), ok);
    sum = dot(float4(q4 & 1023u), wt);
    sw = wt.x + wt.y + wt.z + wt.w;
    float ring = saturate(1.0 - sw * (1.0 / 0.35)); // 0 while the 2x2 match is good: the ring's weight starts from 0, so its onset is continuous
    if (ring > 0.0) {
        // The 4x4 texels around in four gathers (2x2 blocks at -1 and +1 around h0); the component of each block that lies in the 2x2 above is skipped.
        float tolR = 0.5 * tol;
        float tolWR = 0.5 * ao_tol_w(c0.w);
        for (int b = 0; b < 4; b++) {
            int2 org = h0 + int2((b & 1) != 0 ? 1 : -1, (b & 2) != 0 ? 1 : -1);
            float2 gb = (float2(org) + 1.0) / float2(lim);
            uint4 qb = ap.gather(g, gb);
            float4 zb = az.gather(g, gb);
            float4 dx = float(org.x) - hp.x + float4(0.0, 1.0, 1.0, 0.0);
            float4 dy = float(org.y) - hp.y + float4(1.0, 1.0, 0.0, 0.0);
            uint4 ub = (qb >> 10) & 31u;
            bool4 okb = (ub & 16u) != 0u && (cls < 6u ? (ub & 15u) == cls : (cls == 8u ? (ub & 8u) != 0u : (ub & 15u) == 6u));
            float4 qdb = (float4(as_type<half4>(ushort4(qb >> 16))) - key) / tolR;
            float4 qwb = (as_type<float4>(as_type<uint4>(zb) & ~7u) - c0.w) / tolWR;
            float4 wb = select(float4(0.0), ring * exp(-0.5 * (dx * dx + dy * dy) - (qdb * qdb + qwb * qwb)), okb);
            wb[b == 0 ? 1 : (b == 1 ? 0 : (b == 2 ? 2 : 3))] = 0.0; // the texel shared with the 2x2 above
            sum += dot(float4(qb & 1023u), wb);
            sw += wb.x + wb.y + wb.z + wb.w;
        }
    }
    if (!(sw > 1.0e-8)) return 1.0;
    return mix(1.0, sum / sw * (1.0 / 1023.0), saturate(sw * (1.0 / 0.15)));
}
uint sun_lut(constant SunP &s, uint sky, uint blk) {
    uint i = sky * 16u + blk;
    return s.lut[i >> 2][i & 3u];
}
float sun_tv(constant SunP &s, uint4 u) {
    return float(u.x) * (1.0 / 255.0) * (1.0 - s.shape.w * float(u.w >> 4) * (1.0 / 15.0));
}
// tF, eW: the far foliage fade and the face independent wrap it fades to (see the relight).
// leaf: true for tree leaf blocks (keeps 15 % canopy translucency in shadow), false for ground plants (respects hill shadows).
float3 sun_term(constant SunP &s, float3 N, float3 v, float vis, bool foliage, bool leaf, float tF, float eW) {
    float3 L = s.light.xyz;
    float ndl = dot(N, L);
    float visE = mix(s.lightColor.w, 1.0, vis);
    float3 c = s.lightColor.xyz;
    if (foliage) {
        float wrap = mix(saturate((ndl + 0.5) / 1.5), eW, tF) * 0.9;
        float scatter = pow(saturate(dot(v, L)), 4.0) * 0.35;
        return (c * wrap + c * float3(0.85, 1.0, 0.45) * scatter) * (leaf ? max(visE, 0.15) : visE);
    }
    return c * (max(ndl, 0.0) * visE);
}
// World-locked impacts. One short-lived ring per cell, with its centre inset enough
// that even the largest ring fits. Fade before the ring becomes a subpixel highlight.
float sun_rain_ring(float2 xz, float seconds, float pixels) {
    if (pixels <= 6.0) return 0.0;
    float2 cell = floor(xz);
    float3 h = fract(cell.xyx * float3(0.1031, 0.1030, 0.0973));
    h += dot(h, h.yzx + 33.33);
    float3 seed = fract((h.xxy + h.yzz) * h.zyx);
    // Move the next impact only while the previous ring is invisible.
    float cycle = seconds * (0.85 + 0.40 * seed.x) + seed.z;
    float age = fract(cycle) * 2.5;
    float2 impact = fract(seed.xy + floor(cycle) * float2(0.618034, 0.414214));
    float r = length(fract(xz) - (0.25 + 0.5 * impact));
    float edge = 1.0 - smoothstep(0.0, clamp(1.1 / pixels, 0.035, 0.075), abs(r - 0.17 * age));
    return edge * smoothstep(0.0, 0.12, age) * (1.0 - smoothstep(0.25, 1.0, age)) * smoothstep(6.0, 18.0, pixels);
}

// The wet film is rough, so trace a short reflected ray on a coarser grid before
// relighting. The color attachment is still the opaque scene (no feedback loop).
// Store premultiplied reflected light and the fraction of diffuse light replaced.
bool sun_rain_dry_edge(constant VoxP &p, texture3d<uint, access::read> vol, uint col, uint neighbour, float3 adjacent) {
    // Leaves can clear the rain bit without changing the floor height.
    // A matching wet diagonal must never cut a hole in a continuous wet floor.
    uint floorHeight = col & 0x7fffu;
    if (neighbour == floorHeight) return true;
    return (neighbour & 0x7fffu) > floorHeight && sun_probe(p, vol, adjacent) == 0u;
}
float sun_rain_edge(constant VoxP &p, texture3d<uint, access::read> vol, uint col, uint neighbour,
                    float3 adjacent, float distanceToEdge) {
    if (neighbour == col) return 1.0;
    // A continuous floor under an overhang needs a soft transition to dry.
    // A solid wall or step should leave the exposed block wet up to its edge.
    if (sun_rain_dry_edge(p, vol, col, neighbour, adjacent))
        return smoothstep(0.0, 0.46, distanceToEdge);
    return 0.72 + 0.28 * smoothstep(0.0, 0.14, distanceToEdge);
}
fragment float4 pm_sh_rain_fs(SunV in [[stage_in]], texture2d<float, access::read> depth [[texture(0)]],
    texture2d<uint, access::read> light [[texture(1)]], texture2d<float> scene [[texture(2)]],
    texture3d<uint, access::read> vol [[texture(3)]],
    texture2d<uint, access::read> hmap [[texture(4)]], constant VoxP &p [[buffer(0)]], constant SunP &s [[buffer(1)]]) {
    bool ultra = s.pen.w > 14.0;
    float stride = ultra ? 4.0 : 6.0;
    int2 f = min(int2(in.pos.xy * stride), int2(s.dims.xy) - 1);
    uint2 ld = light.read(uint2(f)).xy;
    if (ld.x > 15u || ld.x < 10u || ld.y >= 15u) return 0.0;
    Surf a = sun_surf(s, depth, f);
    if (!a.ok || a.p.y >= -0.01 || a.w > 56.0) return 0.0;
    float3 vb = float3(p.camBlock.xyz - p.winMin.xyz) + p.camFrac.xyz + a.p;
    int2 b = int2(floor(vb.xz)) + p.winMin.xz;
    if (any(uint2(b - s.hMin.xz) >= 512u)) return 0.0;
    uint col = hmap.read(uint2(b) & 511u).x;
    if ((col & 0x8000u) == 0u || abs(vb.y - float(col & 0x7fffu) + 1.0) >= 0.04) return 0.0;

    // Feather inward at the drip line. A roof, step or dry biome next door
    // reduces the film only on the side facing that neighbour.
    float2 local = fract(vb.xz);
    int2 side = select(int2(-1), int2(1), local > 0.5);
    float2 edge = min(local, 1.0 - local);
    float3 air = float3(floor(vb.x), round(vb.y), floor(vb.z)) + 0.5;
    float exposure = sun_rain_edge(p, vol, col, hmap.read(uint2(b + int2(side.x, 0)) & 511u).x,
                                   air + float3(side.x, 0, 0), edge.x);
    exposure *= sun_rain_edge(p, vol, col, hmap.read(uint2(b + int2(0, side.y)) & 511u).x,
                              air + float3(0, 0, side.y), edge.y);
    // Continue the same fade around the corner of a roof. Checking only the
    // two axial neighbours cuts the fade off at the next block boundary.
    if (dot(edge, edge) < 0.46 * 0.46) {
        uint diagonal = hmap.read(uint2(b + side) & 511u).x;
        if (sun_rain_dry_edge(p, vol, col, diagonal, air + float3(side.x, 0, side.y)))
            exposure = min(exposure, smoothstep(0.0, 0.46, length(edge)));
    }
    float dist = length(a.p);
    float wet = exposure * saturate(s.jit.z) * (1.0 - smoothstep(24.0, 52.0, dist));
    wet *= smoothstep(9.0, 15.0, float(ld.x)) * (1.0 - 0.8 * smoothstep(7.0, 15.0, float(ld.y)));
    if (wet < 0.005) return 0.0;

    float3 ray = a.p / dist * float3(1.0, -1.0, 1.0);
    float pixels = s.pen.y * s.res.x * ray.y / max(a.w, 0.001);
    float ring = sun_rain_ring(float2(uint2(b) & 4095u) + local, s.jit.w, pixels / stride);
    // Keep the stone texture visible from above. At walking angles the broader
    // lobe picks up the sky and silhouettes without extending the ray march.
    float3 sky = s.fogColor.xyz * ((ultra ? 1.34 : 1.24) - 0.40 * ray.y);
    float3 reflected = sky;
    float grazing = 1.0 - ray.y;
    float fresnel = (ultra ? 0.105 : 0.080) + (ultra ? 0.65 : 0.57) * grazing * grazing;
    // Keep close surfaces texture-led with a weaker sheen within arm's reach.
    float sceneWeight = smoothstep(4.0, 7.0, dist);
    fresnel = mix(0.035 + 0.10 * grazing * grazing, fresnel, sceneWeight);
    // Nearby objects at a little over half strength: enough to read as wet,
    // faint enough that the screen-space misses as the camera turns stay quiet.
    if (sceneWeight > 0.0 && ray.y < 0.85 && dist < 28.0) {
        float4 origin = s.viewProj * float4(a.p + float3(0, 0.035, 0), 1.0);
        float4 dir = s.viewProj * float4(ray, 0.0);
        float stepSize = ultra ? 0.18 : 0.32;
        float t = 0.0;
        for (int i = 0; i < (ultra ? 11 : 6); ++i) {
            t += stepSize;
            float4 q = origin + dir * t;
            if (q.w < 0.05) break;
            float2 uv = q.xy * (0.5 / q.w) + 0.5;
            if (any(uv <= 0.0) || any(uv >= 1.0)) break;
            float z = depth.read(uint2(uv * float2(s.dims.xy))).x;
            if (z > q.z / q.w && sun_depth_ok(z)) {
                float hw = (s.invViewProj * float4(uv * 2.0 - 1.0, z, 1.0)).w;
                float behind = q.w - 1.0 / max(hw, 1e-6);
                float back = clamp(behind / max(dir.w, 0.05), 0.0, stepSize);
                float4 contact = q - dir * back;
                uv = contact.xy * (0.5 / max(contact.w, 0.05)) + 0.5;
                float excess = behind - back * dir.w;
                float trust = 1.0 - smoothstep(0.06, 0.36, excess);
                float2 border = min(uv, 1.0 - uv);
                trust *= smoothstep(0.0, 0.07, min(border.x, border.y)) * (1.0 - smoothstep(12.0, 28.0, dist));
                constexpr sampler lin(coord::normalized, address::clamp_to_edge, filter::linear);
                float2 spread = float2(0.72, 1.0) * min(0.009, 0.0015 + 0.014 * (t - back) / q.w);
                float2 centre = uv + float2(0.0, spread.y * 0.35 * ring);
                float3 hit = scene.sample(lin, centre + spread * float2(-0.75, -0.35), level(0)).rgb
                           + scene.sample(lin, centre + spread * float2(0.35, -0.75), level(0)).rgb
                           + scene.sample(lin, centre + spread * float2(0.75, 0.35), level(0)).rgb
                           + scene.sample(lin, centre + spread * float2(-0.35, 0.75), level(0)).rgb;
                trust *= sceneWeight * (1.0 - smoothstep(0.55, 0.85, ray.y));
                reflected = mix(sky, saturate(hit * 0.25), trust * (ultra ? 0.35 : 0.30));
                break;
            }
            stepSize *= ultra ? 1.37 : 1.65;
        }
    }
    // Darken the diffuse surface most when looking down, leaving the sky at grazing angles.
    float soak = 0.12 + 0.09 * ray.y;
    float sheen = fresnel + 0.085 * ring;
    return float4(reflected * (wet * sheen), wet * (sheen + soak * (1.0 - sheen)));
}

float sun_sky_estimate(constant VoxP &p, constant SunP &s, texture2d<uint, access::read> hmap, float3 vb) {
    int bx = int(floor(vb.x)) + p.winMin.x;
    int bz = int(floor(vb.z)) + p.winMin.z;
    int ix = bx - s.hMin.x;
    int iz = bz - s.hMin.z;
    if (s.hMin.y == 0 || ix < 0 || ix >= 512 || iz < 0 || iz >= 512) return -1.0;
    uint raw = hmap.read(uint2(as_type<uint>(bx) & 511u, as_type<uint>(bz) & 511u)).x & 0x7fffu;
    if (raw == 0u) return -1.0;
    return vb.y + 0.25 >= float(raw) - 1.0 ? 1.0 : 0.0;
}
// Local block light. XY slices are stacked vertically, one per world Z.
// Sample half a block outside the receiving face. Interpolate within the
// exposed layer only, never across the wall behind it.
float3 sun_colored_light(texture2d<float> grid, constant int4 &origin, float3 q, float3 n,
                         float3 base, float fog, float ao, float sky, float day, float dist) {
    float size = float(grid.get_width());
    float3 cell = q + n * 0.5;
    float3 edge = min(cell, size - cell);
    float margin = min(edge.x, min(edge.y, edge.z));
    if (margin < 1.0) return base;
    bool ultra = size > 24.0;
    float gain = float(origin.w) * 0.01 * (ultra ? 1.0 : 0.68);
    // Fade relative to the camera before the cached box moves.
    gain *= 1.0 - smoothstep(ultra ? 7.0 : 5.0, ultra ? 11.0 : 8.5, dist);
    gain *= smoothstep(1.0, 2.0, margin) * (1.0 - fog) * ao * (1.0 - 0.82 * day * smoothstep(6.0, 15.0, sky));
    constexpr sampler lin(coord::pixel, address::clamp_to_edge, filter::linear);
    float z = cell.z - 0.5;
    float2 uv = cell.xy + float2(0, floor(z) * size);
    float3 tint = mix(grid.sample(lin, uv).rgb, grid.sample(lin, uv + float2(0, size)).rgb, fract(z));
    float peak = max(tint.r, max(tint.g, tint.b));
    float3 chroma = tint - dot(tint, float3(0.25, 0.55, 0.20));
    // Preserve albedo detail. A small lift lets cool lights show through the warm vanilla lightmap.
    float3 lit = base + gain * (base * chroma * 0.82 + tint * (0.105 + 0.07 * peak));
    int3 own = int3(floor(q - n * 0.05));
    float4 material = grid.read(uint2(own.x, own.y + own.z * int(size)));
    if (material.a > 0.5) {
        // Only accent colored flecks of an exposed ore face. Neutral stone stays dark.
        // Warm vanilla block light gives neutral stone appreciable saturation.
        // Balance it before thresholding, and keep the base rock untouched.
        float3 mineral = base * mix(float3(0.78, 1.0, 1.30), float3(1.0), day * smoothstep(5.0, 14.0, sky));
        float lo = min(mineral.r, min(mineral.g, mineral.b));
        float hi = max(mineral.r, max(mineral.g, mineral.b));
        float fleck = smoothstep(0.36, 0.72, (hi - lo) / max(hi, 0.025));
        lit += gain * material.rgb * (0.48 * fleck);
    }
    return max(lit, 0.0);
}

fragment float4 pm_sh_sun_relight_fs(SunV in [[stage_in]], float4 dst [[color(0)]], texture2d<float, access::read> depth [[texture(0)]],
                                     texture2d<uint, access::read> light [[texture(1)]], texture2d<uint, access::read> pk [[texture(2)]],
                                     texture2d<float, access::read> td [[texture(3)]], texture3d<uint, access::read> vol [[texture(5)]], texture2d<uint, access::read> hmap [[texture(6)]],
                                     texture2d<float> aoZt [[texture(7)]], texture2d<uint> aoT [[texture(8)]], texture2d<float> cloudSh [[texture(9)]], texture2d<float> rainMap [[texture(4)]],
                                     texture2d<float> blockGrid [[texture(10)]], constant int4 &blockOrigin [[buffer(4)]],
                                     constant VoxP &p [[buffer(0)]], constant SunP &s [[buffer(1)]], constant AoP &a [[buffer(2)]], constant CloudShP &csp [[buffer(3)]]) {
    int2 f = int2(in.pos.xy);
    Surf c0 = sun_surf(s, depth, f);
    if (!c0.ok) return dst;
    uint2 ld = light.read(uint2(f)).xy;
    bool has = ld.x != 255u;
    bool spec = sun_spec_c; // specialized: debug view 0, all flags and AO from the constants
    uint mode = spec ? 0u : uint(s.cfg.w + 0.5);
    uint flags = spec ? 7u : uint(s.cfg.x + 0.5);
    bool aoE = spec ? sun_ao_c : a.e.x > 0.5;
    bool aoCave = (aoE || blockOrigin.w > 0) && has && ld.x <= 4u && ld.y < 15u; // Phase 5: AO in caves (vanilla light only, no sun work beyond finding the face)
    if (mode == 0u && ((flags & 4u) == 0u || (has && ld.x <= 4u && !aoCave))) { return dst; }
    float3 vb = float3(p.camBlock.xyz - p.winMin.xyz) + p.camFrac.xyz + c0.p;
    float sphD = length(c0.p);
    float cylD = max(length(c0.p.xz), abs(c0.p.y));
    float fogF = max(sun_lin_fog(sphD, s.fog.x, s.fog.y), sun_lin_fog(cylD, s.fog.z, s.fog.w)) * s.cfg.y;
    float se = -1.0;
    if (mode == 0u) {
        if (fogF >= 0.999) return dst;
        if (!has) {
            se = sun_sky_estimate(p, s, hmap, vb);
            if (!(se > 0.5)) return dst;
        }
    }
    float vis = 1.0;
    uint face = 7u;
    bool leafPix = false;
    float tFar = 0.0; // far cube-leaf fade (sun_far_t), 0 unless the pixel's surface belongs to a leaf block (sun_far_leaf_block)
    float bandT = 0.0; // the fade of a pixel in the fade range, applied when it is foliage
    if (aoCave) {
        // A cave pixel (AO only, no sun): the surface class of the nearest shadow texel and nothing else (no visibility, no sun term below).
        int2 tn = min(int2(floor(float2(f) / s.res.x + 0.5)), int2(int(s.dims.z), int(s.dims.w)) - 1);
        uint4 un = pk.read(uint2(tn));
        face = (un.z & 64u) != 0u ? un.z & 7u : 7u;
        leafPix = (un.z & 8u) != 0u;
    } else {
    float2 hp = float2(f) / s.res.x;
    int2 h0 = int2(floor(hp));
    float2 fr = hp - float2(h0);
    int2 lim = int2(int(s.dims.z), int(s.dims.w));
    int2 fmax = int2(int(s.dims.x), int(s.dims.y)) - 1;
    uint4 u0 = uint4(0u); uint4 u1 = uint4(0u); uint4 u2 = uint4(0u); uint4 u3 = uint4(0u);
    if (h0.x >= 0 && h0.y >= 0 && h0.x < lim.x && h0.y < lim.y) u0 = pk.read(uint2(h0));
    if (h0.x + 1 >= 0 && h0.y >= 0 && h0.x + 1 < lim.x && h0.y < lim.y) u1 = pk.read(uint2(h0 + int2(1, 0)));
    if (h0.x >= 0 && h0.y + 1 >= 0 && h0.x < lim.x && h0.y + 1 < lim.y) u2 = pk.read(uint2(h0 + int2(0, 1)));
    if (h0.x + 1 >= 0 && h0.y + 1 >= 0 && h0.x + 1 < lim.x && h0.y + 1 < lim.y) u3 = pk.read(uint2(h0 + int2(1, 1)));
    // Leaves: the pixel's own face (exact and world locked, see sun_leaf_face) and visibility only from leaf texels of that face on the pixel's own plane (bilinear
    // weights). At a distance a quarter resolution texel often lands on another leaf layer seen through a cutout hole, and its depth normal flips between faces; taking
    // its face or value made light and shade speckles that moved with the camera. Matched leaf pixels skip the generic texel search below.
    uint lf = 9u; // 9: not tested, 8: not on a leaf face
    bool leafDone = false;
    int3 fblk = int3(0);
    if (has && (flags & 8u) == 0u) {
        // Every pixel beyond the fade is tested (one voxel read for solid ground): a lone far leaf block between non-leaf texels must be far foliage too. In the
        // fade the pixel's own leaf class decides (below), with no voxel search.
        float tF = sun_far_t(s, c0.w);
        if (tF >= 0.999) { if (sun_far_leaf_block(p, s, vol, hmap, vb, c0.p, c0.w, fblk)) tFar = tF; }
        else bandT = tF;
    }
    if (has && (tFar > 0.0 || ((u0.z | u1.z | u2.z | u3.z) & 8u) != 0u) && (flags & 8u) == 0u) {
        // Far foliage (beyond the fade): the visibility of the pixel's own leaf block (all texels of a block traced the same ray; td.x holds the block key), never
        // the face or the hole the pixel or a texel hits. Nearer: the texels of the pixel's exact leaf face on its own plane.
        bool farM = tFar >= 0.999;
        if (!farM) lf = sun_receiver_leaf_face(p, s, depth, vol, f, c0, vb);
        if (farM || lf < 6u) {
            uint ax = lf >> 1;
            uint want = farM ? 78u : (72u | lf);
            float cp = farM ? sun_far_key(fblk) : (ax == 0u ? c0.p.x : (ax == 1u ? c0.p.y : c0.p.z));
            // Near: cube leaf planes are whole blocks apart, never the next layer (the half float key errs by 0.25 at most). Far: the exact block key.
            float tolL = farM ? 0.25 : min(0.03 + 0.006 * c0.w, 0.45);
            float tolD = 0.25 + 0.002 * c0.w;
            float dB = farM ? sun_far_dist(fblk, vb - c0.p) : c0.w; // far: compared with the texels' block distance (sun_far_dist)
            float lv = 0.0, lw = 0.0, ov = 0.0, ow = 0.0; // ov, ow: far leaf texels of other blocks at the pixel's depth (used when its own block has none)
            for (int k = 0; k < 4; k++) {
                uint4 u = k == 0 ? u0 : (k == 1 ? u1 : (k == 2 ? u2 : u3));
                if ((u.z & 79u) != want) continue;
                float2 tdv = td.read(uint2(min(h0 + int2(k & 1, k >> 1), lim - 1))).xy;
                float bw = ((k & 1) != 0 ? fr.x : 1.0 - fr.x) * ((k >> 1) != 0 ? fr.y : 1.0 - fr.y) + 1.0e-3;
                if (abs(cp - tdv.x) <= tolL && (!farM || abs(tdv.y - dB) <= 2.0)) { lv += sun_tv(s, u) * bw; lw += bw; }
                else if (farM) { float dz = (tdv.y - dB) / tolD; float ww = bw * exp(-dz * dz); ov += sun_tv(s, u) * ww; ow += ww; }
            }
            if (!(lw > 0.0)) {
                // None of the four: the 12 texels around them (Gaussian weights of the screen distance). A far back layer seen through the front layer's holes
                // mostly has its own texels nearby; the generic search below would hand it the front layer's light.
                for (int k = 0; k < 16; k++) {
                    int2 o = int2(k & 3, k >> 2) - 1;
                    if (o.x >= 0 && o.x <= 1 && o.y >= 0 && o.y <= 1) continue;
                    int2 t = h0 + o;
                    if (t.x < 0 || t.y < 0 || t.x >= lim.x || t.y >= lim.y) continue;
                    uint4 u = pk.read(uint2(t));
                    if ((u.z & 79u) != want) continue;
                    float2 tdv = td.read(uint2(t)).xy;
                    float2 dd2 = float2(o) - fr;
                    float bw = exp(-0.5 * dot(dd2, dd2));
                    if (abs(cp - tdv.x) <= tolL && (!farM || abs(tdv.y - dB) <= 2.0)) { lv += sun_tv(s, u) * bw; lw += bw; }
                    else if (farM) { float dz = (tdv.y - dB) / tolD; float ww = bw * exp(-dz * dz); ov += sun_tv(s, u) * ww; ow += ww; }
                }
            }
            if (!(lw > 0.0)) { lv = ov; lw = ow; } // far: no texel of the pixel's own block (a sliver of it seen): its neighbours at the same depth
            if (lw > 0.0) { vis = lv / lw; face = farM ? 2u : lf; leafPix = true; leafDone = true; }
            if (farM) lf = 10u; // no exact face (a far leaf pixel with no texel of its block takes the generic visibility below, still lit as far foliage)
        }
    }
    if (!leafDone) {
        // A plant texel matching this plant block (2x2 first, then 4x4 ring for confirmed plant pixels so thin blades keep their own tuft's visibility
        // instead of borrowing ground/wall visibility).
        float pid = sun_pid(vb);
        bool plantPix = has && sun_is_plant_pix(p, vol, vb, c0.w);
        bool wallPix = false;
        if (!plantPix && ((u0.z & 79u) == 70u || (u1.z & 79u) == 70u || (u2.z & 79u) == 70u || (u3.z & 79u) == 70u)) { // plant texels (far leaf texels are 6 + leaf)
            // Is THIS pixel a plant? Same block id rule as the trace: a gap between blades shows the ground (a solid or flat cover block), which never takes plant lighting.
            float3 raw = sun_normal_raw(s, depth, f, c0);
            float3 ar = abs(raw);
            uint fc = (ar.x >= ar.y && ar.x >= ar.z) ? (raw.x >= 0.0 ? 0u : 1u) : ((ar.y >= ar.z) ? (raw.y >= 0.0 ? 2u : 3u) : (raw.z >= 0.0 ? 4u : 5u));
            uint pidv = sun_probe(p, vol, vb - sun_face_n(fc) * (0.02 + 0.0006 * c0.w));
            wallPix = !(pidv == 26u || (pidv == 0u && max(ar.x, max(ar.y, ar.z)) < 0.92));
        }
        int kn = (fr.x >= 0.5 ? 1 : 0) + (fr.y >= 0.5 ? 2 : 0);
        uint4 un = kn == 0 ? u0 : (kn == 1 ? u1 : (kn == 2 ? u2 : u3));
        bool plantFast = false;
        float plantVis = 1.0;
        if ((un.z & 79u) == 70u) {
            int2 tnp = min(h0 + int2(kn & 1, kn >> 1), lim - 1);
            float2 tdn = td.read(uint2(tnp)).xy;
            if (!wallPix && tdn.x == pid && abs(c0.w - tdn.y) * 0.5 <= 0.2 + 0.03 * c0.w) {
                plantFast = true;
                plantVis = sun_tv(s, un);
            }
        }
        if (!plantFast && plantPix) {
            // Check the other 3 texels in the 2x2, then the 12-texel 4x4 ring, for this plant block's own class-70 texel.
            float pv = 0.0, pw = 0.0;
            float tolD = 0.25 + 0.03 * c0.w;
            for (int k = 0; k < 4; k++) {
                uint4 u = k == 0 ? u0 : (k == 1 ? u1 : (k == 2 ? u2 : u3));
                if ((u.z & 79u) != 70u) continue;
                float2 tdv = td.read(uint2(min(h0 + int2(k & 1, k >> 1), lim - 1))).xy;
                if (tdv.x == pid && abs(c0.w - tdv.y) * 0.5 <= tolD) {
                    float bw = ((k & 1) != 0 ? fr.x : 1.0 - fr.x) * ((k >> 1) != 0 ? fr.y : 1.0 - fr.y) + 1.0e-3;
                    pv += sun_tv(s, u) * bw; pw += bw;
                }
            }
            if (!(pw > 0.0)) {
                for (int k = 0; k < 16; k++) {
                    int2 o = int2(k & 3, k >> 2) - 1;
                    if (o.x >= 0 && o.x <= 1 && o.y >= 0 && o.y <= 1) continue;
                    int2 t = h0 + o;
                    if (t.x < 0 || t.y < 0 || t.x >= lim.x || t.y >= lim.y) continue;
                    uint4 u = pk.read(uint2(t));
                    if ((u.z & 79u) != 70u) continue;
                    float2 tdv = td.read(uint2(t)).xy;
                    if (tdv.x == pid && abs(c0.w - tdv.y) * 0.5 <= tolD) {
                        float2 dd2 = float2(o) - fr;
                        float bw = exp(-0.5 * dot(dd2, dd2));
                        pv += sun_tv(s, u) * bw; pw += bw;
                    }
                }
            }
            if (pw > 0.0) { plantFast = true; plantVis = pv / pw; }
        }
        bool uni = !plantFast && (u0.z & 64u) != 0u && all(u1 == u0) && all(u2 == u0) && all(u3 == u0) && (u0.z & 7u) != 7u;
        if (uni) {
            // Four equal texels still have to describe this pixel's surface: the receiver plane of the nearest texel must agree (a thin silhouette between texels does not).
            int2 tn = min(h0 + int2(fr.x >= 0.5 ? 1 : 0, fr.y >= 0.5 ? 1 : 0), lim - 1);
            float2 tdv = td.read(uint2(tn)).xy;
            uint tf = u0.z & 7u;
            uint ax = tf >> 1;
            float cp = ax == 0u ? c0.p.x : (ax == 1u ? c0.p.y : c0.p.z);
            float pd = tf < 6u ? abs(cp - tdv.x) : abs(c0.w - tdv.y) * 0.5;
            uni = pd <= (tf < 6u ? 0.05 + 0.01 * c0.w : 0.2 + 0.03 * c0.w) && (tf < 6u || (!wallPix && tdv.x == pid));
        }
        bool cop = false;
        if (!plantFast && !uni && (u0.z & 64u) != 0u && (u0.z & 7u) != 7u && u1.z == u0.z && u2.z == u0.z && u3.z == u0.z && (u1.w & 15u) == (u0.w & 15u) && (u2.w & 15u) == (u0.w & 15u) && (u3.w & 15u) == (u0.w & 15u)) {
            // Same face, flags and sky light but different visibility (a penumbra on one surface): when all four texels lie on this pixel's plane, plain bilinear visibility.
            uint tf = u0.z & 7u;
            uint ax = tf >> 1;
            float cp = ax == 0u ? c0.p.x : (ax == 1u ? c0.p.y : c0.p.z);
            float tol = tf < 6u ? 0.05 + 0.01 * c0.w : 0.2 + 0.03 * c0.w;
            float pd = 0.0;
            for (int k = 0; k < 4; k++) {
                float2 tdv = td.read(uint2(min(h0 + int2(k & 1, k >> 1), lim - 1))).xy;
                if (tf == 6u && (wallPix || tdv.x != pid)) pd = 1.0e9;
                pd = max(pd, tf < 6u ? abs(cp - tdv.x) : abs(c0.w - tdv.y) * 0.5);
            }
            cop = pd <= tol;
        }
        if (plantFast) {
            vis = plantVis;
            face = 6u;
            leafPix = false;
        } else if (cop) {
            float vt = mix(sun_tv(s, u0), sun_tv(s, u1), fr.x);
            float vb2 = mix(sun_tv(s, u2), sun_tv(s, u3), fr.x);
            vis = mix(vt, vb2, fr.y);
            face = u0.z & 7u;
            leafPix = (u0.z & 8u) != 0u;
        } else if (uni) {
            vis = sun_tv(s, u0);
            face = u0.z & 7u;
            leafPix = (u0.z & 8u) != 0u;
        } else {
            float tolP = 0.03 + 0.006 * c0.w;
            float tolB = 0.12 + 0.02 * c0.w;
            float w0 = 0.0, w1 = 0.0, w2 = 0.0, w3 = 0.0;
            float bestScore = 1.0e9;
            uint4 bu = uint4(0u);
            bool found = false;
            for (int k = 0; k < 4; k++) {
                uint4 u = k == 0 ? u0 : (k == 1 ? u1 : (k == 2 ? u2 : u3));
                float bw = ((k & 1) != 0 ? fr.x : 1.0 - fr.x) * ((k >> 1) != 0 ? fr.y : 1.0 - fr.y);
                int2 t = h0 + int2(k & 1, k >> 1);
                float wv = 0.0;
                if (bw > 1.0e-4 && (u.z & 64u) != 0u) {
                    float2 tdv = td.read(uint2(t)).xy;
                    uint tf = u.z & 7u;
                    uint ax = tf >> 1;
                    float cp = ax == 0u ? c0.p.x : (ax == 1u ? c0.p.y : c0.p.z);
                    float pd = tf < 6u ? abs(cp - tdv.x) : abs(c0.w - tdv.y) * 0.5;
                    if (tf == 6u && (wallPix || tdv.x != pid)) pd = 1.0e6; // keep as fallback nearest texel (1e9 exceeded bestScore below 44 blocks, leaving vis = 1)
                    float score = pd / (tf < 6u ? tolP : tolB);
                    bool tHas = (u.z & 32u) != 0u;
                    float sw = tHas == has ? (has ? exp(-abs(float(ld.x) - float(u.w & 15u)) * 0.35) : 1.0) : 0.02;
                    wv = bw * exp(-score * score) * sw;
                    if (score - bw * 0.01 < bestScore) { bestScore = score - bw * 0.01; bu = u; found = true; }
                }
                if (k == 0) w0 = wv; else if (k == 1) w1 = wv; else if (k == 2) w2 = wv; else w3 = wv;
            }
            if (found) {
                float sv = 0.0;
                float sw2 = 0.0;
                if (w0 > 0.0 && (u0.z & 15u) == (bu.z & 15u)) { sv += sun_tv(s, u0) * w0; sw2 += w0; }
                if (w1 > 0.0 && (u1.z & 15u) == (bu.z & 15u)) { sv += sun_tv(s, u1) * w1; sw2 += w1; }
                if (w2 > 0.0 && (u2.z & 15u) == (bu.z & 15u)) { sv += sun_tv(s, u2) * w2; sw2 += w2; }
                if (w3 > 0.0 && (u3.z & 15u) == (bu.z & 15u)) { sv += sun_tv(s, u3) * w3; sw2 += w3; }
                vis = sw2 > 1.0e-3 ? sv / sw2 : sun_tv(s, bu);
                face = bu.z & 7u;
                leafPix = (bu.z & 8u) != 0u;
                if (bestScore > 2.5 && (bu.z & 7u) != 6u && (bu.z & 8u) == 0u && has && lf == 9u && (flags & 8u) == 0u) lf = sun_receiver_leaf_face(p, s, depth, vol, f, c0, vb); // a thin canopy edge between non-leaf texels
                if ((bestScore > 2.5 && (bu.z & 7u) != 6u && (bu.z & 8u) == 0u && lf >= 6u) || (wallPix && face == 6u)) { // plants and leaves keep the nearest texel's face (their depth normals are noise)
                    // No texel lies on this pixel's plane (a thin silhouette between texels, or ground seen through grass): keep the nearest texel's visibility and classify
                    // from the full resolution normal so thin grass blades stay face 6 and ground pixels never inherit plant face 6.
                    SunCls cn = sun_classify_normal(p, s, depth, vol, f, c0, has, vb);
                    face = cn.face;
                    leafPix = cn.leaf;
                }
            }
        }
    if (plantPix) { face = 6u; leafPix = false; } // voxel-confirmed upright plant: never flip to ground/cube face when half-res texels miss thin blades
    if (lf < 6u) { face = lf; leafPix = true; } // a leaf pixel with no texel on its plane: the generic visibility, its own face
    else if (lf == 8u && leafPix) {
        // Off the whole block planes: the trace's own depth normal class decides (an inset leaf model stays foliage; a trunk or the ground seen through a gap never
        // takes a leaf texel's face).
        SunCls cn = sun_classify_normal(p, s, depth, vol, f, c0, has, vb);
        face = cn.face;
        leafPix = cn.leaf;
    }
    if (tFar > 0.0) leafPix = true; // the view ray says leaf block: foliage lighting, faded toward the face independent response below
    }
    }
    if (bandT > 0.0 && leafPix) tFar = bandT;
    // Far ground (cube faces of blocks that are not foliage): once a block spans only a few pixels, which face a pixel lands on (a top, or the thin side of a
    // terrace step) changes from frame to frame, and the per face relight turned that into flicker. Its light then fades to the same face independent response
    // as far foliage (below), over 16 down to about 5 pixels per block; vanilla's own face shade stays in the color.
    // Only while looking down onto the ground (the case where tops and thin step sides alternate): seen from eye height, far flat ground is all tops and keeps
    // its own per face light (the averaged cube response would make a far plain change brightness with the view direction). Only pixels with light data.
    float gFar = (has && !leafPix && face < 6u && tFar <= 0.0) ? smoothstep(1.0, 3.0, c0.w * 16.0 / max(s.pen.y * s.res.x, 1.0e-3)) * smoothstep(0.25, 0.5, -normalize(c0.p).y) : 0.0;
    float aoFar = face == 6u ? sun_far_t(s, c0.w) : max(tFar, gFar);
    float3 N = face == 7u ? sun_normal_raw(s, depth, f, c0) : sun_face_n(face);
    // Phase 5: the AO of this pixel's own surface (1 for entities and other pixels without light data, emissive blocks, caves, far and fogged pixels).
    float aoV = 1.0;
    // Far foliage fades its AO out with the face dependent terms: the AO of a far leaf/plant pixel follows the depth of whatever hole or face it hits.
    if (aoE && has && face != 7u && ld.y < 15u && aoFar < 0.999) aoV = mix(ao_upsample(a, aoT, aoZt, f, c0, face, leafPix), 1.0, aoFar);
    if (mode == 4u) return float4(float3(aoV), dst.a);
    if (mode == 1u) return float4(float3(vis), dst.a);
    if (mode == 2u) return float4(mix(N * 0.5 + 0.5, float3(0.5), tFar), dst.a); // far foliage fades to grey: its light ignores the face
    float3 L = s.light.xyz;
    float day = s.light.w;
    bool foliage = leafPix || face == 6u;
    float3 v = foliage ? normalize(c0.p) : float3(0.0, 0.0, 1.0);
    float ny = N.y;
    float hemi = ny >= 0.0 ? mix(s.shape.x, 1.0, ny) : mix(s.shape.x, s.shape.y, -ny);
    float bwt = ny >= 0.0 ? 0.6 * (1.0 - ny) : 0.6 - 0.4 * ny;
    float fshF = sun_face_shade(face);
    float eW = 0.0;
    if (tFar > 0.0) {
        // Far foliage: the expected response of a leaf block seen from this direction, independent of the face the pixel hits: every term (sky hemisphere, bounce,
        // wrapped sun, and vanilla's face shade, which is baked into the color and divided out below) averaged over the three camera facing faces weighted by
        // their projected area. The color keeps vanilla's own per pixel face shade (as Low shows it); the ratio no longer depends on the face.
        float3 aw = abs(v);
        aw /= max(aw.x + aw.y + aw.z, 1.0e-6);
        bool down = v.y < 0.0; // looking down: the tops are seen
        hemi = mix(hemi, (aw.x + aw.z) * s.shape.x + aw.y * (down ? 1.0 : s.shape.y), tFar);
        bwt = mix(bwt, (aw.x + aw.z) * 0.6 + aw.y * (down ? 0.0 : 1.0), tFar);
        fshF = mix(fshF, aw.x * 0.6 + aw.z * 0.8 + aw.y * (down ? 1.0 : 0.5), tFar);
        eW = dot(aw, saturate((-sign(v) * L + 0.5) / 1.5));
    }
    float eG = 0.0;
    if (gFar > 0.0) {
        // The expected response of a cube seen from this direction: every term averaged over the three camera facing faces weighted by their projected area.
        float3 vg = normalize(c0.p);
        float3 aw = abs(vg);
        aw /= max(aw.x + aw.y + aw.z, 1.0e-6);
        bool down = vg.y < 0.0;
        hemi = mix(hemi, (aw.x + aw.z) * s.shape.x + aw.y * (down ? 1.0 : s.shape.y), gFar);
        bwt = mix(bwt, (aw.x + aw.z) * 0.6 + aw.y * (down ? 0.0 : 1.0), gFar);
        fshF = mix(fshF, aw.x * 0.6 + aw.z * 0.8 + aw.y * (down ? 1.0 : 0.5), gFar);
        eG = dot(aw, max(-sign(vg) * L, float3(0.0)));
    }
    float3 ambC = s.amb.xyz * hemi * (leafPix ? 1.25 : 1.0);
    float3 bounce = float3(1.0, 0.9, 0.7) * (s.amb.w * bwt);
    float3 R = float3(1.0);
    if (aoCave) {
        // AO on vanilla's own non-block light (minimum ambient and the little sky light); the block light share wB (torches) stays untouched.
        float wBc = float(sun_lut(s, ld.x, min(ld.y, 15u)) & 255u) * (1.0 / 255.0);
        R = float3(1.0 - (1.0 - max(1.0 - a.k.z * (foliage ? a.e.y : 1.0) * (1.0 - aoV), a.k.w)) * (1.0 - wBc));
    } else if (!has) {
        if (se < 0.0) se = sun_sky_estimate(p, s, hmap, vb);
        if (se > 0.5 && (flags & 4u) != 0u) {
            float3 a = mix(float3(1.0), ambC + bounce, day);
            float3 sv = sun_term(s, N, v, vis, false, false, 0.0, 0.0);
            if (sun_cloud_c) sv *= sun_cloud_shadow(csp, cloudSh, c0.p);
            float3 s1 = sun_term(s, N, v, 1.0, false, false, 0.0, 0.0);
            R = (a + sv) / max(a + s1, 0.03);
        }
    } else if ((flags & 4u) != 0u) {
        uint lv = sun_lut(s, min(ld.x, 15u), min(ld.y, 15u));
        float wB = float(lv & 255u) * (1.0 / 255.0);
        float lold = max(float((lv >> 8) & 255u) * 0.01, 0.12);
        float3 amb = mix(float3(1.0), (ambC + bounce) * pow(max(lold, 0.2), -s.fogColor.w), day);
        float3 sunR = sun_term(s, N, v, vis, foliage, leafPix, tFar, eW);
        if (gFar > 0.0) sunR = mix(sunR, s.lightColor.xyz * (eG * mix(s.lightColor.w, 1.0, vis)), gFar);
        sunR /= lold;
        if (sun_cloud_c) sunR *= sun_cloud_shadow(csp, cloudSh, c0.p);
        float fsh = mix(1.0, fshF, day);
        float3 xs = amb + sunR;
        // Soft knee above 1, as a per channel scale kf of ambient plus sun; AO below never changes kf, so the sun's contribution does not depend on AO.
        float3 xk = select(xs, 1.0 + (xs - 1.0) / (1.0 + (xs - 1.0)), xs > 1.0);
        float3 kf = select(float3(1.0), xk / xs, xs > 1.0);
        float3 rFull = xk / fsh;
        // AO scales the ambient share only (sky fill and bounce by day, vanilla's own light at night or in caves), after the knee: the sun term and the block light
        // share wB stay untouched, so torch light is protected continuously (the darkening is proportional to 1 - wB).
        float aoD = 1.0 - max(1.0 - a.k.z * (foliage ? a.e.y : 1.0) * (1.0 - aoV), a.k.w);
        float skyGate = smoothstep(4.0, 9.0, float(ld.x));
        float3 rSky = mix(rFull - aoD * amb * kf / fsh, float3(1.0), wB);
        float3 rCave = float3(1.0 - aoD * (1.0 - wB)); // caves and the twilight band below sky light 9: vanilla's own non-block light
        R = mix(rCave, rSky, skyGate);
    }
    R = clamp(R, 0.05, 4.0);
    if (mode == 3u) return float4(R * 0.5, dst.a);
    float3 surf = max(dst.rgb - s.fogColor.xyz * fogF, float3(0.0));
    float3 outc = max(dst.rgb + surf * (R - 1.0), float3(0.0));
    // Check the actual receiving face so the low-resolution film cannot spill onto
    // walls, plants, a neighbouring dry column or the floor underneath a roof.
    if (s.jit.z > 0.0 && face == 2u && !foliage && has && ld.x >= 10u && ld.y < 15u && sphD < 52.0) {
        int2 b = int2(floor(vb.xz)) + p.winMin.xz;
        uint col = hmap.read(uint2(b) & 511u).x;
        if ((col & 0x8000u) != 0u && abs(vb.y - float(col & 0x7fffu) + 1.0) < 0.04) {
            constexpr sampler linearRain(coord::pixel, address::clamp_to_edge, filter::linear);
            float stride = s.pen.w > 14.0 ? 4.0 : 6.0;
            float4 film = rainMap.sample(linearRain, (in.pos.xy - 0.5) / stride);
            // Green-dominant surfaces approximate rough grass without a material lookup.
            // Retain diffuse darkening while reducing the reflected sky and silhouettes.
            float grass = smoothstep(0.06, 0.30, (surf.g - max(surf.r, surf.b)) / max(surf.g, 0.06));
            float3 base = surf * R;
            float3 delta = film.rgb * (1.0 - fogF) - base * film.a;
            // Soften bright sky on dark blocks without lifting reflected shadows.
            float dark = 1.0 - smoothstep(0.045, 0.24, max(base.r, max(base.g, base.b)));
            delta -= max(delta, 0.0) * (0.50 * dark);
            outc = max(outc + mix(delta, -base * (0.18 * film.a), 0.72 * grass) * aoV, 0.0);
        }
    }
    if (blockOrigin.w > 0 && has && face < 6u && !leafPix && ld.y < 15u && sphD < 11.0) {
        float3 local = float3(p.camBlock.xyz - blockOrigin.xyz) + p.camFrac.xyz + c0.p;
        outc = sun_colored_light(blockGrid, blockOrigin, local, N, outc, fogF, aoV, float(ld.x), day, sphD);
    }
    if (!(sun_below(outc.x, 0x461c4000u) && sun_below(outc.y, 0x461c4000u) && sun_below(outc.z, 0x461c4000u))) return dst;
    return float4(outc, dst.a);
}
);

#define PM_SUN_SPEC_REPORT 1 // PMDevice.shSunSpecUsed exists (the image compare builds this test against older sources too)

// Parameter block of the sun pass; the layout is shared with SunP in the shader above and with the Java side (SunPass.PARAM_BYTES).
typedef struct {
    float viewProj[16];
    float invViewProj[16];
    float light[4];        // xyz direction to the light, w dayness
    float lightColor[4];   // rgb light color x intensity, a shadow floor (moon)
    float amb[4];          // rgb sky ambient facing up (level included), a bounce strength
    float shape[4];        // side / up and down / up ambient ratios, leaf only visibility floor, contact strength
    float pen[4];          // penumbra tangent, pixels per unit at distance 1 at half resolution, max radius in half pixels, filter taps
    float fog[4];          // environmental start and end, render distance start and end
    float cfg[4];          // flags, fog alpha, filter passes, debug mode
    int32_t hMin[4];       // heightmap window minimum block x, valid, minimum block z, top of everything in volume units
    uint32_t dims[4];      // full width, full height, shadow texel width, shadow texel height
    float fogColor[4];     // vanilla fog color rgb (the relight keeps the fog contribution as it was), canopy ambient lift exponent
    float res[4];          // x: full pixels per shadow texel (2 or 4)
    float jit[4];          // xy: MetalFX Temporal clip-space jitter of the level this frame (0 without it), z: rain, w: rain seconds
    uint32_t lut[256];     // [sky * 16 + block]: block light dominance (0..255) | (old light luma x 100) << 8
    uint32_t masks[256];   // 32 leaf masks of 8 words (16 rows of 16 bits, two rows per word); slot 0 is the generic leaf, slot k the leaf variant with id 63 + k
} PMSunParams;
_Static_assert(sizeof(PMSunParams) == 64 + 64 + 16 * 12 + 1024 + 1024, "PMSunParams layout is shared with the shader and the Java side");

// Phase 5 AO: the native only parameter block (AoP in the shader), derived from PMSunParams each frame. The AO mode comes in PMSunParams.res[3] (0 off, 1 Medium,
// 2 High; SunPass.aoMode). Constants, see docs/SHADERS.md "Phase 5 as built":
#define PM_AO_RADIUS 1.25f     // world radius in blocks
#define PM_AO_STRENGTH 0.6f    // ambient factor = 1 - strength x (1 - visibility)
#define PM_AO_FLOOR 0.6f       // the ambient factor never goes below this (vanilla AO is already baked into the color)
#define PM_AO_FOLIAGE 0.5f     // strength scale on plants and leaves (their depth is noisy, vanilla shades them already)
#define PM_AO_THICKNESS 0.15f  // horizon decay per visible sample behind an occluder (thin occluders)
#define PM_AO_MAX_PX 192.0f    // largest radius in full resolution pixels (the world radius shrinks closer than about 8.6 blocks at 2940 x 1846)
typedef struct {
    float r0[4], r1[4], r2[4];  // rows of the inverse of the x, y, w rows of the view-projection (3x3)
    float c[4];                 // xyz: that inverse times the translation column (x, y, w); w: radius in blocks
    float k[4];                 // AO texels per unit at distance 1, largest radius in texels, strength, floor
    float q[4];                 // ndc per full resolution pixel (2 / W, 2 / H), slices, steps per side
    uint32_t dims[4];           // full width, height, AO width, height
    float e[4];                 // enabled, foliage strength scale, thickness decay, full pixels per AO texel (the sun divisor: 2 High, 4 Medium)
} PMAoParams;

// Fills `a` for an AO grid of aw x ah; 0 when the projection cannot be solved for positions (AO off for the frame).
static int ao_params(const PMSunParams *sp, int mode, NSUInteger aoDiv, NSUInteger aw, NSUInteger ah, PMAoParams *a) {
    memset(a, 0, sizeof(*a));
    (void)mode;
    const float *m = sp->viewProj; // column-major: element (row r, column c) = m[c * 4 + r]
    double A[3][3], t[3];
    const int rows[3] = { 0, 1, 3 };
    for (int i = 0; i < 3; i++) {
        for (int c = 0; c < 3; c++) A[i][c] = m[c * 4 + rows[i]];
        t[i] = m[12 + rows[i]];
    }
    double det = A[0][0] * (A[1][1] * A[2][2] - A[1][2] * A[2][1]) - A[0][1] * (A[1][0] * A[2][2] - A[1][2] * A[2][0]) + A[0][2] * (A[1][0] * A[2][1] - A[1][1] * A[2][0]);
    double scale = 0.0;
    for (int i = 0; i < 3; i++) for (int c = 0; c < 3; c++) scale = fmax(scale, fabs(A[i][c]));
    if (!(fabs(det) > 1.0e-12 * scale * scale * scale) || !isfinite(det)) return 0;
    double Ai[3][3];
    Ai[0][0] = (A[1][1] * A[2][2] - A[1][2] * A[2][1]) / det; Ai[0][1] = (A[0][2] * A[2][1] - A[0][1] * A[2][2]) / det; Ai[0][2] = (A[0][1] * A[1][2] - A[0][2] * A[1][1]) / det;
    Ai[1][0] = (A[1][2] * A[2][0] - A[1][0] * A[2][2]) / det; Ai[1][1] = (A[0][0] * A[2][2] - A[0][2] * A[2][0]) / det; Ai[1][2] = (A[0][2] * A[1][0] - A[0][0] * A[1][2]) / det;
    Ai[2][0] = (A[1][0] * A[2][1] - A[1][1] * A[2][0]) / det; Ai[2][1] = (A[0][1] * A[2][0] - A[0][0] * A[2][1]) / det; Ai[2][2] = (A[0][0] * A[1][1] - A[0][1] * A[1][0]) / det;
    float *r[3] = { a->r0, a->r1, a->r2 };
    for (int i = 0; i < 3; i++) {
        for (int c = 0; c < 3; c++) r[i][c] = (float)Ai[i][c];
        a->c[i] = (float)(Ai[i][0] * t[0] + Ai[i][1] * t[1] + Ai[i][2] * t[2]);
    }
    a->c[3] = PM_AO_RADIUS;
    a->k[0] = sp->pen[1] * sp->res[0] / (float)aoDiv; // pen[1] is in sun texels; the AO grid may be coarser
    a->k[1] = PM_AO_MAX_PX / (float)aoDiv;
    a->k[2] = PM_AO_STRENGTH;
    a->k[3] = PM_AO_FLOOR;
    a->q[0] = 2.0f / (float)sp->dims[0];
    a->q[1] = 2.0f / (float)sp->dims[1];
    a->q[2] = 2.0f;                    // slices (fixed directions, rotated by the 3x3 pattern)
    a->q[3] = aoDiv <= 2 ? 3.0f : 4.0f; // steps per side: 3 on a half resolution grid, 4 on the quarter grid (every preset since High moved AO there)
    a->dims[0] = sp->dims[0]; a->dims[1] = sp->dims[1]; a->dims[2] = (uint32_t)aw; a->dims[3] = (uint32_t)ah;
    a->e[0] = 1.0f;
    a->e[1] = PM_AO_FOLIAGE;
    a->e[2] = PM_AO_THICKNESS;
    a->e[3] = (float)aoDiv;
    for (int i = 0; i < (int)(sizeof(*a) / 4); i++) {
        if (i >= 24 && i < 28) continue; // dims
        if (!isfinite(((const float *)a)[i])) return 0;
    }
    if (!(a->k[0] > 0.0f)) return 0;
    return 1;
}

// Also forgets an allocation failure (like the sun path's explicit release): turning AO off and on again, or a preset toggle, retries the allocation.
static void ao_release_textures(PMDevice *d) {
    pm_release(d->shAoZ); pm_release(d->shAoF); pm_release(d->shAoA); pm_release(d->shAoB);
    d->shAoZ = d->shAoF = d->shAoA = d->shAoB = NULL;
    d->shAoW = d->shAoH = 0;
    d->shAoFailW = d->shAoFailH = 0;
}

static void sun_release_textures(PMDevice *d) {
    pm_release(d->shRain); d->shRain = NULL;
    pm_release(d->shSunHist.tex[0]); pm_release(d->shSunHist.tex[1]);
    memset(&d->shSunHist, 0, sizeof(d->shSunHist));
    pm_release(d->shSunT0); pm_release(d->shSunT1); pm_release(d->shSunD);
    d->shSunT0 = d->shSunT1 = d->shSunD = NULL;
    d->shSunW = d->shSunH = 0;
}

static id<MTLTexture> sun_target(PMDevice *d, MTLPixelFormat format, NSUInteger w, NSUInteger h, NSString *label) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> t = [DEV_MTL(d) newTextureWithDescriptor:td];
    t.label = label;
    return t;
}

// The half resolution targets of the sun pass (two RGBA8Uint: visibility, blocker, face and flags, sky light, trace output and filter ping-pong; one RG16Float:
// the plane coordinate along the face axis and the view depth of the traced pixel), (re)allocated with the world size. False on failure (not retried at that size).
static int ensure_sun_targets(PMDevice *d, NSUInteger fullW, NSUInteger fullH, NSUInteger div) {
    NSUInteger hw = (fullW + div - 1) / div, hh = (fullH + div - 1) / div;
    if (d->shSunT0 && d->shSunW == hw && d->shSunH == hh) return 1;
    if (d->shSunFailW == hw && d->shSunFailH == hh) return 0;
    id<MTLTexture> a = sun_target(d, MTLPixelFormatRGBA8Uint, hw, hh, @"Pure Metal sun shadow A");
    id<MTLTexture> b = sun_target(d, MTLPixelFormatRGBA8Uint, hw, hh, @"Pure Metal sun shadow B");
    id<MTLTexture> g = sun_target(d, MTLPixelFormatRG16Float, hw, hh, @"Pure Metal sun plane");
    if (!a || !b || !g) {
        d->shSunFailW = hw;
        d->shSunFailH = hh;
        NSLog(@"Pure Metal: could not allocate the shaders sun targets (%lux%lu); the sun pass is skipped at this size", (unsigned long)hw, (unsigned long)hh);
        return 0;
    }
    sun_release_textures(d);
    d->shSunT0 = pm_retain(a); d->shSunT1 = pm_retain(b); d->shSunD = pm_retain(g);
    d->shSunW = hw; d->shSunH = hh;
    d->shSunFailW = d->shSunFailH = 0;
    return 1;
}

// The AO targets on the sun texel grid: depth (R32Float, nearest of four), flags (R8Uint), value ping-pong (two R32Uint). False on failure (not retried at that size).
static int ensure_ao_targets(PMDevice *d, NSUInteger fullW, NSUInteger fullH, NSUInteger div) {
    NSUInteger aw = (fullW + div - 1) / div, ah = (fullH + div - 1) / div;
    if (d->shAoZ && d->shAoW == aw && d->shAoH == ah) return 1;
    if (d->shAoFailW == aw && d->shAoFailH == ah) return 0;
    id<MTLTexture> z = sun_target(d, MTLPixelFormatR32Float, aw, ah, @"Pure Metal ao depth");
    id<MTLTexture> f = sun_target(d, MTLPixelFormatR8Uint, aw, ah, @"Pure Metal ao flags");
    id<MTLTexture> a = sun_target(d, MTLPixelFormatR32Uint, aw, ah, @"Pure Metal ao A");
    id<MTLTexture> b = sun_target(d, MTLPixelFormatR32Uint, aw, ah, @"Pure Metal ao B");
    if (!z || !f || !a || !b) {
        d->shAoFailW = aw;
        d->shAoFailH = ah;
        NSLog(@"Pure Metal: could not allocate the shaders AO targets (%lux%lu); AO is off at this size", (unsigned long)aw, (unsigned long)ah);
        return 0;
    }
    ao_release_textures(d);
    d->shAoZ = pm_retain(z); d->shAoF = pm_retain(f); d->shAoA = pm_retain(a); d->shAoB = pm_retain(b);
    d->shAoW = aw; d->shAoH = ah;
    d->shAoFailW = d->shAoFailH = 0;
    return 1;
}

// The sun pipelines: [0] trace, [1] filter, [2] relight RGBA8, [3] relight RGBA16F, [4] trace with the AO downsample, [5] AO, [6] AO blur, [7] wet ground,
// [8] AO downsample, [9] sun temporal. Built once from the voxel and sun shader sources; a failure is not retried.
// `spec` (0..7) selects a specialization of the filter (1: 1 taps 12, 2 taps 16) and the relight (2 or 3: 1 AO off, 2 AO on); 0 is the generic
// pipeline, which reads every value from the parameter block (debug views, test flags). The trace is not specialized: with a constant divisor the compiler
// fused the pixel position math differently and some classifications changed (visible), for about 1 % of its time. The trace (0 and 4) has one debug variant,
// spec 3, the only one that reads flag 8; the production trace never reads it.
static id<MTLFunction> sun_function(id<MTLLibrary> lib, NSString *name, int which, int spec, NSError **error) {
    MTLFunctionConstantValues *v = [MTLFunctionConstantValues new];
    if (spec != 0 && (which == 2 || which == 3)) {
        bool ao = spec == 2 || spec == 6;
        [v setConstantValue:&ao type:MTLDataTypeBool atIndex:12];
        if (spec >= 5) {
            bool cloud = true; // phase 7: the cloud shadow map multiplies the direct light
            [v setConstantValue:&cloud type:MTLDataTypeBool atIndex:14];
        }
    }
    if (spec != 0 && which == 1) {
        uint32_t taps = spec == 1 ? 12u : 16u;
        [v setConstantValue:&taps type:MTLDataTypeUInt atIndex:11];
    }
    if (spec == 3 && (which == 0 || which == 4 || which == 8)) {
        bool dbg = true; // the debug trace: reads flag 8 (the isolation key's leaf face fixes off)
        [v setConstantValue:&dbg type:MTLDataTypeBool atIndex:13];
    }
    return [lib newFunctionWithName:name constantValues:v error:error];
}

static id<MTLRenderPipelineState> ensure_sun_pipeline(PMDevice *d, int which, int spec) {
    int slot = which * 8 + spec;
    if (d->shSunPipe[slot]) return PM_OBJ(id<MTLRenderPipelineState>, d->shSunPipe[slot]);
    if (d->shSunFailed[slot]) return nil;
    NSError *error = nil;
    if (!d->shSunLibrary) {
        if (d->shSunLibraryFailed) return nil;
        id<MTLLibrary> lib = pm_new_library(d, [SHADERS_VOXEL_SHADER stringByAppendingString:SHADERS_SUN_SHADER], shaders_sun_options(), &error);
        if (!lib) {
            d->shSunLibraryFailed = 1;
            NSLog(@"Pure Metal: the shaders sun shader failed to compile (%@); sun shadows are off", error.localizedDescription);
            return nil;
        }
        d->shSunLibrary = pm_retain(lib);
    }
    id<MTLLibrary> lib = PM_OBJ(id<MTLLibrary>, d->shSunLibrary);
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.vertexFunction = [lib newFunctionWithName:@"pm_sh_sun_vs"];
    if (which == 0) {
        p.label = @"Pure Metal sun trace";
        p.fragmentFunction = sun_function(lib, @"pm_sh_sun_trace_fs", which, spec, &error);
        p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Uint;
        p.colorAttachments[1].pixelFormat = MTLPixelFormatRG16Float;
    } else if (which == 1) {
        p.label = @"Pure Metal sun filter";
        p.fragmentFunction = sun_function(lib, @"pm_sh_sun_filter_fs", which, spec, &error);
        p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Uint;
    } else if (which == 4) {
        p.label = @"Pure Metal sun trace (ao)";
        p.fragmentFunction = sun_function(lib, @"pm_sh_sun_trace_ao_fs", which, spec, &error);
        p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Uint;
        p.colorAttachments[1].pixelFormat = MTLPixelFormatRG16Float;
        p.colorAttachments[2].pixelFormat = MTLPixelFormatR32Float;
        p.colorAttachments[3].pixelFormat = MTLPixelFormatR8Uint;
    } else if (which == 8) {
        p.label = @"Pure Metal ao downsample";
        p.fragmentFunction = sun_function(lib, @"pm_sh_ao_down_fs", which, spec, &error);
        p.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
        p.colorAttachments[1].pixelFormat = MTLPixelFormatR8Uint;
    } else if (which == 9) {
        p.label = @"Pure Metal sun temporal";
        p.fragmentFunction = [lib newFunctionWithName:@"pm_sh_sun_temporal_fs"];
        p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Uint;
        p.colorAttachments[1].pixelFormat = MTLPixelFormatR32Uint;
    } else if (which == 7) {
        p.label = @"Pure Metal wet ground";
        p.fragmentFunction = [lib newFunctionWithName:@"pm_sh_rain_fs"];
        p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
    } else if (which == 5 || which == 6) {
        p.label = which == 5 ? @"Pure Metal ao" : @"Pure Metal ao blur";
        p.fragmentFunction = [lib newFunctionWithName:which == 5 ? @"pm_sh_ao_fs" : @"pm_sh_ao_blur_fs"];
        p.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    } else {
        p.label = @"Pure Metal sun relight";
        p.fragmentFunction = sun_function(lib, @"pm_sh_sun_relight_fs", which, spec, &error);
        p.colorAttachments[0].pixelFormat = which == 3 ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA8Unorm;
        p.colorAttachments[0].writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;
    }
    id<MTLRenderPipelineState> state = p.fragmentFunction ? [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error] : nil;
    if (!state) {
        d->shSunFailed[slot] = 1;
        NSLog(@"Pure Metal: the shaders sun pipeline %d.%d failed to build (%@); %s", which, spec, error.localizedDescription,
              spec != 0 ? "the generic one is used" : (which >= 4 ? "AO is off" : "sun shadows are off"));
        return nil;
    }
    d->shSunPipe[slot] = pm_retain(state);
    return state;
}

// One fullscreen pass of the sun pass: descriptor with the given attachment, timed under `label`, viewport and state set. Returns the open encoder or nil
// (nothing encoded then). `loadColor`: the attachment is loaded (the world color), otherwise it is fully written.
static id<MTLRenderCommandEncoder> sun_open_pass4(PMDevice *d, id<MTLCommandBuffer> cb, id<MTLTexture> a0, id<MTLTexture> a1, id<MTLTexture> a2, id<MTLTexture> a3,
                                                   bool loadFirst, const char *label, id<MTLRenderPipelineState> pipe) {
    MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
    rp.colorAttachments[0].texture = a0;
    rp.colorAttachments[0].loadAction = loadFirst ? MTLLoadActionLoad : MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLTexture> more[3] = { a1, a2, a3 };
    for (int i = 0; i < 3; i++) {
        if (!more[i]) continue;
        rp.colorAttachments[i + 1].texture = more[i];
        rp.colorAttachments[i + 1].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[i + 1].storeAction = MTLStoreActionStore;
    }
    NSUInteger w = a0.width, h = a0.height;
    bool timed = !d->m4 && d->passTiming && pass_time_begin(d, cb, rp, label, (int)w, (int)h, false);
    int m4Key = d->m4 && d->passTiming ? pass_time_key(d, label, (int)w, (int)h, false) : -1;
    id<MTLRenderCommandEncoder> e = new_render_encoder(d, cb, rp, label, m4Key);
    if (!e && timed) pass_time_undo(d);
    if (!e) return nil;
    e.label = [NSString stringWithUTF8String:label];
    d->stats[0]++;
    PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
    d->stats[5] += a0.allocatedSize;
    [e setRenderPipelineState:pipe];
    [e setViewport:(MTLViewport){ 0.0, 0.0, (double)w, (double)h, 0.0, 1.0 }];
    [e setScissorRect:(MTLScissorRect){ 0, 0, w, h }];
    [e setCullMode:MTLCullModeNone];
    return e;
}

static id<MTLRenderCommandEncoder> sun_open_pass(PMDevice *d, id<MTLCommandBuffer> cb, id<MTLTexture> a0, id<MTLTexture> a1, bool loadFirst, const char *label,
                                                  id<MTLRenderPipelineState> pipe) {
    return sun_open_pass4(d, cb, a0, a1, nil, nil, loadFirst, label, pipe);
}

static void sun_close_pass(PMDevice *d, id<MTLRenderCommandEncoder> e) {
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    PM_IF_M4(d) m4_ts_render_close(d, (id<MTL4RenderCommandEncoder>)e);
    [e endEncoding];
}

// The sun temporal block (SunTP in the shader).
typedef struct { float prevVP[16]; float delta[4]; float k[4]; } PMSunTemporalParams;
// Sun temporal history targets (two R32Uint on the shadow texel grid). False on failure (the pass is skipped, the frame stays valid).
static int ensure_sun_history(PMDevice *d, NSUInteger w, NSUInteger h, NSUInteger div) {
    struct PMSunHistory *hs = &d->shSunHist;
    if (hs->tex[0] && hs->tex[1] && hs->w == w && hs->h == h && hs->div == div) return 1;
    pm_release(hs->tex[0]); pm_release(hs->tex[1]);
    memset(hs, 0, sizeof(*hs));
    id<MTLTexture> a = sun_target(d, MTLPixelFormatR32Uint, w, h, @"Pure Metal sun history A");
    id<MTLTexture> b = sun_target(d, MTLPixelFormatR32Uint, w, h, @"Pure Metal sun history B");
    if (!a || !b) return 0;
    hs->tex[0] = pm_retain(a); hs->tex[1] = pm_retain(b);
    hs->w = w; hs->h = h; hs->div = div;
    return 1;
}
// Encodes the sun temporal pass from `src` into `dst`. The history is dropped when the settings that shape the visibility (flags, filter passes and taps, debug
// view), the light direction (more than 1 degree, a time jump), the camera (more than 16 blocks: teleport, respawn, dimension) or the frame rhythm (more than
// half a second since the last pass) changed. Returns 0 when nothing was encoded.
static int sun_temporal_encode(PMDevice *d, id<MTLCommandBuffer> cb, id<MTLRenderPipelineState> pipe, id<MTLTexture> src, id<MTLTexture> dst, id<MTLTexture> plane,
                               id<MTLTexture> depth, const PMSunParams *sp, const PMVoxDebugParams *vp) {
    NSUInteger div = (NSUInteger)(sp->res[0] + 0.5f);
    if (!ensure_sun_history(d, src.width, src.height, div)) return 0;
    struct PMSunHistory *hs = &d->shSunHist;
    double cam[3];
    for (int i = 0; i < 3; i++) cam[i] = (double)vp->camBlock[i] + (double)vp->camFrac[i];
    double now = CACurrentMediaTime();
    bool ok = hs->valid != 0;
    if (ok) {
        double dx = cam[0] - hs->cam[0], dy = cam[1] - hs->cam[1], dz = cam[2] - hs->cam[2];
        float dl = sp->light[0] * hs->light[0] + sp->light[1] * hs->light[1] + sp->light[2] * hs->light[2];
        if (!(dx * dx + dy * dy + dz * dz < 16.0 * 16.0) || !(dl > 0.99985f) || now - hs->time > 0.5 || now < hs->time
                || sp->cfg[0] != hs->cfg[0] || sp->cfg[2] != hs->cfg[2] || sp->cfg[3] != hs->cfg[3] || sp->pen[3] != hs->cfg[1]) {
            ok = false;
        }
    }
    PMSunTemporalParams tpar;
    memset(&tpar, 0, sizeof(tpar));
    memcpy(tpar.prevVP, hs->prevVP, sizeof(tpar.prevVP));
    for (int i = 0; i < 3; i++) tpar.delta[i] = (float)(cam[i] - hs->cam[i]);
    tpar.delta[3] = hs->jit[0];
    tpar.k[3] = hs->jit[1];
    tpar.k[0] = 0.15f; // about 13 frames to settle; 0.1 and 0.2 measured the same on the far terraces
    tpar.k[1] = ok ? 1.0f : 0.0f;
    tpar.k[2] = 0.02f;
    id<MTLTexture> prev = PM_OBJ(id<MTLTexture>, hs->tex[hs->cur]);
    id<MTLTexture> next = PM_OBJ(id<MTLTexture>, hs->tex[hs->cur ^ 1]);
    id<MTLRenderCommandEncoder> e = sun_open_pass(d, cb, dst, next, false, "Pure Metal sun temporal", pipe);
    if (!e) return 0;
    bind_texture(d, e, PM_STAGE_FRAGMENT, src, 0);
    bind_texture(d, e, PM_STAGE_FRAGMENT, plane, 1);
    bind_texture(d, e, PM_STAGE_FRAGMENT, prev, 2);
    bind_texture(d, e, PM_STAGE_FRAGMENT, depth, 3);
    bind_bytes(d, e, PM_STAGE_FRAGMENT, sp, sizeof(PMSunParams), 0);
    bind_bytes(d, e, PM_STAGE_FRAGMENT, &tpar, sizeof(tpar), 1);
    sun_close_pass(d, e);
    hs->cur ^= 1;
    hs->valid = 1;
    hs->frames = ok ? hs->frames + 1 : 0;
    memcpy(hs->prevVP, sp->viewProj, sizeof(hs->prevVP));
    for (int i = 0; i < 3; i++) { hs->cam[i] = cam[i]; hs->light[i] = sp->light[i]; }
    hs->cfg[0] = sp->cfg[0]; hs->cfg[1] = sp->pen[3]; hs->cfg[2] = sp->cfg[2]; hs->cfg[3] = sp->cfg[3];
    hs->time = now;
    hs->jit[0] = sp->jit[0]; hs->jit[1] = sp->jit[1];
    return 1;
}

// Phase 7: the cloud shadow lookup block of the relight (CloudShP in the sun shader): origin xy = the map's minimum corner (camera relative x, z), z = 1 / its extent,
// w = strength; dir xyz = the direction to the light the map was traced along, w = the cloud base height relative to the camera.
typedef struct { float origin[4]; float dir[4]; } PMCloudShadowLookup;
static void cloud_shadow_lookup(PMDevice *d, bool on, PMCloudShadowLookup *o) {
    memset(o, 0, sizeof(*o));
    if (!on) return;
    const PMCloudParams *c = &d->shCloud;
    o->origin[0] = c->shadow[0];
    o->origin[1] = c->shadow[1];
    o->origin[2] = c->shadow[2];
    o->origin[3] = c->shadow[3];
    o->dir[0] = c->shadowL[0];
    o->dir[1] = c->shadowL[1];
    o->dir[2] = c->shadowL[2];
    o->dir[3] = c->slab[0] - c->cam[1];
}

// Runs the sun pass (trace, one or two filter passes, relight) over the world. Same contract as pm_shaders_light_pass, and it must run right after it in the same gap:
// it reads the private light texture that pass wrote. `colorView` is loaded and stored (rgb written, alpha kept), `depthView` is read as a texture,
// `volume`/`coarse`/`height` are the voxel textures of MetalVoxels, `voxParams` a PMVoxDebugParams (camera frame, window, box table; dims.x/y must be the world size)
// and `sunParams` a PMSunParams. Returns 1 when the passes were encoded, 0 when skipped (nothing was encoded then: a failure after the first pass cannot happen,
// every refusal is decided before the first encoder opens).
PM_EXPORT int pm_shaders_sun_pass_lit(PMDevice *d, void *colorView, void *depthView, void *volume, void *coarse, void *height, const void *voxParams, int voxBytes,
                                  const void *sunParams, int sunBytes, void *colored, int x, int y, int z, int strength) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!d || !colorView || !depthView || !volume || !coarse || !height || !voxParams || !sunParams) return 0;
        if (voxBytes != (int)sizeof(PMVoxDebugParams) || sunBytes != (int)sizeof(PMSunParams)) return 0;
        id<MTLTexture> color = PM_OBJ(id<MTLTexture>, colorView);
        id<MTLTexture> depth = PM_OBJ(id<MTLTexture>, depthView);
        id<MTLTexture> vol = PM_OBJ(id<MTLTexture>, volume);
        id<MTLTexture> crs = PM_OBJ(id<MTLTexture>, coarse);
        id<MTLTexture> hgt = PM_OBJ(id<MTLTexture>, height);
        if (!temporal_depth_ok(depth.pixelFormat) || !(depth.usage & MTLTextureUsageShaderRead) || depth.storageMode == MTLStorageModeMemoryless
                || depth.sampleCount != 1 || depth.textureType != MTLTextureType2D) {
            return 0;
        }
        if (color.sampleCount != 1 || color.textureType != MTLTextureType2D || color.width != depth.width || color.height != depth.height
                || (color.pixelFormat != MTLPixelFormatRGBA8Unorm && color.pixelFormat != MTLPixelFormatRGBA16Float)
                || !(color.usage & MTLTextureUsageRenderTarget) || color.storageMode == MTLStorageModeMemoryless) {
            return 0;
        }
        if (vol.textureType != MTLTextureType3D || vol.pixelFormat != MTLPixelFormatR8Uint || vol.width != 256 || vol.height != 256 || vol.depth != 384
                || crs.textureType != MTLTextureType3D || crs.pixelFormat != MTLPixelFormatR8Uint || crs.width != 32 || crs.height != 32 || crs.depth != 48
                || hgt.textureType != MTLTextureType2D || hgt.pixelFormat != MTLPixelFormatR16Uint || hgt.width != 512 || hgt.height != 512) {
            return 0;
        }
        const PMSunParams *sp = (const PMSunParams *)sunParams;
        NSUInteger div = (NSUInteger)(sp->res[0] + 0.5f);
        if (div != 2 && div != 4) return 0;
        if (sp->dims[0] != depth.width || sp->dims[1] != depth.height || sp->dims[2] != (depth.width + div - 1) / div || sp->dims[3] != (depth.height + div - 1) / div) return 0;
        // The light texture of the light pass that just ran at this size.
        if (!d->shLight || d->shLightW != depth.width || d->shLightH != depth.height) return 0;
        id<MTLTexture> light = PM_OBJ(id<MTLTexture>, d->shLight);
        // Generic pipelines are required; the specialized ones (the game's settings: debug view 0, all flags) replace them when they build.
        int relightIdx = color.pixelFormat == MTLPixelFormatRGBA16Float ? 3 : 2;
        int tapsN = (int)(sp->pen[3] + 0.5f);
        bool gameCfg = (int)(sp->cfg[3] + 0.5f) == 0 && ((int)(sp->cfg[0] + 0.5f) & ~16) == 7;
        int traceSpec = ((int)(sp->cfg[0] + 0.5f) & 8) != 0 ? 3 : 0; // flag 8 (debug only) needs the debug trace
        id<MTLRenderPipelineState> trace = ensure_sun_pipeline(d, 0, traceSpec);
        id<MTLRenderPipelineState> filter = ensure_sun_pipeline(d, 1, 0);
        id<MTLRenderPipelineState> relight = ensure_sun_pipeline(d, relightIdx, 0);
        d->shSunSpecUsed = 0;
        if (filter && (tapsN == 12 || tapsN == 16)) { id<MTLRenderPipelineState> t = ensure_sun_pipeline(d, 1, tapsN == 12 ? 1 : 2); if (t) { filter = t; d->shSunSpecUsed |= 1; } }
        id<MTLRenderPipelineState> relightAo = relight; // with AO on (chosen after the AO passes: a failed AO pass turns AO off for the frame)
        // Phase 7: with this frame's cloud shadow map the specialized relight multiplies the direct light by it (spec 5 and 6); the game's settings only.
        bool cloudSh = gameCfg && d->shCloudShadowReady && d->shCloudShadowMap;
        if (relight && gameCfg) {
            id<MTLRenderPipelineState> t = ensure_sun_pipeline(d, relightIdx, cloudSh ? 5 : 1);
            id<MTLRenderPipelineState> ta = ensure_sun_pipeline(d, relightIdx, cloudSh ? 6 : 2);
            if (t && ta) { relight = t; relightAo = ta; d->shSunSpecUsed |= cloudSh ? 6 : 2; }
            else cloudSh = false;
        } else {
            cloudSh = false;
        }
        if (!trace || !filter || !relight || !ensure_sun_targets(d, depth.width, depth.height, div)) return 0;
        id<MTLTexture> ta = PM_OBJ(id<MTLTexture>, d->shSunT0);
        id<MTLTexture> tb = PM_OBJ(id<MTLTexture>, d->shSunT1);
        id<MTLTexture> tp = PM_OBJ(id<MTLTexture>, d->shSunD);
        uint32_t passes = sp->cfg[2] >= 1.5f ? 2 : 1;
        // Phase 5 AO (Medium and High; mode in res[3]): decided here, before the first encoder, like every refusal of the sun pass. A failure turns AO off for the
        // frame only; the sun pass runs on.
        int aoMode = sp->res[3] >= 1.5f ? 2 : (sp->res[3] >= 0.5f ? 1 : 0);
        PMAoParams ap;
        memset(&ap, 0, sizeof(ap));
        bool aoOn = aoMode != 0 && ((int)sp->cfg[0] & 4) != 0;
        id<MTLRenderPipelineState> aoTrace = nil, aoPipe = nil, aoBlur = nil;
        // AO always runs on the quarter grid: with the sun on the quarter grid too (Medium) the trace writes the AO downsample, otherwise (High, Ultra: sun on half
        // resolution) a separate downsample pass does.
        NSUInteger aoDiv = div < 4 ? 4 : div;
        bool aoOwnDown = aoDiv != div;
        if (aoOn) {
            aoTrace = ensure_sun_pipeline(d, aoOwnDown ? 8 : 4, traceSpec);
            aoPipe = ensure_sun_pipeline(d, 5, 0);
            aoBlur = ensure_sun_pipeline(d, 6, 0);
            aoOn = aoTrace && aoPipe && aoBlur && ensure_ao_targets(d, depth.width, depth.height, aoDiv)
                && ao_params(sp, aoMode, aoDiv, (depth.width + aoDiv - 1) / aoDiv, (depth.height + aoDiv - 1) / aoDiv, &ap);
        } else if (aoMode == 0 && (d->shAoZ || d->shAoFailW)) {
            ao_release_textures(d); // AO turned off while the sun stays on
        }
        double begin = CACurrentMediaTime();
        end_blit(d);
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return 0;
        // 1. trace (half or quarter resolution) into A; with AO also the AO downsample (nearest depth of four and its class)
        id<MTLTexture> aoZ = aoOn ? PM_OBJ(id<MTLTexture>, d->shAoZ) : nil;
        id<MTLTexture> aoF = aoOn ? PM_OBJ(id<MTLTexture>, d->shAoF) : nil;
        {
            bool fused = aoOn && !aoOwnDown;
            id<MTLRenderCommandEncoder> e = sun_open_pass4(d, cb, ta, tp, fused ? aoZ : nil, fused ? aoF : nil, false, "Pure Metal sun trace", fused ? aoTrace : trace);
            if (!e) return 0;
            bind_texture(d, e, PM_STAGE_FRAGMENT, depth, 0);
            bind_texture(d, e, PM_STAGE_FRAGMENT, light, 1);
            bind_texture(d, e, PM_STAGE_FRAGMENT, vol, 2);
            bind_texture(d, e, PM_STAGE_FRAGMENT, crs, 3);
            bind_texture(d, e, PM_STAGE_FRAGMENT, hgt, 4);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, voxParams, sizeof(PMVoxDebugParams), 0);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, sunParams, sizeof(PMSunParams), 1);
            sun_close_pass(d, e);
        }
        if (aoOn && aoOwnDown) {
            id<MTLRenderCommandEncoder> e = sun_open_pass4(d, cb, aoZ, aoF, nil, nil, false, "Pure Metal ao downsample", aoTrace);
            if (e) {
                uint32_t D = (uint32_t)aoDiv;
                bind_texture(d, e, PM_STAGE_FRAGMENT, depth, 0);
                bind_texture(d, e, PM_STAGE_FRAGMENT, light, 1);
                bind_texture(d, e, PM_STAGE_FRAGMENT, vol, 2);
                bind_bytes(d, e, PM_STAGE_FRAGMENT, voxParams, sizeof(PMVoxDebugParams), 0);
                bind_bytes(d, e, PM_STAGE_FRAGMENT, sunParams, sizeof(PMSunParams), 1);
                bind_bytes(d, e, PM_STAGE_FRAGMENT, &D, sizeof(D), 2);
                sun_close_pass(d, e);
            } else {
                aoOn = false;
            }
        }
        // 2. contact hardening filter: A -> B, and for two passes B -> A. `result` is the texture the relight reads.
        id<MTLTexture> result = ta;
        for (uint32_t pass = 0; pass < passes; pass++) {
            id<MTLTexture> src = pass == 0 ? ta : tb;
            id<MTLTexture> dstT = pass == 0 ? tb : ta;
            id<MTLRenderCommandEncoder> e = sun_open_pass(d, cb, dstT, nil, false, pass == 0 ? "Pure Metal sun filter" : "Pure Metal sun filter 2", filter);
            if (!e) break; // the trace is encoded and `result` still holds an unfiltered (valid) map
            bind_texture(d, e, PM_STAGE_FRAGMENT, src, 0);
            bind_texture(d, e, PM_STAGE_FRAGMENT, tp, 1);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, sunParams, sizeof(PMSunParams), 0);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, &pass, sizeof(pass), 1);
            sun_close_pass(d, e);
            result = dstT;
        }
        // 2b. temporal: the filtered visibility blended with its reprojected history into the free target (`result` then points there), the history ping-pong
        // updated. Without a usable history (first frame, size, settings, sun or camera jump) the texels pass through unchanged and the history restarts.
        if (!d->shSunTemporalOff && ((int)(sp->cfg[0] + 0.5f) & 1) != 0) {
            id<MTLRenderPipelineState> tpipe = ensure_sun_pipeline(d, 9, 0);
            if (tpipe && sun_temporal_encode(d, cb, tpipe, result, result == ta ? tb : ta, tp, depth, sp, (const PMVoxDebugParams *)voxParams)) {
                result = result == ta ? tb : ta;
            }
        }
        // 3. AO on the sun texel grid: GTAO, 3x3 blur. `aoResult` is what the relight reads.
        id<MTLTexture> aoResult = nil;
        if (aoOn) {
            id<MTLTexture> aoA = PM_OBJ(id<MTLTexture>, d->shAoA);
            id<MTLTexture> aoB = PM_OBJ(id<MTLTexture>, d->shAoB);
            id<MTLRenderCommandEncoder> e = sun_open_pass(d, cb, aoA, nil, false, "Pure Metal ao", aoPipe);
            if (e) {
                bind_texture(d, e, PM_STAGE_FRAGMENT, aoZ, 0);
                bind_texture(d, e, PM_STAGE_FRAGMENT, aoF, 1);
                bind_bytes(d, e, PM_STAGE_FRAGMENT, &ap, sizeof(ap), 2);
                sun_close_pass(d, e);
                aoResult = aoA;
                e = sun_open_pass(d, cb, aoB, nil, false, "Pure Metal ao blur", aoBlur);
                if (e) { // without it the unblurred AO is still valid
                    bind_texture(d, e, PM_STAGE_FRAGMENT, aoA, 0);
                    bind_texture(d, e, PM_STAGE_FRAGMENT, aoZ, 1);
                    bind_bytes(d, e, PM_STAGE_FRAGMENT, &ap, sizeof(ap), 2);
                    sun_close_pass(d, e);
                    aoResult = aoB;
                }
            }
            if (!aoResult) aoOn = false;
        }
        if (!aoOn) memset(&ap, 0, sizeof(ap)); // the relight then reads AO 1 everywhere (its textures are placeholders below)
        // 1/36 of the pixels on High, 1/16 on Ultra. Never sample stale rain data
        // if the renderer supplies a render-only target or the optional pass fails.
        id<MTLTexture> rainMap = nil;
        PMSunParams dry;
        if (sp->jit[2] > 0.0f) {
            if (sp->hMin[1] && (color.usage & MTLTextureUsageShaderRead) && sp->cfg[3] == 0.0f) {
                NSUInteger stride = tapsN > 14 ? 4 : 6;
                NSUInteger rw = (depth.width + stride - 1) / stride, rh = (depth.height + stride - 1) / stride;
                id<MTLTexture> rt = PM_OBJ(id<MTLTexture>, d->shRain);
                if (!rt || rt.width != rw || rt.height != rh) {
                    rt = sun_target(d, MTLPixelFormatRGBA8Unorm, rw, rh, @"Pure Metal wet ground");
                    pm_release(d->shRain);
                    d->shRain = pm_retain(rt);
                }
                id<MTLRenderPipelineState> pipe = ensure_sun_pipeline(d, 7, 0);
                id<MTLRenderCommandEncoder> e = pipe && rt ? sun_open_pass(d, cb, rt, nil, false, "Pure Metal wet ground", pipe) : nil;
                if (e) {
                    bind_texture(d, e, PM_STAGE_FRAGMENT, depth, 0);
                    bind_texture(d, e, PM_STAGE_FRAGMENT, light, 1);
                    bind_texture(d, e, PM_STAGE_FRAGMENT, color, 2);
                    bind_texture(d, e, PM_STAGE_FRAGMENT, vol, 3);
                    bind_texture(d, e, PM_STAGE_FRAGMENT, hgt, 4);
                    bind_bytes(d, e, PM_STAGE_FRAGMENT, voxParams, sizeof(PMVoxDebugParams), 0);
                    bind_bytes(d, e, PM_STAGE_FRAGMENT, sp, sizeof(PMSunParams), 1);
                    sun_close_pass(d, e);
                    rainMap = rt;
                }
            }
            if (!rainMap) {
                dry = *sp;
                dry.jit[2] = 0.0f;
                sunParams = &dry;
            }
        }
        // 4. relight (full resolution, rgb only)
        {
            id<MTLRenderCommandEncoder> e = sun_open_pass(d, cb, color, nil, true, "Pure Metal sun relight", aoOn ? relightAo : relight);
            if (!e) return 1;
            id<MTLTexture> grid = PM_OBJ(id<MTLTexture>, colored);
            int32_t origin[4] = {x, y, z, grid && div == 2 && strength > 0 && strength <= 100 ? strength : 0};
            bind_texture(d, e, PM_STAGE_FRAGMENT, grid ?: tp, 10);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, origin, sizeof(origin), 4);
            bind_texture(d, e, PM_STAGE_FRAGMENT, rainMap ?: tp, 4);
            bind_texture(d, e, PM_STAGE_FRAGMENT, aoOn ? aoZ : depth, 7);
            bind_texture(d, e, PM_STAGE_FRAGMENT, aoOn ? aoResult : light, 8);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, &ap, sizeof(ap), 2);
            // Phase 7: the cloud shadow map and its lookup block (placeholders the pipeline does not read when the map is off this frame).
            PMCloudShadowLookup csl;
            cloud_shadow_lookup(d, cloudSh, &csl);
            bind_texture(d, e, PM_STAGE_FRAGMENT, cloudSh ? PM_OBJ(id<MTLTexture>, d->shCloudShadowMap) : depth, 9);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, &csl, sizeof(csl), 3);
            bind_texture(d, e, PM_STAGE_FRAGMENT, depth, 0);
            bind_texture(d, e, PM_STAGE_FRAGMENT, light, 1);
            bind_texture(d, e, PM_STAGE_FRAGMENT, vol, 5);
            bind_texture(d, e, PM_STAGE_FRAGMENT, result, 2);
            bind_texture(d, e, PM_STAGE_FRAGMENT, tp, 3);
            bind_texture(d, e, PM_STAGE_FRAGMENT, hgt, 6);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, voxParams, sizeof(PMVoxDebugParams), 0);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, sunParams, sizeof(PMSunParams), 1);
            sun_close_pass(d, e);
        }
        // Debug mode only (device labels on): one line per second, never per frame.
        if (d->debugLabels) {
            d->shSunPasses++;
            d->shSunEncodeNs += (uint64_t)((CACurrentMediaTime() - begin) * 1e9);
            uint64_t nowMs = (uint64_t)(CACurrentMediaTime() * 1000.0);
            if (nowMs - d->shSunLoggedMs >= 1000) {
                if (d->shSunLoggedMs) {
                    NSLog(@"Pure Metal shaders sun: %llu sun passes, %.3f ms CPU encode each (%lux%lu, shadow texels %lux%lu)", (unsigned long long)d->shSunPasses,
                          (double)d->shSunEncodeNs / 1e6 / (double)d->shSunPasses, (unsigned long)depth.width, (unsigned long)depth.height,
                          (unsigned long)d->shSunW, (unsigned long)d->shSunH);
                }
                d->shSunLoggedMs = nowMs;
                d->shSunPasses = 0;
                d->shSunEncodeNs = 0;
            }
        }
        return 1;
    }
}

PM_EXPORT int pm_shaders_sun_pass(PMDevice *d, void *colorView, void *depthView, void *volume, void *coarse, void *height, const void *voxParams, int voxBytes,
                                  const void *sunParams, int sunBytes) {
    return pm_shaders_sun_pass_lit(d, colorView, depthView, volume, coarse, height, voxParams, voxBytes, sunParams, sunBytes, NULL, 0, 0, 0, 0);
}

// ---------------------------------------------------------------------------------------------------------------
// Shaders phase 7: volumetric clouds and cloud shadows (Medium and High). See docs/SHADERS.md "Phase 7 as built".
// Passes, all fullscreen fragment passes on the frame's command buffer (Metal 3 and Metal 4 alike):
//   cloud shadow (256^2 R16F, before the sun relight, which multiplies its direct light by it), clouds (the trace at reduced resolution, unjittered),
//   clouds temporal (history reprojected with the cloud hit position plus wind, Catmull-Rom, neighborhood clamp), cloud upsample (depth aware, composited over
//   the world color: color x transmittance + radiance).
// Noise: a tileable Perlin-Worley shape volume (64^3), a Worley detail volume (32^3) and a weather map (128^2), built once on a worker (CPU only) and uploaded on
// the render thread. The shape and the weather map are equalized (histogram spread) so the shape value under trilinear filtering is uniform: the cloud
// coverage at a point is then exactly the local weather value (tools/test_shaders_clouds.m measures it).

typedef struct PMCloudNoise {
    _Atomic int state;    // 1 running, 2 done, 3 failed
    _Atomic int refs;     // 2 at the start: the worker and the device each drop one when done with it; the last one frees the job
    uint16_t *shape;      // 64^3, x fastest, then z (texture y), then height (texture z)
    uint8_t *detail;      // 32^3
    uint16_t *weather;    // 128^2
} PMCloudNoise;

#define PM_CLOUD_SHAPE 64
#define PM_CLOUD_DETAIL 32
#define PM_CLOUD_WEATHER 128
#define PM_CLOUD_SHADOW 256

static uint32_t cn_hash(uint32_t x) {
    x ^= x >> 16; x *= 0x7feb352du; x ^= x >> 15; x *= 0x846ca68bu; x ^= x >> 16;
    return x;
}
static uint32_t cn_hash3(int x, int y, int z, uint32_t seed) {
    return cn_hash((uint32_t)x * 0x8da6b343u ^ (uint32_t)y * 0xd8163841u ^ (uint32_t)z * 0xcb1ab31fu ^ seed * 0x9e3779b9u);
}
static float cn_unit(uint32_t h) { return (float)(h >> 8) * (1.0f / 16777216.0f); }
static int cn_wrap(int i, int n) { int r = i % n; return r < 0 ? r + n : r; }

// Tileable Worley F1 (cells per tile n) at a point of the unit tile, normalized so one cell is 1 (clamped).
static float cn_worley3(float x, float y, float z, int n, uint32_t seed) {
    float px = x * n, py = y * n, pz = z * n;
    int cx = (int)floorf(px), cy = (int)floorf(py), cz = (int)floorf(pz);
    float best = 9.0f;
    for (int k = -1; k <= 1; k++) for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) {
        int gx = cx + i, gy = cy + j, gz = cz + k;
        uint32_t h = cn_hash3(cn_wrap(gx, n), cn_wrap(gy, n), cn_wrap(gz, n), seed);
        float fx = gx + cn_unit(h), fy = gy + cn_unit(cn_hash(h ^ 0x68bc21ebu)), fz = gz + cn_unit(cn_hash(h ^ 0x02e5be93u));
        float dx = fx - px, dy = fy - py, dz = fz - pz;
        float dd = dx * dx + dy * dy + dz * dz;
        if (dd < best) best = dd;
    }
    float r = sqrtf(best);
    return r > 1.0f ? 1.0f : r;
}

static float cn_fade(float t) { return t * t * t * (t * (t * 6.0f - 15.0f) + 10.0f); }
static float cn_grad3(uint32_t h, float x, float y, float z) {
    switch (h % 12u) {
        case 0: return x + y; case 1: return -x + y; case 2: return x - y; case 3: return -x - y;
        case 4: return x + z; case 5: return -x + z; case 6: return x - z; case 7: return -x - z;
        case 8: return y + z; case 9: return -y + z; case 10: return y - z; default: return -y - z;
    }
}
// Tileable gradient noise with period n over the unit tile, about -1..1.
static float cn_perlin3(float x, float y, float z, int n, uint32_t seed) {
    float px = x * n, py = y * n, pz = z * n;
    int ix = (int)floorf(px), iy = (int)floorf(py), iz = (int)floorf(pz);
    float fx = px - ix, fy = py - iy, fz = pz - iz;
    float u = cn_fade(fx), v = cn_fade(fy), w = cn_fade(fz);
    float c[8];
    for (int k = 0; k < 2; k++) for (int j = 0; j < 2; j++) for (int i = 0; i < 2; i++) {
        uint32_t h = cn_hash3(cn_wrap(ix + i, n), cn_wrap(iy + j, n), cn_wrap(iz + k, n), seed);
        c[k * 4 + j * 2 + i] = cn_grad3(h, fx - i, fy - j, fz - k);
    }
    float x00 = c[0] + (c[1] - c[0]) * u, x10 = c[2] + (c[3] - c[2]) * u, x01 = c[4] + (c[5] - c[4]) * u, x11 = c[6] + (c[7] - c[6]) * u;
    float y0 = x00 + (x10 - x00) * v, y1 = x01 + (x11 - x01) * v;
    return y0 + (y1 - y0) * w;
}

static int cn_cmp_float(const void *a, const void *b) {
    float x = *(const float *)a, y = *(const float *)b;
    return x < y ? -1 : (x > y ? 1 : 0);
}
typedef struct { float v; uint32_t i; } CnRank;
static int cn_cmp_rank(const void *a, const void *b) {
    const CnRank *x = a, *y = b;
    if (x->v < y->v) return -1;
    if (x->v > y->v) return 1;
    return x->i < y->i ? -1 : (x->i > y->i ? 1 : 0);
}
// Rank equalization: the n values become (rank + 0.5) / n.
static int cn_equalize(float *v, size_t n) {
    CnRank *r = malloc(n * sizeof(CnRank));
    if (!r) return 0;
    for (size_t i = 0; i < n; i++) { r[i].v = v[i]; r[i].i = (uint32_t)i; }
    qsort(r, n, sizeof(CnRank), cn_cmp_rank);
    for (size_t i = 0; i < n; i++) v[r[i].i] = ((float)i + 0.5f) / (float)n;
    free(r);
    return 1;
}
// Equalizes the values seen through filtering: samples m filtered points (trilinear, wrapped; dims 3 or 2), sorts them, and maps every texel value through
// that empirical distribution, twice. The filtered value of the result is then close to uniform (the coverage test checks it on the GPU).
static int cn_equalize_filtered(float *v, int size, int dims, size_t m) {
    float *smp = malloc(m * sizeof(float));
    if (!smp) return 0;
    for (int iter = 0; iter < 2; iter++) {
        uint32_t st = 0x1234567u + (uint32_t)iter * 977u;
        for (size_t s = 0; s < m; s++) {
            float c[3];
            for (int a = 0; a < 3; a++) { st = st * 1664525u + 1013904223u; c[a] = (float)(st >> 8) * (1.0f / 16777216.0f) * size - 0.5f; }
            int x0 = (int)floorf(c[0]), y0 = (int)floorf(c[1]), z0 = dims == 3 ? (int)floorf(c[2]) : 0;
            float fx = c[0] - x0, fy = c[1] - y0, fz = dims == 3 ? c[2] - z0 : 0.0f;
            float acc = 0.0f;
            for (int k = 0; k < (dims == 3 ? 2 : 1); k++) for (int j = 0; j < 2; j++) for (int i = 0; i < 2; i++) {
                size_t idx = (size_t)cn_wrap(x0 + i, size) + (size_t)cn_wrap(y0 + j, size) * size + (dims == 3 ? (size_t)cn_wrap(z0 + k, size) * size * size : 0);
                float w = (i ? fx : 1.0f - fx) * (j ? fy : 1.0f - fy) * (dims == 3 ? (k ? fz : 1.0f - fz) : 1.0f);
                acc += w * v[idx];
            }
            smp[s] = acc;
        }
        qsort(smp, m, sizeof(float), cn_cmp_float);
        size_t n = dims == 3 ? (size_t)size * size * size : (size_t)size * size;
        for (size_t i = 0; i < n; i++) {
            size_t lo = 0, hi = m;
            while (lo < hi) { size_t mid = (lo + hi) / 2; if (smp[mid] <= v[i]) lo = mid + 1; else hi = mid; }
            v[i] = ((float)lo + 0.5f) / (float)(m + 1);
        }
    }
    free(smp);
    return 1;
}

static uint16_t cn_u16(float v) { float c = v < 0.0f ? 0.0f : (v > 1.0f ? 1.0f : v); return (uint16_t)(c * 65535.0f + 0.5f); }

// Builds the three noise textures (deterministic: fixed seeds). CPU only; runs on a worker.
static int cloud_noise_build(PMCloudNoise *job) {
    const int S = PM_CLOUD_SHAPE, D = PM_CLOUD_DETAIL, W = PM_CLOUD_WEATHER;
    size_t ns = (size_t)S * S * S;
    float *f = malloc(ns * sizeof(float));
    job->shape = malloc(ns * sizeof(uint16_t));
    job->detail = malloc((size_t)D * D * D);
    job->weather = malloc((size_t)W * W * sizeof(uint16_t));
    if (!f || !job->shape || !job->detail || !job->weather) { free(f); return 0; }
    // Shape: Perlin-Worley (gradient fbm carved by inverted Worley fbm), billowy cells of about a quarter tile.
    for (int z = 0; z < S; z++) for (int y = 0; y < S; y++) for (int x = 0; x < S; x++) {
        float px = (x + 0.5f) / S, py = (y + 0.5f) / S, pz = (z + 0.5f) / S;
        float p = 0.5f * cn_perlin3(px, py, pz, 4, 11u) + 0.25f * cn_perlin3(px, py, pz, 8, 12u) + 0.125f * cn_perlin3(px, py, pz, 16, 13u);
        p = p * 0.75f + 0.5f;
        float w = 0.625f * (1.0f - cn_worley3(px, py, pz, 4, 21u)) + 0.25f * (1.0f - cn_worley3(px, py, pz, 8, 22u))
            + 0.125f * (1.0f - cn_worley3(px, py, pz, 16, 23u));
        float pw = (p - (w - 1.0f)) / (2.0f - w); // remap(p, w - 1, 1, 0, 1)
        f[(size_t)z * S * S + (size_t)y * S + x] = 0.55f * pw + 0.45f * w;
    }
    // Every horizontal slice is equalized on its own (bilinear): the clouds at one height see one thin range of z, and a 3D histogram leaves the slices
    // uneven (thin coverage came out at half the weather value). Neighbouring slices are strongly correlated, so their trilinear blend stays close to uniform.
    for (int z = 0; z < S; z++)
        if (!cn_equalize(f + (size_t)z * S * S, (size_t)S * S) || !cn_equalize_filtered(f + (size_t)z * S * S, S, 2, (size_t)1 << 16)) { free(f); return 0; }
    for (size_t i = 0; i < ns; i++) job->shape[i] = cn_u16(f[i]);
    // Detail: inverted Worley fbm (erodes the edges).
    for (int z = 0; z < D; z++) for (int y = 0; y < D; y++) for (int x = 0; x < D; x++) {
        float px = (x + 0.5f) / D, py = (y + 0.5f) / D, pz = (z + 0.5f) / D;
        float w = 0.625f * (1.0f - cn_worley3(px, py, pz, 4, 31u)) + 0.25f * (1.0f - cn_worley3(px, py, pz, 8, 32u))
            + 0.125f * (1.0f - cn_worley3(px, py, pz, 16, 33u));
        float c = w < 0.0f ? 0.0f : (w > 1.0f ? 1.0f : w);
        job->detail[(size_t)z * D * D + (size_t)y * D + x] = (uint8_t)(c * 255.0f + 0.5f);
    }
    // Weather: 2D gradient fbm (one slice of the 3D noise), equalized like the shape.
    size_t nw = (size_t)W * W;
    for (int y = 0; y < W; y++) for (int x = 0; x < W; x++) {
        float px = (x + 0.5f) / W, py = (y + 0.5f) / W;
        float p = 0.5f * cn_perlin3(px, py, 0.5f, 4, 41u) + 0.25f * cn_perlin3(px, py, 0.5f, 8, 42u) + 0.125f * cn_perlin3(px, py, 0.5f, 16, 43u)
            + 0.0625f * cn_perlin3(px, py, 0.5f, 32, 44u);
        f[(size_t)y * W + x] = p;
    }
    if (!cn_equalize(f, nw) || !cn_equalize_filtered(f, W, 2, (size_t)1 << 19)) { free(f); return 0; }
    for (size_t i = 0; i < nw; i++) job->weather[i] = cn_u16(f[i]);
    free(f);
    return 1;
}

static void cloud_noise_free(PMCloudNoise *job) {
    if (!job) return;
    free(job->shape); free(job->detail); free(job->weather);
    free(job);
}
// Drops one owner of the job (the worker when it finished, the device when it uploaded or released it); the last one frees it.
static void cloud_noise_drop(PMCloudNoise *job) {
    if (job && atomic_fetch_sub(&job->refs, 1) == 1) cloud_noise_free(job);
}

static void cloud_release_targets(PMDevice *d) {
    pm_release(d->shCloudTraceC); pm_release(d->shCloudTraceD);
    pm_release(d->shCloudHistC[0]); pm_release(d->shCloudHistC[1]);
    pm_release(d->shCloudHistD[0]); pm_release(d->shCloudHistD[1]);
    d->shCloudTraceC = d->shCloudTraceD = d->shCloudHistC[0] = d->shCloudHistC[1] = d->shCloudHistD[0] = d->shCloudHistD[1] = NULL;
    d->shCloudW = d->shCloudH = 0;
    d->shCloudHistValid = 0;
}

static void cloud_release_all(PMDevice *d) {
    cloud_release_targets(d);
    pm_release(d->shCloudShadowMap);
    pm_release(d->shCloudShape); pm_release(d->shCloudDetail); pm_release(d->shCloudWeather);
    d->shCloudShadowMap = d->shCloudShape = d->shCloudDetail = d->shCloudWeather = NULL;
    if (d->shCloudJob) {
        PMCloudNoise *job = d->shCloudJob;
        d->shCloudJob = NULL;
        cloud_noise_drop(job);
    }
    d->shCloudFailW = d->shCloudFailH = 0;
    d->shCloudValid = d->shCloudShadowReady = 0;
}

// 1 when the noise textures exist or are about to be uploaded by the next cloud pass (the job finished); starts the job on first use. Never encodes anything.
PM_EXPORT int pm_shaders_clouds_ready(PMDevice *d) {
    if (!d || d->shCloudNoiseFailed) return 0;
    if (d->shCloudShape) return 1;
    if (!d->shCloudJob) {
        PMCloudNoise *job = calloc(1, sizeof(PMCloudNoise));
        if (!job) { d->shCloudNoiseFailed = 1; return 0; }
        atomic_store(&job->state, 1);
        atomic_store(&job->refs, 2);
        d->shCloudJob = job;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            int ok = cloud_noise_build(job);
            atomic_store(&job->state, ok ? 2 : 3);
            cloud_noise_drop(job);
        });
        return 0;
    }
    int st = atomic_load(&d->shCloudJob->state);
    if (st == 3) {
        d->shCloudNoiseFailed = 1;
        NSLog(@"Pure Metal: the cloud noise could not be built; the volumetric clouds stay off");
        return 0;
    }
    return st == 2;
}

static id<MTLTexture> cloud_noise_texture(PMDevice *d, MTLPixelFormat pf, int size, bool volume, NSString *label) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor new];
    desc.textureType = volume ? MTLTextureType3D : MTLTextureType2D;
    desc.pixelFormat = pf;
    desc.width = (NSUInteger)size;
    desc.height = (NSUInteger)size;
    desc.depth = volume ? (NSUInteger)size : 1;
    desc.mipmapLevelCount = 1;
    desc.storageMode = MTLStorageModePrivate;
    desc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> t = [DEV_MTL(d) newTextureWithDescriptor:desc];
    t.label = label;
    return t;
}

// Uploads the finished noise (render thread, on the frame's blit encoder; the staging buffer is released after encoding: the command buffer keeps it on Metal 3,
// pm_release defers it on Metal 4). 1 when the textures exist afterwards.
static int cloud_noise_upload(PMDevice *d) {
    if (d->shCloudShape) return 1;
    if (!d->shCloudJob || atomic_load(&d->shCloudJob->state) != 2) return 0;
    PMCloudNoise *job = d->shCloudJob;
    const size_t S = PM_CLOUD_SHAPE, D = PM_CLOUD_DETAIL, W = PM_CLOUD_WEATHER;
    size_t bs = S * S * S * 2, bd = D * D * D, bw = W * W * 2;
    id<MTLBuffer> staging = [DEV_MTL(d) newBufferWithLength:bs + bd + bw options:MTLResourceStorageModeShared];
    id<MTLTexture> ts = cloud_noise_texture(d, MTLPixelFormatR16Unorm, (int)S, true, @"Pure Metal cloud shape");
    id<MTLTexture> td = cloud_noise_texture(d, MTLPixelFormatR8Unorm, (int)D, true, @"Pure Metal cloud detail");
    id<MTLTexture> tw = cloud_noise_texture(d, MTLPixelFormatR16Unorm, (int)W, false, @"Pure Metal cloud weather");
    if (!staging || !ts || !td || !tw) {
        d->shCloudNoiseFailed = 1;
        NSLog(@"Pure Metal: could not allocate the cloud noise textures; the volumetric clouds stay off");
        return 0;
    }
    uint8_t *dst = staging.contents;
    memcpy(dst, job->shape, bs);
    memcpy(dst + bs, job->detail, bd);
    memcpy(dst + bs + bd, job->weather, bw);
    void *hb = pm_retain(staging), *hs = pm_retain(ts), *hd = pm_retain(td), *hw = pm_retain(tw);
    id<MTLBlitCommandEncoder> blit = blit_encoder(d, 1);
    if (!blit) {
        pm_release(hb); pm_release(hs); pm_release(hd); pm_release(hw);
        return 0;
    }
    PM_IF_M4(d) m4_blit_deps(d, &d->blitHaz, (id<MTL4ComputeCommandEncoder>)blit, hb, tex_key_ptr(hs), true);
    [blit copyFromBuffer:staging sourceOffset:0 sourceBytesPerRow:S * 2 sourceBytesPerImage:S * S * 2 sourceSize:MTLSizeMake(S, S, S)
               toTexture:ts destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    PM_IF_M4(d) m4_blit_deps(d, &d->blitHaz, (id<MTL4ComputeCommandEncoder>)blit, hb, tex_key_ptr(hd), true);
    [blit copyFromBuffer:staging sourceOffset:bs sourceBytesPerRow:D sourceBytesPerImage:D * D sourceSize:MTLSizeMake(D, D, D)
               toTexture:td destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    PM_IF_M4(d) m4_blit_deps(d, &d->blitHaz, (id<MTL4ComputeCommandEncoder>)blit, hb, tex_key_ptr(hw), true);
    [blit copyFromBuffer:staging sourceOffset:bs + bd sourceBytesPerRow:W * 2 sourceBytesPerImage:W * W * 2 sourceSize:MTLSizeMake(W, W, 1)
               toTexture:tw destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    end_blit(d);
    pm_release(hb);
    d->shCloudShape = hs;
    d->shCloudDetail = hd;
    d->shCloudWeather = hw;
    d->shCloudJob = NULL;
    cloud_noise_drop(job);
    return 1;
}

// The cloud shader. Library source: the metal header, PM_SKY_FN (the phase 6 sky: cloud ambient and the horizon band) and this. Compiled with fast math like the
// sun library; NaN and infinity are caught on the integer bits (cl_fin), never with isfinite.
// CloudP mirrors PMCloudParams: unjittered inverse view-projection, its forward matrix, the previous frame's; then
//   cam (x, z: camera position modulo the noise period 8192, y: camera height), slab (cloud base, thickness, planet radius, maximum march distance),
//   cov (coverage, weather spread, extinction per block at density 1, detail strength), wind (xy: offset modulo the period, zw: movement since the previous frame),
//   delta (camera movement since the previous frame, w: 1 resets the history), light (direction to the cloud light, w: powder strength),
//   lightCol (light color x intensity, w: ambient scale), phase (forward g, forward, silver lining and back lobe weights), march (step cap, maximum steps,
//   light steps, frame offset), size (trace size, full size), shadow (map origin x z relative to the camera, 1 / extent, strength), shadowL (direction of the
//   map, steps), haze (render fog end, 1 / haze distance, light march length, debug view), scales (shape per block horizontal and vertical, detail and weather
//   per block), misc (history weight of the new frame, ambient at the base, multiple scattering strength, back lobe g).
static NSString *const SHADERS_CLOUD_SHADER = PM_MSL(
struct CloudP {
    float4x4 invVP; float4x4 vp; float4x4 prevVP;
    float4 cam; float4 slab; float4 cov; float4 wind; float4 delta; float4 light; float4 lightCol; float4 phase; float4 march; float4 size;
    float4 shadow; float4 shadowL; float4 haze; float4 scales; float4 misc;
};
struct ClFrame {
    uint4 fr;          // xy: 2x2 interleave offset, z: nlFull, w: nlHalf
    float4 ambTop;     // xyz: ambient top, w: ms norm
    float4 ambBot;     // xyz: ambient bottom, w: 1 / slab.y
    float4 sphere;     // x: oy = cam.y + slab.z, y: dSafeHist, z: zSafe, w: 0.51 / slab.z
    float4 camC;       // xyz: camera center C, w: oy * oy
    float4 ltFull[16]; // x: tm, y: dl, z: ramp, w: 0
    float4 ltHalf[8];  // x: tm, y: dl, z: ramp, w: 0
};
struct ClV { float4 pos [[position]]; };
struct ClRayV { float4 pos [[position]]; float4 a [[center_no_perspective]]; float4 b [[center_no_perspective]]; };
constant bool fc_cl_dbg0 [[function_constant(30)]];
constant uint fc_cl_nl [[function_constant(31)]];
vertex ClV pm_cl_vs(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    ClV o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;
}
vertex ClRayV pm_cl_up_vs(uint vid [[vertex_id]], constant PMSky &k [[buffer(1)]]) {
    float2 q = float2((vid << 1) & 2, vid & 2);
    ClRayV o; o.pos = float4(q * 2.0 - 1.0, 0.0, 1.0);
    float2 ndc = float2(o.pos.x, -o.pos.y);
    o.a = k.invViewProj * float4(ndc, 0.0, 1.0); o.b = k.invViewProj * float4(ndc, 0.5, 1.0);
    return o;
}
constexpr sampler cl_rep(coord::normalized, address::repeat, filter::linear);
constexpr sampler cl_clamp(coord::normalized, address::clamp_to_edge, filter::linear);
bool cl_fin(float x) { return (as_type<uint>(x) & 0x7f800000u) != 0x7f800000u; }
bool cl_fin4(float4 v) { return all((as_type<uint4>(v) & 0x7f800000u) != 0x7f800000u); }
float cl_hash(uint2 p, uint f) {
    uint h = p.x * 1664525u + p.y * 22695477u + f * 2654435761u;
    h ^= h >> 16; h *= 0x7feb352du; h ^= h >> 15; h *= 0x846ca68bu; h ^= h >> 16;
    return float(h >> 8) * (1.0 / 16777216.0);
}
// Henyey-Greenstein relative to the isotropic phase (1 everywhere for g 0).
float cl_hg(float c, float g) { float d = max(1.0 + g * g - 2.0 * g * c, 1e-4); return (1.0 - g * g) * rsqrt(d * d * d); }
float3 cl_ray(constant CloudP &c, float4x4 inv, float2 ndc) {
    float4 a = inv * float4(ndc, 1.0, 1.0);
    float4 b = inv * float4(ndc, 0.5, 1.0);
    float3 d = (b.xyz * a.w - a.xyz * b.w) * sign(a.w * b.w);
    return d * rsqrt(max(dot(d, d), 1e-30));
}
// Height above the camera-centered planet (the slab curves down with the distance, so it reaches the horizon).
float cl_alt(constant CloudP &c, float3 p) { float3 q = float3(p.x, p.y + c.cam.y + c.slab.z, p.z); return length(q) - c.slab.z; }
// Ray against the sphere of world height y around the camera-centered planet: (near, far) roots, or (-1, -1) when missed. Stable forms: the constant term is
// (cy - y)(cy + y + 2R) and the roots are q and cterm / q.
float2 cl_sphere(constant CloudP &c, float dy, float y) {
    float oy = c.cam.y + c.slab.z;
    float b = oy * dy;
    float ct = (c.cam.y - y) * (c.cam.y + y + 2.0 * c.slab.z);
    float disc = b * b - ct;
    if (disc < 0.0) return float2(-1.0);
    float q = -(b + (b >= 0.0 ? 1.0 : -1.0) * sqrt(disc));
    float t0 = q, t1 = abs(q) > 1e-6 ? ct / q : 0.0;
    return float2(min(t0, t1), max(t0, t1));
}
// The cloud segment of the ray: [enter, exit] of the first pass through the slab; x > y when there is none.
float2 cl_segment(constant CloudP &c, float3 dir) {
    float B = c.slab.x, T = c.slab.x + c.slab.y, cy = c.cam.y;
    float2 rb = cl_sphere(c, dir.y, B), rt = cl_sphere(c, dir.y, T);
    float t0 = 1.0, t1 = 0.0;
    if (cy < B) {
        t0 = rb.y; t1 = rt.y;
    } else if (cy <= T) {
        t0 = 0.0; t1 = rt.y;
        if (rb.x > 0.0 && rb.y > c.slab.w) t1 = min(t1, rb.x);
    } else if (rt.y > 0.0) {
        t0 = max(rt.x, 0.0);
        t1 = rb.x > 0.0 ? rb.x : rt.y;
    }
    return float2(t0, t1);
}
// Height profile of the coverage: a rounded base (first seventh), full coverage up to 45 % of the slab, then a rounded top. Where it is 1 the coverage equals the
// local weather value exactly (the shape value is uniform).
float cl_profile(float hn) { return saturate(hn * 14.0) * (1.0 - smoothstep(0.30, 0.95, hn)); }
// Local coverage from the weather map at a noise position (world xz minus the wind).
float cl_cover(constant CloudP &c, texture2d<float> weather, float2 n) {
    float w = weather.sample(cl_rep, n * c.scales.w).x;
    return saturate(c.cov.x + (w - 0.5) * c.cov.y);
}
// Density (0..1) at a noise position and height. The support (density > 0) is exactly where the shape value exceeds 1 - coverage x profile; the detail noise only
// lowers the density inside it (multiplicatively), so the coverage stays linear in the weather value.
float cl_density(constant CloudP &c, texture3d<float> shape, texture3d<float> detail, float2 n, float h, float hn, float cv, float detW, float ramp) {
    float prof = cv * cl_profile(hn);
    if (prof <= 0.0) return 0.0;
    float s = shape.sample(cl_rep, float3(n * c.scales.x, h * c.scales.y)).x;
    float e = s - (1.0 - prof);
    if (e <= 0.0) return 0.0;
    // Tops: coarse detail (twice the detail period) erodes the support itself above 30 % of the slab, cauliflower relief seen from above.
    if (detW > 0.0 && hn > 0.3) {
        float dt = detail.sample(cl_rep, float3(n * c.scales.z, h * c.scales.z) * 0.5).x;
        e -= 0.06 * detW * dt * smoothstep(0.3, 0.9, hn);
        if (e <= 0.0) return 0.0;
    }
    float base = saturate(e * ramp);
    if (detW > 0.0) {
        float dn = detail.sample(cl_rep, float3(n * c.scales.z, h * c.scales.z)).x;
        base *= 1.0 - detW * (1.0 - base * 0.6) * dn;
    }
    return base * (0.75 + 0.25 * hn);
}
// The shadow map: transmittance of the slab along the light from the cloud base plane, at world locked texels (flat slab, no detail: 4 blocks per texel).
fragment float pm_cl_shadow_fs(ClV in [[stage_in]], texture3d<float> shape [[texture(0)]], texture2d<float> weather [[texture(1)]],
                               constant CloudP &c [[buffer(0)]]) {
    float3 L = c.shadowL.xyz;
    float texel = 1.0 / (c.shadow.z * 256.0);
    float2 q = c.shadow.xy + (floor(in.pos.xy) + 0.5) * texel + c.cam.xz - c.wind.xy;
    float B = c.slab.x, H = c.slab.y, invH = 1.0 / H;
    float ly = max(L.y, 0.03);
    float len = H / ly;
    // Fixed step count per preset (16/24/32) so sample positions never pop as sun elevation changes; two sub-texel rays on the diagonal with staggered
    // steps (a filter over the texel), so a cloud edge spreads over the texel and drifting clouds change the texels smoothly instead of popping.
    uint n = uint(clamp(c.shadowL.w * 2.0, 16.0, 32.0));
    float invN = 1.0 / float(n);
    float ds = len * invN;
    float2 dnx = L.xz * ds;
    float dh = ly * ds;
    float3 dShapeUV = float3(dnx * c.scales.x, dh * c.scales.y);
    float2 dWeathUV = dnx * c.scales.w;
    float2 nx0 = q - 0.25 * texel + L.xz * (0.25 * ds);
    float2 nx1 = q + 0.25 * texel + L.xz * (0.75 * ds);
    float h0 = B + 0.25 * dh, h1 = B + 0.75 * dh;
    float3 sUV0 = float3(nx0 * c.scales.x, h0 * c.scales.y);
    float3 sUV1 = float3(nx1 * c.scales.x, h1 * c.scales.y);
    float2 wUV0 = nx0 * c.scales.w, wUV1 = nx1 * c.scales.w;
    float covX = c.cov.x, covY = c.cov.y;
    float tau = 0.0;
    for (uint i = 0u; i < n; i++) {
        float hn0 = (float(i) + 0.25) * invN;
        float pr0 = cl_profile(hn0);
        if (pr0 > 0.0) {
            float cv0 = saturate(covX + (weather.sample(cl_rep, wUV0).x - 0.5) * covY);
            float prof0 = cv0 * pr0;
            if (prof0 > 0.0) {
                float e0 = shape.sample(cl_rep, sUV0).x - (1.0 - prof0);
                if (e0 > 0.0) tau += saturate(e0 * 10.0) * (0.75 + 0.25 * hn0);
            }
        }
        float hn1 = (float(i) + 0.75) * invN;
        float pr1 = cl_profile(hn1);
        if (pr1 > 0.0) {
            float cv1 = saturate(covX + (weather.sample(cl_rep, wUV1).x - 0.5) * covY);
            float prof1 = cv1 * pr1;
            if (prof1 > 0.0) {
                float e1 = shape.sample(cl_rep, sUV1).x - (1.0 - prof1);
                if (e1 > 0.0) tau += saturate(e1 * 10.0) * (0.75 + 0.25 * hn1);
            }
        }
        sUV0 += dShapeUV; sUV1 += dShapeUV;
        wUV0 += dWeathUV; wUV1 += dWeathUV;
    }
    float tr = exp(-tau * (0.5 * ds * c.cov.z));
    return cl_fin(tr) ? tr : 1.0;
}
struct ClTraceOut { float4 color [[color(0)]]; float4 depth [[color(1)]]; };
// The march limit of a trace pixel: the distance of the terrain at its representative full resolution sample (the effective camera of the depth buffer).
// The farthest of the four corners of the pixel's footprint grown by one full resolution pixel: the depth is jittered (MetalFX) and the trace is not, so a
// single read flips between terrain and sky along thin silhouettes every frame; the farthest is stable, and the composite cuts each full resolution pixel
// at its own terrain anyway.
float cl_limit(constant CloudP &c, constant PMSky &k, texture2d<float, access::read> depth, uint2 px) {
    int2 hi = int2(c.size.zw) - 1;
    int2 f0 = clamp(int2(floor(float2(px) * c.size.zw / c.size.xy)) - 1, int2(0), hi);
    int2 f1 = clamp(int2(ceil((float2(px) + 1.0) * c.size.zw / c.size.xy)), int2(0), hi);
    uint2 f = uint2(f0);
    float z = depth.read(f).x;
    float zb = depth.read(uint2(f1.x, f0.y)).x; if (zb < z) { z = zb; f = uint2(f1.x, f0.y); }
    zb = depth.read(uint2(f0.x, f1.y)).x; if (zb < z) { z = zb; f = uint2(f0.x, f1.y); }
    zb = depth.read(uint2(f1)).x; if (zb < z) { z = zb; f = uint2(f1); }
    float limit = 60000.0;
    if (z > 0.0 && z <= 1.0) {
        float2 nf = (float2(f) + 0.5) / c.size.zw * 2.0 - 1.0;
        float4 hp = k.invViewProj * float4(nf, z, 1.0);
        float dd = length(hp.xyz / hp.w);
        if (cl_fin(dd)) limit = min(dd, 60000.0);
    }
    return limit;
}
// Density for the light march: the support edge (e = 0) is a symmetric ramp (0.5 at the edge), so the mean density of a stretch crossing an edge is kept
// while a single sample varies smoothly with position. No detail noise.
float cl_light_density(constant CloudP &c, texture3d<float> shape, float2 n, float h, float hn, float cv, float ramp) {
    float prof = cv * cl_profile(hn);
    if (prof <= 0.0) return 0.0;
    float e = shape.sample(cl_rep, float3(n * c.scales.x, h * c.scales.y)).x - (1.0 - prof);
    // the density also fades continuously to zero as the slab profile does (no step at the profile boundary, whatever the sun angle)
    return saturate(0.5 + e * ramp) * (0.75 + 0.25 * hn) * saturate(prof * 12.0);
}
// Transmittance toward the light from a sample: quadratic spacing over haze.z blocks, nl steps, the sample's own weather value.
float cl_light_tau(constant CloudP &c, texture3d<float> shape, float3 p, float2 n, float cv, float jit, uint nl) {
    float3 L = c.light.xyz;
    float tau = 0.0;
    float total = c.haze.z;
    // Step edges total x (j / nl)^k, k from 2 up to 3 so the first step is at most 12 blocks (small bumps shade themselves).
    float k = clamp(log2(12.0 / total) / log2(1.0 / float(max(nl, 2u))), 2.0, 3.0);
    for (uint j = 0u; j < nl; j++) {
        float a0 = pow(float(j) / float(nl), k), a1 = pow(float(j + 1u) / float(nl), k);
        float tm = total * mix(a0, a1, jit);
        float dl = total * (a1 - a0);
        float3 q = p + L * tm;
        float h = cl_alt(c, q);
        float hn = (h - c.slab.x) / c.slab.y;
        if (hn <= 0.0 || hn >= 1.0) continue;
        // The sample stands for its whole step: the density edge is as wide as the step is long (ramp 24 over 8 blocks and less, 200 / dl beyond, centered
        // on the support's edge), so a puff edge slides through a long step as a gradual change of its share instead of a jump. Hard edges made hard
        // contours and dark blotches at a low sun, where the light path runs along the slab and 4 steps of up to 150 blocks cross many puff edges.
        tau += cl_light_density(c, shape, n + L.xz * tm, h, hn, cv, clamp(200.0 / dl, 1.5, 24.0)) * dl;
    }
    return tau * c.cov.z;
}
// Precomputed light-march helper: uses CPU-tabulated step positions, lengths and ramps (eliminates per-sample pow/log2/div).
float cl_light_tau_step(constant CloudP &c, constant ClFrame &fr, texture3d<float> shape, float3 p, float2 n, float cv, float4 st) {
    float3 L = c.light.xyz;
    float tm = st.x, dl = st.y, ramp = st.z;
    float3 q = p + L * tm;
    float3 qq = float3(q.x, q.y + fr.sphere.x, q.z);
    float h = length(qq) - c.slab.z;
    float hn = (h - c.slab.x) * fr.ambBot.w;
    if (hn <= 0.0 || hn >= 1.0) return 0.0;
    float prof = cv * cl_profile(hn);
    if (prof <= 0.0) return 0.0;
    float2 nq = n + L.xz * tm;
    float e = shape.sample(cl_rep, float3(nq * c.scales.x, h * c.scales.y)).x - (1.0 - prof);
    return saturate(0.5 + e * ramp) * (0.75 + 0.25 * hn) * saturate(prof * 12.0) * dl;
}
float cl_light_tau_pre(constant CloudP &c, constant ClFrame &fr, texture3d<float> shape, float3 p, float2 n, float cv, bool useHalf) {
    float tau = 0.0;
    if (fc_cl_nl == 4u) {
        if (useHalf) {
            tau += cl_light_tau_step(c, fr, shape, p, n, cv, fr.ltHalf[0]);
            tau += cl_light_tau_step(c, fr, shape, p, n, cv, fr.ltHalf[1]);
        } else {
            tau += cl_light_tau_step(c, fr, shape, p, n, cv, fr.ltFull[0]);
            tau += cl_light_tau_step(c, fr, shape, p, n, cv, fr.ltFull[1]);
            tau += cl_light_tau_step(c, fr, shape, p, n, cv, fr.ltFull[2]);
            tau += cl_light_tau_step(c, fr, shape, p, n, cv, fr.ltFull[3]);
        }
    } else {
        uint nl = useHalf ? fr.fr.w : fr.fr.z;
        for (uint j = 0u; j < nl; j++) {
            float4 st = useHalf ? fr.ltHalf[j] : fr.ltFull[j];
            tau += cl_light_tau_step(c, fr, shape, p, n, cv, st);
        }
    }
    return tau * c.cov.z;
}
// The trace: one ray per trace pixel through the unjittered camera, clamped to the terrain of the pixel's full resolution sample, step at most march.x blocks with
// a per pixel hash offset that moves by the golden ratio every frame. Output: radiance (rgb) and transmittance (a), both with the horizon haze applied, and the
// depths (transmittance weighted cloud distance, the march limit, the first hit).
fragment ClTraceOut pm_cl_trace_fs(ClV in [[stage_in]], texture2d<float, access::read> depth [[texture(0)]], texture3d<float> shape [[texture(1)]],
                                   texture3d<float> detail [[texture(2)]], texture2d<float> weather [[texture(3)]],
                                   constant CloudP &c [[buffer(0)]], constant PMSky &k [[buffer(1)]], constant ClFrame &fr [[buffer(2)]]) {
    ClTraceOut o;
    // This frame's pixel of the 2x2 block (the last row or column of an odd size repeats its neighbour, harmless).
    uint2 px = min(uint2(in.pos.xy) * 2u + fr.fr.xy, uint2(c.size.xy) - 1u);
    float2 ndc = (float2(px) + 0.5) / c.size.xy * 2.0 - 1.0;
    float3 dir = cl_ray(c, c.invVP, ndc);
    float limit = cl_limit(c, k, depth, px);
    float2 seg = cl_segment(c, dir);
    float t0 = seg.x;
    float t1 = min(min(seg.y, limit), min(c.slab.w, t0 + c.march.x * c.march.y));
    float3 Lrad = float3(0.0);
    float T = 1.0, wsum = 0.0, dsum = 0.0, enter = -1.0;
    if (t1 > t0) {
        float len = t1 - t0;
        // Use <=12-block coarse steps when the ray path through the slab is short (overhead clouds), scaling smoothly up to march.y steps at the horizon.
        // Prevents 32-48 block jumps from skipping over 15-25 block cloud rims and creating stippled fringes.
        uint n = uint(clamp(ceil(len * (1.0 / 12.0)), 1.0, c.march.y));
        float ds = len / float(n);
        float jit = fract(cl_hash(px, 0u) + c.march.w);
        float3 Ld = c.light.xyz;
        float cosT = dot(dir, Ld);
        float ph0 = min(c.phase.y * cl_hg(cosT, c.phase.x) + c.phase.z * cl_hg(cosT, 0.88) + c.phase.w * cl_hg(cosT, c.misc.w), 3.2);
        float ph1 = min(c.phase.y * cl_hg(cosT, c.phase.x * 0.5) + c.phase.z * cl_hg(cosT, 0.44) + c.phase.w * cl_hg(cosT, c.misc.w * 0.5), 3.2);
        float ph2 = min(c.phase.y * cl_hg(cosT, c.phase.x * 0.25) + c.phase.z * cl_hg(cosT, 0.22) + c.phase.w * cl_hg(cosT, c.misc.w * 0.25), 3.2);
        float ms = c.misc.z;
        float3 ambTop = fr.ambTop.xyz;
        float3 ambBot = fr.ambBot.xyz;
        float3 lightColNorm = c.lightCol.rgb * fr.ambTop.w;
        float powderW = c.light.w * (0.5 - 0.5 * cosT);
        float dsf = clamp(ds * 0.25, min(ds, 4.0), 8.0);
        bool fine = false;
        float st0 = t0 < 120.0 ? min(ds, 10.0) : ds;
        float t = t0 + st0 * jit;
        uint empty = 0u;
        uint fineSteps = 0u;
        uint budget = n + 64u;
        for (uint i = 0u; i < budget && t < t1; i++) {
            float coarseSt = t < 120.0 ? min(ds, 10.0) : ds;
            float st = fine ? min(dsf, max(t * 0.02, 2.0)) : coarseSt;
            float3 p = dir * t;
            float h = cl_alt(c, p);
            float hn = (h - c.slab.x) * fr.ambBot.w;
            bool hit = false;
            if (hn > 0.0 && hn < 1.0) {
                float pr = cl_profile(hn);
                if (pr > 0.0) {
                    float2 nx = p.xz + c.cam.xz - c.wind.xy;
                    float w = weather.sample(cl_rep, nx * c.scales.w).x;
                    float cv = saturate(c.cov.x + (w - 0.5) * c.cov.y) * (1.0 - 0.35 * smoothstep(3000.0, 8000.0, t));
                    float prof = cv * pr;
                    if (prof > 0.0) {
                        float e = shape.sample(cl_rep, float3(nx * c.scales.x, h * c.scales.y)).x - (1.0 - prof);
                        if (e > 0.0) {
                            float detW = c.cov.w * (1.0 - smoothstep(1500.0, 4000.0, t));
                            if (detW > 0.0 && hn > 0.3) {
                                float dt = detail.sample(cl_rep, float3(nx * c.scales.z, h * c.scales.z) * 0.5).x;
                                e -= 0.06 * detW * dt * smoothstep(0.3, 0.9, hn);
                            }
                            if (e > 0.0) {
                                if (!fine && t < 2500.0 && fineSteps < 48u) {
                                    fine = true;
                                    empty = 0u;
                                    float tb = max(t - coarseSt, t0);
                                    float stf = min(dsf, max(tb * 0.02, 2.0));
                                    t = tb + stf * jit;
                                    fineSteps++;
                                    continue;
                                }
                                float base = saturate(e * 12.0);
                                if (detW > 0.0) {
                                    float dn = detail.sample(cl_rep, float3(nx * c.scales.z, h * c.scales.z)).x;
                                    base *= 1.0 - detW * (1.0 - base * 0.65) * dn;
                                }
                                float dens = base * (0.75 + 0.25 * hn);
                                if (dens > 0.0) {
                                    hit = true;
                                    float sig = dens * c.cov.z;
                                    float tau = cl_light_tau_pre(c, fr, shape, p, nx, cv, t > 1500.0);
                                    float sun = ph0 * exp(-tau) + ms * (0.68 * ph1 * exp(-0.48 * tau) + 0.4624 * ph2 * exp(-0.2304 * tau));
                                    float powder = mix(1.0, 1.0 - exp(-sig * 40.0), powderW);
                                    float3 S = lightColNorm * (sun * powder) + mix(ambBot, ambTop, hn);
                                    float Ts = exp(-sig * st);
                                    float a = T * (1.0 - Ts);
                                    Lrad += S * a;
                                    dsum += t * a;
                                    wsum += a;
                                    if (enter < 0.0) enter = t;
                                    T *= Ts;
                                    if (T < 0.02) break;
                                }
                            }
                        }
                    }
                }
            }
            if (fine) {
                fineSteps++;
                empty = hit ? 0u : empty + 1u;
                if (empty >= 8u || fineSteps >= 48u) fine = false;
            }
            t += st;
        }
    }
    float wd = wsum > 1e-5 ? dsum / wsum : (t1 > t0 ? t0 : min(limit, 60000.0));
    if (enter < 0.0) enter = wd;
    if (wsum > 0.0) {
        float s = abs(dir.y);
        float kb = k.zenith.w;
        float fogW = min(kb * rsqrt(max(sqrt(s * s * s * s + kb * kb * kb * kb), 1e-12)), 1.0);
        float far = smoothstep(c.haze.x * 0.8, c.haze.x + 1.0, wd);
        float dh = wd * c.haze.y;
        float haze = max(1.0 - exp(-dh * dh), fogW * far);
        T = mix(T, 1.0, haze);
        Lrad *= 1.0 - haze;
    }
    float4 col = float4(Lrad, T);
    if (!cl_fin4(col)) col = float4(0.0, 0.0, 0.0, 1.0);
    o.color = clamp(col, 0.0, 60000.0);
    o.depth = float4(min(wd, 60000.0), limit, min(enter, 60000.0), 0.0);
    return o;
}
// Catmull-Rom from 5 bilinear taps (corners dropped).
float4 cl_catrom(texture2d<float> t, float2 uv, float2 size) {
    float2 sp = uv * size;
    float2 tp = floor(sp - 0.5) + 0.5;
    float2 f = sp - tp;
    float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
    float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
    float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
    float2 w3 = f * f * (-0.5 + 0.5 * f);
    float2 w12 = w1 + w2;
    float2 o12 = w2 / w12;
    float2 p0 = (tp - 1.0) / size, p3 = (tp + 2.0) / size, p12 = (tp + o12) / size;
    float4 r = t.sample(cl_clamp, float2(p12.x, p0.y)) * (w12.x * w0.y) + t.sample(cl_clamp, float2(p0.x, p12.y)) * (w0.x * w12.y)
        + t.sample(cl_clamp, p12) * (w12.x * w12.y) + t.sample(cl_clamp, float2(p3.x, p12.y)) * (w3.x * w12.y)
        + t.sample(cl_clamp, float2(p12.x, p3.y)) * (w12.x * w3.y);
    float ws = w12.x * w0.y + w0.x * w12.y + w12.x * w12.y + w3.x * w12.y + w12.x * w3.y;
    return r / ws;
}
struct ClHistOut { float4 color [[color(0)]]; float4 depth [[color(1)]]; };
// Temporal accumulation at the trace resolution. The history is reprojected through the cloud point (the weighted cloud distance on this pixel's ray, moved back by
// the wind and the camera movement, projected with the previous unjittered view-projection), read with Catmull-Rom and clamped to the 3x3 neighborhood of the new
// trace. Rejected (the new trace alone) on a reset (resize, preset, camera cut, time or weather jump: delta.w), off screen, and where the march limit changed by more
// than 10 % (disocclusion or a new occluder).
fragment ClHistOut pm_cl_temporal_fs(ClV in [[stage_in]], texture2d<float, access::read> cur [[texture(0)]], texture2d<float, access::read> curD [[texture(1)]],
                                     texture2d<float> hist [[texture(2)]], texture2d<float> histD [[texture(3)]],
                                     texture2d<float, access::read> depth [[texture(4)]], constant CloudP &c [[buffer(0)]], constant PMSky &k [[buffer(1)]],
                                     constant ClFrame &fr [[buffer(2)]]) {
    ClHistOut o;
    int2 px = int2(in.pos.xy);
    int2 lim = int2(c.size.xy) - 1;
    // The trace holds one pixel of each 2x2 block: this pixel's own sample when it is this frame's, else its block's (a neighbour, used only without history).
    int2 q = px / 2;
    int2 qlim = int2(cur.get_width(), cur.get_height()) - 1;
    bool traced = all(min(q * 2 + int2(fr.fr.xy), lim) == px);
    uint2 bestQ = uint2(q);
    float4 d0 = curD.read(bestQ);
    float own = 0.0;
    bool nbMiss = false;
    if (!traced) {
        // Without history this pixel takes the sample of a neighbouring block that saw the same surface (the closest march limit).
        own = cl_limit(c, k, depth, uint2(px));
        float lo = log2(max(own, 1.0));
        float best = abs(log2(max(d0.y, 1.0)) - lo);
        if (best > 0.01) {
            int2 offs[4] = { int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1) };
            for (int n = 0; n < 4; n++) {
                uint2 qn = uint2(clamp(q + offs[n], int2(0), qlim));
                float4 dn = curD.read(qn);
                float e = abs(log2(max(dn.y, 1.0)) - lo);
                if (e < best - 0.01) { best = e; d0 = dn; bestQ = qn; }
            }
        }
        // Keep the march limit of the ray that produced this color. At a thin silhouette even
        // the best neighbour may be sky; the composite uses its true limit to truncate the cloud.
        nbMiss = best > 0.1375;
    }
    o.depth = d0;
    if (c.delta.w > 0.5) { o.color = cur.read(bestQ); return o; }
    float2 ndc = (float2(px) + 0.5) / c.size.xy * 2.0 - 1.0;
    float3 dir = cl_ray(c, c.invVP, ndc);
    float3 C = fr.camC.xyz;
    float3 P = C + dir * d0.x;
    float3 Pp = P + c.delta.xyz - float3(c.wind.z, 0.0, c.wind.w);
    float4 clip = c.prevVP * float4(Pp, 1.0);
    if (!(clip.w > 1e-4)) { o.color = cur.read(bestQ); return o; }
    float2 uv = clip.xy / clip.w * 0.5 + 0.5;
    if (any(uv < 0.0) || any(uv > 1.0)) { o.color = cur.read(bestQ); return o; }
    float4 hd = histD.sample(cl_clamp, uv);
    if (nbMiss) {
        // Thin geometry (a pillar a pixel or two wide) that no trace texel of this frame saw: the neighbours are sky, so their cloud would cover it and
        // it would flicker with the 2x2 trace rotation. Keep this pixel's own history, reprojected through its own surface, when that history saw it.
        float4 cp = c.prevVP * float4(C + dir * own + c.delta.xyz, 1.0);
        if (cp.w > 1e-4) {
            float2 ou = cp.xy / cp.w * 0.5 + 0.5;
            if (all(ou >= 0.0) && all(ou <= 1.0)) {
                uint2 ot = uint2(clamp(int2(ou * c.size.xy), int2(0), lim));
                float4 od = histD.read(ot), oc = hist.read(ot);
                if (abs(log2(max(own, 1.0) / max(od.y, 1.0))) <= 0.1375 && cl_fin4(oc) && cl_fin4(od)) {
                    o.color = float4(max(oc.rgb, 0.0), saturate(oc.a));
                    o.depth = float4(max(od.x, 0.0), od.y, max(od.z, 0.0), 0.0);
                    return o;
                }
            }
        }
    }
    float lr = abs(log2(max(d0.y, 1.0) / max(hd.y, 1.0)));
    if (lr > 0.1375) { o.color = cur.read(bestQ); return o; }
    float4 h = cl_catrom(hist, uv, c.size.xy);
    if (!cl_fin4(h)) { o.color = cur.read(bestQ); return o; }
    // Clamp Catmull-Rom ringing (prevents cyan/dark halos on sharp cloud edges).
    h = float4(max(h.rgb, 0.0), saturate(h.a));
    // Neighbourhood clamp: triggered by parallax uncertainty, cloud-depth mismatch (prevents sky pixels from dragging stale clouds), or screen motion.
    float3 Pz = C + dir * d0.z + c.delta.xyz - float3(c.wind.z, 0.0, c.wind.w);
    float4 clipz = c.prevVP * float4(Pz, 1.0);
    float2 uvz = clipz.w > 1e-4 ? clipz.xy / clipz.w * 0.5 + 0.5 : uv;
    float unc = length((uvz - uv) * c.size.xy);
    float cdiff = abs(log2(max(d0.x, 1.0) / max(hd.x, 1.0)));
    float2 curUv = (float2(px) + 0.5) / c.size.xy;
    float motion = length((uv - curUv) * c.size.xy);
    float clampW = saturate(max(max(unc * 1.5 - 0.15, (cdiff - 0.15) * 4.0), (motion - 0.8) * 1.2));
    float4 c0 = cur.read(bestQ);
    if (clampW > 0.0) {
        // Cross (5-tap) neighborhood clamp avoids the wide 6x6 halo of a full 3x3 box while still keeping soft edges stable.
        float4 mn = c0, mx = c0;
        int2 co[4] = { int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1) };
        for (int k = 0; k < 4; k++) {
            float4 v = cur.read(uint2(clamp(q + co[k], int2(0), qlim)));
            mn = min(mn, v); mx = max(mx, v);
        }
        float4 pad = (mx - mn) * 0.04;
        h = mix(h, clamp(h, mn - pad, mx + pad), clampW);
    }
    float nearBlend = saturate(1.0 - d0.x * (1.0 / 64.0));
    float edgeDiff = saturate((abs(c0.a - h.a) - 0.08) * 4.0) * saturate((cdiff - 0.10) * 4.0);
    float a = traced ? mix(c.misc.x * 2.0, 0.60, max(nearBlend, saturate((motion - 0.8) * 0.30)))
                     : max(nearBlend * saturate(max(unc, motion) - 0.4) * 0.45, edgeDiff * 0.28);
    o.color = a > 0.0 ? mix(h, c0, a) : h;
    float shift = length(P - C) - length(Pp - C);
    o.depth = float4(max(mix(hd.x + shift, d0.x, a), 0.0), d0.y, max(mix(hd.z + shift, d0.z, a), 0.0), 0.0);
    if (!cl_fin4(o.color) || !cl_fin4(o.depth)) { o.color = (traced || clampW > 0.0) ? c0 : cur.read(bestQ); o.depth = d0; }
    return o;
}
// Depth aware upsample and composite at full resolution: the pixel's ray (the effective, jittered camera of the depth buffer) is mapped into the unjittered trace;
// the four nearest trace texels are weighted bilinearly and by how well their march limit matches this pixel's (log distance), so terrain edges take the texels
// on their own side; a texel that marched past this pixel's terrain only counts with the part of its cloud in front of it. out = world x transmittance + radiance.
// debug (haze.w): 1 the clouds alone over grey, 2 the transmittance.
// The cloud in front of a pixel at depth z (reverse Z; 0 = sky): float4(radiance, transmittance); (0, 0, 0, 1) is exactly no cloud. Shared by the upsample and,
// phase 8, the water pass (clouds in front of the water it draws). dbg != 0 disables the early outs (the debug views show every pixel).
float4 cl_composite(constant CloudP &c, constant PMSky &k, float2 fpos, float z, texture2d<float> hc, texture2d<float, access::read> hdep, uint dbg) {
    float2 pix = floor(fpos) + 0.5;
    float2 ndc = pix / c.size.zw * 2.0 - 1.0;
    float D = 60000.0;
    float3 dir;
    if (z > 0.0 && z <= 1.0) {
        float4 hp = k.invViewProj * float4(ndc, z, 1.0);
        float3 p = hp.xyz / hp.w;
        D = min(length(p), 60000.0);
        dir = p;
        // Terrain whose whole line of sight stays below the slab (the planet's curvature lifts it by at most D^2 / 2R) has no cloud in front: done, exactly.
        if (dbg == 0u && c.cam.y + max(p.y, 0.0) + D * D * 0.51 / c.slab.z < c.slab.x) return float4(0.0, 0.0, 0.0, 1.0);
    } else {
        dir = cl_ray(c, k.invViewProj, ndc);
    }
    // A sky pixel maps as a direction (w 0: at infinity), so the view bob's translation in the projection does not shift it as if it were 1 block away.
    float4 clip = c.vp * float4(dir, D < 60000.0 ? 1.0 : 0.0);
    float2 uv = clip.w > 1e-6 ? clip.xy / clip.w * 0.5 + 0.5 : float2(0.5);
    float2 q = uv * c.size.xy - 0.5;
    float2 b = floor(q);
    float2 fr = q - b;
    // Most pixels see no cloud in any of the four texels (transmittance exactly 1, no radiance): one gather of the transmittances and done, exactly dst.
    float4 tg = hc.gather(cl_clamp, (b + 1.0) / c.size.xy, int2(0), component::w);
    if (dbg == 0u && min(min(tg.x, tg.y), min(tg.z, tg.w)) >= 1.0) return float4(0.0, 0.0, 0.0, 1.0);
    int2 lim = int2(c.size.xy) - 1;
    float lD = log2(max(D, 1.0));
    float4 acc = float4(0.0);
    float wsum = 0.0, bestW = -1.0;
    float4 best = float4(0.0, 0.0, 0.0, 1.0);
    for (int j = 0; j < 2; j++) for (int i = 0; i < 2; i++) {
        uint2 t = uint2(clamp(int2(b) + int2(i, j), int2(0), lim));
        float4 v = hc.read(t);
        float4 dd = hdep.read(t);
        float wb = (i == 0 ? 1.0 - fr.x : fr.x) * (j == 0 ? 1.0 - fr.y : fr.y);
        float m = exp2(-abs(log2(max(dd.y, 1.0)) - lD) * 6.0);
        // Cloud that lies behind this pixel's terrain does not count: keep the part between the first hit and this pixel's distance.
        if (dd.y > D * 1.02) {
            float g = saturate((D - dd.z) / max(2.0 * (dd.x - dd.z), 8.0));
            v = float4(v.rgb * g, 1.0 - (1.0 - v.a) * g);
        }
        float w = wb * m;
        acc += v * w;
        wsum += w;
        if (m > bestW) { bestW = m; best = v; }
    }
    float4 cl = wsum > 1e-4 ? acc / wsum : best;
    if (!cl_fin4(cl)) cl = float4(0.0, 0.0, 0.0, 1.0);
    return float4(max(cl.rgb, 0.0), saturate(cl.a));
}
fragment float4 pm_cl_upsample_fs(ClRayV in [[stage_in]], texture2d<float, access::read> depth [[texture(0)]],
                                  texture2d<float> hc [[texture(1)]], texture2d<float> hdep [[texture(2)]],
                                  constant CloudP &c [[buffer(0)]], constant PMSky &k [[buffer(1)]], constant ClFrame &fr [[buffer(2)]]) {
    uint dbg = fc_cl_dbg0 ? 0u : uint(c.haze.w + 0.5);
    float z = depth.read(uint2(in.pos.xy)).x;
    if (fc_cl_dbg0 && z > fr.sphere.z && z <= 1.0) discard_fragment();
    float D = 60000.0;
    float3 dir;
    if (z > 0.0 && z <= 1.0) {
        float4 hp = in.a + k.invViewProj[2] * z;
        float3 p = hp.xyz / hp.w;
        D = min(length(p), 60000.0);
        dir = p;
        if (fc_cl_dbg0 && c.cam.y + max(p.y, 0.0) + D * D * fr.sphere.w < c.slab.x) discard_fragment();
    } else {
        float3 d = (in.a.xyz * in.b.w - in.b.xyz * in.a.w) * (in.a.w * in.b.w < 0.0 ? -1.0 : 1.0);
        dir = d * rsqrt(max(dot(d, d), 1e-30));
    }
    float4 clip = c.vp * float4(dir, D < 60000.0 ? 1.0 : 0.0);
    float2 uv = clip.w > 1e-6 ? clip.xy / clip.w * 0.5 + 0.5 : float2(0.5);
    float2 q = uv * c.size.xy - 0.5;
    float2 b = floor(q);
    float2 guv = (b + 1.0) / c.size.xy;
    float4 tg = hc.gather(cl_clamp, guv, int2(0), component::w);
    if (fc_cl_dbg0 && min(min(tg.x, tg.y), min(tg.z, tg.w)) >= 1.0) discard_fragment();
    float4 cl;
    if (D >= 60000.0) {
        float4 dg = hdep.gather(cl_clamp, guv, int2(0), component::y);
        float2 frq = q - b;
        int2 lim = int2(c.size.xy) - 1;
        if (min(min(dg.x, dg.y), min(dg.z, dg.w)) >= 59999.0) {
            uint2 t00 = uint2(clamp(int2(b), int2(0), lim));
            uint2 t10 = uint2(clamp(int2(b) + int2(1, 0), int2(0), lim));
            uint2 t01 = uint2(clamp(int2(b) + int2(0, 1), int2(0), lim));
            uint2 t11 = uint2(clamp(int2(b) + int2(1, 1), int2(0), lim));
            cl = mix(mix(hc.read(t00), hc.read(t10), frq.x), mix(hc.read(t01), hc.read(t11), frq.x), frq.y);
        } else {
            float lD = log2(60000.0);
            float4 acc = float4(0.0);
            float wsum = 0.0, bestW = -1.0;
            float4 best = float4(0.0, 0.0, 0.0, 1.0);
            for (int j = 0; j < 2; j++) for (int i = 0; i < 2; i++) {
                uint2 t = uint2(clamp(int2(b) + int2(i, j), int2(0), lim));
                float4 v = hc.read(t);
                float4 dd = hdep.read(t);
                float wb = (i == 0 ? 1.0 - frq.x : frq.x) * (j == 0 ? 1.0 - frq.y : frq.y);
                float m = exp2(-abs(log2(max(dd.y, 1.0)) - lD) * 6.0);
                float w = wb * m;
                acc += v * w; wsum += w;
                if (m > bestW) { bestW = m; best = v; }
            }
            cl = wsum > 1e-4 ? acc / wsum : best;
        }
    } else {
        float2 frq = q - b;
        int2 lim = int2(c.size.xy) - 1;
        float lD = log2(max(D, 1.0));
        float4 acc = float4(0.0);
        float wsum = 0.0, bestW = -1.0;
        float4 best = float4(0.0, 0.0, 0.0, 1.0);
        for (int j = 0; j < 2; j++) for (int i = 0; i < 2; i++) {
            uint2 t = uint2(clamp(int2(b) + int2(i, j), int2(0), lim));
            float4 v = hc.read(t);
            float4 dd = hdep.read(t);
            float wb = (i == 0 ? 1.0 - frq.x : frq.x) * (j == 0 ? 1.0 - frq.y : frq.y);
            float m = exp2(-abs(log2(max(dd.y, 1.0)) - lD) * 6.0);
            if (dd.y > D * 1.02) {
                float g = saturate((D - dd.z) / max(2.0 * (dd.x - dd.z), 8.0));
                v = float4(v.rgb * g, 1.0 - (1.0 - v.a) * g);
            }
            float w = wb * m;
            acc += v * w; wsum += w;
            if (m > bestW) { bestW = m; best = v; }
        }
        cl = wsum > 1e-4 ? acc / wsum : best;
    }
    if (!cl_fin4(cl)) cl = float4(0.0, 0.0, 0.0, 1.0);
    cl = float4(max(cl.rgb, 0.0), saturate(cl.a));
    if (fc_cl_dbg0) {
        if (cl.a >= 1.0 && cl.r == 0.0 && cl.g == 0.0 && cl.b == 0.0) discard_fragment();
        return cl; // hardware blend: 1 * cl.rgb + cl.a * dst.rgb
    }
    float T = cl.a;
    if (dbg == 1u) return float4(cl.rgb + T * 0.25, 0.0);
    if (dbg == 2u) return float4(float3(T), 0.0);
    return cl;
}
);

typedef struct {
    uint32_t fr[4];
    float ambTop[4], ambBot[4], sphere[4], camC[4];
    float ltFull[16][4];
    float ltHalf[8][4];
} PMClFrame;

static float cl_sky_lobe_cpu(float c, float g) {
    float q = fmaxf(1.0f + g * g - 2.0f * g * c, 1e-6f);
    float r = 1.0f / sqrtf(q);
    float a = 1.0f - g;
    return a * a * a * r * r * r;
}

static float cl_sky_ramp_cpu(float x, float e0, float inv) {
    float t = fminf(fmaxf((x - e0) * inv, 0.0f), 1.0f);
    return t * t * (3.0f - 2.0f * t);
}

static void cloud_sky_color_cpu(float dx, float dy, float dz, const PMSkyParams *k, float out[3]) {
    float s = fminf(fmaxf(dy, -1.0f), 1.0f);
    float fi = fminf(fmaxf((0.5f + 0.5f * (s >= 0.0f ? 1.0f : -1.0f) * sqrtf(fabsf(s))) * 63.0f, 0.0f), 63.0f);
    int i0 = (int)fi; if (i0 > 62) i0 = 62;
    float f = fi - (float)i0;
    float prof[3], mie[3];
    for (int i = 0; i < 3; i++) {
        prof[i] = k->lut[2 * i0][i] * (1.0f - f) + k->lut[2 * i0 + 2][i] * f;
        mie[i]  = k->lut[2 * i0 + 1][i] * (1.0f - f) + k->lut[2 * i0 + 3][i] * f;
    }
    float s2 = s * s, k2 = k->zenith[3] * k->zenith[3];
    float fogW = s > 0.0f ? fminf(k->zenith[3] / sqrtf(sqrtf(s2 * s2 + k2 * k2)), 1.0f) : 1.0f;
    float c[3];
    for (int i = 0; i < 3; i++) c[i] = (k->zenith[i] * prof[i]) * (1.0f - fogW) + k->fog[i] * fogW;
    float above = cl_sky_ramp_cpu(s, -0.005f, 1.0f / 0.11f);
    if (k->sun[3] > 0.0f) {
        float cs = dx * k->sun[0] + dy * k->sun[1] + dz * k->sun[2];
        float lob = k->lobes[0] * cl_sky_lobe_cpu(cs, 0.90f) + k->lobes[1] * cl_sky_lobe_cpu(cs, 0.76f) + k->lobes[2] * cl_sky_lobe_cpu(cs, 0.55f);
        float sc = lob * k->sun[3] * above * (1.0f - k->lobes[3] * fogW);
        for (int i = 0; i < 3; i++) c[i] += k->sunCol[i] * mie[i] * sc;
    }
    if (k->moon[3] > 0.0f) {
        float cm = dx * k->moon[0] + dy * k->moon[1] + dz * k->moon[2];
        float sc = (0.6f * cl_sky_lobe_cpu(cm, 0.92f) + 0.4f * cl_sky_lobe_cpu(cm, 0.70f)) * k->moon[3] * above;
        for (int i = 0; i < 3; i++) c[i] += k->moonCol[i] * sc;
    }
    if (k->fog[3] > 0.0f) {
        float il = 1.0f / sqrtf(fmaxf(dx * dx + dz * dz, 1e-12f));
        float ca = (dx * il) * k->misc[0] + (dz * il) * k->misc[1] - 1.0f;
        float sp = fmaxf(s, 0.0f);
        float e5 = exp2f(-5.0f * sp), e10 = e5 * e5, e15 = e10 * e5;
        float band = (e10 - e15 * e10) * 3.07f;
        float azP = exp2f(1.8755203f * ca);
        float wp = fminf(fmaxf(k->fog[3] * k->pink[3] * band * azP, 0.0f), 1.0f);
        float wb = fminf(fmaxf(k->fog[3] * k->belt[3] * band * (1.0f - azP), 0.0f), 1.0f);
        float wg = fminf(fmaxf(k->fog[3] * k->gold[3] * e15 * above * (azP * azP), 0.0f), 1.0f);
        for (int i = 0; i < 3; i++) {
            c[i] = c[i] * (1.0f - wp) + k->pink[i] * wp;
            c[i] = c[i] * (1.0f - wb) + k->belt[i] * wb;
            c[i] = c[i] * (1.0f - wg) + k->gold[i] * wg;
        }
    }
    float sw = 1.0f - fogW;
    if (k->moonCol[3] > 0.0f) {
        float lum = c[0] * 0.2126f + c[1] * 0.7152f + c[2] * 0.0722f;
        float w = k->moonCol[3] * sw;
        const float tint[3] = { 0.93f, 0.98f, 1.08f };
        for (int i = 0; i < 3; i++) c[i] = c[i] * (1.0f - w) + (lum * tint[i]) * w;
    }
    float mul = 1.0f + (k->sunCol[3] - 1.0f) * sw;
    for (int i = 0; i < 3; i++) out[i] = fmaxf(c[i] * mul, 0.0f);
}

static void cloud_fill_light_steps(float out[][4], uint32_t nl, float total) {
    if (nl == 0u) return;
    uint32_t nl2 = nl < 2u ? 2u : nl;
    float k = fminf(fmaxf(log2f(12.0f / total) / log2f(1.0f / (float)nl2), 2.0f), 3.0f);
    for (uint32_t j = 0u; j < nl; j++) {
        float a0 = powf((float)j / (float)nl, k);
        float a1 = powf((float)(j + 1u) / (float)nl, k);
        float tm = total * (a0 + (a1 - a0) * 0.5f);
        float dl = total * (a1 - a0);
        float ramp = fminf(fmaxf(200.0f / dl, 1.5f), 24.0f);
        out[j][0] = tm; out[j][1] = dl; out[j][2] = ramp; out[j][3] = 0.0f;
    }
}

static void cloud_fill_frame(PMClFrame *f, const PMCloudParams *c, const PMSkyParams *k, uint32_t px, uint32_t py) {
    memset(f, 0, sizeof(*f));
    uint32_t nlFull = (uint32_t)c->march[2];
    if (nlFull > 16u) nlFull = 16u;
    uint32_t nlHalf = nlFull / 2u; if (nlHalf < 2u) nlHalf = 2u;
    if (nlFull == 0u) nlHalf = 0u;
    f->fr[0] = px; f->fr[1] = py; f->fr[2] = nlFull; f->fr[3] = nlHalf;
    float lhx = c->light[0], lhz = c->light[2];
    float ilh = 1.0f / sqrtf(fmaxf(lhx * lhx + lhz * lhz, 1e-8f));
    lhx *= ilh; lhz *= ilh;
    float ilow = 1.0f / sqrtf(lhx * lhx + 0.25f * 0.25f + lhz * lhz);
    float skyUp[3], skyLow[3];
    cloud_sky_color_cpu(0.0f, 1.0f, 0.0f, k, skyUp);
    cloud_sky_color_cpu(lhx * ilow, 0.25f * ilow, lhz * ilow, k, skyLow);
    float amb[3];
    for (int i = 0; i < 3; i++) amb[i] = 0.6f * skyUp[i] + 0.4f * skyLow[i];
    float lum = amb[0] * 0.2126f + amb[1] * 0.7152f + amb[2] * 0.0722f;
    for (int i = 0; i < 3; i++) {
        f->ambTop[i] = (lum * 0.35f + amb[i] * 0.65f) * c->lightCol[3];
        f->ambBot[i] = f->ambTop[i] * c->misc[1];
    }
    f->ambTop[3] = 1.0f / (1.0f + c->misc[2] * (0.68f + 0.4624f));
    f->ambBot[3] = 1.0f / c->slab[1];
    float oy = c->cam[1] + c->slab[2];
    float B = c->slab[0], cy = c->cam[1], R = c->slab[2];
    // Conservative distance bound below cloud slab: cam.y + D + D^2 * 0.51 / R < B.
    float dSafe = 0.0f;
    if (cy < B - 4.0f) {
        float gap = B - cy;
        // Solve D + 0.51/R * D^2 = gap -> D = (-1 + sqrt(1 + 4*0.51*gap/R)) / (2*0.51/R), conservatively * 0.96
        float a = 0.51f / R;
        dSafe = ((-1.0f + sqrtf(1.0f + 4.0f * a * gap)) / (2.0f * a)) * 0.96f;
    }
    // For temporal: any matching history has limit <= d0.y * 2^0.1375 = d0.y * 1.10 -> safe if d0.y < dSafe / 1.12
    float dSafeHist = dSafe > 4.0f ? dSafe * (1.0f / 1.12f) : 0.0f;
    // Conservative reverse-Z threshold zSafe: for all 4 screen corners, z >= zSafe => length(unproj(corner, z)) <= dSafe.
    float zSafe = 2.0f;
    if (dSafe > 4.0f) {
        const float *m = k->invViewProj;
        bool ok = true;
        float lo = 0.0f, hi = 1.0f;
        // Verify z = 1 (near) is closer than dSafe at all 4 corners
        for (int ci = 0; ci < 4 && ok; ci++) {
            float nx = (ci & 1) ? 1.0f : -1.0f, ny = (ci & 2) ? 1.0f : -1.0f;
            float hx = m[0]*nx + m[4]*ny + m[8] + m[12];
            float hy = m[1]*nx + m[5]*ny + m[9] + m[13];
            float hz = m[2]*nx + m[6]*ny + m[10] + m[14];
            float hw = m[3]*nx + m[7]*ny + m[11] + m[15];
            if (!(fabsf(hw) > 1e-6f)) { ok = false; break; }
            float px = hx/hw, py = hy/hw, pz = hz/hw;
            float d2 = px*px + py*py + pz*pz;
            if (!isfinite(d2) || d2 >= dSafe * dSafe) ok = false;
        }
        if (ok) {
            for (int it = 0; it < 14; it++) {
                float mid = 0.5f * (lo + hi);
                bool allIn = true;
                for (int ci = 0; ci < 4; ci++) {
                    float nx = (ci & 1) ? 1.0f : -1.0f, ny = (ci & 2) ? 1.0f : -1.0f;
                    float hx = m[0]*nx + m[4]*ny + m[8]*mid + m[12];
                    float hy = m[1]*nx + m[5]*ny + m[9]*mid + m[13];
                    float hz = m[2]*nx + m[6]*ny + m[10]*mid + m[14];
                    float hw = m[3]*nx + m[7]*ny + m[11]*mid + m[15];
                    if (!(fabsf(hw) > 1e-6f)) { allIn = false; break; }
                    float px = hx/hw, py = hy/hw, pz = hz/hw;
                    float d2 = px*px + py*py + pz*pz;
                    if (!isfinite(d2) || d2 >= dSafe * dSafe) { allIn = false; break; }
                }
                if (allIn) hi = mid; else lo = mid;
            }
            zSafe = fminf(hi * 1.02f + 1e-5f, 1.0f);
        }
    }
    f->sphere[0] = oy;
    f->sphere[1] = dSafeHist;
    f->sphere[2] = zSafe;
    f->sphere[3] = 0.51f / R;
    // Camera center C = (invVP * (0,0,1,0)).xyz / w
    float chx = c->invViewProj[8], chy = c->invViewProj[9], chz = c->invViewProj[10], chw = c->invViewProj[11];
    float cx = 0.0f, cyc = 0.0f, cz = 0.0f;
    if (fabsf(chw) > 1e-12f) {
        cx = chx / chw; cyc = chy / chw; cz = chz / chw;
        if (!isfinite(cx) || !isfinite(cyc) || !isfinite(cz) || cx * cx + cyc * cyc + cz * cz > 64.0f) cx = cyc = cz = 0.0f;
    }
    f->camC[0] = cx; f->camC[1] = cyc; f->camC[2] = cz; f->camC[3] = oy * oy;
    cloud_fill_light_steps(f->ltFull, nlFull, c->haze[2]);
    cloud_fill_light_steps(f->ltHalf, nlHalf, c->haze[2]);
}

static id<MTLRenderPipelineState> ensure_cloud_pipeline(PMDevice *d, int which) {
    if (d->shCloudPipe[which]) return PM_OBJ(id<MTLRenderPipelineState>, d->shCloudPipe[which]);
    if (d->shCloudPipeFailed[which] || d->shCloudLibFailed) return nil;
    NSError *error = nil;
    if (!d->shCloudLibrary) {
        NSString *src = [@"#include <metal_stdlib>\nusing namespace metal;\n" PM_SKY_FN stringByAppendingString:SHADERS_CLOUD_SHADER];
        id<MTLLibrary> lib = pm_new_library(d, src, shaders_sun_options(), &error);
        if (!lib) {
            d->shCloudLibFailed = 1;
            NSLog(@"Pure Metal: the cloud shader failed to compile (%@); the volumetric clouds are off", error.localizedDescription);
            return nil;
        }
        d->shCloudLibrary = pm_retain(lib);
    }
    id<MTLLibrary> lib = PM_OBJ(id<MTLLibrary>, d->shCloudLibrary);
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    if (which == 0) {
        p.label = @"Pure Metal cloud shadow";
        p.vertexFunction = [lib newFunctionWithName:@"pm_cl_vs"];
        p.fragmentFunction = [lib newFunctionWithName:@"pm_cl_shadow_fs"];
        p.colorAttachments[0].pixelFormat = MTLPixelFormatR16Float;
    } else if (which == 1 || which == 2 || which == 7) {
        p.label = which == 2 ? @"Pure Metal clouds temporal" : @"Pure Metal clouds";
        p.vertexFunction = [lib newFunctionWithName:@"pm_cl_vs"];
        if (which == 2) {
            p.fragmentFunction = [lib newFunctionWithName:@"pm_cl_temporal_fs"];
        } else {
            uint32_t nl = which == 7 ? 4u : 0u;
            MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
            [cv setConstantValue:&nl type:MTLDataTypeUInt atIndex:31];
            p.fragmentFunction = [lib newFunctionWithName:@"pm_cl_trace_fs" constantValues:cv error:&error];
        }
        p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
        p.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
    } else {
        // which 3/4: generic (debug views), 5/6: specialized dbg == 0 (RGBA8 / RGBA16F)
        bool dbg0 = (which >= 5);
        MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
        [cv setConstantValue:&dbg0 type:MTLDataTypeBool atIndex:30];
        p.label = @"Pure Metal cloud upsample";
        p.vertexFunction = [lib newFunctionWithName:@"pm_cl_up_vs"];
        p.fragmentFunction = [lib newFunctionWithName:@"pm_cl_upsample_fs" constantValues:cv error:&error];
        p.colorAttachments[0].pixelFormat = (which == 4 || which == 6) ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA8Unorm;
        p.colorAttachments[0].writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;
        // Hardware blend: 1 * cl.rgb + cl.a * dst.rgb (avoids programmable-blending dst read stall and allows discard_fragment!).
        p.colorAttachments[0].blendingEnabled = YES;
        p.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
        p.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorSourceAlpha;
        p.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
        p.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorZero;
        p.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
        p.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
    }
    id<MTLRenderPipelineState> state = p.fragmentFunction ? [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error] : nil;
    if (!state) {
        d->shCloudPipeFailed[which] = 1;
        NSLog(@"Pure Metal: the cloud pipeline %d failed to build (%@); the volumetric clouds are off", which, error.localizedDescription);
        return nil;
    }
    d->shCloudPipe[which] = pm_retain(state);
    return state;
}

static id<MTLTexture> cloud_target(PMDevice *d, MTLPixelFormat pf, NSUInteger w, NSUInteger h, NSString *label) {
    return sun_target(d, pf, w, h, label);
}

// The trace and history targets at the trace size; a new size drops the history. False on failure (not retried at that size).
static int ensure_cloud_targets(PMDevice *d, NSUInteger w, NSUInteger h) {
    if (d->shCloudTraceC && d->shCloudW == w && d->shCloudH == h) return 1;
    if (d->shCloudFailW == w && d->shCloudFailH == h && d->shCloudFailWait > 0) { d->shCloudFailWait--; return 0; } // retried after 240 frames
    // The trace covers one pixel of every 2x2 block per frame (the history fills the other three).
    id<MTLTexture> tc = cloud_target(d, MTLPixelFormatRGBA16Float, (w + 1) / 2, (h + 1) / 2, @"Pure Metal clouds trace");
    id<MTLTexture> td = cloud_target(d, MTLPixelFormatRGBA16Float, (w + 1) / 2, (h + 1) / 2, @"Pure Metal clouds trace depth");
    id<MTLTexture> h0 = cloud_target(d, MTLPixelFormatRGBA16Float, w, h, @"Pure Metal clouds history A");
    id<MTLTexture> h1 = cloud_target(d, MTLPixelFormatRGBA16Float, w, h, @"Pure Metal clouds history B");
    id<MTLTexture> e0 = cloud_target(d, MTLPixelFormatRGBA16Float, w, h, @"Pure Metal clouds history depth A");
    id<MTLTexture> e1 = cloud_target(d, MTLPixelFormatRGBA16Float, w, h, @"Pure Metal clouds history depth B");
    if (!tc || !td || !h0 || !h1 || !e0 || !e1) {
        d->shCloudFailW = w;
        d->shCloudFailWait = 240;
        d->shCloudFailH = h;
        NSLog(@"Pure Metal: could not allocate the cloud targets (%lux%lu); the volumetric clouds are skipped at this size", (unsigned long)w, (unsigned long)h);
        return 0;
    }
    cloud_release_targets(d);
    d->shCloudTraceC = pm_retain(tc); d->shCloudTraceD = pm_retain(td);
    d->shCloudHistC[0] = pm_retain(h0); d->shCloudHistC[1] = pm_retain(h1);
    d->shCloudHistD[0] = pm_retain(e0); d->shCloudHistD[1] = pm_retain(e1);
    d->shCloudW = w; d->shCloudH = h;
    d->shCloudFailW = d->shCloudFailH = 0;
    d->shCloudHistValid = 0;
    d->shCloudCur = 0;
    return 1;
}

// Stages the cloud parameter block and a copy of the sky block (PMSkyParams; its inverse view-projection is the effective, jittered camera the depth was drawn
// with) for this frame's cloud passes. Refused (0, nothing staged) for a wrong size or a non-finite value.
PM_EXPORT int pm_shaders_cloud_params(PMDevice *d, const void *params, int bytes, const void *sky, int skyBytes) {
    if (!d) return 0;
    d->shCloudValid = 0;
    d->shCloudShadowReady = 0;
    if (!params || bytes != (int)sizeof(PMCloudParams) || !sky || skyBytes != (int)sizeof(PMSkyParams)) return 0;
    const uint32_t *w = (const uint32_t *)params;
    for (size_t i = 0; i < sizeof(PMCloudParams) / 4; i++) if ((w[i] & 0x7f800000u) == 0x7f800000u) return 0;
    w = (const uint32_t *)sky;
    for (size_t i = 0; i < sizeof(PMSkyParams) / 4; i++) if ((w[i] & 0x7f800000u) == 0x7f800000u) return 0;
    const PMCloudParams *c = (const PMCloudParams *)params;
    if (!(c->size[0] >= 1.0f && c->size[1] >= 1.0f && c->size[0] <= 8192.0f && c->size[1] <= 8192.0f && c->march[0] > 0.0f && c->march[1] >= 1.0f
          && c->march[1] <= 256.0f && c->march[2] >= 0.0f && c->march[2] <= 16.0f && c->shadowL[3] >= 0.0f && c->shadowL[3] <= 64.0f && c->slab[1] > 0.0f
          && c->slab[2] > 1000.0f)) return 0;
    memcpy(&d->shCloud, params, sizeof(PMCloudParams));
    memcpy(&d->shCloudSky, sky, sizeof(PMSkyParams));
    d->shCloudValid = 1;
    return 1;
}

static void cloud_close(PMDevice *d, id<MTLRenderCommandEncoder> e) { sun_close_pass(d, e); }

// The cloud shadow map of this frame (Medium and High; strength shadow.w > 0), traced before the sun pass, whose relight then multiplies the direct light by it.
// 1 when it was encoded.
PM_EXPORT int pm_shaders_cloud_shadow(PMDevice *d) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!d || !d->shCloudValid || d->shCloud.shadow[3] <= 0.0f || d->shCloud.shadowL[3] < 1.0f || d->shCloudShadowFailed) return 0;
        end_blit(d);
        if (!cloud_noise_upload(d)) return 0;
        id<MTLRenderPipelineState> pipe = ensure_cloud_pipeline(d, 0);
        if (!pipe) return 0;
        if (!d->shCloudShadowMap) {
            id<MTLTexture> t = cloud_target(d, MTLPixelFormatR16Float, PM_CLOUD_SHADOW, PM_CLOUD_SHADOW, @"Pure Metal cloud shadow");
            if (!t) {
                d->shCloudShadowFailed = 1;
                NSLog(@"Pure Metal: could not allocate the cloud shadow map; cloud shadows are off");
                return 0;
            }
            d->shCloudShadowMap = pm_retain(t);
        }
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return 0;
        id<MTLRenderCommandEncoder> e = sun_open_pass(d, cb, PM_OBJ(id<MTLTexture>, d->shCloudShadowMap), nil, false, "Pure Metal cloud shadow", pipe);
        if (!e) return 0;
        bind_texture(d, e, PM_STAGE_FRAGMENT, PM_OBJ(id<MTLTexture>, d->shCloudShape), 0);
        bind_texture(d, e, PM_STAGE_FRAGMENT, PM_OBJ(id<MTLTexture>, d->shCloudWeather), 1);
        bind_bytes(d, e, PM_STAGE_FRAGMENT, &d->shCloud, sizeof(PMCloudParams), 0);
        cloud_close(d, e);
        d->shCloudShadowReady = 1;
        return 1;
    }
}

// The clouds of this frame over the world: trace (reduced resolution), temporal, upsample and composite into `colorView` (RGBA8Unorm or RGBA16Float, loaded and
// stored, rgb written), `depthView` read as a texture. Same contract as the other P1 steps (runs in the pass gap after the sun pass, or standalone). Returns 1 when
// the composite was encoded; 0 when skipped (nothing encoded: every refusal comes before the first encoder). Consumes the staged parameters.
PM_EXPORT int pm_shaders_clouds(PMDevice *d, void *colorView, void *depthView) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!d) return 0;
        int valid = d->shCloudValid;
        d->shCloudValid = 0;
        d->shCloudShadowReady = 0;
        if (!valid || !colorView || !depthView) return 0;
        id<MTLTexture> color = PM_OBJ(id<MTLTexture>, colorView);
        id<MTLTexture> depth = PM_OBJ(id<MTLTexture>, depthView);
        if (!temporal_depth_ok(depth.pixelFormat) || !(depth.usage & MTLTextureUsageShaderRead) || depth.storageMode == MTLStorageModeMemoryless
                || depth.sampleCount != 1 || depth.textureType != MTLTextureType2D) return 0;
        if (color.sampleCount != 1 || color.textureType != MTLTextureType2D || color.width != depth.width || color.height != depth.height
                || (color.pixelFormat != MTLPixelFormatRGBA8Unorm && color.pixelFormat != MTLPixelFormatRGBA16Float)
                || !(color.usage & MTLTextureUsageRenderTarget) || color.storageMode == MTLStorageModeMemoryless) return 0;
        const PMCloudParams *c = &d->shCloud;
        if (c->size[2] != (float)color.width || c->size[3] != (float)color.height || d->shCloudSky.size[0] != (float)color.width
                || d->shCloudSky.size[1] != (float)color.height) return 0;
        NSUInteger tw = (NSUInteger)(c->size[0] + 0.5f), th = (NSUInteger)(c->size[1] + 0.5f);
        if (tw < 1 || th < 1 || tw > color.width || th > color.height) return 0;
        end_blit(d);
        if (!cloud_noise_upload(d)) return 0;
        bool dbg0 = ((int)(c->haze[3] + 0.5f) == 0);
        int upIdx = (color.pixelFormat == MTLPixelFormatRGBA16Float ? 4 : 3) + (dbg0 ? 2 : 0);
        int trIdx = ((int)(c->march[2] + 0.5f) == 4) ? 7 : 1;
        id<MTLRenderPipelineState> trace = ensure_cloud_pipeline(d, trIdx);
        id<MTLRenderPipelineState> temporal = ensure_cloud_pipeline(d, 2);
        id<MTLRenderPipelineState> up = ensure_cloud_pipeline(d, upIdx);
        if (!trace || !temporal || !up || !ensure_cloud_targets(d, tw, th)) return 0;
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return 0;
        id<MTLTexture> tc = PM_OBJ(id<MTLTexture>, d->shCloudTraceC), tdp = PM_OBJ(id<MTLTexture>, d->shCloudTraceD);
        int prev = d->shCloudCur, next = prev ^ 1;
        id<MTLTexture> hcPrev = PM_OBJ(id<MTLTexture>, d->shCloudHistC[prev]), hdPrev = PM_OBJ(id<MTLTexture>, d->shCloudHistD[prev]);
        id<MTLTexture> hcNext = PM_OBJ(id<MTLTexture>, d->shCloudHistC[next]), hdNext = PM_OBJ(id<MTLTexture>, d->shCloudHistD[next]);
        PMCloudParams cp = *c;
        if (!d->shCloudHistValid) cp.delta[3] = 1.0f; // new targets: nothing to reproject
        // Interleave phase (x, y of the traced pixel in each 2x2 block), in the order of a 2x2 Bayer matrix.
        static const uint32_t phase[4][2] = { { 0, 0 }, { 1, 1 }, { 1, 0 }, { 0, 1 } };
        if (cp.delta[3] > 0.5f) d->shCloudFrame = 0; // a reset starts the cycle over (the same frame from history or from nothing is the same image)
        uint32_t ph = d->shCloudFrame++ & 3u;
        PMClFrame cf;
        cloud_fill_frame(&cf, &cp, &d->shCloudSky, phase[ph][0], phase[ph][1]);
        // 1. trace
        {
            id<MTLRenderCommandEncoder> e = sun_open_pass(d, cb, tc, tdp, false, "Pure Metal clouds", trace);
            if (!e) return 0;
            bind_texture(d, e, PM_STAGE_FRAGMENT, depth, 0);
            bind_texture(d, e, PM_STAGE_FRAGMENT, PM_OBJ(id<MTLTexture>, d->shCloudShape), 1);
            bind_texture(d, e, PM_STAGE_FRAGMENT, PM_OBJ(id<MTLTexture>, d->shCloudDetail), 2);
            bind_texture(d, e, PM_STAGE_FRAGMENT, PM_OBJ(id<MTLTexture>, d->shCloudWeather), 3);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, &cp, sizeof(cp), 0);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, &d->shCloudSky, sizeof(PMSkyParams), 1);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, &cf, sizeof(cf), 2);
            cloud_close(d, e);
        }
        // 2. temporal: trace + previous history -> next history (the trace alone on a reset)
        {
            id<MTLRenderCommandEncoder> e = sun_open_pass(d, cb, hcNext, hdNext, false, "Pure Metal clouds temporal", temporal);
            if (!e) return 0; // the composite below needs the history: skip it (the trace alone was encoded, harmless)
            bind_texture(d, e, PM_STAGE_FRAGMENT, tc, 0);
            bind_texture(d, e, PM_STAGE_FRAGMENT, tdp, 1);
            bind_texture(d, e, PM_STAGE_FRAGMENT, hcPrev, 2);
            bind_texture(d, e, PM_STAGE_FRAGMENT, hdPrev, 3);
            bind_texture(d, e, PM_STAGE_FRAGMENT, depth, 4);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, &cp, sizeof(cp), 0);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, &d->shCloudSky, sizeof(PMSkyParams), 1);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, &cf, sizeof(cf), 2);
            cloud_close(d, e);
        }
        d->shCloudCur = next;
        d->shCloudHistValid = 1;
        // 3. upsample and composite (full resolution, rgb only)
        {
            id<MTLRenderCommandEncoder> e = sun_open_pass(d, cb, color, nil, true, "Pure Metal cloud upsample", up);
            if (!e) return 0;
            bind_texture(d, e, PM_STAGE_FRAGMENT, depth, 0);
            bind_texture(d, e, PM_STAGE_FRAGMENT, hcNext, 1);
            bind_texture(d, e, PM_STAGE_FRAGMENT, hdNext, 2);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, &cp, sizeof(cp), 0);
            bind_bytes(d, e, PM_STAGE_VERTEX | PM_STAGE_FRAGMENT, &d->shCloudSky, sizeof(PMSkyParams), 1);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, &cf, sizeof(cf), 2);
            cloud_close(d, e);
        }
        d->shWaterClouds = 1; // phase 8: the water pass recomposites these clouds over the water it draws
        d->shCloudFresh = 1;  // phase 9: the shafts read this frame's transmittance
        return 1;
    }
}

// Frees the cloud targets and the shadow map (clouds turned off while Shaders stays on); the noise textures stay (small, rebuilt only with the device).
PM_EXPORT void pm_shaders_clouds_release(PMDevice *d) {
    if (!d) return;
    cloud_release_targets(d);
    pm_release(d->shCloudShadowMap);
    d->shCloudShadowMap = NULL;
    d->shCloudValid = d->shCloudShadowReady = 0;
    d->shCloudFailW = d->shCloudFailH = 0;
}

// ---------------------------------------------------------------------------------------------------------------
// Shaders phase 8: water (T + P1.5). See docs/SHADERS.md "Phase 8 as built".
//   P1 (after the sun pass, before the clouds): pm_shaders_water_prep snapshots the world color and depth (the seabed: opaque only, before the clouds are
//     composited) and, after a resize or a skipped frame, clears the mark buffer ("Pure Metal water mark").
//   T: the water variant of the translucent terrain pipelines (visual/WaterMarkPatch) marks the nearest water depth and an info word per pixel in the mark buffer
//     (pm_pass_bind_water binds it); on the OIT path it also discards the water from the OIT stages.
//   P1.5 (classic: before executeTranslucentAfterTerrain; OIT: before the composite): pm_shaders_water draws the sky and cloud hemisphere map ("Pure Metal water
//     sky"), on High the Hi-Z max pyramid of the snapshot depth ("Pure Metal water ssr"), then shades every water pixel that nothing is in front of ("Pure Metal
//     water": waves, Beer-Lambert absorption of the seabed, Fresnel reflection of the map or, on High, SSR, GGX sun and moon glint, vanilla fog, the clouds in
//     front recomposited, the MetalFX reactive weight) and clears the mark words it read.
// Library: the metal header, PM_SKY_FN, SHADERS_CLOUD_SHADER (CloudP, the cloud functions and cl_composite) and this. Fast math like the sun and cloud libraries;
// NaN and infinity are caught on the integer bits.
// WaterP mirrors PMWaterParams: inverse and forward effective (jittered) view-projection; size (w, h, 1 / w, 1 / h); cam (camera world position modulo 1024, w: blocks
// per pixel at distance 1); sun and moon (direction, w: glint strength); sunCol (w: 1 = the cloud shadow map is bound); moonCol (w: rain); amb (sky light on the water
// body, w: sun on the body); blk (block light color); wave (x still and y flowing slope, z ripple slope, w rain boost); offs (wave layer offsets, two per float4);
// absorb (x absorption scale, y turbidity, z scatter albedo, w refraction); misc (x debug view, y reactive strength, z clouds in the hemisphere map, w SSR distance);
// fog (vanilla environmental start, end, render distance start, end); fogCol (rgb, a); still, flow, over (atlas rectangles, used by the mark binding only); shadowO,
// shadowD (the cloud shadow lookup, as CloudShP in the sun shader).
static NSString *const SHADERS_WATER_SHADER = PM_MSL(
struct WaterP {
    float4x4 invVP; float4x4 vp;
    float4 size; float4 cam; float4 sun; float4 sunCol; float4 moon; float4 moonCol; float4 amb; float4 blk; float4 wave; float4 offs[4]; float4 absorb;
    float4 misc; float4 fog; float4 fogCol; float4 still; float4 flow; float4 over; float4 shadowO; float4 shadowD;
};
constant bool wa_fc_ssr [[function_constant(20)]];
constant bool wa_fc_clouds [[function_constant(21)]];
constant bool wa_fc_clear [[function_constant(22)]];
constant bool wa_fc_under [[function_constant(23)]];
constant bool wa_ssr_c = is_function_constant_defined(wa_fc_ssr) ? wa_fc_ssr : false;
constant bool wa_clouds_c = is_function_constant_defined(wa_fc_clouds) ? wa_fc_clouds : false;
constant bool wa_clear_c = is_function_constant_defined(wa_fc_clear) ? wa_fc_clear : false;
constant bool wa_under_c = is_function_constant_defined(wa_fc_under) ? wa_fc_under : false;
constexpr sampler wa_lin(coord::normalized, address::clamp_to_edge, filter::linear);
constexpr sampler wa_tile_s(coord::normalized, address::repeat, filter::linear, mip_filter::linear, max_anisotropy(1));
// The hemisphere map: the upper hemisphere folded octahedrally into a square (the horizon is the square's border); directions below the horizon read the horizon.
float2 wa_hemi_uv(float3 d) {
    float3 a = abs(d);
    float s = a.x + a.z + max(d.y, 0.0);
    float2 q = s > 1e-8 ? d.xz / s : float2(0.0);
    return float2(q.x + q.y, q.x - q.y) * 0.5 + 0.5;
}
float3 wa_hemi_dir(float2 uv) {
    float2 st = uv * 2.0 - 1.0;
    float2 q = float2(st.x + st.y, st.x - st.y) * 0.5;
    float y = max(1.0 - abs(q.x) - abs(q.y), 0.0);
    return normalize(float3(q.x, y, q.y));
}
// Sky and clouds of the hemisphere: pm_sky_color, and with clouds a short fixed march through the slab (24 steps at fixed positions, no detail noise, 3 light steps;
// the same phase, ambient and haze as the trace). rgb: radiance, a: cloud transmittance (1 without clouds).
fragment float4 pm_wa_hemi_fs(ClV in [[stage_in]], texture3d<float> shape [[texture(0)]], texture2d<float> weather [[texture(1)]],
                              constant CloudP &c [[buffer(0)]], constant PMSky &k [[buffer(1)]], constant WaterP &w [[buffer(2)]],
                              device uint *gate [[buffer(3)]]) {
    // The water Hi-Z gate (one texel does it; this pass runs every prepared frame, after the last frame's shading and before this frame's Hi-Z): gate[8] is set by
    // a shading pass that shaded water; it restarts a countdown of PM_WATER_GATE_HOLD frames (gate[9]), and the Hi-Z of this frame draws 3 vertices (gate[0],
    // an indirect draw block) while the countdown runs, else none. The countdown keeps a sliver of water flickering at the screen edge from toggling the pyramid.
    if (in.pos.x < 1.0 && in.pos.y < 1.0) {
        uint n = gate[8] != 0u ? 30u : (gate[9] > 0u ? gate[9] - 1u : 0u); // PM_WATER_GATE_HOLD
        gate[8] = 0u;
        gate[9] = n;
        gate[0] = n > 0u ? 3u : 0u;
    }
    float2 uv = in.pos.xy * (1.0 / 256.0); // PM_WATER_HEMI
    float3 dir = wa_hemi_dir(uv);
    float3 sky = pm_sky_color(dir, k);
    if (!wa_clouds_c) return pm_sky_finite(sky) ? float4(max(sky, 0.0), 1.0) : float4(0.0, 0.0, 0.0, 1.0);
    float3 cd = normalize(float3(dir.x, max(dir.y, 0.02), dir.z));
    float2 seg = cl_segment(c, cd);
    float t0 = seg.x, t1 = min(seg.y, c.slab.w);
    float3 L = float3(0.0);
    float T = 1.0, wsum = 0.0, dsum = 0.0;
    if (t1 > t0) {
        const uint N = 24u;
        float ds = (t1 - t0) / float(N);
        float3 Ld = c.light.xyz;
        float cosT = dot(cd, Ld);
        float ph = min(c.phase.y * cl_hg(cosT, c.phase.x) + c.phase.z * cl_hg(cosT, 0.90) + c.phase.w * cl_hg(cosT, c.misc.w), 8.0);
        float2 lh = Ld.xz * rsqrt(max(dot(Ld.xz, Ld.xz), 1e-8));
        float3 amb = 0.6 * pm_sky_color(float3(0.0, 1.0, 0.0), k) + 0.4 * pm_sky_color(normalize(float3(lh.x, 0.25, lh.y)), k);
        float3 ambTop = mix(float3(dot(amb, float3(0.2126, 0.7152, 0.0722))), amb, 0.65) * c.lightCol.w;
        float3 ambBot = ambTop * c.misc.y;
        float ms = c.misc.z;
        float norm = 1.0 / (1.0 + ms * (0.68 + 0.4624));
        for (uint i = 0u; i < N; i++) {
            float t = t0 + (float(i) + 0.5) * ds;
            float3 p = cd * t;
            float h = cl_alt(c, p);
            float hn = (h - c.slab.x) / c.slab.y;
            if (hn <= 0.0 || hn >= 1.0) continue;
            float2 nx = p.xz + c.cam.xz - c.wind.xy;
            float cv = cl_cover(c, weather, nx) * (1.0 - 0.35 * smoothstep(3000.0, 8000.0, t));
            float dens = cl_density(c, shape, shape, nx, h, hn, cv, 0.0, 24.0);
            if (dens <= 0.0) continue;
            float sig = dens * c.cov.z;
            float tau = cl_light_tau(c, shape, p, nx, cv, 0.5, 3u);
            float sun = ph * exp(-tau) + ms * ph * 0.5 * (0.68 * exp(-0.48 * tau) + 0.4624 * exp(-0.2304 * tau));
            float3 S = c.lightCol.rgb * (sun * norm) + mix(ambBot, ambTop, hn);
            float Ts = exp(-sig * ds);
            float a = T * (1.0 - Ts);
            L += S * a;
            dsum += t * a;
            wsum += a;
            T *= Ts;
            if (T < 0.02) break;
        }
    }
    float wd = wsum > 1e-5 ? dsum / wsum : t0;
    float s = abs(cd.y);
    float kb = k.zenith.w;
    float fogW = min(kb * rsqrt(max(sqrt(s * s * s * s + kb * kb * kb * kb), 1e-12)), 1.0);
    float far = smoothstep(c.haze.x * 0.8, c.haze.x + 1.0, wd);
    float dh = wd * c.haze.y;
    float haze = max(1.0 - exp(-dh * dh), fogW * far);
    T = mix(T, 1.0, haze);
    L *= 1.0 - haze;
    float4 o = float4(sky * T + L, T);
    return cl_fin4(o) ? clamp(o, 0.0, 60000.0) : float4(0.0, 0.0, 0.0, 1.0);
}
// The P1 snapshot: world color and depth into the snapshot targets; with wa_clear_c the mark words of the pixel are cleared too (first frame, resize, a frame whose
// water pass did not run). The mark buffer is otherwise cleared by the water pass as it reads it.
struct WaPrepOut { float4 color [[color(0)]]; float depth [[color(1)]]; };
fragment WaPrepOut pm_wa_prep_fs(ClV in [[stage_in]], texture2d<float, access::read> world [[texture(0)]], texture2d<float, access::read> depth [[texture(1)]],
                                 device uint *mark [[buffer(0)]], constant uint4 &sz [[buffer(1)]]) {
    uint2 px = uint2(in.pos.xy);
    WaPrepOut o;
    o.color = world.read(px);
    o.depth = depth.read(px).x;
    if (wa_clear_c && px.x < sz.x && px.y < sz.y) {
        uint i = (px.y * sz.x + px.x) * 3u;
        mark[i] = 0u;
        mark[i + 1u] = 0u;
        mark[i + 2u] = 0u;
    }
    return o;
}
// Hi-Z max pyramid (reverse Z: the nearest depth of the footprint). Level 0 is the snapshot depth itself; level n (size max(1, size >> n)) takes the max of the
// 2 x 2 texels of level n - 1 under it, the last row and column also the third one an odd size leaves. Levels alternate between two textures (odd levels in one, even
// in the other, mip n - 1 of a texture of half the size), so a pass never reads the texture it renders to. lv.xy: this level's size.
fragment float pm_wa_hiz_fs(ClV in [[stage_in]], texture2d<float, access::read> src [[texture(0)]], constant uint4 &lv [[buffer(0)]]) {
    uint2 px = uint2(in.pos.xy);
    uint2 lim = uint2(src.get_width(), src.get_height()) - 1u;
    uint2 b = min(px * 2u, lim);
    uint2 e = min(select(b + 1u, lim, px + 1u >= lv.xy), lim);
    float m = 0.0;
    for (uint y = b.y; y <= e.y; y++) for (uint x = b.x; x <= e.x; x++) m = max(m, src.read(uint2(x, y)).x);
    return m;
}
bool wa_fin(float x) { return (as_type<uint>(x) & 0x7f800000u) != 0x7f800000u; }
float3 wa_unproject(constant WaterP &w, float2 ndc, float z) {
    float4 h = w.invVP * float4(ndc, z, 1.0);
    return h.xyz / h.w;
}
// The ray of an NDC point from the camera center (two points of the ray: no division by a w that may be 0 at the near plane).
float3 wa_ray(constant WaterP &w, float2 ndc) {
    float4 a = w.invVP * float4(ndc, 1.0, 1.0);
    float4 b = w.invVP * float4(ndc, 0.5, 1.0);
    float3 d = (b.xyz * a.w - a.xyz * b.w) * sign(a.w * b.w);
    return d * rsqrt(max(dot(d, d), 1e-30));
}
float wa_linfog(float d, float s, float e) { return d <= s ? 0.0 : d >= e ? 1.0 : (d - s) / max(e - s, 1e-6); }
// The wave layers: an integer matrix k = (a, b) maps world x z to tile coordinates, u = (a x - b z, b x + a z) / 1024, so a camera wrap of 1024 blocks moves every
// layer by whole tiles (seamless); the tile period is 1024 / |k| blocks and the direction differs per layer. Four swell octaves and two ripple layers. Slopes are the
// RMS slope of each layer at amplitude 1.
constant float2 WA_K[6] = { float2(24.0, 7.0), float2(-33.0, 56.0), float2(-117.0, -44.0), float2(300.0, -125.0), float2(680.0, 420.0), float2(-1300.0, 1330.0) };
constant float WA_SLOPE[6] = { 0.20, 0.15, 0.10, 0.07, 0.05, 0.035 };
struct WaWave { float2 slope; float lost; float drawn; };
// Slope of the water surface at world position x z (blocks), with the screen footprint gradients gx gy (blocks per pixel along x and y, on the plane) and the isotropic
// footprint fp. The tile holds unit RMS slopes of a band of sinusoids (4 to 12 cycles per tile); each layer is faded out before its shortest wave gets under about 3
// pixels, and the slope variance it loses is returned (the glint widens by it instead of sparkling).
constant float2 WA_R[4] = { float2(24.0 / 1024.0, 7.0 / 1024.0), float2(-33.0 / 1024.0, 56.0 / 1024.0), float2(-117.0 / 1024.0, -44.0 / 1024.0), float2(300.0 / 1024.0, -125.0 / 1024.0) };
constant float2 WA_RN[4] = { float2(24.0 / 25.0, 7.0 / 25.0), float2(-33.0 / 65.0, 56.0 / 65.0), float2(-117.0 / 125.0, -44.0 / 125.0), float2(300.0 / 325.0, -125.0 / 325.0) };
constant float WA_LMIN[4] = { 1024.0 / 25.0 / 12.0, 1024.0 / 65.0 / 12.0, 1024.0 / 125.0 / 12.0, 1024.0 / 325.0 / 12.0 };
constant float WA_INV_LMIN[4] = { 25.0 * 12.0 / 1024.0, 65.0 * 12.0 / 1024.0, 125.0 * 12.0 / 1024.0, 325.0 * 12.0 / 1024.0 };
constant float WA_INV_CELL[12] = { 1.0, 0.5, 0.25, 0.125, 0.0625, 0.03125, 0.015625, 0.0078125, 0.00390625, 0.001953125, 0.0009765625, 0.00048828125 };
WaWave wa_waves(constant WaterP &w, texture2d<float> tile, float2 x, float2 gx, float2 gy, float fp, float amp, float ripple) {
    WaWave o;
    o.slope = float2(0.0);
    o.drawn = 0.0;
    // the two finest layers are not drawn (a calmer, more readable mirror); their slope variance still widens the glint
    o.lost = (WA_SLOPE[4] * WA_SLOPE[4] + WA_SLOPE[5] * WA_SLOPE[5]) * ripple * ripple;
    float invFp = 1.0 / max(fp, 1e-6);
    for (int i = 0; i < 4; i++) {
        float2 r = WA_R[i];
        float2 off = (i & 1) == 0 ? w.offs[i >> 1].xy : w.offs[i >> 1].zw;
        float2 u = float2(r.x * x.x - r.y * x.y, r.y * x.x + r.x * x.y) + off;
        float2 ux = float2(r.x * gx.x - r.y * gx.y, r.y * gx.x + r.x * gx.y);
        float2 uy = float2(r.x * gy.x - r.y * gy.y, r.y * gy.x + r.x * gy.y);
        float s = WA_SLOPE[i] * (i >= 3 ? ripple : amp);
        float f = saturate((WA_LMIN[i] * invFp - 3.0) * (1.0 / 3.0));
        // the slope variance this layer loses: all of it as it fades out, and the part inside the pixel while it is visible (Toksvig style), so the glint
        // widens instead of sparkling on sub-pixel waves
        float kf = fp * WA_INV_LMIN[i];
        float f2 = f * f;
        o.lost += s * s * ((1.0 - f2) + f2 * min(kf * kf, 1.0) * 0.5);
        if (f <= 0.0) continue;
        float2 g = tile.sample(wa_tile_s, u, gradient2d(ux, uy)).xy;
        // back to world axes (the inverse rotation; the tile holds unit RMS slopes)
        float2 rn = WA_RN[i];
        float2 gw = float2(rn.x * g.x + rn.y * g.y, -rn.y * g.x + rn.x * g.y);
        o.slope += gw * (s * f);
        o.drawn += s * s * f2;
    }
    return o;
}
// Phase 9, the underside seen from below: the two swell layers of wa_waves only (same lattice, clock and footprint fade; the underside needs no glint, so no
// lost variance), half the sampling cost.
float2 wa_swells(constant WaterP &w, texture2d<float> tile, float2 x, float2 gx, float2 gy, float fp, float amp) {
    float2 slope = float2(0.0);
    for (int i = 2; i < 4; i++) {
        float2 r = WA_K[i] * (1.0 / 1024.0);
        float kl = length(WA_K[i]);
        float2 off = (i & 1) == 0 ? w.offs[i >> 1].xy : w.offs[i >> 1].zw;
        float2 u = float2(r.x * x.x - r.y * x.y, r.y * x.x + r.x * x.y) + off;
        float2 ux = float2(r.x * gx.x - r.y * gx.y, r.y * gx.x + r.x * gx.y);
        float2 uy = float2(r.x * gy.x - r.y * gy.y, r.y * gy.x + r.x * gy.y);
        float f = saturate((1024.0 / kl / 12.0 / max(fp, 1e-6) - 3.0) / 3.0);
        if (f <= 0.0) continue;
        float2 g = tile.sample(wa_tile_s, u, gradient2d(ux, uy)).xy;
        float2 rn = WA_K[i] / kl;
        slope += float2(rn.x * g.x + rn.y * g.y, -rn.y * g.x + rn.x * g.y) * (WA_SLOPE[i] * amp * f);
    }
    return slope;
}
float wa_ggx(float ndh, float a2) { float d = ndh * ndh * (a2 - 1.0) + 1.0; return a2 / max(3.14159265 * d * d, 1e-8); }
float wa_vis(float ndl, float ndv, float a) { float k = a * 0.5; return 0.25 / max((ndl * (1.0 - k) + k) * (ndv * (1.0 - k) + k), 1e-4); }
// Screen space reflection (High) against the snapshot depth through the Hi-Z max pyramid: the reflected ray in screen space (pixels and NDC z, linear in the screen),
// a hierarchical walk (up a level after an empty cell, down when the ray may pass behind the nearest surface of the cell), then bisection at level 0 with a
// thickness test (a ray passing behind a thin object does not hit it). rgb: the snapshot color at the hit (point sampled), a: confidence (screen edge, ray length,
// rays toward the camera fade out).
float wa_hiz(texture2d<float, access::read> snapD, texture2d<float, access::read> hzOdd, texture2d<float, access::read> hzEven, uint2 c, int level) {
    if (level == 0) return snapD.read(c).x;
    return (level & 1) != 0 ? hzOdd.read(c, uint(level - 1)).x : hzEven.read(c, uint(level - 1)).x;
}
float4 wa_ssr(constant WaterP &w, texture2d<float, access::read> hzOdd, texture2d<float, access::read> hzEven, uint levels, texture2d<float, access::read> snapD,
              texture2d<float> snapC, float3 P, float3 R) {
    // misc.w: the ray length in blocks; negative: the half resolution march (High) walks the Hi-Z pyramid from level 1, so the ray advances in 2 x 2 pixel cells
    // and the level 0 steps are skipped; positive: full resolution (Ultra).
    float L = abs(w.misc.w);
    int minLevel = w.misc.w < 0.0 ? 1 : 0;
    // misc.z: a cost probe for the bench (0 normal, 1 64 blocks, 3 3 bisection steps, 4 no march, 5 64 steps, 6 the old 96 steps)
    int probe = int(w.misc.z);
    if (probe == 4) return float4(0.0);
    if (probe == 1) L = min(L, 64.0);
    // 48 Hi-Z steps (was 96: the owner look check found a very small difference for about 3 to 4 ms less on Ultra at 2940x1846)
    int maxIt = probe == 5 ? 64 : probe == 6 ? 96 : 48;
    float4 c0 = w.vp * float4(P, 1.0);
    float4 c1 = w.vp * float4(P + R * L, 1.0);
    if (c1.w < 0.05) {
        // clip the end to just in front of the camera plane
        float t = (c0.w - 0.05) / max(c0.w - c1.w, 1e-6);
        L *= t;
        c1 = w.vp * float4(P + R * L, 1.0);
    }
    if (!(c0.w > 1e-4) || !(c1.w > 1e-4)) return float4(0.0);
    float3 s0 = float3((c0.xy / c0.w * 0.5 + 0.5) * w.size.xy, c0.z / c0.w);
    float3 s1 = float3((c1.xy / c1.w * 0.5 + 0.5) * w.size.xy, c1.z / c1.w);
    float3 d = s1 - s0;
    float n = max(abs(d.x), abs(d.y));
    if (n < 1.0) return float4(0.0);
    float3 st = d / n;
    bool2 stSmall = abs(st.xy) < 1e-6;
    float2 invSt = select(1.0 / st.xy, float2(0.0), stSmall);
    float2 stepDir = step(0.0, st.xy);
    float4 invC2 = w.invVP[2];
    float t = 1.5, tPrev = 0.0;
    int level = minLevel;
    bool hit = false;
    float hitT = 0.0;
    for (int it = 0; it < maxIt && t < n; it++) {
        float3 p = s0 + st * t;
        if (p.x < 0.0 || p.y < 0.0 || p.x >= w.size.x || p.y >= w.size.y) break;
        float cell = float(1 << level);
        // t at the next cell boundary of this level (along the major axis direction of motion)
        float2 cp = floor(p.xy * WA_INV_CELL[level]);
        float2 nb = (cp + stepDir) * cell;
        float2 dt2 = select((nb - p.xy) * invSt, float2(1e9), stSmall);
        float tc = t + max(min(dt2.x, dt2.y), 0.0) + 0.01;
        float zEnd = s0.z + st.z * min(tc, n);
        float rayMin = min(p.z, zEnd);
        uint2 ls = max(uint2(w.size.xy) >> uint(level), uint2(1u));
        float zmax = wa_hiz(snapD, hzOdd, hzEven, min(uint2(max(cp, float2(0.0))), ls - 1u), level);
        if (rayMin >= zmax) {
            tPrev = t;
            t = tc;
            level = min(level + 1, int(levels) - 1);
            continue;
        }
        if (level > minLevel) { level--; continue; }
        // lowest level: the ray reaches behind this pixel's surface; thickness test in view distance (1 matmul instead of 2)
        float zs = snapD.read(uint2(p.xy)).x;
        if (p.z < zs && zs > 0.0) {
            float2 ndc = p.xy * w.size.zw * 2.0 - 1.0;
            float4 base = w.invVP * float4(ndc, 0.0, 1.0);
            float4 ha = base + invC2 * zs, hb = base + invC2 * max(p.z, 1e-7);
            float la = length(ha.xyz / ha.w);
            float behind = length(hb.xyz / hb.w) - la;
            if (behind < 0.6 + 0.03 * la) { hit = true; hitT = t; break; }
        }
        tPrev = t;
        t = tc;
    }
    if (!hit) return float4(0.0);
    // bisection between the last free sample and the hit
    float lo = tPrev, hi = hitT;
    int bisect = probe == 3 ? 3 : 5;
    for (int b = 0; b < bisect; b++) {
        float m = 0.5 * (lo + hi);
        float3 p = s0 + st * m;
        float zs = snapD.read(uint2(clamp(p.xy, float2(0.0), w.size.xy - 1.0))).x;
        if (p.z < zs) hi = m; else lo = m;
    }
    float3 ph = s0 + st * hi;
    uint2 q = uint2(clamp(ph.xy, float2(0.0), w.size.xy - 1.0));
    float4 col = snapC.read(q);
    float2 e = min(ph.xy, w.size.xy - ph.xy) * w.size.zw;
    float edge = saturate(min(e.x, e.y) / 0.06);
    float along = 1.0 - smoothstep(0.7, 1.0, hi / n);
    // rays heading back toward the camera leave the screen's information (what they would hit is behind what the camera sees): faded by the angle to the view
    // direction (P is camera relative). Not by R.y: near-horizontal rays are the reflections of the pillar bases and shores, the ones that must hit.
    float conf = edge * along * smoothstep(-0.25, 0.05, dot(R, normalize(P)));
    if (!cl_fin4(col)) return float4(0.0);
    return float4(max(col.rgb, 0.0), conf);
}
float3 wa_unpack_oct(uint u) {
    float2 o = float2(u & 65535u, u >> 16) * (2.0 / 65535.0) - 1.0;
    float3 n = float3(o.x, 1.0 - abs(o.x) - abs(o.y), o.y);
    if (n.y < 0.0) n.xz = (1.0 - abs(n.zx)) * select(float2(-1.0), float2(1.0), n.xz >= 0.0);
    return normalize(n);
}
float2 wa_under_plane_sl(constant WaterP &w, texture2d<float> tile, float2 pos, float2 gx, float2 gy, float f2, float f3, float ampU) {
    float2 sl = float2(0.0);
    if (f2 > 0.0) {
        const float2 r2 = float2(-117.0 / 1024.0, -44.0 / 1024.0);
        const float2 rn2 = float2(-117.0 / 125.0, -44.0 / 125.0);
        float2 u = float2(r2.x * pos.x - r2.y * pos.y, r2.y * pos.x + r2.x * pos.y) + w.offs[1].xy;
        float2 ux = float2(r2.x * gx.x - r2.y * gx.y, r2.y * gx.x + r2.x * gx.y);
        float2 uy = float2(r2.x * gy.x - r2.y * gy.y, r2.y * gy.x + r2.x * gy.y);
        float2 g = tile.sample(wa_tile_s, u, gradient2d(ux, uy)).xy;
        sl += float2(rn2.x * g.x + rn2.y * g.y, -rn2.y * g.x + rn2.x * g.y) * (0.10 * ampU * f2);
    }
    if (f3 > 0.0) {
        const float2 r3 = float2(300.0 / 1024.0, -125.0 / 1024.0);
        const float2 rn3 = float2(300.0 / 325.0, -125.0 / 325.0);
        float2 u = float2(r3.x * pos.x - r3.y * pos.y, r3.y * pos.x + r3.x * pos.y) + w.offs[1].zw;
        float2 ux = float2(r3.x * gx.x - r3.y * gx.y, r3.y * gx.x + r3.x * gx.y);
        float2 uy = float2(r3.x * gy.x - r3.y * gy.y, r3.y * gy.x + r3.x * gy.y);
        float2 g = tile.sample(wa_tile_s, u, gradient2d(ux, uy)).xy;
        sl += float2(rn3.x * g.x + rn3.y * g.y, -rn3.y * g.x + rn3.x * g.y) * (0.07 * ampU * f3);
    }
    return sl;
}
struct WaShade { float4 color; float depth; bool keep; };
// Shades one pixel: keep = false leaves it as it was (no water, or something in front of the water).
WaShade wa_shade(constant WaterP &w, constant PMSky &k, float2 fpos, float4 dst, device uint *mark,
                 texture2d<float> snapC, texture2d<float, access::read> snapD, texture2d<float> hemi, texture2d<float> tile,
                 texture2d<float> cloudSh, texture2d<float, access::read> hzOdd, texture2d<float, access::read> hzEven, uint hizLevels, constant CloudP &c, texture2d<float> hc,
                 texture2d<float, access::read> hdep, float3 skyAmbIn, float2 cloudTIn) {
    WaShade o;
    o.color = dst;
    o.depth = 0.0;
    o.keep = false;
    uint2 px = uint2(fpos);
    uint W = uint(w.size.x);
    if (px.x >= W || px.y >= uint(w.size.y)) return o;
    uint idx = (px.y * W + px.x) * 3u;
    uint key = mark[idx];
    if (key == 0u) return o;
    uint info = mark[idx + 1u];
    uint npack = mark[idx + 2u];
    mark[idx] = 0u;
    mark[idx + 1u] = 0u;
    mark[idx + 2u] = 0u;
    uint dbg = uint(w.misc.x + 0.5);
    float zW = as_type<float>(key);
    // (something nearer than the water, glass, a boat, an entity, terrain hiding this water, fails the pass's depth test against the water depth)
    if (!(zW > 0.0) || zW > 1.0) return o;
    if (wa_under_c) {
        // Unified water-to-air underwater shading for all faces 1..6 (flat ceiling, sloped flowing water, and vertical waterfall sides):
        // uses the exact packed geometric normal from WaterMarkPatch, triplanar 2D ripples, unified Snell/Fresnel optics, and refracted snapC/snapD lookup.
        uint face = (info >> 27) & 7u;
        if (face == 0u && w.blk.w <= 1.5) return o;
        float2 ndc = (floor(fpos) + 0.5) * w.size.zw * 2.0 - 1.0;
        float4 h = w.invVP * float4(ndc, zW, 1.0);
        float3 P = h.xyz / h.w;
        float4 c2 = w.invVP[2];
        bool c2Ok = abs(c2.w) > 1e-12;
        float3 C = c2Ok ? c2.xyz / c2.w : float3(0.0);
        if (!cl_fin4(float4(C, 0.0)) || dot(C, C) > 64.0) { C = float3(0.0); c2Ok = false; }
        float3 V = P - C;
        float dist = length(V);
        V = V / max(dist, 1e-6);
        bool flow = (info & (1u << 30)) != 0u;
        float3 fcU = max(w.fogCol.rgb, 0.0);
        float fbU = clamp(fcU.b, 0.04, 1.0);
        float3 aquaU = mix(fcU, float3(max(fcU.r, fbU * 0.25) * 0.60, max(fcU.g, fbU * 0.72) * 0.88, fbU * 0.86), 0.78);
        float3 rgb;
        if (face >= 1u) {
            float3 Ng = npack != 0u ? wa_unpack_oct(npack) : (face == 1u ? float3(0.0, -1.0, 0.0) : face == 2u ? float3(1.0, 0.0, 0.0)
                : face == 3u ? float3(-1.0, 0.0, 0.0) : face == 4u ? float3(0.0, 0.0, 1.0) : face == 5u ? float3(0.0, 0.0, -1.0) : float3(0.0, -1.0, 0.0));
            if (dot(Ng, V) > 0.0) Ng = -Ng;
            float fpu = dist * w.cam.w;
            float invFpu = 1.0 / max(fpu, 1e-6);
            const float lmin2 = 1024.0 / 125.0 / 12.0;
            const float lmin3 = 1024.0 / 325.0 / 12.0;
            float f2 = saturate((lmin2 * invFpu - 3.0) * (1.0 / 3.0));
            float f3 = saturate((lmin3 * invFpu - 3.0) * (1.0 / 3.0));
            // Same calm ripple amplitude across still/flow transitions for seamless continuity.
            float ampU = 0.40 * (1.0 + w.wave.w * w.moonCol.w);
            float3 G = float3(0.0);
            if (f2 > 0.0 || f3 > 0.0) {
                // Local plane ray-intersection derivatives for exact 3D footprint gradients on any face orientation.
                float3 dx3 = float3(fpu, 0.0, 0.0), dy3 = float3(0.0, 0.0, fpu);
                if (c2Ok) {
                    float sgn = (h.w * c2.w) >= 0.0 ? 1.0 : -1.0;
                    float3 r0 = (h.xyz * c2.w - c2.xyz * h.w) * sgn;
                    float4 c0 = w.invVP[0], c1 = w.invVP[1];
                    float3 rxU = r0 + (c0.xyz * c2.w - c2.xyz * c0.w) * (2.0 * w.size.z * sgn);
                    float3 ryU = r0 + (c1.xyz * c2.w - c2.xyz * c1.w) * (2.0 * w.size.w * sgn);
                    float denom0 = dot(Ng, P - C);
                    float dxD = dot(Ng, rxU), dyD = dot(Ng, ryU);
                    if (dxD * denom0 > 0.0 && dxD * dxD > 1e-10 * dot(rxU, rxU)) dx3 = (C + rxU * (denom0 / dxD)) - P;
                    if (dyD * denom0 > 0.0 && dyD * dyD > 1e-10 * dot(ryU, ryU)) dy3 = (C + ryU * (denom0 / dyD)) - P;
                    float glen = max(length(dx3), length(dy3));
                    if (glen > 64.0 * fpu) { float sc = 64.0 * fpu / glen; dx3 *= sc; dy3 *= sc; }
                }
                float3 X = P + w.cam.xyz;
                float3 aN = abs(Ng);
                float3 tw = aN * aN; tw = tw * tw;
                tw /= max(tw.x + tw.y + tw.z, 1e-6);
                if (tw.y > 0.005) {
                    float2 sl = wa_under_plane_sl(w, tile, X.xz, dx3.xz, dy3.xz, f2, f3, ampU);
                    G += float3(sl.x, 0.0, sl.y) * tw.y;
                }
                if (tw.x > 0.005) {
                    float2 sl = wa_under_plane_sl(w, tile, X.zy, dx3.zy, dy3.zy, f2, f3, ampU);
                    G += float3(0.0, sl.y, sl.x) * tw.x;
                }
                if (tw.z > 0.005) {
                    float2 sl = wa_under_plane_sl(w, tile, X.xy, dx3.xy, dy3.xy, f2, f3, ampU);
                    G += float3(sl.x, sl.y, 0.0) * tw.z;
                }
                G -= Ng * dot(G, Ng);
            }
            float3 Nd = normalize(Ng + G);
            float ci = -dot(Nd, V);
            if (ci < 0.02) {
                Nd = normalize(mix(Ng, Nd, 0.25));
                ci = max(-dot(Nd, V), 0.02);
            }
            ci = clamp(ci, 0.02, 1.0);
            const float eta = 1.333;
            float kk = 1.0 - eta * eta * (1.0 - ci * ci);
            float F = 1.0;
            float3 Lair = float3(0.0);
            if (kk > 0.0) {
                float ct = sqrt(kk);
                float3 Tr = normalize(eta * V + (eta * ci - ct) * Nd);
                // Exact unpolarized Fresnel (water -> air): reaches 1.0 continuously at the critical angle.
                float rs = (eta * ci - ct) / max(eta * ci + ct, 1e-5);
                float rp = (ci - eta * ct) / max(ci + eta * ct, 1e-5);
                F = clamp(0.5 * (rs * rs + rp * rp), 0.0, 1.0);
                // Sky/sun fallback along refracted ray Tr.
                float sky = float((info >> 19) & 15u) * (1.0 / 15.0);
                float skyVis = smoothstep(0.30, 1.0, sky);
                float sv2 = skyVis * skyVis;
                float3 skyCol;
                if (Tr.y >= -0.02) {
                    float3 TrUp = Tr.y < 0.0 ? normalize(float3(Tr.x, 0.0, Tr.z)) : Tr;
                    skyCol = max(hemi.sample(wa_lin, wa_hemi_uv(TrUp)).rgb, 0.0) * (1.30 * sv2);
                    float tws = 1.5 * w.cam.w * (1.0 + 1.0 / max(ct, 0.15));
                    float lk = 1.0 / (1.0 / 6500.0 + 0.5 * tws * tws);
                    skyCol += w.sunCol.rgb * (1.6 * w.sun.w * (lk * (1.0 / 6500.0)) * exp2(-(1.0 - dot(TrUp, w.sun.xyz)) * lk * 1.44269504f) * sv2);
                    skyCol *= clamp(1.0 + 0.45 * dot(G.xz, w.sun.xz * rsqrt(max(dot(w.sun.xz, w.sun.xz), 1e-4))), 0.85, 1.20);
                } else {
                    skyCol = aquaU * 0.85;
                }
                // Trace refracted ray P + t*Tr against opaque snapD/snapC so blocks/leaves behind waterfalls or ceilings refract cleanly.
                float3 hitCol = skyCol;
                float hitW = 0.0;
                const float steps[6] = { 0.35, 0.9, 2.0, 4.0, 8.0, 16.0 };
                for (int si = 0; si < 6; si++) {
                    float4 cp = w.vp * float4(P + Tr * steps[si], 1.0);
                    if (cp.w <= 1e-4) break;
                    float2 suv = cp.xy / cp.w * 0.5 + 0.5;
                    if (any(suv < 0.0) || any(suv > 1.0)) break;
                    float rayZ = cp.z / cp.w;
                    uint2 spx = uint2(clamp(suv * w.size.xy, float2(0.0), w.size.xy - 1.0));
                    float zs = snapD.read(spx).x;
                    if (zs > 0.0 && zs < zW && rayZ <= zs) {
                        float2 ef = min(suv, 1.0 - suv);
                        hitW = saturate(min(ef.x, ef.y) * 16.0);
                        hitCol = max(snapC.sample(wa_lin, suv).rgb, 0.0);
                        break;
                    }
                }
                Lair = mix(skyCol, hitCol, hitW);
            }
            // Unified liquid-water TIR reflection on every face.
            float rip = clamp(dot(G, float3(2.4, 2.0, 2.2)), -0.32, 0.45);
            float3 Lwater = aquaU * (0.72 + 0.30 * rip) + float3(0.04, 0.12, 0.15) * pow(max(rip, 0.0), 1.4);
            rgb = Lair * (1.0 - F) + Lwater * F;
            if (dbg == 2u) rgb = Nd * 0.5 + 0.5;
            if (dbg == 3u) rgb = float3(kk > 0.0 ? 1.0 : 0.0, 1.0, 0.0);
        } else {
            // face == 0 on OIT path (top seen from above while head is under water): vanilla fallback
            float3 tint = float3(float(info & 63u) * (1.0 / 63.0), float((info >> 6) & 127u) * (1.0 / 127.0), float((info >> 13) & 63u) * (1.0 / 63.0));
            float sky = float((info >> 19) & 15u) * (1.0 / 15.0);
            rgb = tint * w.offs[3].rgb * (sky * sky) + max(dst.rgb, 0.0) * w.offs[3].w;
        }
        float fogu = max(wa_linfog(length(P), w.fog.x, w.fog.y), wa_linfog(max(length(P.xz), abs(P.y)), w.fog.z, w.fog.w)) * w.fogCol.a;
        rgb = mix(rgb, w.fogCol.rgb, saturate(fogu));
        if (dbg == 1u) {
            float3 tint = float3(float(info & 63u) * (1.0 / 63.0), float((info >> 6) & 127u) * (1.0 / 127.0), float((info >> 13) & 63u) * (1.0 / 63.0));
            rgb = tint * 0.5 + float3(flow ? 0.3 : 0.0, 0.0, face == 1u ? 0.3 : 0.0);
        }
        if (!cl_fin4(float4(rgb, 1.0))) rgb = dst.rgb;
        o.color = float4(clamp(rgb, 0.0, 60000.0), dst.a);
        o.depth = zW;
        o.keep = true;
        return o;
    }
    float3 tint = float3(float(info & 63u) / 63.0, float((info >> 6) & 127u) / 127.0, float((info >> 13) & 63u) / 63.0);
    float sky = float((info >> 19) & 15u) / 15.0;
    float blk = float((info >> 23) & 15u) / 15.0;
    uint face = (info >> 27) & 7u;
    bool flow = (info & (1u << 30)) != 0u;
    float2 ndc = (floor(fpos) + 0.5) * w.size.zw * 2.0 - 1.0;
    float4 hP = w.invVP * float4(ndc, zW, 1.0);
    float3 P = hP.xyz / hP.w;
    float4 ch = w.invVP[2];
    bool chOk = abs(ch.w) > 1e-12;
    float3 C = chOk ? ch.xyz / ch.w : float3(0.0);
    if (!cl_fin4(float4(C, 0.0)) || dot(C, C) > 64.0) { C = float3(0.0); chOk = false; }
    float3 V = P - C;
    float dist = length(V);
    V = V / max(dist, 1e-6);
    float3 Ng = face == 1u ? float3(0.0, -1.0, 0.0) : face == 2u ? float3(1.0, 0.0, 0.0) : face == 3u ? float3(-1.0, 0.0, 0.0)
        : face == 4u ? float3(0.0, 0.0, 1.0) : face == 5u ? float3(0.0, 0.0, -1.0) : float3(0.0, 1.0, 0.0);
    bool flat = face == 0u || face == 6u;
    bool side = face >= 2u && face <= 5u;
    float rain = w.moonCol.w;
    float amp = (flow ? w.wave.y : w.wave.x) * (1.0 + w.wave.w * rain);
    float ripple = w.wave.z * (1.0 + 2.0 * w.wave.w * rain) * (flow ? 1.4 : 1.0);
    float3 N = Ng;
    float lost = 0.0, drawn = 0.0;
    float2 slope = float2(0.0);
    float fp = dist * w.cam.w;
    if (flat && -V.y > 0.0) {
        // Linear ray derivatives on the horizontal water plane (eliminates 4 full 4x4 matrix multiplies per water pixel).
        float hgt = P.y - C.y;
        float2 gx = float2(fp, 0.0), gy = float2(0.0, fp);
        if (chOk) {
            float sgn = (hP.w * ch.w) >= 0.0 ? 1.0 : -1.0;
            float3 r0 = (hP.xyz * ch.w - ch.xyz * hP.w) * sgn;
            float4 c0 = w.invVP[0], c1 = w.invVP[1];
            float3 rx = r0 + (c0.xyz * ch.w - ch.xyz * c0.w) * (2.0 * w.size.z * sgn);
            float3 ry = r0 + (c1.xyz * ch.w - ch.xyz * c1.w) * (2.0 * w.size.w * sgn);
            if (rx.y < 0.0 && rx.y * rx.y > 1e-10 * dot(rx, rx)) gx = (C + rx * (hgt / rx.y)).xz - P.xz;
            if (ry.y < 0.0 && ry.y * ry.y > 1e-10 * dot(ry, ry)) gy = (C + ry * (hgt / ry.y)).xz - P.xz;
            float glen = max(length(gx), length(gy));
            if (glen > 64.0 * fp) { float sc = 64.0 * fp / glen; gx *= sc; gy *= sc; }
        }
        WaWave wv = wa_waves(w, tile, P.xz + w.cam.xz, gx, gy, fp, amp, ripple);
        lost = wv.lost;
        drawn = wv.drawn;
        slope = wv.slope;
        N = normalize(float3(-wv.slope.x, 1.0, -wv.slope.y));
    } else if (side) {
        // Falling water / waterfall side faces: downward-scrolling ripples so waterfalls match realistic water.
        float horiz = (face <= 3u ? P.z + w.cam.z : P.x + w.cam.x);
        float vert = P.y + w.cam.y;
        float2 u1 = float2(horiz * 0.22, vert * 0.14 + w.offs[1].x * 16.0);
        float2 u2 = float2(horiz * 0.45 - 0.17, vert * 0.28 + w.offs[1].z * 12.0);
        float mLod = clamp(log2(max(dist * 0.05, 1.0)), 0.0, 4.0);
        float2 g = (tile.sample(wa_tile_s, u1, level(mLod)).xy * 0.14 + tile.sample(wa_tile_s, u2, level(mLod)).xy * 0.09) * amp;
        float3 T = face <= 3u ? float3(0.0, 0.0, 1.0) : float3(1.0, 0.0, 0.0);
        N = normalize(Ng + T * g.x + float3(0.0, 1.0, 0.0) * g.y);
        slope = g;
    }
    float3 vv = -V;
    float ndv = dot(N, vv);
    if (ndv < 0.02) {
        // waves facing away from the camera at grazing angles: bend toward the camera (no black facets)
        N = normalize(N + vv * (0.02 - ndv));
        ndv = max(dot(N, vv), 0.02);
    }
    float3 R = reflect(V, N);
    if (flat && R.y < 0.01) { R.y = 0.01; R = normalize(R); }
    float F = 0.05 + 0.95 * pow(1.0 - saturate(ndv), 3.3);
    // reflection: sky and clouds, shaded by the water's sky light (no bright sky reflected in caves or under trees)
    float skyVis = smoothstep(0.30, 1.0, sky);
    skyVis *= skyVis;
    float4 hm = hemi.sample(wa_lin, wa_hemi_uv(R));
    if (rain > 0.01) {
        // rain roughens the surface below what the waves resolve: the overcast sky is reflected blurred (four more taps around R), not as the sharp light and
        // dark cloud patches the wave normals would scatter across the water
        float3 t1 = normalize(cross(R, float3(0.0, 1.0, 0.0)) + float3(1e-4, 0.0, 0.0));
        float3 t2 = cross(R, t1);
        float sp = 0.18 * rain;
        hm.rgb += hemi.sample(wa_lin, wa_hemi_uv(normalize(R + t1 * sp))).rgb + hemi.sample(wa_lin, wa_hemi_uv(normalize(R - t1 * sp))).rgb
            + hemi.sample(wa_lin, wa_hemi_uv(normalize(R + t2 * sp))).rgb + hemi.sample(wa_lin, wa_hemi_uv(normalize(R - t2 * sp))).rgb;
        hm.rgb *= 0.2;
    }
    float3 refl = max(hm.rgb, 0.0) * skyVis;
    if (wa_ssr_c && flat && w.misc.w != 0.0 && hizLevels != 0u) {
        float4 ss = wa_ssr(w, hzOdd, hzEven, hizLevels, snapD, snapC, P, R);
        refl = mix(refl, ss.rgb, saturate(ss.a));
    }
    // glint: GGX, the roughness widening at grazing angles and by the wave detail the footprint lost; the sun under a cloud (cloud shadow map, else the hemisphere's
    // cloud transmittance toward it) or below the horizon gives none; the moon by its phase
    float a = 0.038 + 0.08 * pow(1.0 - ndv, 4.0);
    float a2 = min(a * a + 2.0 * lost, 0.5);
    // The glint sees the resolved waves at 0.45 of their slope, the rest of their variance as roughness: crisp BSL-style sparkle without hard swell blobs.
    float3 Nw = flat ? normalize(float3(-slope.x * 0.45, 1.0, -slope.y * 0.45)) : N;
    float a2w = min(a2 + 2.0 * (1.0 - 0.45 * 0.45) * drawn, 0.5);
    float3 glint = float3(0.0);
    if (w.sun.w > 0.0 && flat) {
        float3 L = w.sun.xyz;
        float3 H = normalize(L + vv);
        float ndl = dot(Ng, L), ndh = saturate(dot(Nw, H));
        if (ndl > 0.0) {
            float cloudT = cloudTIn.x;
            if (w.sunCol.w > 0.5) {
                float tt = max((w.shadowD.w - P.y) / max(w.shadowD.y, 0.03), 0.0);
                float2 suv = (P.xz + w.shadowD.xz * tt - w.shadowO.xy) * w.shadowO.z;
                float2 e = abs(suv - 0.5) * 2.0;
                float tr = cloudSh.sample(wa_lin, suv).x;
                cloudT = mix(cloudT, saturate(tr), 1.0 - smoothstep(0.75, 1.0, max(e.x, e.y)));
            }
            float spec = wa_ggx(ndh, max(a2w, 1e-4)) * wa_vis(ndl, ndv, sqrt(max(a2w, 1e-4))) * ndl;
            float Fh = 0.02 + 0.98 * pow(1.0 - saturate(dot(H, vv)), 5.0);
            glint += w.sunCol.rgb * (min(spec, 400.0) * Fh * w.sun.w * cloudT * cloudT * skyVis);
        }
    }
    if (w.moon.w > 0.0 && flat) {
        float3 L = w.moon.xyz;
        float3 H = normalize(L + vv);
        float ndl = dot(Ng, L), ndh = saturate(dot(Nw, H));
        if (ndl > 0.0) {
            float a2m = min(a2w * 1.5 + 0.001, 0.5);
            float cloudT = cloudTIn.y;
            float spec = wa_ggx(ndh, a2m) * wa_vis(ndl, ndv, sqrt(a2m)) * ndl;
            float Fh = 0.02 + 0.98 * pow(1.0 - saturate(dot(H, vv)), 5.0);
            glint += w.moonCol.rgb * (min(spec, 400.0) * Fh * w.moon.w * cloudT * skyVis);
        }
    }
    // the water body: the seabed seen through the water (refracted where the offset pixel is also behind this water), Beer-Lambert along the view path plus the
    // seabed's own depth below the surface (light comes down to it first), and the light the water scatters toward the camera
    float3 sigma = w.absorb.x * (-log(max(tint, float3(0.02)))) + w.absorb.y;
    // the refraction offset (pixels) grows with the water depth at this pixel: none at the shore line
    float zS0 = snapD.read(px).x;
    float th0 = 64.0;
    if (zS0 > 0.0 && zS0 <= 1.0) th0 = length(wa_unproject(w, ndc, zS0) - P);
    float2 off = (flat || side) ? (flat ? float2(N.x, N.z) : slope) * (w.absorb.w * saturate(th0 * 0.5) / max(fp, 1e-4)) : float2(0.0);
    off = clamp(off, -48.0, 48.0);
    // continuous (bilinear) so the refraction never snaps from pixel to pixel; refused where the offset point is not behind this water (the pillar's edge)
    float2 sp = clamp(floor(fpos) + 0.5 + off, float2(0.5), w.size.xy - 0.5);
    uint2 pq = uint2(sp);
    float zS = snapD.read(pq).x;
    if (!(zS < zW)) { pq = px; zS = zS0; sp = floor(fpos) + 0.5; }
    float3 S = max(snapC.sample(wa_lin, sp * w.size.zw).rgb, 0.0);
    float thick = 64.0, below = 16.0;
    float3 Pb = P;
    if (zS > 0.0 && zS <= 1.0) {
        Pb = wa_unproject(w, (float2(pq) + 0.5) * w.size.zw * 2.0 - 1.0, zS);
        thick = clamp(length(Pb - P), 0.0, 64.0);
        below = clamp(P.y - Pb.y, 0.0, 64.0);
    }
    float3 Tv = exp(-sigma * thick);
    float3 Td = exp(-sigma * below * 0.28);
    float sunBody = max(w.sun.y, 0.0) * w.amb.w * smoothstep(-0.05, 0.1, w.sun.y);
    // Subtle sunlit seabed caustics through shallow clear water (BSL-inspired, 1 cheap tile tap using seabed world xz).
    if (flat && zS > 0.0 && zS <= 1.0 && thick < 18.0 && w.sun.w > 0.0) {
        float2 cuv = (Pb.xz + w.cam.xz) * 0.09 + w.offs[1].xy * 2.0;
        float2 cg = tile.sample(wa_tile_s, cuv, level(clamp(log2(max(dist * 0.04, 1.0)), 0.0, 4.0))).xy;
        float caust = pow(saturate(1.0 - length(cg) * 0.65), 3.0);
        float cStr = (1.0 - rain) * sky * sky * smoothstep(0.05, 0.35, w.sun.y) * exp(-thick * 0.14) * saturate(thick * 1.5);
        S *= 1.0 + caust * cStr * 0.45;
    }
    // sky light on the water body (the hemisphere map straight up and toward the sun, see wa_body_sky): the same for every pixel, evaluated once per frame in the
    // vertex stage (pm_wa_vs) and handed over flat
    float3 skyAmb = skyAmbIn;
    float3 light = skyAmb * w.amb.rgb * (sky * sky) + w.sunCol.rgb * sunBody * sky + w.blk.rgb * (blk * blk);
    // softened tint: clean teal-blue depth gradient (BSL-style); low sun warms the water subtly at sunset
    float lowSun = smoothstep(-0.02, 0.04, w.sun.y) * (1.0 - smoothstep(0.08, 0.35, w.sun.y));
    float3 scatter = pow(tint, float3(0.80, 0.48, 0.45)) * w.absorb.z * light + sqrt(tint) * w.sunCol.rgb * (0.22 * lowSun * sky);
    float3 body = S * Tv * Td + scatter * (1.0 - Tv);
    // Soft shoreline contact foam / edge brightening where shallow water meets terrain
    float shore = flat && zS > 0.0 && zS <= 1.0 ? (1.0 - smoothstep(0.02, 0.32, thick)) * saturate(thick * 10.0) * sky : 0.0;
    body = mix(body, max(body, light * 0.85), shore * 0.16);
    // the body never darker than vanilla's water under the same sky light: vanilla's translucent texture over the seabed (offs[3].rgb: vanilla's lightmap at
    // full sky light times the texture's average and alpha, w: 1 - alpha, the share of the seabed vanilla lets through at any depth)
    body = max(body, tint * w.offs[3].rgb * (sky * sky) + max(snapC.read(px).rgb, 0.0) * w.offs[3].w);
    // Upward faces reflect at full Fresnel; waterfall side faces reflect softly so falling water looks glossy and realistic too.
    float Fr = flat ? F : (side ? F * 0.65 : 0.0);
    float3 rgb = mix(body, refl, Fr) + glint;
    // vanilla's fog over the water (the same distances as the terrain shader: spherical and cylindrical, camera relative)
    float fogv = max(wa_linfog(length(P), w.fog.x, w.fog.y), wa_linfog(max(length(P.xz), abs(P.y)), w.fog.z, w.fog.w)) * w.fogCol.a;
    rgb = mix(rgb, w.fogCol.rgb, saturate(fogv));
    if (wa_clouds_c) {
        float4 cl = cl_composite(c, k, fpos, zW, hc, hdep, 0u);
        rgb = rgb * cl.a + cl.rgb;
    }
    if (dbg == 1u) rgb = tint * 0.5 + float3(flow ? 0.3 : 0.0, flat ? 0.3 : 0.0, 0.0);
    else if (dbg == 2u) rgb = N * 0.5 + 0.5;
    else if (dbg == 3u) rgb = refl + glint;
    else if (dbg == 4u) rgb = body; // tests only: the water body alone
    else if (dbg == 5u) rgb = glint; // the glint alone
    else if (dbg == 6u) rgb = tint; // the biome water color of the vertex (F3 + K "view water tint")
    else if (dbg == 7u) rgb = Tv; // the seabed's share through the water (F3 + K "view water absorption": black deep, bright shallow)
    else if (dbg == 8u) rgb = light; // the sky, sun and block light on the water body (F3 + K "view water light")
    else if (dbg == 13u) rgb = float3(0.5); // tests only: a constant (the water pixels of a frame)
    else if (dbg == 14u) rgb = float3(0.0);

    if (!cl_fin4(float4(rgb, 1.0))) rgb = dst.rgb;
    float alpha = dst.a;
    if (w.misc.y > 0.0) {
        float gl = dot(glint, float3(0.2126, 0.7152, 0.0722));
        alpha = max(dst.a, saturate(F * 1.5 + gl * 0.25) * w.misc.y);
    }
    o.color = float4(clamp(rgb, 0.0, 60000.0), alpha);
    o.depth = zW;
    o.keep = true;
    return o;
}
// Drawn inside the world pass (pm_shaders_water_inpass): the world color through programmable blending, the water depth as the fragment depth (the pass's
// depth test, greater or equal, keeps whatever is nearer); pixels without water are discarded after their mark words are cleared. The mark buffer is in raster
// order group 0, as in the marking terrain variants: on the classic path they draw in this same encoder, and the group orders their writes before this read.
struct WaV { float4 pos [[position]]; float3 skyAmb [[flat]]; float2 cloudT [[flat]]; };
// The per frame constants of the shading, evaluated in the vertex stage (3 invocations) instead of once per water pixel: the body's sky light, the cosine weighted
// mean of the hemisphere map (zenith, 4 taps at 62 degrees, 4 at 28; the sun side light the mean of 4 taps around the sun's azimuth; not single points: one cloud puff
// drifting through the zenith or the sun direction would brighten or darken the whole lake at once), and the cloud transmittance toward the sun and the moon.
vertex WaV pm_wa_vs(uint vid [[vertex_id]], texture2d<float> hemi [[texture(3)]], constant WaterP &w [[buffer(0)]], constant PMSky &k [[buffer(1)]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    WaV o;
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    float2 sh = w.sun.xz;
    sh = dot(sh, sh) > 1e-6 ? normalize(sh) : float2(1.0, 0.0);
    float3 skyUp = hemi.sample(wa_lin, float2(0.5)).rgb * 0.2;
    float3 skySun = float3(0.0);
    for (int i = 0; i < 4; i++) {
        float az = 0.7853982 + 1.5707963 * float(i);
        float ca = cos(az), sa = sin(az);
        skyUp += hemi.sample(wa_lin, wa_hemi_uv(float3(0.4695 * ca, 0.8829, 0.4695 * sa))).rgb * 0.12;
        skyUp += hemi.sample(wa_lin, wa_hemi_uv(float3(0.8829 * sa, 0.4695, 0.8829 * ca))).rgb * 0.08;
        float d = (float(i) - 1.5) * 0.3;
        float cd = cos(d), sd = sin(d);
        float2 sd2 = float2(sh.x * cd - sh.y * sd, sh.x * sd + sh.y * cd);
        skySun += hemi.sample(wa_lin, wa_hemi_uv(normalize(float3(sd2.x * 0.96, i < 2 ? 0.27 : 0.5, sd2.y * 0.96)))).rgb * 0.25;
    }
    skyUp = max(skyUp, 0.0);
    skySun = max(skySun, 0.0);
    if (uint(w.misc.x + 0.5) == 9u) {
        // A/B (F3 + K "water body: clear sky light"): the body's sky light from the analytic clear sky, no hemisphere map and no clouds in it
        skyUp = max(pm_sky_color(float3(0.0, 1.0, 0.0), k), 0.0);
        skySun = max(pm_sky_color(normalize(float3(sh.x * 0.96, 0.27, sh.y * 0.96)), k), 0.0);
    }
    // the zenith's color mostly neutralized (the tint already makes the body blue; a blue sky times a blue tint reads as ultramarine), the sun side's kept
    skyUp = mix(float3(dot(skyUp, float3(0.2126, 0.7152, 0.0722))), skyUp, 0.35);
    o.skyAmb = 0.5 * (skyUp + skySun);
    o.cloudT = float2(hemi.sample(wa_lin, wa_hemi_uv(w.sun.xyz)).a, hemi.sample(wa_lin, wa_hemi_uv(w.moon.xyz)).a);
    return o;
}
struct WaOut { float4 color [[color(0)]]; float depth [[depth(any)]]; };
fragment WaOut pm_wa_shade_fs(WaV in [[stage_in]], float4 dst [[color(0)]], device uint *mark [[buffer(3), raster_order_group(0)]],
                              texture2d<float> snapC [[texture(1)]], texture2d<float, access::read> snapD [[texture(2)]],
                              texture2d<float> hemi [[texture(3)]], texture2d<float> tile [[texture(4)]], texture2d<float> cloudSh [[texture(5)]],
                              texture2d<float, access::read> hzOdd [[texture(6)]], texture2d<float, access::read> hzEven [[texture(9)]], texture2d<float> hc [[texture(7)]],
                              texture2d<float, access::read> hdep [[texture(8)]],
                              constant WaterP &w [[buffer(0)]], constant PMSky &k [[buffer(1)]], constant CloudP &c [[buffer(2)]], constant uint4 &lv [[buffer(4)]],
                              device uint *gate [[buffer(5)]]) {
    // SSR only when this frame's Hi-Z was built (the gate's indirect block drew 3 vertices); otherwise the sky reflection alone, never an older pyramid (the
    // first frame as water comes back into view after the gate closed).
    uint levels = wa_ssr_c && gate[0] == 0u ? 0u : lv.x;
    WaShade s = wa_shade(w, k, in.pos.xy, dst, mark, snapC, snapD, hemi, tile, cloudSh, hzOdd, hzEven, levels, c, hc, hdep, in.skyAmb, in.cloudT);
    // Water shaded: restart the gate's countdown at the next frame's hemisphere pass (one lane per SIMD group writes).
    if (s.keep && simd_is_first()) gate[8] = 1u;
    if (!s.keep) discard_fragment();
    WaOut o;
    o.color = s.color;
    o.depth = s.depth;
    return o;
}
);

#define PM_WATER_HEMI 256
#define PM_WATER_TILE 256
#define PM_WATER_HIZ_LEVELS 7
#define PM_WATER_GATE_HOLD 30 // frames the water Hi-Z keeps being built after the last frame that shaded water (also in pm_wa_hemi_fs)
// Pipelines: [0] hemisphere, [1] hemisphere with clouds, [2] prep, [3] prep with the mark clear, [4] Hi-Z, [5..20] the shading, drawn inside the open world pass:
// 5 + (depth Depth32Float_Stencil8 ? 8 : 0) + (RGBA16F ? 4 : 0) + (SSR ? 2 : 0) + (clouds ? 1 : 0); [21..24] the shading under water (phase 9, no SSR, no
// clouds): 21 + (depth Depth32Float_Stencil8 ? 2 : 0) + (RGBA16F ? 1 : 0).
static id<MTLRenderPipelineState> ensure_water_pipeline(PMDevice *d, int which) {
    if (which < 0 || which >= 25) return nil;
    if (d->shWaterPipe[which]) return PM_OBJ(id<MTLRenderPipelineState>, d->shWaterPipe[which]);
    if (d->shWaterPipeFailed[which] || d->shWaterLibFailed) return nil;
    NSError *error = nil;
    if (!d->shWaterLibrary) {
        NSString *src = [[@"#include <metal_stdlib>\nusing namespace metal;\n" PM_SKY_FN stringByAppendingString:SHADERS_CLOUD_SHADER]
            stringByAppendingString:SHADERS_WATER_SHADER];
        id<MTLLibrary> lib = pm_new_library(d, src, shaders_sun_options(), &error);
        if (!lib) {
            d->shWaterLibFailed = 1;
            NSLog(@"Pure Metal: the water shader failed to compile (%@); the shaders water is off", error.localizedDescription);
            return nil;
        }
        d->shWaterLibrary = pm_retain(lib);
    }
    id<MTLLibrary> lib = PM_OBJ(id<MTLLibrary>, d->shWaterLibrary);
    // Every function is specialized (all three constants set, also where the function does not read them), as the dev game's API validation wants.
    bool ssr = false, clouds = false, clear = false, under = false;
    NSString *fn = nil;
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    if (which <= 1) {
        fn = @"pm_wa_hemi_fs"; clouds = which == 1;
        p.label = @"Pure Metal water sky";
        p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
    } else if (which <= 3) {
        fn = @"pm_wa_prep_fs"; clear = which == 3;
        p.label = @"Pure Metal water mark";
        p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
        p.colorAttachments[1].pixelFormat = MTLPixelFormatR32Float;
    } else if (which == 4) {
        fn = @"pm_wa_hiz_fs";
        p.label = @"Pure Metal water ssr";
        p.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
    } else if (which >= 21) {
        int v = which - 21;
        under = true;
        fn = @"pm_wa_shade_fs";
        p.label = @"Pure Metal water";
        p.colorAttachments[0].pixelFormat = (v & 1) ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA8Unorm;
        p.depthAttachmentPixelFormat = (v & 2) ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatDepth32Float;
        if (v & 2) p.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    } else {
        int v = which - 5;
        ssr = (v & 2) != 0; clouds = (v & 1) != 0;
        fn = @"pm_wa_shade_fs";
        p.label = @"Pure Metal water";
        p.colorAttachments[0].pixelFormat = (v & 4) ? MTLPixelFormatRGBA16Float : MTLPixelFormatRGBA8Unorm;
        p.depthAttachmentPixelFormat = (v & 8) ? MTLPixelFormatDepth32Float_Stencil8 : MTLPixelFormatDepth32Float;
        if (v & 8) p.stencilAttachmentPixelFormat = MTLPixelFormatDepth32Float_Stencil8;
    }
    MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
    [cv setConstantValue:&ssr type:MTLDataTypeBool atIndex:20];
    [cv setConstantValue:&clouds type:MTLDataTypeBool atIndex:21];
    [cv setConstantValue:&clear type:MTLDataTypeBool atIndex:22];
    [cv setConstantValue:&under type:MTLDataTypeBool atIndex:23];
    p.vertexFunction = [lib newFunctionWithName:which >= 5 ? @"pm_wa_vs" : @"pm_cl_vs" constantValues:cv error:&error];
    p.fragmentFunction = p.vertexFunction ? [lib newFunctionWithName:fn constantValues:cv error:&error] : nil;
    id<MTLRenderPipelineState> state = p.fragmentFunction ? [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error] : nil;
    if (!state) {
        d->shWaterPipeFailed[which] = 1;
        NSLog(@"Pure Metal: the water pipeline %d failed to build (%@); the shaders water is off", which, error.localizedDescription);
        return nil;
    }
    d->shWaterPipe[which] = pm_retain(state);
    return state;
}

static void water_release_targets(PMDevice *d) {
    void **all[] = { &d->shWaterMark, &d->shWaterSnapC, &d->shWaterSnapD, &d->shWaterHiz, &d->shWaterHiz2, &d->shWaterHemi, &d->shWaterGate };
    for (size_t i = 0; i < sizeof(all) / sizeof(all[0]); i++) { pm_release(*all[i]); *all[i] = NULL; }
    for (int i = 0; i < 14; i++) { pm_release(d->shWaterHizView[i]); d->shWaterHizView[i] = NULL; }
    d->shWaterHizLevels = 0;
    d->shWaterW = d->shWaterH = 0;
    d->shWaterPrepared = 0;
    d->shWaterDirty = 1;
}

// The wave slope tile (RG16Float, mipmapped, baked once on the CPU): a height field of sinusoids on the integer lattice of the tile, 4 to 12 cycles per tile (the
// shortest wave is 1/12 of the tile), random phases and a 1/|k|^2 amplitude falloff, as slopes dh/du normalized to a unit RMS slope magnitude. Mips are box filtered.
static uint16_t water_half(float f) {
    __fp16 h = (__fp16)f;
    uint16_t u;
    memcpy(&u, &h, 2);
    return u;
}

static int water_tile_upload(PMDevice *d) {
    if (d->shWaterTile) return 1;
    if (d->shWaterTileFailed) return 0;
    const int N = PM_WATER_TILE;
    int levels = 1;
    while ((N >> levels) >= 1) levels++;
    float *sx = calloc((size_t)N * N * 2, sizeof(float));
    if (!sx) { d->shWaterTileFailed = 1; return 0; }
    uint32_t seed = 0x9e3779b9u;
    double sum2 = 0.0;
    float table[512];
    for (int i = 0; i < 512; i++) table[i] = sinf((float)i * (float)(2.0 * M_PI / 512.0));
    for (int ky = -12; ky <= 12; ky++) for (int kx = -12; kx <= 12; kx++) {
        int k2 = kx * kx + ky * ky;
        if (k2 < 16 || k2 > 144) continue;
        if (ky < 0 || (ky == 0 && kx < 0)) continue; // one of each +k, -k pair
        seed = seed * 1664525u + 1013904223u;
        int phase = (int)(seed >> 23);
        seed = seed * 1664525u + 1013904223u;
        float amp = (0.6f + 0.8f * (float)(seed >> 8) / 16777216.0f) / (float)k2;
        for (int y = 0; y < N; y++) for (int x = 0; x < N; x++) {
            // h = a cos(2 pi (k.u) + phi): dh/du = -a 2 pi k sin(...)
            int arg = ((kx * x + ky * y) * 512 / N + phase) & 511;
            float sn = table[arg] * amp * (float)(2.0 * M_PI);
            sx[((size_t)y * N + x) * 2] -= sn * (float)kx;
            sx[((size_t)y * N + x) * 2 + 1] -= sn * (float)ky;
        }
    }
    for (size_t i = 0; i < (size_t)N * N * 2; i++) sum2 += (double)sx[i] * sx[i];
    float norm = (float)(1.0 / sqrt(sum2 / ((double)N * N) + 1e-30));
    {
        // the underside TIR early-out in the water shader assumes |g| <= 2.75 for every tile sample (convex combinations of mip 0 texels, plus half rounding)
        double mx2 = 0.0;
        for (size_t i = 0; i < (size_t)N * N; i++) {
            double a = (double)sx[i * 2] * norm, b = (double)sx[i * 2 + 1] * norm;
            mx2 = fmax(mx2, a * a + b * b);
        }
        if (mx2 * (1.0 + 1.0 / 512.0) > 2.75 * 2.75) {
            free(sx);
            d->shWaterTileFailed = 1;
            NSLog(@"Pure Metal: the water wave tile exceeds the slope bound of the underside early-out; the shaders water is off");
            return 0;
        }
    }
    size_t total = 0;
    for (int l = 0; l < levels; l++) { int s = N >> l; total += (size_t)s * s * 4; }
    id<MTLBuffer> staging = [DEV_MTL(d) newBufferWithLength:total options:MTLResourceStorageModeShared];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:N height:N mipmapped:YES];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tile = [DEV_MTL(d) newTextureWithDescriptor:td];
    if (!staging || !tile) {
        free(sx);
        d->shWaterTileFailed = 1;
        NSLog(@"Pure Metal: could not allocate the water wave tile; the shaders water is off");
        return 0;
    }
    tile.label = @"Pure Metal water waves";
    uint16_t *dst = staging.contents;
    float *cur = sx;
    size_t off = 0;
    for (int l = 0; l < levels; l++) {
        int s = N >> l;
        for (size_t i = 0; i < (size_t)s * s * 2; i++) dst[off / 2 + i] = water_half(cur[i] * norm);
        off += (size_t)s * s * 4;
        if (l + 1 < levels) {
            int h = s >> 1;
            for (int y = 0; y < h; y++) for (int x = 0; x < h; x++) for (int c = 0; c < 2; c++) {
                float a = cur[((size_t)(2 * y) * s + 2 * x) * 2 + c] + cur[((size_t)(2 * y) * s + 2 * x + 1) * 2 + c]
                    + cur[((size_t)(2 * y + 1) * s + 2 * x) * 2 + c] + cur[((size_t)(2 * y + 1) * s + 2 * x + 1) * 2 + c];
                cur[((size_t)y * h + x) * 2 + c] = a * 0.25f; // in place: row y of the half level only overwrites rows already read
            }
        }
    }
    free(sx);
    void *hb = pm_retain(staging), *ht = pm_retain(tile);
    id<MTLBlitCommandEncoder> blit = blit_encoder(d, 1);
    if (!blit) { pm_release(hb); pm_release(ht); return 0; }
    off = 0;
    for (int l = 0; l < levels; l++) {
        int s = N >> l;
        PM_IF_M4(d) m4_blit_deps(d, &d->blitHaz, (id<MTL4ComputeCommandEncoder>)blit, hb, tex_key_ptr(ht), true);
        [blit copyFromBuffer:staging sourceOffset:off sourceBytesPerRow:(NSUInteger)s * 4 sourceBytesPerImage:(NSUInteger)s * s * 4
                  sourceSize:MTLSizeMake((NSUInteger)s, (NSUInteger)s, 1) toTexture:tile destinationSlice:0 destinationLevel:(NSUInteger)l
           destinationOrigin:MTLOriginMake(0, 0, 0)];
        off += (size_t)s * s * 4;
    }
    end_blit(d);
    pm_release(hb);
    d->shWaterTile = ht;
    return 1;
}

// The per-size targets: mark buffer, snapshot color and depth, the hemisphere map; with `ssr` the two Hi-Z textures and their level views. False on failure.
static int ensure_water_targets(PMDevice *d, NSUInteger w, NSUInteger h, bool ssr) {
    if (d->shWaterMark && d->shWaterW == w && d->shWaterH == h && (!ssr || d->shWaterHizLevels > 0)) return 1;
    if (d->shWaterFailW == w && d->shWaterFailH == h) return 0;
    if (!(d->shWaterMark && d->shWaterW == w && d->shWaterH == h)) {
        water_release_targets(d);
        id<MTLBuffer> mark = [DEV_MTL(d) newBufferWithLength:(NSUInteger)w * h * 12 options:MTLResourceStorageModePrivate];
        id<MTLTexture> sc = sun_target(d, MTLPixelFormatRGBA16Float, w, h, @"Pure Metal water snapshot");
        id<MTLTexture> sd = sun_target(d, MTLPixelFormatR32Float, w, h, @"Pure Metal water snapshot depth");
        id<MTLTexture> hm = sun_target(d, MTLPixelFormatRGBA16Float, PM_WATER_HEMI, PM_WATER_HEMI, @"Pure Metal water sky");
        // The gate (see pm_wa_hemi_fs): the indirect draw block of the Hi-Z (3 vertices, 1 instance), the "water shaded" word and the countdown, which starts full:
        // the first frames build the Hi-Z (water is assumed on screen until the shading finds none for PM_WATER_GATE_HOLD frames).
        const uint32_t gateInit[12] = { 3, 1, 0, 0, 0, 0, 0, 0, 0, PM_WATER_GATE_HOLD, 0, 0 };
        id<MTLBuffer> gate = [DEV_MTL(d) newBufferWithBytes:gateInit length:sizeof(gateInit) options:MTLResourceStorageModeShared];
        if (!mark || !sc || !sd || !hm || !gate) {
            d->shWaterFailW = w; d->shWaterFailH = h;
            NSLog(@"Pure Metal: could not allocate the water targets (%lux%lu); the shaders water is skipped at this size", (unsigned long)w, (unsigned long)h);
            return 0;
        }
        mark.label = @"Pure Metal water mark";
        d->shWaterMark = pm_retain(mark);
        d->shWaterSnapC = pm_retain(sc);
        d->shWaterSnapD = pm_retain(sd);
        d->shWaterHemi = pm_retain(hm);
        gate.label = @"Pure Metal water gate";
        d->shWaterGate = pm_retain(gate);
        d->shWaterW = w; d->shWaterH = h;
        d->shWaterDirty = 1;
    }
    if (ssr && d->shWaterHizLevels == 0) {
        NSUInteger bw = w > 1 ? w >> 1 : 1, bh = h > 1 ? h >> 1 : 1;
        int levels = 1;
        while (levels < PM_WATER_HIZ_LEVELS && ((w >> levels) >= 2 || (h >> levels) >= 2)) levels++;
        // levels: pyramid levels including 0 (the snapshot); textures hold mips 0 .. levels - 2
        NSUInteger mips = (NSUInteger)(levels > 1 ? levels - 1 : 1);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:bw height:bh mipmapped:YES];
        td.mipmapLevelCount = mips;
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        id<MTLTexture> a = [DEV_MTL(d) newTextureWithDescriptor:td];
        id<MTLTexture> b = [DEV_MTL(d) newTextureWithDescriptor:td];
        if (!a || !b || levels < 2) {
            NSLog(@"Pure Metal: could not allocate the water Hi-Z (%lux%lu); the water reflections fall back to the sky", (unsigned long)w, (unsigned long)h);
            return 1; // the water itself still runs (shWaterHizLevels stays 0: no SSR)
        }
        a.label = @"Pure Metal water hiz odd";
        b.label = @"Pure Metal water hiz even";
        d->shWaterHiz = pm_retain(a);
        d->shWaterHiz2 = pm_retain(b);
        for (int n = 1; n < levels; n++) {
            id<MTLTexture> t = (n & 1) ? a : b;
            id<MTLTexture> v = [t newTextureViewWithPixelFormat:MTLPixelFormatR32Float textureType:MTLTextureType2D levels:NSMakeRange((NSUInteger)(n - 1), 1)
                                                         slices:NSMakeRange(0, 1)];
            if (!v) { for (int i = 0; i < 14; i++) { pm_release(d->shWaterHizView[i]); d->shWaterHizView[i] = NULL; }
                pm_release(d->shWaterHiz); pm_release(d->shWaterHiz2); d->shWaterHiz = d->shWaterHiz2 = NULL; return 1; }
            d->shWaterHizView[n] = pm_retain(v);
        }
        d->shWaterHizLevels = levels;
    }
    return 1;
}

// Stages the water parameter block (PMWaterParams) and a copy of the sky block for this frame. Refused (0, nothing staged) for a wrong size or a non-finite value.
PM_EXPORT int pm_shaders_water_params(PMDevice *d, const void *params, int bytes, const void *sky, int skyBytes) {
    if (!d) return 0;
    d->shWaterValid = 0;
    if (!params || bytes != (int)sizeof(PMWaterParams) || !sky || skyBytes != (int)sizeof(PMSkyParams)) return 0;
    const uint32_t *w = (const uint32_t *)params;
    for (size_t i = 0; i < sizeof(PMWaterParams) / 4; i++) if ((w[i] & 0x7f800000u) == 0x7f800000u) return 0;
    w = (const uint32_t *)sky;
    for (size_t i = 0; i < sizeof(PMSkyParams) / 4; i++) if ((w[i] & 0x7f800000u) == 0x7f800000u) return 0;
    const PMWaterParams *p = (const PMWaterParams *)params;
    if (!(p->size[0] >= 1.0f && p->size[1] >= 1.0f && p->size[0] <= 16384.0f && p->size[1] <= 16384.0f && p->cam[3] > 0.0f)) return 0;
    memcpy(&d->shWater, params, sizeof(PMWaterParams));
    memcpy(&d->shWaterSky, sky, sizeof(PMSkyParams));
    d->shWaterValid = 1;
    return 1;
}

// P1, after the sun pass and before the clouds: the snapshot of the world color and depth (the seabed and the SSR source; the clouds are not in it), the mark
// clear when the buffer is not known to be clear, and the frame's cloud shadow lookup. Opens the mark binding (pm_pass_bind_water) until pm_shaders_water.
// `colorView` (RGBA8Unorm or RGBA16Float) must be shader-readable. 1 when prepared.
PM_EXPORT int pm_shaders_water_prep(PMDevice *d, void *colorView, void *depthView) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!d) return 0;
        if (d->shWaterPrepared) d->shWaterDirty = 1; // the last prep was never consumed: its marks may still be in the buffer
        d->shWaterPrepared = 0;
        int valid = d->shWaterValid;
        d->shWaterValid = 0;
        if (!valid || !colorView || !depthView) return 0;
        id<MTLTexture> color = PM_OBJ(id<MTLTexture>, colorView);
        id<MTLTexture> depth = PM_OBJ(id<MTLTexture>, depthView);
        if (!temporal_depth_ok(depth.pixelFormat) || !(depth.usage & MTLTextureUsageShaderRead) || depth.storageMode == MTLStorageModeMemoryless
                || depth.sampleCount != 1 || depth.textureType != MTLTextureType2D) return 0;
        if (color.sampleCount != 1 || color.textureType != MTLTextureType2D || color.width != depth.width || color.height != depth.height
                || (color.pixelFormat != MTLPixelFormatRGBA8Unorm && color.pixelFormat != MTLPixelFormatRGBA16Float)
                || color.storageMode == MTLStorageModeMemoryless) return 0;
        if (!(color.usage & MTLTextureUsageShaderRead)) {
            if (!d->shWaterReadLogged) {
                d->shWaterReadLogged = 1;
                NSLog(@"Pure Metal: the world color is not shader-readable; the shaders water is off");
            }
            return 0;
        }
        if (d->shWater.size[0] != (float)color.width || d->shWater.size[1] != (float)color.height) return 0;
        bool ssr = d->shWater.misc[3] != 0.0f;
        // Take the opaque snapshot underwater too so non-flat/waterfall faces (sideU) can refract the clean world behind them instead of showing vanilla's water texture.
        bool slim = false;
        end_blit(d);
        if (!water_tile_upload(d)) return 0;
        if (!ensure_water_targets(d, color.width, color.height, ssr)) return 0;
        bool clear = d->shWaterDirty;
        id<MTLRenderPipelineState> pipe = ensure_water_pipeline(d, clear ? 3 : 2);
        if (!pipe) return 0;
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return 0;
        if (slim && clear) {
            // the slim pass clears the mark buffer alone (a fill, no snapshot)
            id<MTLBuffer> mark = PM_OBJ(id<MTLBuffer>, d->shWaterMark);
            id<MTLBlitCommandEncoder> blit = blit_encoder(d, 3);
            if (!blit) return 0;
            PM_IF_M4(d) m4_blit_deps(d, &d->blitHaz, (id<MTL4ComputeCommandEncoder>)blit, NULL, d->shWaterMark, true);
            [blit fillBuffer:mark range:NSMakeRange(0, mark.length) value:0];
            end_blit(d);
        } else if (!slim) {
        id<MTLBuffer> mark = PM_OBJ(id<MTLBuffer>, d->shWaterMark);
        id<MTLRenderCommandEncoder> e = sun_open_pass4(d, cb, PM_OBJ(id<MTLTexture>, d->shWaterSnapC), PM_OBJ(id<MTLTexture>, d->shWaterSnapD), nil, nil, false,
                                                       "Pure Metal water mark", pipe);
        if (!e) return 0;
        uint32_t sz[4] = { (uint32_t)color.width, (uint32_t)color.height, 0, 0 };
        bind_texture(d, e, PM_STAGE_FRAGMENT, color, 0);
        bind_texture(d, e, PM_STAGE_FRAGMENT, depth, 1);
        bool m4Bound = false;
        PM_IF_M4(d) {
            m4_use(d, (id<MTL4CommandEncoder>)e, (__bridge void *)mark, MTLStageFragment, true, true, "water mark clear");
            m4_set_buffer(d, 0, mark, 0);
            m4Bound = true;
        }
        if (!m4Bound) [e setFragmentBuffer:mark offset:0 atIndex:0];
        bind_bytes(d, e, PM_STAGE_FRAGMENT, sz, sizeof(sz), 1);
        sun_close_pass(d, e);
        }
        d->shWaterDirty = 0;
        // The cloud shadow map of this frame (traced before the sun pass) gates the sun glint.
        PMCloudShadowLookup csl;
        int csh = d->shCloudShadowReady && d->shCloudShadowMap;
        cloud_shadow_lookup(d, csh, &csl);
        memcpy(d->shWater.shadowO, csl.origin, sizeof(csl.origin));
        memcpy(d->shWater.shadowD, csl.dir, sizeof(csl.dir));
        d->shWater.sunCol[3] = csh ? 1.0f : 0.0f;
        d->shWaterCloudSh = csh;
        d->shWaterClouds = 0; // set by pm_shaders_clouds, which runs after this in the same gap
        d->shWaterPrepared = 1;
        d->shAtSnapFresh = !slim; // phase 9: the opaque depth of this frame for the shaft mask (the slim under water prep takes none)
        return 1;
    }
}

// The terrain mark binding for the water variant of a terrain pipeline (WaterMarkPatch): the mark buffer at fragment buffer 28 (written: atomic max) and the info
// block (water sprite rectangles and the buffer size) at 29, in the open render pass. 0 when no prep is open (the caller then must not draw the variant).
PM_EXPORT int pm_pass_bind_water(PMDevice *d) {
    PM_ENC_SCOPE(PM_ENC_BIND);
    @autoreleasepool {
        if (!d || !d->render || !d->shWaterPrepared || !d->shWaterMark) return 0;
        id<MTLRenderCommandEncoder> e = REN(d);
        id<MTLBuffer> mark = PM_OBJ(id<MTLBuffer>, d->shWaterMark);
        struct { float still[4], flow[4], over[4]; uint32_t size[4]; } info;
        memcpy(info.still, d->shWater.still, sizeof(info.still));
        memcpy(info.flow, d->shWater.flow, sizeof(info.flow));
        memcpy(info.over, d->shWater.over, sizeof(info.over));
        info.size[0] = (uint32_t)d->shWaterW; info.size[1] = (uint32_t)d->shWaterH; info.size[2] = info.size[3] = 0;
        PM_IF_M4(d) {
            m4_use(d, (id<MTL4CommandEncoder>)e, (__bridge void *)mark, MTLStageFragment, true, true, "water mark");
            m4_set_buffer(d, 28, mark, 0);
            m4_set_bytes(d, 29, &info, sizeof(info));
            return 1;
        }
        [e setFragmentBuffer:mark offset:0 atIndex:28];
        [e setFragmentBytes:&info length:sizeof(info) atIndex:29];
        return 1;
    }
}

// Waving Leaves: replaces the sprite class grid (w x h bytes, WavePatch.GRID_INDEX; 0 still, 0x80 leaf, 0x40 plus a 6 bit height for a plant). A null grid or a
// bad size clears it (the wave variants then never bind). 1 = a grid is held.
PM_EXPORT int pm_wave_grid(PMDevice *d, const uint8_t *grid, int w, int h) {
    @autoreleasepool {
        if (!d) return 0;
        id<MTLBuffer> b = nil;
        if (grid && w >= 1 && h >= 1 && w <= 16384 && h <= 16384) {
            b = [DEV_MTL(d) newBufferWithBytes:grid length:(NSUInteger)w * (NSUInteger)h options:MTLResourceStorageModeShared];
        }
        void *old = d->waveGrid;
        d->waveGrid = b ? pm_retain(b) : NULL;
        d->waveW = b ? w : 0;
        d->waveH = b ? h : 0;
        pm_release(old);
        return b ? 1 : 0;
    }
}

// Waving Leaves, per frame: the 12 floats of PmWave (phase[4], cfg[4], cam[4]); the atlas size in cfg is the grid's. Refused (0) for a non finite value.
PM_EXPORT int pm_wave_params(PMDevice *d, const float *params) {
    if (!d) return 0;
    d->waveParamsOk = 0;
    if (!params) return 0;
    const uint32_t *w = (const uint32_t *)params;
    for (int i = 0; i < 12; i++) if ((w[i] & 0x7f800000u) == 0x7f800000u) return 0;
    memcpy(d->waveParams, params, sizeof(d->waveParams));
    d->waveParamsOk = 1;
    return 1;
}

// The vertex bindings of a wave variant draw: the grid at vertex buffer 30 and the frame block at 27, in the open render pass. 0 when there is no grid or no
// block this frame (the caller then draws the stock state).
PM_EXPORT int pm_pass_bind_wave(PMDevice *d) {
    PM_ENC_SCOPE(PM_ENC_BIND);
    @autoreleasepool {
        if (!d || !d->render || !d->waveGrid || !d->waveParamsOk) return 0;
        id<MTLRenderCommandEncoder> e = REN(d);
        id<MTLBuffer> grid = PM_OBJ(id<MTLBuffer>, d->waveGrid);
        float block[12];
        memcpy(block, d->waveParams, sizeof(block));
        block[6] = (float)d->waveW;
        block[7] = (float)d->waveH;
        PM_IF_M4(d) {
            m4_use(d, (id<MTL4CommandEncoder>)e, (__bridge void *)grid, MTLStageVertex, true, false, "wave grid");
            m4_set_buffer(d, 30, grid, 0);
            m4_set_bytes(d, 27, block, sizeof(block));
            return 1;
        }
        [e setVertexBuffer:grid offset:0 atIndex:30];
        [e setVertexBytes:block length:sizeof(block) atIndex:27];
        return 1;
    }
}

// Distant Horizons LOD shader params (28 floats: sunDir, sunCol, ambCol, hazeCol, glowCol, cam, skyCol). NULL clears.
PM_EXPORT int pm_dh_params(PMDevice *d, const float *params) {
    if (!d) return 0;
    d->dhParamsOk = 0;
    if (!params) return 0;
    const uint32_t *w = (const uint32_t *)params;
    for (int i = 0; i < 28; i++) if ((w[i] & 0x7f800000u) == 0x7f800000u) return 0;
    memcpy(d->dhParams, params, sizeof(d->dhParams));
    d->dhParamsOk = 1;
    return 1;
}

// Fragment binding for Distant Horizons terrain shader variant (PmDhParams at fragment buffer 27).
PM_EXPORT int pm_pass_bind_dh(PMDevice *d) {
    PM_ENC_SCOPE(PM_ENC_BIND);
    @autoreleasepool {
        if (!d || !d->render || !d->dhParamsOk) return 0;
        id<MTLRenderCommandEncoder> e = REN(d);
        PM_IF_M4(d) {
            MTLGPUAddress addr = m4_inline(d, d->dhParams, sizeof(d->dhParams));
            if (!addr) return 0;
            m4_table_address(d, 27, addr);
            return 1;
        }
        [e setFragmentBytes:d->dhParams length:sizeof(d->dhParams) atIndex:27];
        return 1;
    }
}

// P1, after the clouds (same gap as the prep): the sky and cloud hemisphere map and, on High, the Hi-Z pyramid of the snapshot depth, for this frame's P1.5. 1 when
// both were encoded (the water pass needs them; without them it does not run).
PM_EXPORT int pm_shaders_water_sky(PMDevice *d) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!d) return 0;
        d->shWaterSkyDone = 0;
        if (!d->shWaterPrepared) return 0;
        bool ssr = d->shWater.misc[3] != 0.0f && d->shWaterHizLevels >= 2;
        bool hemiClouds = d->shWaterClouds && d->shCloudShape && d->shCloudWeather;
        id<MTLRenderPipelineState> hemiPipe = ensure_water_pipeline(d, hemiClouds ? 1 : 0);
        id<MTLRenderPipelineState> hizPipe = ssr ? ensure_water_pipeline(d, 4) : nil;
        if (!hemiPipe || (ssr && !hizPipe)) return 0;
        end_blit(d);
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return 0;
        PMWaterParams wp = d->shWater;
        wp.misc[2] = hemiClouds ? 1.0f : 0.0f;
        id<MTLBuffer> gate = PM_OBJ(id<MTLBuffer>, d->shWaterGate);
        if (!gate) return 0;
        {
            id<MTLRenderCommandEncoder> e = sun_open_pass(d, cb, PM_OBJ(id<MTLTexture>, d->shWaterHemi), nil, false, "Pure Metal water sky", hemiPipe);
            if (!e) return 0;
            if (hemiClouds) {
                bind_texture(d, e, PM_STAGE_FRAGMENT, PM_OBJ(id<MTLTexture>, d->shCloudShape), 0);
                bind_texture(d, e, PM_STAGE_FRAGMENT, PM_OBJ(id<MTLTexture>, d->shCloudWeather), 1);
            }
            // The sky the water sees is the sky over the water, not over the camera: the hemisphere march starts at a fixed height, 64 blocks under the cloud base (a camera below it moved the toward the sun ray across cloud puffs, 3.6 blocks per block of climb), so a
            // camera flying into (or above) the cloud layer no longer changes the light of the water body (its straight up and toward the sun samples) by the
            // layer's own interior (rain look: the lake lost a quarter of its light within 20 blocks of climbing into the layer).
            PMCloudParams hc = d->shCloud;
            hc.cam[1] = hc.slab[0] - 64.0f;
            bind_bytes(d, e, PM_STAGE_FRAGMENT, &hc, sizeof(PMCloudParams), 0);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, &d->shWaterSky, sizeof(PMSkyParams), 1);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, &wp, sizeof(wp), 2);
            bool m4Gate = false;
            PM_IF_M4(d) {
                m4_use(d, (id<MTL4CommandEncoder>)e, d->shWaterGate, MTLStageFragment, true, true, "water gate");
                m4_set_buffer(d, 3, gate, 0);
                m4Gate = true;
            }
            if (!m4Gate) [e setFragmentBuffer:gate offset:0 atIndex:3];
            sun_close_pass(d, e);
        }
        d->shWaterHizBuilt = 0;
        if (ssr) {
            // The Hi-Z draws through the gate's indirect block (3 vertices within PM_WATER_GATE_HOLD frames of shaded water, else none: no fragment work, and the
            // shading then reflects the sky only, never this stale pyramid).
            id<MTLTexture> snapD = PM_OBJ(id<MTLTexture>, d->shWaterSnapD);
            int n = 1;
            for (; n < d->shWaterHizLevels; n++) {
                id<MTLTexture> dst = PM_OBJ(id<MTLTexture>, d->shWaterHizView[n]);
                id<MTLTexture> src = n == 1 ? snapD : PM_OBJ(id<MTLTexture>, d->shWaterHizView[n - 1]);
                id<MTLRenderCommandEncoder> e = sun_open_pass(d, cb, dst, nil, false, "Pure Metal water ssr", hizPipe);
                if (!e) break;
                uint32_t lv[4] = { (uint32_t)dst.width, (uint32_t)dst.height, 0, 0 };
                bind_texture(d, e, PM_STAGE_FRAGMENT, src, 0);
                bind_bytes(d, e, PM_STAGE_FRAGMENT, lv, sizeof(lv), 0);
                uint64_t off = 0;
                bool m4Drawn = false;
                PM_IF_M4(d) {
                    m4_use(d, (id<MTL4CommandEncoder>)e, d->shWaterGate, MTLStageVertex | MTLStageFragment, true, false, "water gate");
                    [(id<MTL4RenderCommandEncoder>)e drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:gate.gpuAddress + off];
                    m4Drawn = true;
                }
                if (!m4Drawn) [e drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:gate indirectBufferOffset:(NSUInteger)off];
                PM_IF_M4(d) m4_ts_render_close(d, (id<MTL4RenderCommandEncoder>)e);
                [e endEncoding];
            }
            d->shWaterHizBuilt = n == d->shWaterHizLevels;
        }
        d->shWaterSkyDone = 1;
        return 1;
    }
}

// P1.5, inside the open world pass (classic: right after the translucent terrain; OIT: first thing in the composite pass, whose attachments are the world color
// and depth): one fullscreen triangle shades every water pixel through programmable blending, its depth the water's (depth test greater or equal, reverse Z:
// glass, boats, entities, particles or terrain nearer than the water keep their pixel), and clears the mark words it reads. The pass's first color attachment
// must be the world color the prep snapshot (RGBA8Unorm or RGBA16Float, single sample) and its depth Depth32Float(_Stencil8). The encoder's state is left
// unknown to the binding cache (the caller replays its own). Always closes the prep. 1 when drawn.
// flags: 1 the MetalFX reactive mask was cleared before this pass (classic path, known only now): the water writes its reactive weight (params misc.y, else 0).
// 4 the OIT path (phase 9 under water: faces other than the underside are shaded with vanilla's look there, the OIT stages discarded them).
// 2 check only (no pass needed, nothing drawn, the prep stays open): builds the shading pipelines for both color and both depth formats of this frame's
// variant and the depth state; 1 when all exist (the OIT path arms its discarding water variants only then, so a discarded water is always shaded).
static id<MTLDepthStencilState> water_depth_state(PMDevice *d) {
    if (!d->shWaterDepthState) {
        MTLDepthStencilDescriptor *dd = [MTLDepthStencilDescriptor new];
        dd.depthCompareFunction = MTLCompareFunctionGreaterEqual;
        dd.depthWriteEnabled = YES;
        id<MTLDepthStencilState> ds = [DEV_MTL(d) newDepthStencilStateWithDescriptor:dd];
        if (!ds) return nil;
        d->shWaterDepthState = pm_retain(ds);
    }
    return PM_OBJ(id<MTLDepthStencilState>, d->shWaterDepthState);
}

PM_EXPORT int pm_shaders_water_inpass(PMDevice *d, int flags) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!d) return 0;
        if (flags & 2) {
            if (!d->shWaterPrepared || !d->shWaterSkyDone || !d->shWaterMark) return 0;
            bool ssr = d->shWater.misc[3] != 0.0f && d->shWaterHizBuilt;
            bool clouds = d->shWaterClouds && d->shCloudShape && d->shCloudHistC[d->shCloudCur] && d->shCloudHistD[d->shCloudCur];
            bool under = d->shWater.blk[3] > 0.5f;
            for (int f = 0; f < 4; f++) if (!ensure_water_pipeline(d, under ? 21 + f : 5 + ((f << 2) | (ssr ? 2 : 0) | (clouds ? 1 : 0)))) return 0;
            return water_depth_state(d) ? 1 : 0;
        }
        int prepared = d->shWaterPrepared, sky = d->shWaterSkyDone;
        d->shWaterPrepared = 0;
        d->shWaterSkyDone = 0;
        if (!prepared) return 0;
        d->shWaterDirty = 1; // until the shading below is encoded
        if (!sky || !d->render || !d->passColors[0] || !d->passDepth) return 0;
        for (int i = 1; i < PM_MAX_COLOR; i++) if (d->passColors[i]) return 0;
        id<MTLTexture> color = PM_OBJ(id<MTLTexture>, d->passColors[0]);
        id<MTLTexture> depth = PM_OBJ(id<MTLTexture>, d->passDepth);
        if (color.width != d->shWaterW || color.height != d->shWaterH || depth.width != color.width || depth.height != color.height
                || d->passWidth != (int)color.width || d->passHeight != (int)color.height || color.sampleCount != 1 || depth.sampleCount != 1
                || (color.pixelFormat != MTLPixelFormatRGBA8Unorm && color.pixelFormat != MTLPixelFormatRGBA16Float)
                || (depth.pixelFormat != MTLPixelFormatDepth32Float && depth.pixelFormat != MTLPixelFormatDepth32Float_Stencil8)) return 0;
        int ax = d->passArea[0], ay = d->passArea[1], aw = d->passArea[2], ah = d->passArea[3];
        if (ax < 0 || ay < 0 || aw <= 0 || ah <= 0 || ax >= d->passWidth || ay >= d->passHeight) return 0;
        if (aw > d->passWidth - ax) aw = d->passWidth - ax;
        if (ah > d->passHeight - ay) ah = d->passHeight - ay;
        bool ssr = d->shWater.misc[3] != 0.0f && d->shWaterHizBuilt;
        bool clouds = d->shWaterClouds && d->shCloudShape && d->shCloudHistC[d->shCloudCur] && d->shCloudHistD[d->shCloudCur];
        int v = (depth.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 ? 8 : 0) | (color.pixelFormat == MTLPixelFormatRGBA16Float ? 4 : 0)
            | (ssr ? 2 : 0) | (clouds ? 1 : 0);
        bool under = d->shWater.blk[3] > 0.5f;
        id<MTLRenderPipelineState> shade = ensure_water_pipeline(d, under ? 21 + (v >> 2) : 5 + v);
        if (!shade || !water_depth_state(d)) return 0;
        PMWaterParams wp = d->shWater;
        if (!(flags & 1)) wp.misc[1] = 0.0f;
        if (under) wp.blk[3] = (flags & 4) ? 2.0f : 1.0f; // 4: the OIT path (the water was discarded from the OIT stages)
        if (!(d->shWaterCloudSh && d->shCloudShadowMap)) wp.sunCol[3] = 0.0f;
        id<MTLTexture> snapC = PM_OBJ(id<MTLTexture>, d->shWaterSnapC), snapD = PM_OBJ(id<MTLTexture>, d->shWaterSnapD);
        id<MTLTexture> hemi = PM_OBJ(id<MTLTexture>, d->shWaterHemi);
        id<MTLTexture> cloudSh = d->shWaterCloudSh && d->shCloudShadowMap ? PM_OBJ(id<MTLTexture>, d->shCloudShadowMap) : hemi;
        id<MTLRenderCommandEncoder> e = REN(d);
        [e setRenderPipelineState:shade];
        [e setDepthStencilState:PM_OBJ(id<MTLDepthStencilState>, d->shWaterDepthState)];
        [e setViewport:(MTLViewport){ 0.0, 0.0, (double)d->passWidth, (double)d->passHeight, 0.0, 1.0 }];
        [e setScissorRect:(MTLScissorRect){ (NSUInteger)ax, (NSUInteger)ay, (NSUInteger)aw, (NSUInteger)ah }];
        [e setCullMode:MTLCullModeNone];
        [e setTriangleFillMode:MTLTriangleFillModeFill];
        bind_texture(d, e, PM_STAGE_FRAGMENT, snapC, 1);
        bind_texture(d, e, PM_STAGE_FRAGMENT, snapD, 2);
        bind_texture(d, e, PM_STAGE_VERTEX | PM_STAGE_FRAGMENT, hemi, 3);
        bind_texture(d, e, PM_STAGE_FRAGMENT, PM_OBJ(id<MTLTexture>, d->shWaterTile), 4);
        bind_texture(d, e, PM_STAGE_FRAGMENT, cloudSh, 5);
        bind_texture(d, e, PM_STAGE_FRAGMENT, ssr ? PM_OBJ(id<MTLTexture>, d->shWaterHiz) : snapD, 6);
        bind_texture(d, e, PM_STAGE_FRAGMENT, ssr ? PM_OBJ(id<MTLTexture>, d->shWaterHiz2) : snapD, 9);
        bind_texture(d, e, PM_STAGE_FRAGMENT, clouds ? PM_OBJ(id<MTLTexture>, d->shCloudHistC[d->shCloudCur]) : hemi, 7);
        bind_texture(d, e, PM_STAGE_FRAGMENT, clouds ? PM_OBJ(id<MTLTexture>, d->shCloudHistD[d->shCloudCur]) : snapD, 8);
        id<MTLBuffer> mark = PM_OBJ(id<MTLBuffer>, d->shWaterMark);
        bool m4Bound = false;
        PM_IF_M4(d) {
            m4_use(d, (id<MTL4CommandEncoder>)e, (__bridge void *)mark, MTLStageFragment, true, true, "water mark read");
            m4_set_buffer(d, 3, mark, 0);
            m4Bound = true;
        }
        if (!m4Bound) [e setFragmentBuffer:mark offset:0 atIndex:3];
        uint32_t lv[4] = { (uint32_t)(ssr ? d->shWaterHizLevels : 1), 0, 0, 0 };
        id<MTLBuffer> gate = PM_OBJ(id<MTLBuffer>, d->shWaterGate);
        bool m4Gate = false;
        PM_IF_M4(d) {
            m4_use(d, (id<MTL4CommandEncoder>)e, d->shWaterGate, MTLStageFragment, true, true, "water gate");
            m4_set_buffer(d, 5, gate, 0);
            m4Gate = true;
        }
        if (!m4Gate) [e setFragmentBuffer:gate offset:0 atIndex:5];
        bind_bytes(d, e, PM_STAGE_VERTEX | PM_STAGE_FRAGMENT, &wp, sizeof(wp), 0);
        bind_bytes(d, e, PM_STAGE_VERTEX | PM_STAGE_FRAGMENT, &d->shWaterSky, sizeof(PMSkyParams), 1);
        bind_bytes(d, e, PM_STAGE_FRAGMENT, &d->shCloud, sizeof(PMCloudParams), 2);
        bind_bytes(d, e, PM_STAGE_FRAGMENT, lv, sizeof(lv), 4);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        // Nothing the binding cache knew about the encoder holds any more: pipeline, depth state, cull, fill, bindings, inline bytes. The viewport and scissor go back to
        // the pass's.
        memset(&d->bindings, 0, sizeof(d->bindings));
        d->stateSet = 0;
        d->inlineValid = 0;
        [e setViewport:(MTLViewport){ (double)d->passViewport[0], (double)d->passViewport[1], (double)d->passViewport[2], (double)d->passViewport[3], 0.0, 1.0 }];
        int sx = d->passScissor[0] < 0 ? 0 : (d->passScissor[0] > d->passWidth ? d->passWidth : d->passScissor[0]);
        int sy = d->passScissor[1] < 0 ? 0 : (d->passScissor[1] > d->passHeight ? d->passHeight : d->passScissor[1]);
        int sw = d->passScissor[2] < 0 ? 0 : (d->passScissor[2] > d->passWidth - sx ? d->passWidth - sx : d->passScissor[2]);
        int sh = d->passScissor[3] < 0 ? 0 : (d->passScissor[3] > d->passHeight - sy ? d->passHeight - sy : d->passScissor[3]);
        [e setScissorRect:(MTLScissorRect){ (NSUInteger)sx, (NSUInteger)sy, (NSUInteger)sw, (NSUInteger)sh }];
        d->shWaterDirty = 0;
        return 1;
    }
}

// Frees the water targets (water turned off while Shaders stays on); the wave tile and the pipelines stay (small).
PM_EXPORT void pm_shaders_water_release(PMDevice *d) {
    if (!d) return;
    water_release_targets(d);
    d->shWaterValid = 0;
    d->shWaterFailW = d->shWaterFailH = 0;
}

// ---------------------------------------------------------------------------------------------------------------
// Shaders phase 9, P2a (before the hand, the existing Temporal prepare hook): aerial haze, light shafts, bloom and the dimension looks, on the RGBA16F world.
// One composite pass over the world color (Load / Store, rgb written, alpha kept: it carries the reactive and HDR marks) does everything per pixel; before it,
// at reduced resolution: the bloom mip chain (half resolution prefilter with a Karis average and the emissive / HDR source boost, 13-tap downsamples, tent
// upsamples, each up level a normalized mix with the next, so the chain is a normalized blur) and the shaft mask (quarter resolution: the fraction of sky
// pixels in each 4x4 footprint times the phase 7 cloud transmittance, no per pixel binary decision) blurred toward the sun by three radial passes of 8 taps
// (steps of reach / 512, / 64, / 8: a gapless 512 tap average along the segment to the sun, no noise, so nothing crawls).
// Composite: haze = exponential height fog integrated along the ray toward vanilla's fog color plus a forward glow (overworld: tapered by vanilla's own fog
// and by the pixel's sky light; Nether: warm tint and lava glow; End: violet, ending on the End sky's horizon color; underwater: Beer-Lambert per channel
// toward vanilla's water fog color), the End sky (violet gradient, nebula, stars at least one pixel wide), shafts (sky visibility toward the sun x a forward
// phase x the air in front of the pixel), then bloom mixed in as (1 - s) color + s bloom. Parameter block: PMAtmosParams (visual/AtmosModel.java).
// The library is compiled with fast math; every non-finite result falls back to the pixel's own value (integer bit tests).
static NSString *const SHADERS_ATMOS_SHADER = @"#include <metal_stdlib>\nusing namespace metal;\n" PM_MSL(
struct AtP {
    float4x4 invVP; float4x4 vp; float4x4 cloudVP;
    float4 size; float4 mode; float4 cam; float4 haze; float4 hazeCol; float4 glow; float4 sun; float4 sunCol; float4 fog; float4 bloom;
    float4 dim; float4 dim2; float4 shaft;
};
struct AtV { float4 pos [[position]]; float4 a [[center_no_perspective]]; float4 b [[center_no_perspective]]; };
struct AtSV { float4 pos [[position]]; };
struct AtCompEx {
    float4 uvScale;   // xy: bloom uv scale, zw: shaft uv scale
    float4 fogInv;    // x: 1/(fog.y-fog.x), y: 1/(fog.w-fog.z), z: hazeRhoEff, w: mistRhoEff
    float4 shaftCol;  // xyz: sunCol * (sun.w * shaft.w), w: 0
};
struct AtBlurP {
    float4 st;        // x: step, y: unused, zw: 1 / dstSize
    float4 w[3];      // 12 pre-normalized radial blur weights
};
constant bool fc_at_light [[function_constant(40)]];
constant uint fc_at_taps [[function_constant(41)]];
constant bool fc_at_ow [[function_constant(42)]];
constant bool fc_at_shafts [[function_constant(43)]];
constant bool fc_at_bloom [[function_constant(44)]];
constexpr sampler at_lin(coord::normalized, address::clamp_to_edge, filter::linear);
constexpr sampler at_pt(coord::normalized, address::clamp_to_edge, filter::nearest);
bool at_fin3(float3 v) { return all((as_type<uint3>(v) & 0x7f800000u) != 0x7f800000u); }
bool at_fin3h(half3 v) { return all((as_type<ushort3>(v) & 0x7c00u) != 0x7c00u); }
float at_luma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }
half at_lumah(half3 c) { return dot(c, half3(0.2126h, 0.7152h, 0.0722h)); }
// A value safe to blur: non-finite -> 0, clamped to [0, 64].
float3 at_sane(float3 c) { return at_fin3(c) ? clamp(c, 0.0, 64.0) : float3(0.0); }
half3 at_saneh(half3 c) { return at_fin3h(c) ? clamp(c, 0.0h, 64.0h) : half3(0.0h); }
vertex AtSV pm_at_simple_vs(uint vid [[vertex_id]]) {
    float2 q = float2((vid << 1) & 2, vid & 2);
    AtSV o; o.pos = float4(q * 2.0 - 1.0, 0.0, 1.0);
    return o;
}
vertex AtV pm_at_vs(uint vid [[vertex_id]], constant AtP &p [[buffer(0)]]) {
    float2 q = float2((vid << 1) & 2, vid & 2);
    AtV o; o.pos = float4(q * 2.0 - 1.0, 0.0, 1.0);
    // The game's ndc has pixel row 0 at y -1: clip y flipped (as the phase 6 sky).
    float2 ndc = float2(o.pos.x, -o.pos.y);
    o.a = p.invVP * float4(ndc, 0.0, 1.0); o.b = p.invVP * float4(ndc, 0.5, 1.0);
    return o;
}
// The view ray from two points of it (directions only: the view bob's translation cancels, w 0 rule).
float3 at_ray(float4 a, float4 b) {
    float3 d = (a.xyz * b.w - b.xyz * a.w) * (a.w * b.w < 0.0 ? -1.0 : 1.0);
    return d * rsqrt(max(dot(d, d), 1e-30));
}
// Henyey-Greenstein shape with peak 1 toward the body.
float at_lobe(float c, float g) { float r = rsqrt(max(1.0 + g * g - 2.0 * g * c, 1e-6)); float a = 1.0 - g; return a * a * a * r * r * r; }

// ---- bloom ----
half3 at_tap_h(texture2d<half> t, float2 uv) { return t.sample(at_lin, uv).rgb; }
float3 at_tap_f(texture2d<float> t, float2 uv) { return t.sample(at_lin, uv).rgb; }
// One Karis group of already-sanitized float3 taps: average and weight base / (1 + luma).
float4 at_kg_f(float3 a, float3 b, float3 c, float3 d, float base) {
    float3 m = (a + b + c + d) * 0.25;
    float w = base / (1.0 + at_luma(m));
    return float4(m * w, w);
}
struct At13 { float3 a, b, c, d, e, f, g, h, i, j, k, l, m; };
// Quad-shared 13-tap Jimenez filter: reduces 12 outer+inner bilinear taps per pixel to 5.25 via 2x2 quad shuffles (exact).
At13 at_13_quad(texture2d<float> src, float2 uv, float2 t, uint2 qxy, float3 se, bool sanitize) {
    float2 t2 = t * 2.0;
    float sx = qxy.x == 0u ? -t2.x : t2.x;
    float sy = qxy.y == 0u ? -t2.y : t2.y;
    float3 px = at_tap_f(src, uv + float2(sx, 0.0));
    float3 py = at_tap_f(src, uv + float2(0.0, sy));
    float3 pxy = at_tap_f(src, uv + float2(sx, sy));
    if (sanitize) { px = at_sane(px); py = at_sane(py); pxy = at_sane(pxy); }
    float3 se_x = quad_shuffle_xor(se, 1);
    float3 se_y = quad_shuffle_xor(se, 2);
    float3 se_xy = quad_shuffle_xor(se, 3);
    float3 px_y = quad_shuffle_xor(px, 2);
    float3 py_x = quad_shuffle_xor(py, 1);
    At13 o;
    o.e = se;
    o.d = qxy.x == 0u ? px : se_x;
    o.f = qxy.x == 0u ? se_x : px;
    o.b = qxy.y == 0u ? py : se_y;
    o.h = qxy.y == 0u ? se_y : py;
    o.a = qxy.x == 0u ? (qxy.y == 0u ? pxy : px_y) : (qxy.y == 0u ? py_x : se_xy);
    o.c = qxy.x == 0u ? (qxy.y == 0u ? py_x : se_xy) : (qxy.y == 0u ? pxy : px_y);
    o.g = qxy.x == 0u ? (qxy.y == 0u ? px_y : pxy) : (qxy.y == 0u ? se_xy : py_x);
    o.i = qxy.x == 0u ? (qxy.y == 0u ? se_xy : py_x) : (qxy.y == 0u ? px_y : pxy);
    // 9 unique inner taps across the 2x2 quad: 4 outer corners + 4 shared edges + 1 center.
    float ix = qxy.x == 0u ? -t.x : t.x;
    float iy = qxy.y == 0u ? -t.y : t.y;
    float3 qOut = at_tap_f(src, uv + float2(ix, iy));
    // Edge taps: lane 0 -> top(+t.x,-t.y), lane 1 -> right(+t.x,+t.y), lane 2 -> left(-t.x,-t.y), lane 3 -> bottom(-t.x,+t.y)
    float2 eOff = qxy.y == 0u ? (qxy.x == 0u ? float2(t.x, -t.y) : float2(t.x, t.y))
                              : (qxy.x == 0u ? float2(-t.x, -t.y) : float2(-t.x, t.y));
    float3 qEdge = at_tap_f(src, uv + eOff);
    float3 qMid = (qxy.x == 0u && qxy.y == 0u) ? at_tap_f(src, uv + t) : float3(0.0);
    if (sanitize) { qOut = at_sane(qOut); qEdge = at_sane(qEdge); qMid = at_sane(qMid); }
    float3 topM = quad_broadcast(qEdge, 0);
    float3 rgtM = quad_broadcast(qEdge, 1);
    float3 lftM = quad_broadcast(qEdge, 2);
    float3 botM = quad_broadcast(qEdge, 3);
    float3 midM = quad_broadcast(qMid, 0);
    o.j = qxy.x == 0u ? (qxy.y == 0u ? qOut : lftM) : (qxy.y == 0u ? topM : midM);
    o.k = qxy.x == 0u ? (qxy.y == 0u ? topM : midM) : (qxy.y == 0u ? qOut : rgtM);
    o.l = qxy.x == 0u ? (qxy.y == 0u ? lftM : qOut) : (qxy.y == 0u ? midM : botM);
    o.m = qxy.x == 0u ? (qxy.y == 0u ? midM : botM) : (qxy.y == 0u ? rgtM : qOut);
    return o;
}
// Prefilter: full resolution world -> half resolution. Karis average of the five 2x2 groups plus the source boost over the texel's own 2x2 footprint.
// Reuses the 4 exact reads for the center tap `e` and shares outer/inner taps across the 2x2 quad via quad_shuffle (5.25 bilinear taps instead of 13).
fragment float4 pm_at_bloom_pre_fs(AtSV in [[stage_in]], texture2d<float> src [[texture(0)]], texture2d<uint, access::read> light [[texture(1)]],
                                   constant AtP &p [[buffer(0)]], constant uint4 &cfg [[buffer(1)]]) {
    float2 t = p.size.zw;
    int2 px = int2(floor(in.pos.xy));
    int2 base = px * 2;
    int2 lim = int2(p.size.xy) - 1;
    uint2 q00 = uint2(min(base, lim));
    uint2 q10 = uint2(min(base + int2(1, 0), lim));
    uint2 q01 = uint2(min(base + int2(0, 1), lim));
    uint2 q11 = uint2(min(base + int2(1, 1), lim));
    float3 r00 = src.read(q00).rgb;
    float3 r10 = src.read(q10).rgb;
    float3 r01 = src.read(q01).rgb;
    float3 r11 = src.read(q11).rgb;
    float3 se = at_sane((r00 + r10 + r01 + r11) * 0.25);
    float2 uv = float2(base) * t + t;
    At13 s = at_13_quad(src, uv, t, uint2(px) & 1u, se, true);
    float4 g = at_kg_f(s.j, s.k, s.l, s.m, 0.5) + at_kg_f(s.a, s.b, s.d, s.e, 0.125) + at_kg_f(s.b, s.c, s.e, s.f, 0.125)
             + at_kg_f(s.d, s.e, s.g, s.h, 0.125) + at_kg_f(s.e, s.f, s.h, s.i, 0.125);
    float3 col = g.rgb * (1.0 / max(g.w, 1e-6));
    float3 c00 = at_sane(r00), c10 = at_sane(r10), c01 = at_sane(r01), c11 = at_sane(r11);
    float l00 = at_luma(c00), l10 = at_luma(c10), l01 = at_luma(c01), l11 = at_luma(c11);
    float lmax = max(max(l00, l10), max(l01, l11));
    if (lmax > 0.30) {
        float3 extra = float3(0.0), exE = float3(0.0);
        float emN = 0.0;
        float3 cs[4] = { c00, c10, c01, c11 };
        float ls[4] = { l00, l10, l01, l11 };
        uint2 qs[4] = { q00, q10, q01, q11 };
        for (int k = 0; k < 4; k++) {
            float l = ls[k];
            if (l <= 0.30) continue;
            float cap = min(1.0, 4.0 / l);
            if (fc_at_light) {
                uint2 ld = light.read(qs[k]).xy;
                if (ld.y == 15u && ld.x <= 15u) {
                    float e = smoothstep(0.30, 0.75, l);
                    emN += 1.0;
                    exE += cs[k] * (p.bloom.y * e * cap);
                }
            }
            if (l > 1.0) extra += cs[k] * (p.bloom.z * smoothstep(1.0, 2.0, l) * cap);
        }
        col += (extra + exE * (0.15 + 0.85 * emN * 0.25)) * 0.25;
    }
    return float4(at_fin3(col) ? col : float3(0.0), 1.0);
}
// Downsample: 13 taps of the previous level (st.xy its texel size, st.zw this level's).
fragment float4 pm_at_bloom_down_fs(AtSV in [[stage_in]], texture2d<float> src [[texture(0)]], constant float4 &st [[buffer(1)]]) {
    float2 uv = in.pos.xy * st.zw;
    float2 t = st.xy, t2 = t * 2.0;
    float3 sa = at_tap_f(src, uv + float2(-t2.x, -t2.y)); float3 sb = at_tap_f(src, uv + float2(0.0, -t2.y)); float3 sc = at_tap_f(src, uv + float2(t2.x, -t2.y));
    float3 sd = at_tap_f(src, uv + float2(-t2.x, 0.0));   float3 se = at_tap_f(src, uv);                      float3 sf = at_tap_f(src, uv + float2(t2.x, 0.0));
    float3 sg = at_tap_f(src, uv + float2(-t2.x, t2.y));  float3 sh = at_tap_f(src, uv + float2(0.0, t2.y));  float3 si = at_tap_f(src, uv + float2(t2.x, t2.y));
    float3 sj = at_tap_f(src, uv + float2(-t.x, -t.y));   float3 sk = at_tap_f(src, uv + float2(t.x, -t.y));
    float3 sl = at_tap_f(src, uv + float2(-t.x, t.y));    float3 sm = at_tap_f(src, uv + float2(t.x, t.y));
    float3 o = se * 0.125 + (sa + sc + sg + si) * 0.03125 + (sb + sd + sf + sh) * 0.0625 + (sj + sk + sl + sm) * 0.125;
    return float4(at_sane(o), 1.0);
}
// Upsample: this level (cur, read at its own texel) mixed with a 3x3 tent of the next coarser result (st.xy its texel size): (1 - r) cur + r tent.
fragment float4 pm_at_bloom_up_fs(AtSV in [[stage_in]], texture2d<float> low [[texture(0)]], texture2d<float> cur [[texture(1)]], constant AtP &p [[buffer(0)]],
                                  constant float4 &st [[buffer(1)]]) {
    float2 uv = in.pos.xy * st.zw;
    float2 t = st.xy;
    float3 u = at_tap_f(low, uv) * 4.0
             + (at_tap_f(low, uv + float2(t.x, 0.0)) + at_tap_f(low, uv - float2(t.x, 0.0)) + at_tap_f(low, uv + float2(0.0, t.y)) + at_tap_f(low, uv - float2(0.0, t.y))) * 2.0
             + at_tap_f(low, uv + t) + at_tap_f(low, uv - t) + at_tap_f(low, uv + float2(t.x, -t.y)) + at_tap_f(low, uv + float2(-t.x, t.y));
    float3 c = cur.read(uint2(in.pos.xy)).rgb;
    float3 o = mix(c, u * (1.0 / 16.0), p.bloom.w);
    return float4(at_sane(o), 1.0);
}

// ---- shafts ----
// Mask (quarter resolution): exact 8x8 separable tent over sky pixels (depth == 0) using 16 hardware gathers (4x fewer texture instructions than 64 reads),
// times the phase 7 cloud transmittance.
fragment half4 pm_at_mask_fs(AtV in [[stage_in]], texture2d<float> depth [[texture(0)]], texture2d<half> hc [[texture(1)]],
                             constant AtP &p [[buffer(0)]], constant uint4 &cfg [[buffer(1)]]) {
    float2 base = floor(in.pos.xy) * 4.0;
    float2 invSz = p.size.zw;
    // Separable weights {1, 3, 5, 7, 7, 5, 3, 1} grouped into 4 pairs of 2x2 gathers.
    // Metal gather at (bx + 1, by + 1) * invSz returns: w=(bx,by), z=(bx+1,by), x=(bx,by+1), y=(bx+1,by+1).
    const half2 pw[4] = { half2(1.0h, 3.0h), half2(5.0h, 7.0h), half2(7.0h, 5.0h), half2(3.0h, 1.0h) };
    half n = 0.0h;
    for (int j = 0; j < 4; j++) {
        half wy0 = pw[j].x, wy1 = pw[j].y;
        float gy = (base.y + float(j * 2 - 1)) * invSz.y;
        for (int i = 0; i < 4; i++) {
            half wx0 = pw[i].x, wx1 = pw[i].y;
            float gx = (base.x + float(i * 2 - 1)) * invSz.x;
            float4 d4 = depth.gather(at_pt, float2(gx, gy));
            half4 sky4 = select(half4(1.0h), half4(0.0h), d4 > 0.0);
            n += dot(sky4, half4(wx0 * wy1, wx1 * wy1, wx1 * wy0, wx0 * wy0));
        }
    }
    half v = n * (1.0h / 1024.0h);
    if (v > 0.0h && cfg.z != 0u) {
        float3 dir = at_ray(in.a, in.b);
        float4 clip = p.cloudVP * float4(dir, 0.0);
        if (clip.w > 1e-6) v *= saturate(hc.sample(at_lin, clip.xy / clip.w * 0.5 + 0.5).a);
    }
    return half4(v);
}
// Radial blur toward the sun: uses CPU-precomputed normalized weights (eliminates 8-12 exp2s + divide per pixel) and unrolled tap counts.
fragment half4 pm_at_shaft_blur_fs(AtSV in [[stage_in]], texture2d<half> src [[texture(0)]], constant AtP &p [[buffer(0)]], constant AtBlurP &bp [[buffer(1)]]) {
    float2 uv = in.pos.xy * bp.st.zw;
    float2 duv = (p.shaft.xy - uv) * bp.st.x;
    half acc = 0.0h;
    if (fc_at_taps == 8u) {
        float2 q = uv;
        acc += half(bp.w[0].x) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[0].y) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[0].z) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[0].w) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[1].x) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[1].y) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[1].z) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[1].w) * src.sample(at_lin, q).r;
    } else if (fc_at_taps == 12u) {
        float2 q = uv;
        acc += half(bp.w[0].x) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[0].y) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[0].z) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[0].w) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[1].x) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[1].y) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[1].z) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[1].w) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[2].x) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[2].y) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[2].z) * src.sample(at_lin, q).r; q += duv;
        acc += half(bp.w[2].w) * src.sample(at_lin, q).r;
    } else {
        int taps = max(int(p.dim2.z + 0.5), 8);
        float accf = 0.0, ws = 0.0;
        for (int j = 0; j < taps; j++) {
            float t = float(j) * bp.st.x;
            float w = exp2(-p.sunCol.w * t);
            accf += w * float(src.sample(at_lin, uv + (p.shaft.xy - uv) * t).r);
            ws += w;
        }
        acc = half(accf / ws);
    }
    return half4((as_type<ushort>(acc) & 0x7c00u) != 0x7c00u ? acc : 0.0h);
}

// ---- End sky ----
float at_hash(int3 q) {
    uint h = uint(q.x) * 73856093u ^ uint(q.y) * 19349663u ^ uint(q.z) * 83492791u;
    h ^= h >> 16; h *= 0x7feb352du; h ^= h >> 15; h *= 0x846ca68bu; h ^= h >> 16;
    return float(h >> 8) * (1.0 / 16777216.0);
}
float at_vnoise(float3 x) {
    float3 i = floor(x), f = x - i;
    f = f * f * (3.0 - 2.0 * f);
    int3 q = int3(i);
    float a = mix(at_hash(q), at_hash(q + int3(1, 0, 0)), f.x), b = mix(at_hash(q + int3(0, 1, 0)), at_hash(q + int3(1, 1, 0)), f.x);
    float c = mix(at_hash(q + int3(0, 0, 1)), at_hash(q + int3(1, 0, 1)), f.x), d = mix(at_hash(q + int3(0, 1, 1)), at_hash(q + int3(1, 1, 1)), f.x);
    return mix(mix(a, b, f.y), mix(c, d, f.y), f.z);
}
// The End's base gradient: a lighter violet band at the horizon, dark violet above, a deeper void below.
float3 at_end_base(float3 dir) {
    float s = dir.y;
    float3 hor = float3(0.095, 0.050, 0.140), zen = float3(0.026, 0.013, 0.050), vo = float3(0.014, 0.007, 0.028);
    return s >= 0.0 ? mix(hor, zen, smoothstep(0.0, 0.75, s)) : mix(hor, vo, smoothstep(0.0, 0.4, -s));
}
// dim.x stars, dim.y nebula; pixA the angle of one pixel (radians).
float3 at_end_sky(float3 dir, float pixA, constant AtP &p) {
    float3 c = at_end_base(dir);
    if (p.dim.y > 0.0) {
        float n = at_vnoise(dir * 2.2) * 0.5 + at_vnoise(dir * 4.7 + 3.1) * 0.3 + at_vnoise(dir * 9.8 + 7.3) * 0.2;
        float m = at_vnoise(dir * 1.3 + 11.0);
        float neb = smoothstep(0.42, 0.85, n);
        c += (float3(0.13, 0.04, 0.20) * (neb * (0.5 + 0.8 * m)) + float3(0.02, 0.05, 0.12) * (smoothstep(0.55, 0.95, m) * n)) * p.dim.y;
    }
    if (p.dim.x > 0.0) {
        // Stars on a 3D cell grid around the unit sphere (about 0.8 degrees per cell), the 8 cells nearest the ray. Each star is a gaussian at least 1.1 pixels
        // wide whose peak shrinks as it widens (constant energy), so no star is ever a sub-pixel feature.
        const float K = 72.0;
        float r0 = 0.0009, r = max(r0, pixA * 1.1);
        float inv = 1.0 / (r * r), norm = (r0 * r0) * inv;
        int3 b = int3(floor(dir * K - 0.5));
        float3 acc = float3(0.0);
        for (int z = 0; z < 2; z++) for (int y = 0; y < 2; y++) for (int x = 0; x < 2; x++) {
            int3 q = b + int3(x, y, z);
            float h0 = at_hash(q);
            if (h0 > 0.42) continue;
            float3 sp = float3(q) + 0.2 + 0.6 * float3(at_hash(q + int3(17, 3, 5)), at_hash(q + int3(7, 29, 11)), at_hash(q + int3(13, 5, 31)));
            float3 sd = normalize(sp);
            float3 dd = dir - sd;
            float d2 = dot(dd, dd);
            float h1 = at_hash(q + int3(41, 43, 47));
            float bright = 0.06 + 1.6 * h1 * h1 * h1 * h1;
            acc += mix(float3(0.70, 0.62, 1.00), float3(1.0, 0.96, 0.92), h1) * (bright * exp(-d2 * inv));
        }
        c += acc * (norm * p.dim.x) * smoothstep(-0.25, 0.05, dir.y);
    }
    return c;
}

// Optical depth with CPU-precomputed rhoEff = rho * exp(-clamp((camY - base) * ih, -1, 40)).
float at_od_pre(float rhoEff, float ih, float py, float dist) {
    float x = clamp(ih * py, -1.0, 40.0);
    float f = abs(x) < 1e-3 ? 1.0 - 0.5 * x : (1.0 - exp(-x)) / x;
    return rhoEff * f * dist;
}
float at_vfog_pre(float3 P, float dist, constant AtP &p, float2 fogInv) {
    float cyl = max(length(P.xz), abs(P.y));
    float e = saturate((dist - p.fog.x) * fogInv.x);
    float r = saturate((cyl - p.fog.z) * fogInv.y);
    return max(e, r) * p.hazeCol.w;
}

// Composite. Specialized for Overworld production (fc_at_ow) to strip Nether/End/Underwater/Debug registers and branches;
// uses vertex-interpolated invVP for 1-FMA position reconstruction and CPU-precomputed rhoEff / fogInv / shaftCol.
fragment float4 pm_at_composite_fs(AtV in [[stage_in]], float4 dst [[color(0)]], texture2d<float, access::read> depth [[texture(0)]],
                                   texture2d<half> bloomT [[texture(1)]], texture2d<half> shaftT [[texture(2)]], texture2d<uint, access::read> light [[texture(3)]],
                                   constant AtP &p [[buffer(0)]], constant uint4 &cfg [[buffer(1)]], constant AtCompEx &ex [[buffer(2)]]) {
    uint2 pix = uint2(in.pos.xy);
    float z = depth.read(pix).r;
    bool sky = !(z > 0.0);
    float3 c = dst.rgb;
    if (fc_at_ow) {
        if (sky && !fc_at_shafts && !fc_at_bloom) return dst;
        float3 c = dst.rgb;
        if (sky && !fc_at_shafts) {
            float3 B = float3(bloomT.sample(at_lin, in.pos.xy * ex.uvScale.xy).rgb);
            c = mix(c, B, p.bloom.x);
            if (!at_fin3(c)) c = dst.rgb;
            return float4(c, dst.a);
        }
        float3 dir = at_ray(in.a, in.b);
        float cosS = dot(dir, p.sun.xyz);
        float dist = 1.0e5;
        float vf = 1.0;
        if (!sky) {
            float4 hp = in.a + p.invVP[2] * z;
            float3 P = hp.xyz / hp.w;
            dist = max(length(P), 1e-3);
            vf = at_vfog_pre(P, dist, p, ex.fogInv.xy);
            if (vf < 1.0) {
                float vis = p.cam.w;
                if (cfg.y != 0u) { uint2 ld = light.read(pix).xy; if (ld.x <= 15u) vis = smoothstep(3.0, 13.0, float(ld.x)); }
                if (vis > 0.0) {
                    float od = ex.fogInv.z > 0.0 ? at_od_pre(ex.fogInv.z, p.haze.y, P.y, dist) : 0.0;
                    if (ex.fogInv.w > 0.0) od += at_od_pre(ex.fogInv.w, p.haze.w, P.y, dist);
                    float a = (1.0 - exp(-od)) * (1.0 - vf) * vis;
                    float3 H = p.hazeCol.rgb + p.glow.rgb * at_lobe(cosS, p.glow.w);
                    c = mix(c, H, min(a, 0.97));
                }
            }
        }
        if (fc_at_shafts) {
            float sh = float(shaftT.sample(at_lin, in.pos.xy * ex.uvScale.zw).r);
            if (sh > 0.02) {
                float air = sky ? 0.6 : mix(0.6 + 0.4 * (1.0 - exp(-dist * (1.0 / 40.0))), 0.6, vf);
                float ph = 0.6 * at_lobe(cosS, 0.70) + 0.4 * at_lobe(cosS, 0.35);
                sh = smoothstep(0.02, 0.5, sh);
                c += ex.shaftCol.rgb * (sh * ph * air);
            }
        }
        if (fc_at_bloom) {
            float3 B = float3(bloomT.sample(at_lin, in.pos.xy * ex.uvScale.xy).rgb);
            c = mix(c, B, p.bloom.x);
        }
        if (!at_fin3(c)) c = dst.rgb;
        return float4(c, dst.a);
    }
    uint mode = uint(p.mode.x + 0.5), fl = cfg.x, dbg = uint(p.mode.z + 0.5);
    float3 dir = at_ray(in.a, in.b);
    float3 P = dir * 1.0e5;
    float dist = 1.0e5;
    if (!sky) {
        float4 hp = in.a + p.invVP[2] * z;
        P = hp.xyz / hp.w;
        dist = max(length(P), 1e-3);
    }
    if ((fl & 1u) != 0u && !sky) {
        if (mode == 3u) {
            float3 T = exp(-p.dim.rgb * dist);
            c = c * T + p.hazeCol.rgb * (1.0 + p.dim.w) * (1.0 - T);
        } else {
            float od = ex.fogInv.z > 0.0 ? at_od_pre(ex.fogInv.z, p.haze.y, P.y, dist) : 0.0;
            if (mode <= 1u && ex.fogInv.w > 0.0) od += at_od_pre(ex.fogInv.w, p.haze.w, P.y, dist);
            float a = 1.0 - exp(-od);
            float vf = at_vfog_pre(P, dist, p, ex.fogInv.xy);
            float3 H = p.hazeCol.rgb;
            if (mode == 0u) {
                float vis = p.cam.w;
                if (cfg.y != 0u) { uint2 ld = light.read(pix).xy; if (ld.x <= 15u) vis = smoothstep(3.0, 13.0, float(ld.x)); }
                a *= (1.0 - vf) * vis;
                H += p.glow.rgb * at_lobe(dot(dir, p.sun.xyz), p.glow.w);
            } else if (mode == 1u) {
                a *= 1.0 - vf * vf;
                float y0 = p.cam.x, y1 = p.cam.x + P.y;
                float lava = 1.0;
                if (cfg.y != 0u) { uint2 ld = light.read(pix).xy; if (ld.x <= 15u) lava = 0.35 + 0.65 * smoothstep(4.0, 15.0, float(ld.y)); }
                H += p.dim.rgb * (p.dim.w * lava * 0.5 * (exp(-max(y0 - 31.0, 0.0) * (1.0 / 24.0)) + exp(-max(y1 - 31.0, 0.0) * (1.0 / 24.0))));
            } else {
                a = max(a, vf);
                H = at_end_base(dir);
            }
            c = mix(c, H, min(a, 0.97));
        }
    }
    if ((fl & 1u) != 0u && mode == 1u) {
        float fs = sky ? 1.0 : at_vfog_pre(P, dist, p, ex.fogInv.xy);
        c += p.dim.rgb * (p.dim2.y * fs * exp(-max(dir.y + 0.2, 0.0) * 8.0));
    }
    if ((fl & 8u) != 0u && sky) {
        float3 e = at_end_sky(dir, p.cam.z, p);
        float wv = smoothstep(0.22, 0.45, at_luma(dst.rgb));
        c = mix(e + max(dst.rgb, 0.0) * p.dim.z, dst.rgb, wv);
    }
    float sh = 0.0;
    if ((fl & 2u) != 0u) {
        sh = float(shaftT.sample(at_lin, in.pos.xy * ex.uvScale.zw).r);
        float air = sky ? 0.6 : mix(0.6 + 0.4 * (1.0 - exp(-dist * (1.0 / 40.0))), 0.6, at_vfog_pre(P, dist, p, ex.fogInv.xy));
        float cosS = dot(dir, p.sun.xyz);
        float ph = 0.6 * at_lobe(cosS, 0.70) + 0.4 * at_lobe(cosS, 0.35);
        sh = smoothstep(0.02, 0.5, sh);
        c += ex.shaftCol.rgb * (sh * ph * air);
    }
    if ((fl & 4u) != 0u) {
        float3 B = float3(bloomT.sample(at_lin, in.pos.xy * ex.uvScale.xy).rgb);
        c = dbg == 1u ? B : mix(c, B, p.bloom.x);
    }
    if (dbg == 2u) c = float3(sh);
    if (!at_fin3(c)) c = dst.rgb;
    return float4(c, dst.a);
}
);

typedef struct {
    float invViewProj[16], viewProj[16], cloudViewProj[16];
    float size[4], mode[4], cam[4], haze[4], hazeCol[4], glow[4], sun[4], sunCol[4], fog[4], bloom[4], dim[4], dim2[4], shaft[4];
} PMAtmosParams;
_Static_assert(sizeof(PMAtmosParams) == 192 + 13 * 16, "PMAtmosParams layout (AtmosModel.PARAM_BYTES)");

#define PM_AT_LEVELS 6
enum {
    PM_AT_PRE, PM_AT_DOWN, PM_AT_UP, PM_AT_MASK, PM_AT_BLUR, PM_AT_COMPOSITE,
    PM_AT_PRE_NOLIGHT, PM_AT_BLUR_8, PM_AT_BLUR_12,
    PM_AT_COMP_OW_H, PM_AT_COMP_OW_HB, PM_AT_COMP_OW_HS, PM_AT_COMP_OW_HSB,
    PM_AT_PIPES
};

typedef struct {
    float uvScale[4];
    float fogInv[4];
    float shaftCol[4];
} PMAtCompEx;

typedef struct {
    float st[4];
    float w[12];
} PMAtBlurP;

static id<MTLRenderPipelineState> ensure_atmos_pipeline(PMDevice *d, int which) {
    if (d->shAtPipe[which]) return PM_OBJ(id<MTLRenderPipelineState>, d->shAtPipe[which]);
    if (d->shAtPipeFailed[which] || d->shAtLibFailed) return nil;
    NSError *error = nil;
    if (!d->shAtLibrary) {
        id<MTLLibrary> lib = pm_new_library(d, SHADERS_ATMOS_SHADER, shaders_sun_options(), &error);
        if (!lib) {
            d->shAtLibFailed = 1;
            NSLog(@"Pure Metal: the atmosphere shader failed to compile (%@); haze, shafts and bloom are off", error.localizedDescription);
            return nil;
        }
        d->shAtLibrary = pm_retain(lib);
    }
    id<MTLLibrary> lib = PM_OBJ(id<MTLLibrary>, d->shAtLibrary);
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
    bool fcLight = (which == PM_AT_PRE);
    uint32_t fcTaps = (which == PM_AT_BLUR_8) ? 8u : (which == PM_AT_BLUR_12) ? 12u : 0u;
    bool fcOw = (which >= PM_AT_COMP_OW_H);
    bool fcShafts = (which == PM_AT_COMP_OW_HS || which == PM_AT_COMP_OW_HSB);
    bool fcBloom = (which == PM_AT_COMP_OW_HB || which == PM_AT_COMP_OW_HSB);
    [cv setConstantValue:&fcLight type:MTLDataTypeBool atIndex:40];
    [cv setConstantValue:&fcTaps type:MTLDataTypeUInt atIndex:41];
    [cv setConstantValue:&fcOw type:MTLDataTypeBool atIndex:42];
    [cv setConstantValue:&fcShafts type:MTLDataTypeBool atIndex:43];
    [cv setConstantValue:&fcBloom type:MTLDataTypeBool atIndex:44];
    NSString *fsName = nil;
    bool needRayVS = false;
    if (which == PM_AT_PRE || which == PM_AT_PRE_NOLIGHT) {
        p.label = @"Pure Metal bloom";
        fsName = @"pm_at_bloom_pre_fs";
        p.colorAttachments[0].pixelFormat = MTLPixelFormatRG11B10Float;
    } else if (which == PM_AT_DOWN) {
        p.label = @"Pure Metal bloom";
        fsName = @"pm_at_bloom_down_fs";
        p.colorAttachments[0].pixelFormat = MTLPixelFormatRG11B10Float;
    } else if (which == PM_AT_UP) {
        p.label = @"Pure Metal bloom";
        fsName = @"pm_at_bloom_up_fs";
        p.colorAttachments[0].pixelFormat = MTLPixelFormatRG11B10Float;
    } else if (which == PM_AT_MASK) {
        p.label = @"Pure Metal shafts";
        fsName = @"pm_at_mask_fs";
        needRayVS = true;
        p.colorAttachments[0].pixelFormat = MTLPixelFormatR16Float;
    } else if (which == PM_AT_BLUR || which == PM_AT_BLUR_8 || which == PM_AT_BLUR_12) {
        p.label = @"Pure Metal shafts";
        fsName = @"pm_at_shaft_blur_fs";
        p.colorAttachments[0].pixelFormat = MTLPixelFormatR16Float;
    } else {
        p.label = @"Pure Metal haze";
        fsName = @"pm_at_composite_fs";
        needRayVS = true;
        p.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
        p.colorAttachments[0].writeMask = MTLColorWriteMaskRed | MTLColorWriteMaskGreen | MTLColorWriteMaskBlue;
    }
    p.vertexFunction = [lib newFunctionWithName:needRayVS ? @"pm_at_vs" : @"pm_at_simple_vs"];
    p.fragmentFunction = [lib newFunctionWithName:fsName constantValues:cv error:&error];
    id<MTLRenderPipelineState> state = p.fragmentFunction ? [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error] : nil;
    if (!state) {
        d->shAtPipeFailed[which] = 1;
        NSLog(@"Pure Metal: the atmosphere pipeline %d failed to build (%@); haze, shafts and bloom are off", which, error.localizedDescription);
        return nil;
    }
    d->shAtPipe[which] = pm_retain(state);
    return state;
}

static void atmos_release_targets(PMDevice *d) {
    for (int i = 0; i < PM_AT_LEVELS; i++) {
        pm_release(d->shAtBloomD[i]); pm_release(d->shAtBloomU[i]);
        d->shAtBloomD[i] = d->shAtBloomU[i] = NULL;
    }
    for (int i = 0; i < 3; i++) { pm_release(d->shAtShaft[i]); d->shAtShaft[i] = NULL; }
    d->shAtBloomW = d->shAtBloomH = d->shAtShaftW = d->shAtShaftH = 0;
    d->shAtLevels = 0;
}

static void atmos_release_all(PMDevice *d) {
    atmos_release_targets(d);
    for (int i = 0; i < 14; i++) { pm_release(d->shAtPipe[i]); d->shAtPipe[i] = NULL; }
    pm_release(d->shAtLibrary);
    pm_release(d->shAtDummyF); pm_release(d->shAtDummyU);
    d->shAtLibrary = d->shAtDummyF = d->shAtDummyU = NULL;
}

// The bloom chain (half resolution down to PM_AT_LEVELS levels, each at least 2 x 2) and the three quarter resolution shaft targets, for a world of w x h.
static int ensure_atmos_targets(PMDevice *d, NSUInteger w, NSUInteger h, bool bloom, bool shafts) {
    if (!d->shAtDummyF && !d->shAtDummyFailed) {
        id<MTLTexture> f = sun_target(d, MTLPixelFormatR16Float, 1, 1, @"Pure Metal atmosphere dummy");
        id<MTLTexture> u = sun_target(d, MTLPixelFormatRG8Uint, 1, 1, @"Pure Metal atmosphere dummy light");
        if (!f || !u) { d->shAtDummyFailed = 1; return 0; }
        d->shAtDummyF = pm_retain(f);
        d->shAtDummyU = pm_retain(u);
    }
    if (!d->shAtDummyF) return 0;
    NSUInteger bw = (w + 1) / 2, bh = (h + 1) / 2, qw = (w + 3) / 4, qh = (h + 3) / 4;
    if ((bloom && !(d->shAtBloomW == bw && d->shAtBloomH == bh && d->shAtLevels > 0)) || (shafts && !(d->shAtShaftW == qw && d->shAtShaftH == qh))) {
        if (d->shAtFailW == w && d->shAtFailH == h && d->shAtFailWait > 0) { d->shAtFailWait--; return 0; }
        bool ok = true;
        if (bloom && !(d->shAtBloomW == bw && d->shAtBloomH == bh && d->shAtLevels > 0)) {
            for (int i = 0; i < PM_AT_LEVELS; i++) {
                pm_release(d->shAtBloomD[i]); pm_release(d->shAtBloomU[i]);
                d->shAtBloomD[i] = d->shAtBloomU[i] = NULL;
            }
            int levels = 0;
            NSUInteger lw = bw, lh = bh;
            for (int i = 0; i < PM_AT_LEVELS && lw >= 2 && lh >= 2 && ok; i++) {
                id<MTLTexture> dn = sun_target(d, MTLPixelFormatRG11B10Float, lw, lh, @"Pure Metal bloom down");
                id<MTLTexture> up = i + 1 < PM_AT_LEVELS ? sun_target(d, MTLPixelFormatRG11B10Float, lw, lh, @"Pure Metal bloom up") : nil;
                if (!dn || (i + 1 < PM_AT_LEVELS && !up)) { ok = false; break; }
                d->shAtBloomD[i] = pm_retain(dn);
                d->shAtBloomU[i] = up ? pm_retain(up) : NULL;
                levels++;
                lw = (lw + 1) / 2; lh = (lh + 1) / 2;
            }
            d->shAtLevels = ok ? levels : 0;
            d->shAtBloomW = ok ? bw : 0;
            d->shAtBloomH = ok ? bh : 0;
        }
        if (ok && shafts && !(d->shAtShaftW == qw && d->shAtShaftH == qh)) {
            for (int i = 0; i < 3 && ok; i++) {
                pm_release(d->shAtShaft[i]);
                d->shAtShaft[i] = NULL;
                id<MTLTexture> t = sun_target(d, MTLPixelFormatR16Float, qw, qh, @"Pure Metal shafts");
                if (!t) ok = false;
                else d->shAtShaft[i] = pm_retain(t);
            }
            d->shAtShaftW = ok ? qw : 0;
            d->shAtShaftH = ok ? qh : 0;
        }
        if (!ok) {
            atmos_release_targets(d);
            d->shAtFailW = w; d->shAtFailH = h; d->shAtFailWait = 240;
            NSLog(@"Pure Metal: could not allocate the atmosphere targets (%lux%lu); haze, shafts and bloom are skipped at this size", (unsigned long)w, (unsigned long)h);
            return 0;
        }
        d->shAtFailW = d->shAtFailH = 0;
    }
    return 1;
}

static id<MTLRenderCommandEncoder> atmos_open(PMDevice *d, id<MTLCommandBuffer> cb, id<MTLTexture> target, bool load, const char *label, int which,
                                              const PMAtmosParams *p) {
    id<MTLRenderPipelineState> pipe = ensure_atmos_pipeline(d, which);
    if (!pipe) return nil;
    id<MTLRenderCommandEncoder> e = sun_open_pass4(d, cb, target, nil, nil, nil, load, label, pipe);
    if (e) {
        bool needRayVS = (which == PM_AT_MASK || which == PM_AT_COMPOSITE || which >= PM_AT_COMP_OW_H);
        bind_bytes(d, e, needRayVS ? (PM_STAGE_VERTEX | PM_STAGE_FRAGMENT) : PM_STAGE_FRAGMENT, p, sizeof(*p), 0);
    }
    return e;
}

// Frees the atmosphere targets (bloom and shafts turned off, Low or Off); the library, pipelines and 1x1 dummies stay until the device goes.
PM_EXPORT void pm_shaders_atmos_release(PMDevice *d) {
    if (!d) return;
    atmos_release_targets(d);
    d->shAtFailW = d->shAtFailH = 0;
}

// P2a: haze, shafts, bloom and the dimension looks over `colorView` (the RGBA16Float world, a render target, loaded and stored, rgb written) with `depthView`
// (read as a texture), `params` a PMAtmosParams for this size (mode.y: flags bit 0 haze, 1 shafts, 2 bloom, 3 End sky). The sun's screen position and its
// fade are derived here from viewProj; the cloud camera from this frame's phase 7 block when the clouds ran; the light texture when this frame's light pass ran.
// Runs outside any render pass (the parked world pass ends with its normal store actions). Returns the bits of what was encoded (0: nothing; every refusal comes
// before the first encoder). Consumes the per frame cloud and light marks.
PM_EXPORT int pm_shaders_atmos(PMDevice *d, void *colorView, void *depthView, const void *params, int bytes) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!d) return 0;
        int cloudFresh = d->shCloudFresh, lightFresh = d->shLightFresh, snapFresh = d->shAtSnapFresh;
        d->shCloudFresh = d->shLightFresh = d->shAtSnapFresh = 0;
        d->shAtDrawn = 0;
        if (!colorView || !depthView || !params || bytes != (int)sizeof(PMAtmosParams)) return 0;
        const uint32_t *wv = (const uint32_t *)params;
        for (size_t i = 0; i < sizeof(PMAtmosParams) / 4; i++) if ((wv[i] & 0x7f800000u) == 0x7f800000u) return 0;
        id<MTLTexture> color = PM_OBJ(id<MTLTexture>, colorView);
        id<MTLTexture> depth = PM_OBJ(id<MTLTexture>, depthView);
        if (!temporal_depth_ok(depth.pixelFormat) || !(depth.usage & MTLTextureUsageShaderRead) || depth.storageMode == MTLStorageModeMemoryless
                || depth.sampleCount != 1 || depth.textureType != MTLTextureType2D) return 0;
        if (color.sampleCount != 1 || color.textureType != MTLTextureType2D || color.width != depth.width || color.height != depth.height
                || color.pixelFormat != MTLPixelFormatRGBA16Float || !(color.usage & MTLTextureUsageRenderTarget) || !(color.usage & MTLTextureUsageShaderRead)
                || color.storageMode == MTLStorageModeMemoryless) return 0;
        PMAtmosParams p;
        memcpy(&p, params, sizeof(p));
        NSUInteger w = color.width, h = color.height;
        if (p.size[0] != (float)w || p.size[1] != (float)h) return 0;
        int mode = (int)(p.mode[0] + 0.5f), flags = (int)(p.mode[1] + 0.5f);
        if (mode < 0 || mode > 3 || flags < 0 || flags > 15) return 0;
        if (mode != 2) flags &= ~8;
        if (mode != 0) flags &= ~2;
        // The sun on screen: its direction (w 0) through the effective view-projection; shafts fade out as it leaves the screen and stop behind the camera.
        if ((flags & 2) && p.sun[3] > 0.0f) {
            const float *m = p.viewProj;
            float cx = m[0] * p.sun[0] + m[4] * p.sun[1] + m[8] * p.sun[2];
            float cy = m[1] * p.sun[0] + m[5] * p.sun[1] + m[9] * p.sun[2];
            float cw = m[3] * p.sun[0] + m[7] * p.sun[1] + m[11] * p.sun[2];
            float fade = 0.0f;
            float u = 0.5f, v = 0.5f;
            if (cw > 1e-4f) {
                u = cx / cw * 0.5f + 0.5f;
                v = cy / cw * 0.5f + 0.5f;
                float out = fmaxf(fmaxf(fmaxf(-u, u - 1.0f), fmaxf(-v, v - 1.0f)), 0.0f);
                float t = fminf(fmaxf((out - 0.10f) / 0.50f, 0.0f), 1.0f);
                fade = 1.0f - t * t * (3.0f - 2.0f * t);
                // Clamp the radial center (a far off-screen sun only fades; its taps stay inside a bounded region).
                u = fminf(fmaxf(u, -1.0f), 2.0f);
                v = fminf(fmaxf(v, -1.0f), 2.0f);
            }
            NSUInteger qw = (w + 3) / 4, qh = (h + 3) / 4;
            p.shaft[0] = u * (float)w / (float)(qw * 4);
            p.shaft[1] = v * (float)h / (float)(qh * 4);
            p.shaft[3] = fade;
            if (!(fade > 0.0f)) flags &= ~2;
        } else {
            flags &= ~2;
        }
        if (!flags && (int)(p.mode[2] + 0.5f) == 0) return 0;
        bool bloom = (flags & 4) != 0, shafts = (flags & 2) != 0;
        if (!ensure_atmos_targets(d, w, h, bloom, shafts)) return 0;
        if (bloom && d->shAtLevels < 2) { flags &= ~4; bloom = false; }
        bool lightOk = lightFresh && d->shLight && d->shLightW == w && d->shLightH == h;
        int dbg = (int)(p.mode[2] + 0.5f);
        int prePipe = lightOk ? PM_AT_PRE : PM_AT_PRE_NOLIGHT;
        int ntInt = (int)fmaxf(floorf(p.dim2[2] + 0.5f), 8.0f);
        int blurPipe = ntInt == 8 ? PM_AT_BLUR_8 : ntInt == 12 ? PM_AT_BLUR_12 : PM_AT_BLUR;
        int compPipe = PM_AT_COMPOSITE;
        if (mode == 0 && dbg == 0 && (flags & 1) != 0) {
            compPipe = (flags & 2) ? ((flags & 4) ? PM_AT_COMP_OW_HSB : PM_AT_COMP_OW_HS)
                                   : ((flags & 4) ? PM_AT_COMP_OW_HB : PM_AT_COMP_OW_H);
        }
        if ((bloom && (!ensure_atmos_pipeline(d, prePipe) || !ensure_atmos_pipeline(d, PM_AT_DOWN) || !ensure_atmos_pipeline(d, PM_AT_UP)))
                || (shafts && (!ensure_atmos_pipeline(d, PM_AT_MASK) || !ensure_atmos_pipeline(d, blurPipe)))
                || !ensure_atmos_pipeline(d, compPipe)) return 0;
        bool cloudOk = shafts && cloudFresh && d->shCloudHistValid && d->shCloudHistC[d->shCloudCur];
        if (cloudOk) memcpy(p.cloudViewProj, d->shCloud.viewProj, sizeof(p.cloudViewProj));
        // The opaque depth of P1 (the phase 8 water snapshot, taken before any translucent draw on the classic and OIT paths): the shaft mask then sees the sky
        // behind glass and water (the OIT composite writes the nearest translucent depth for any coverage).
        bool snapOk = snapFresh && d->shWaterSnapD && d->shWaterW == w && d->shWaterH == h;
        id<MTLTexture> opaque = snapOk ? PM_OBJ(id<MTLTexture>, d->shWaterSnapD) : depth;
        end_blit(d);
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return 0;
        id<MTLTexture> dummyF = PM_OBJ(id<MTLTexture>, d->shAtDummyF), dummyU = PM_OBJ(id<MTLTexture>, d->shAtDummyU);
        id<MTLTexture> lightT = lightOk ? PM_OBJ(id<MTLTexture>, d->shLight) : dummyU;
        uint32_t cfg[4] = { (uint32_t)flags, lightOk ? 1u : 0u, cloudOk ? 1u : 0u, snapOk ? 1u : 0u };
        id<MTLTexture> bloomOut = dummyF;
        if (bloom) {
            int L = d->shAtLevels;
            id<MTLTexture> D[PM_AT_LEVELS], U[PM_AT_LEVELS];
            for (int i = 0; i < L; i++) { D[i] = PM_OBJ(id<MTLTexture>, d->shAtBloomD[i]); U[i] = PM_OBJ(id<MTLTexture>, d->shAtBloomU[i]); }
            id<MTLRenderCommandEncoder> e = atmos_open(d, cb, D[0], false, "Pure Metal bloom prefilter", prePipe, &p);
            if (!e) return 0;
            bind_texture(d, e, PM_STAGE_FRAGMENT, color, 0);
            bind_texture(d, e, PM_STAGE_FRAGMENT, lightT, 1);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, cfg, sizeof(cfg), 1);
            sun_close_pass(d, e);
            for (int i = 1; i < L; i++) {
                float st[4] = { 1.0f / (float)D[i - 1].width, 1.0f / (float)D[i - 1].height, 1.0f / (float)D[i].width, 1.0f / (float)D[i].height };
                e = atmos_open(d, cb, D[i], false, "Pure Metal bloom downsample", PM_AT_DOWN, &p);
                if (!e) return 0;
                bind_texture(d, e, PM_STAGE_FRAGMENT, D[i - 1], 0);
                bind_bytes(d, e, PM_STAGE_FRAGMENT, st, sizeof(st), 1);
                sun_close_pass(d, e);
            }
            // Up: U[L-2] = mix(D[L-2], tent(D[L-1])), ..., U[0] = mix(D[0], tent(U[1])).
            for (int i = L - 2; i >= 0; i--) {
                id<MTLTexture> low = i == L - 2 ? D[L - 1] : U[i + 1];
                float st[4] = { 1.0f / (float)low.width, 1.0f / (float)low.height, 1.0f / (float)U[i].width, 1.0f / (float)U[i].height };
                e = atmos_open(d, cb, U[i], false, "Pure Metal bloom upsample", PM_AT_UP, &p);
                if (!e) return 0;
                bind_texture(d, e, PM_STAGE_FRAGMENT, low, 0);
                bind_texture(d, e, PM_STAGE_FRAGMENT, D[i], 1);
                bind_bytes(d, e, PM_STAGE_FRAGMENT, st, sizeof(st), 1);
                sun_close_pass(d, e);
            }
            bloomOut = U[0];
        }
        id<MTLTexture> shaftOut = dummyF;
        if (shafts) {
            id<MTLTexture> S[3] = { PM_OBJ(id<MTLTexture>, d->shAtShaft[0]), PM_OBJ(id<MTLTexture>, d->shAtShaft[1]), PM_OBJ(id<MTLTexture>, d->shAtShaft[2]) };
            id<MTLRenderCommandEncoder> e = atmos_open(d, cb, S[0], false, "Pure Metal shafts mask", PM_AT_MASK, &p);
            if (!e) return 0;
            bind_texture(d, e, PM_STAGE_FRAGMENT, opaque, 0);
            bind_texture(d, e, PM_STAGE_FRAGMENT, cloudOk ? PM_OBJ(id<MTLTexture>, d->shCloudHistC[d->shCloudCur]) : dummyF, 1);
            bind_bytes(d, e, PM_STAGE_FRAGMENT, cfg, sizeof(cfg), 1);
            sun_close_pass(d, e);
            float reach = fminf(fmaxf(p.shaft[2], 0.0f), 1.0f);
            float nt = (float)ntInt; // the taps per pass: each pass steps nt times farther than the one before (a gapless nt^3 tap average)
            float steps[3] = { reach / (nt * nt * nt), reach / (nt * nt), reach / nt };
            int src = 0;
            for (int k = 0; k < 3; k++) {
                int dstI = src == 1 ? 2 : 1;
                PMAtBlurP bp;
                memset(&bp, 0, sizeof(bp));
                bp.st[0] = steps[k];
                bp.st[1] = p.sunCol[3];
                bp.st[2] = 1.0f / (float)S[dstI].width;
                bp.st[3] = 1.0f / (float)S[dstI].height;
                if (ntInt <= 12) {
                    float ws = 0.0f;
                    for (int j = 0; j < ntInt; j++) { bp.w[j] = exp2f(-p.sunCol[3] * ((float)j * steps[k])); ws += bp.w[j]; }
                    float invWs = ws > 0.0f ? 1.0f / ws : 0.0f;
                    for (int j = 0; j < ntInt; j++) bp.w[j] *= invWs;
                }
                e = atmos_open(d, cb, S[dstI], false, "Pure Metal shafts blur", blurPipe, &p);
                if (!e) return 0;
                bind_texture(d, e, PM_STAGE_FRAGMENT, S[src], 0);
                bind_bytes(d, e, PM_STAGE_FRAGMENT, &bp, sizeof(bp), 1);
                sun_close_pass(d, e);
                src = dstI;
            }
            shaftOut = S[src];
        }
        PMAtCompEx ex;
        memset(&ex, 0, sizeof(ex));
        if (bloom) { ex.uvScale[0] = 1.0f / (2.0f * (float)bloomOut.width); ex.uvScale[1] = 1.0f / (2.0f * (float)bloomOut.height); }
        if (shafts) { ex.uvScale[2] = 1.0f / (4.0f * (float)shaftOut.width); ex.uvScale[3] = 1.0f / (4.0f * (float)shaftOut.height); }
        ex.fogInv[0] = 1.0f / (p.fog[1] - p.fog[0]);
        ex.fogInv[1] = 1.0f / (p.fog[3] - p.fog[2]);
        if (p.haze[0] > 0.0f) {
            float c0 = fminf(fmaxf((p.cam[0] - p.cam[1]) * p.haze[1], -1.0f), 40.0f);
            ex.fogInv[2] = p.haze[0] * expf(-c0);
        }
        if (p.haze[2] > 0.0f) {
            float c1 = fminf(fmaxf((p.cam[0] - p.dim2[0]) * p.haze[3], -1.0f), 40.0f);
            ex.fogInv[3] = p.haze[2] * expf(-c1);
        }
        float shGain = p.sun[3] * p.shaft[3];
        ex.shaftCol[0] = p.sunCol[0] * shGain;
        ex.shaftCol[1] = p.sunCol[1] * shGain;
        ex.shaftCol[2] = p.sunCol[2] * shGain;
        id<MTLRenderCommandEncoder> e = atmos_open(d, cb, color, true, "Pure Metal haze", compPipe, &p);
        if (!e) return 0;
        bind_texture(d, e, PM_STAGE_FRAGMENT, depth, 0);
        bind_texture(d, e, PM_STAGE_FRAGMENT, bloomOut, 1);
        bind_texture(d, e, PM_STAGE_FRAGMENT, shaftOut, 2);
        bind_texture(d, e, PM_STAGE_FRAGMENT, lightT, 3);
        bind_bytes(d, e, PM_STAGE_FRAGMENT, cfg, sizeof(cfg), 1);
        bind_bytes(d, e, PM_STAGE_FRAGMENT, &ex, sizeof(ex), 2);
        sun_close_pass(d, e);
        d->shAtDrawn = flags | 16;
        return d->shAtDrawn;
    }
}

// ---------------------------------------------------------------------------------------------------------------
// Shaders phase 1, P2b: resolves the RGBA16F world into the 8-bit target (one fullscreen pass, frame-local). With Shaders on the
// level and the hand are drawn into a 16F texture holding the very same quantity the 8-bit main target holds (RGBA8Unorm, no
// transfer function: vanilla shaders write display-referred values and the hardware does not encode), so the neutral operator
// here is: clamp to [0, 1] and add triangular dither of one 8-bit step, once. Bloom, the filmic curve, white balance and grading
// of later phases go between the read and the dither. Alpha is carried through unchanged (it holds the temporal reactive mask
// marks and, later, the HDR Highlights weight), only sanitized.
// Safe math is used for this library; NaN and infinity are removed with integer tests on the bits anyway, so they never depend on
// the compiler's floating point flags: NaN -> 0 (alpha 1), +inf -> 1, -inf -> 0.
static NSString *const SHADERS_RESOLVE_SHADER =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     PM_HDR_WORLD_WEIGHT_FN
     "struct V { float4 pos [[position]]; };\n"
     // zeroAlpha: HDR Highlights asked for its weight in alpha (the same replacement the folded upscale draw makes).
     "struct R { float amp; uint frame; uint zeroAlpha; uint grade; };\n"
     // Phase 6 grading (grade != 0; 12 floats: wb gains rgb and vibrance, shade tint rgb and strength, contrast and 3 unused): white balance, contrast on the
     // luminance (the toe), vibrance, the cool tint of the shade, then the tone curve (knee PM_GRADE_KNEE, white point 2 - knee).
     "struct G { float4 wb; float4 cool; float4 tone; };\n"
     "float pm_ramp(float x, float e0, float inv) { float t = clamp((x - e0) * inv, 0.0, 1.0); return t * t * (3.0 - 2.0 * t); }\n"
     "float3 pm_grade(float3 x, constant G &g) {\n"
     "  const float3 lw = float3(0.2126, 0.7152, 0.0722);\n"
     "  x = max(x, 0.0);\n"
     // Chroma of the input: vibrance spares colors that are already strong, and the warm white balance caps its red gain at 1.12 on them (badlands, desert).
     "  float mx = max(x.r, max(x.g, x.b)), ir = rsqrt(max(mx, 1e-4));\n"
     "  float chroma = (mx - min(x.r, min(x.g, x.b))) * (ir * ir);\n"
     "  float3 wb = g.wb.rgb;\n"
     "  wb.r -= max(wb.r - 1.12, 0.0) * pm_ramp(chroma, 0.5, 1.0 / 0.2);\n"
     "  x *= wb;\n"
     "  float l = dot(x, lw);\n"
     // Contrast on the luminance around 0.40: l' = 0.40 (l / 0.40)^c, the color scaled by l' / l (powr of a positive base; 1 when c is 1).
     "  float lc = max(l, 1e-6);\n"
     "  float f = powr(lc * 2.5, g.tone.x - 1.0);\n"
     "  x *= f; l *= f;\n"
     "  x = max(l + (x - l) * (1.0 + (g.wb.w - 1.0) * (1.0 - chroma)), 0.0);\n"
     // The shade: darker than about 0.6, not black, and not warm (torch light keeps its amber); smooth weights only, no per pixel switch.
     // Safe math keeps every divide (smoothstep's too): constant reciprocals and one rsqrt instead.
     "  float il = rsqrt(max(l, 1e-3));\n"
     "  float warm = (x.r - x.b) * (il * il);\n"
     "  float shade = (1.0 - pm_ramp(l, 0.10, 1.0 / 0.50)) * pm_ramp(l, 0.005, 1.0 / 0.035) * (1.0 - pm_ramp(warm, 0.05, 1.0 / 0.30));\n"
     "  x *= 1.0 + (g.cool.w * shade) * (g.cool.rgb - 1.0);\n"
     "  return pm_grade_curve(x);\n"
     "}\n"
     "vertex V pm_sh_resolve_vs(uint vid [[vertex_id]]) {\n"
     "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
     "  V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;\n"
     "}\n"
     "uint pm_pcg(uint v) {\n"
     "  uint s = v * 747796405u + 2891336289u;\n"
     "  uint w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u;\n"
     "  return (w >> 22u) ^ w;\n"
     "}\n"
     "float4 pm_sh_sanitize(float4 s, float white) {\n"
     "  uint4 bits = as_type<uint4>(s);\n"
     "  uint4 mag = bits & 0x7fffffffu;\n"
     "  bool4 isNan = mag > 0x7f800000u;\n"
     "  bool4 isInf = mag == 0x7f800000u;\n"
     "  bool4 neg = (bits & 0x80000000u) != 0u;\n"
     "  float4 v = select(s, float4(0.0, 0.0, 0.0, 1.0), isNan);\n"
     "  return select(v, select(float4(white), float4(0.0), neg), isInf);\n"
     "}\n"
     "fragment float4 pm_sh_resolve_fs(V in [[stage_in]], texture2d<float, access::read> src [[texture(0)]], constant R &r [[buffer(0)]],\n"
     "                                 constant G &g [[buffer(1)]]) {\n"
     "  uint2 c = uint2(in.pos.xy);\n"
     // +inf is white: 1 for the plain clamp, above the curve's white point when graded.
     "  float4 s = pm_sh_sanitize(src.read(c), r.grade != 0u ? 2.0 : 1.0);\n"
     "  float3 rgb = r.grade != 0u ? clamp(pm_grade(s.rgb, g), 0.0, 1.0) : clamp(s.rgb, 0.0, 1.0);\n"
     "  float a = clamp(s.a, 0.0, 1.0);\n"
     "  float3 pre = rgb;\n"
     // One triangular value in (-amp, amp) per pixel and frame, shared by the three channels (no color speckle). Values already at
     // the ends of the range stay exactly there so black and white are never speckled.
     "  uint h = pm_pcg(c.x + pm_pcg(c.y + pm_pcg(r.frame)));\n"
     "  uint h2 = pm_pcg(h ^ 0x9e3779b9u);\n"
     "  float u1 = float(h >> 8) * (1.0 / 16777216.0), u2 = float(h2 >> 8) * (1.0 / 16777216.0);\n"
     "  float n = (u1 + u2 - 1.0) * r.amp;\n"
     "  float3 inner = float3(rgb.r > 0.0 && rgb.r < 1.0, rgb.g > 0.0 && rgb.g < 1.0, rgb.b > 0.0 && rgb.b < 1.0);\n"
     "  rgb = clamp(rgb + n * inner, 0.0, 1.0);\n"
     // The weight is taken from the value the 8-bit store will hold, so it equals what a separate alpha pass over the stored target gives. Graded: from the
     // value before the dither (quantized the same way), because inverting the curve's shoulder amplifies the frame-varying dither near white (a steady
     // pixel would flicker between weights); it still equals the separate pass whenever the dither is 0.
     "  if (r.zeroAlpha != 0u) {\n"
     "    float3 q = round((r.grade != 0u ? pre : rgb) * 255.0) / 255.0;\n"
     "    a = 1.0 - (r.grade != 0u ? pm_hdr_world_weight_graded(q) : pm_hdr_world_weight(q));\n"
     "  }\n"
     "  return float4(rgb, a);\n"
     "}\n";

static MTLCompileOptions *shaders_safe_options(void) {
    MTLCompileOptions *opts = [MTLCompileOptions new];
    opts.languageVersion = MTLLanguageVersion3_0;
    if (@available(macOS 15.0, *)) {
        opts.mathMode = MTLMathModeSafe;
    } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        opts.fastMathEnabled = NO;
#pragma clang diagnostic pop
    }
    return opts;
}

static MTLCompileOptions *shaders_sun_options(void) {
    MTLCompileOptions *opts = shaders_safe_options();
    if (!getenv("PM_SUN_SAFE")) {
        if (@available(macOS 15.0, *)) opts.mathMode = MTLMathModeFast;
    }
    return opts;
}

static int ensure_shaders_resolve_pipeline(PMDevice *d, MTLPixelFormat format) {
    if (d->shResolvePipeline && d->shResolveFormat == format) return 1;
    if (d->shResolveFailedFormat == format) return 0;
    NSError *error = nil;
    if (!d->shResolveLibrary) {
        id<MTLLibrary> lib = pm_new_library(d, SHADERS_RESOLVE_SHADER, shaders_safe_options(), &error);
        if (!lib) {
            d->shResolveFailedFormat = format;
            NSLog(@"Pure Metal: the shaders resolve shader failed to compile (%@); the HDR world target stays off", error.localizedDescription);
            return 0;
        }
        d->shResolveLibrary = pm_retain(lib);
    }
    id<MTLLibrary> lib = PM_OBJ(id<MTLLibrary>, d->shResolveLibrary);
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.label = @"Pure Metal shaders resolve";
    p.vertexFunction = [lib newFunctionWithName:@"pm_sh_resolve_vs"];
    p.fragmentFunction = [lib newFunctionWithName:@"pm_sh_resolve_fs"];
    p.colorAttachments[0].pixelFormat = format;
    id<MTLRenderPipelineState> state = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error];
    if (!state) {
        d->shResolveFailedFormat = format;
        NSLog(@"Pure Metal: the shaders resolve pipeline failed to build (%@); the HDR world target stays off", error.localizedDescription);
        return 0;
    }
    pm_release(d->shResolvePipeline);
    d->shResolvePipeline = pm_retain(state);
    d->shResolveFormat = format;
    return 1;
}

// The resolve pipeline for a pass that also has a Depth32Float attachment (the pass keeps its depth; this draw ignores it).
static int ensure_shaders_resolve_depth_pipeline(PMDevice *d, MTLPixelFormat format) {
    if (!ensure_shaders_resolve_pipeline(d, format)) return 0;
    if (d->shResolveDepthPipeline && d->shResolveDepthFormat == format) return 1;
    NSError *error = nil;
    id<MTLLibrary> lib = PM_OBJ(id<MTLLibrary>, d->shResolveLibrary);
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.label = @"Pure Metal shaders resolve (depth pass)";
    p.vertexFunction = [lib newFunctionWithName:@"pm_sh_resolve_vs"];
    p.fragmentFunction = [lib newFunctionWithName:@"pm_sh_resolve_fs"];
    p.colorAttachments[0].pixelFormat = format;
    p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    id<MTLRenderPipelineState> state = [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error];
    if (!state) return 0; // the resolve then encodes as a pass of its own
    pm_release(d->shResolveDepthPipeline);
    d->shResolveDepthPipeline = pm_retain(state);
    d->shResolveDepthFormat = format;
    return 1;
}

// Fast FP16 graded resolve (only when d->shGradeOn != 0; ungraded resolve stays on SHADERS_RESOLVE_SHADER for byte-identical Off/ungraded output).
// Uses texture2d<half>, bit-exact FP16 NaN/Inf sanitization, fast-math half ALU with hoisted per-frame constants, function-constant specialization, and a
// 64x64 R16Float TPDF dither LUT (L1-cached, frame-offset per frame).
typedef struct {
    float wb[4];        // rgb = wb.rgb, w = wb.w - 1.0 (vibrance delta)
    float coolDelta[4]; // rgb = cool.w * (cool.rgb - 1.0), w = max(wb.r - 1.12, 0.0)
    float tone[4];      // x = tone.x - 1.0, y = (tone.x - 1.0) * log2(2.5), z = ditherAmp, w = 0
    uint32_t dither[4]; // xy = frame shift & 63, zw = 0
} PMFastGradeU;

static NSString *const SHADERS_GRADE_FAST_SHADER =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     PM_HDR_WORLD_WEIGHT_FN
     "struct PMFastGradeU { float4 wb; float4 coolDelta; float4 tone; uint4 dither; };\n"
     "constant bool pm_fg_contrast [[function_constant(0)]];\n"
     "constant bool pm_fg_shade [[function_constant(1)]];\n"
     "constant bool pm_fg_wbCap [[function_constant(2)]];\n"
     "constant bool pm_fg_zeroAlpha [[function_constant(3)]];\n"
     "struct V { float4 pos [[position]]; };\n"
     "vertex V pm_fg_vs(uint vid [[vertex_id]]) {\n"
     "  float2 p = float2((vid << 1) & 2, vid & 2);\n"
     "  V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); return o;\n"
     "}\n"
     "inline float pm_fg_ramp(float x, float e0, float inv) { float t = saturate((x - e0) * inv); return t * t * (3.0 - 2.0 * t); }\n"
     "inline half4 pm_fg_sanitize(half4 s) {\n"
     "  ushort4 bits = as_type<ushort4>(s);\n"
     "  ushort4 mag = bits & 0x7fffu;\n"
     "  bool4 isNan = mag > 0x7c00u;\n"
     "  bool4 isInf = mag == 0x7c00u;\n"
     "  bool4 neg = (bits & 0x8000u) != 0u;\n"
     "  half4 v = select(s, half4(0.0h, 0.0h, 0.0h, 1.0h), isNan);\n"
     "  return select(v, select(half4(2.0h), half4(0.0h), neg), isInf);\n"
     "}\n"
     "fragment half4 pm_fg_fs(V in [[stage_in]], texture2d<half, access::read> src [[texture(0)]],\n"
     "                        texture2d<half, access::read> dtex [[texture(1)]], constant PMFastGradeU &g [[buffer(0)]]) {\n"
     "  uint2 c = uint2(in.pos.xy);\n"
     "  half4 sh = pm_fg_sanitize(src.read(c));\n"
     "  float3 x = max(float3(sh.rgb), 0.0);\n"
     "  float mx = max(x.r, max(x.g, x.b));\n"
     "  float mn = min(x.r, min(x.g, x.b));\n"
     "  float chroma = (mx - mn) / max(mx, 1e-4);\n"
     "  float3 wb = g.wb.rgb;\n"
     "  if (pm_fg_wbCap) wb.r -= g.coolDelta.w * pm_fg_ramp(chroma, 0.5, 5.0);\n"
     "  x *= wb;\n"
     "  float l = dot(x, float3(0.2126, 0.7152, 0.0722));\n"
     "  if (pm_fg_contrast) {\n"
     "    float lc = max(l, 1e-6);\n"
     "    float f = exp2(g.tone.x * log2(lc) + g.tone.y);\n"
     "    x *= f; l *= f;\n"
     "  }\n"
     "  x = max(l + (x - l) * (1.0 + g.wb.w * (1.0 - chroma)), 0.0);\n"
     "  if (pm_fg_shade) {\n"
     "    float warm = (x.r - x.b) / max(l, 1e-3);\n"
     "    float shade = (1.0 - pm_fg_ramp(l, 0.10, 2.0)) * pm_fg_ramp(l, 0.005, 1.0 / 0.035) * (1.0 - pm_fg_ramp(warm, 0.05, 1.0 / 0.30));\n"
     "    x *= 1.0 + shade * g.coolDelta.rgb;\n"
     "  }\n"
     "  float3 t = saturate((x - 0.70) * (0.5 / 0.30));\n"
     "  float3 omt = 1.0 - t;\n"
     "  float3 rgb = saturate(select(x, 0.70 + 0.30 * (1.0 - omt * omt), x > 0.70));\n"
     "  float a = saturate(float(sh.a));\n"
     "  float3 pre = rgb;\n"
     "  float n = float(dtex.read((c + g.dither.xy) & 63u).x) * g.tone.z;\n"
     "  float3 inner = select(float3(0.0), float3(1.0), rgb > 0.0 && rgb < 1.0);\n"
     "  rgb = saturate(rgb + n * inner);\n"
     "  if (pm_fg_zeroAlpha) {\n"
     "    float3 q = round(pre * 255.0) * (1.0 / 255.0);\n"
     "    a = 1.0 - pm_hdr_world_weight_graded(q);\n"
     "  }\n"
     "  return half4(half3(rgb), half(a));\n"
     "}\n";

static uint32_t grade_pcg(uint32_t v) {
    uint32_t s = v * 747796405u + 2891336289u;
    uint32_t w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u;
    return (w >> 22u) ^ w;
}

static id<MTLTexture> ensure_grade_dither_tex(PMDevice *d) {
    if (d->shGradeDitherTex) return PM_OBJ(id<MTLTexture>, d->shGradeDitherTex);
    if (d->shGradeDitherFailed) return nil;
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float width:64 height:64 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> tex = [DEV_MTL(d) newTextureWithDescriptor:td];
    if (!tex) { d->shGradeDitherFailed = 1; return nil; }
    tex.label = @"Pure Metal grade dither";
    uint16_t data[64 * 64];
    for (uint32_t i = 0; i < 64 * 64; i++) {
        uint32_t h = grade_pcg(i * 2u + 1u);
        uint32_t h2 = grade_pcg(h ^ 0x9e3779b9u);
        float u1 = (float)(h >> 8) * (1.0f / 16777216.0f);
        float u2 = (float)(h2 >> 8) * (1.0f / 16777216.0f);
        _Float16 val = (_Float16)(u1 + u2 - 1.0f);
        memcpy(&data[i], &val, 2);
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0 withBytes:data bytesPerRow:64 * 2];
    d->shGradeDitherTex = pm_retain(tex);
    return tex;
}

static id<MTLRenderPipelineState> ensure_grade_fast_pipeline(PMDevice *d, MTLPixelFormat format, bool withDepth, int spec) {
    if (d->shGradeFastFormat != format) {
        for (int wd = 0; wd < 2; wd++) {
            for (int sp = 0; sp < 16; sp++) {
                pm_release(d->shGradeFastPipe[wd][sp]);
                d->shGradeFastPipe[wd][sp] = NULL;
                d->shGradeFastFailed[wd][sp] = 0;
            }
        }
        d->shGradeFastFormat = format;
    }
    int wd = withDepth ? 1 : 0;
    if (d->shGradeFastPipe[wd][spec]) return PM_OBJ(id<MTLRenderPipelineState>, d->shGradeFastPipe[wd][spec]);
    if (d->shGradeFastFailed[wd][spec]) return nil;
    NSError *error = nil;
    if (!d->shGradeFastLib) {
        if (d->shGradeFastLibFailed) return nil;
        id<MTLLibrary> lib = pm_new_library(d, SHADERS_GRADE_FAST_SHADER, shaders_sun_options(), &error);
        if (!lib) { d->shGradeFastLibFailed = 1; return nil; }
        d->shGradeFastLib = pm_retain(lib);
    }
    id<MTLLibrary> lib = PM_OBJ(id<MTLLibrary>, d->shGradeFastLib);
    MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
    bool c = (spec & 1) != 0, sh = (spec & 2) != 0, wb = (spec & 4) != 0, za = (spec & 8) != 0;
    [cv setConstantValue:&c type:MTLDataTypeBool atIndex:0];
    [cv setConstantValue:&sh type:MTLDataTypeBool atIndex:1];
    [cv setConstantValue:&wb type:MTLDataTypeBool atIndex:2];
    [cv setConstantValue:&za type:MTLDataTypeBool atIndex:3];
    MTLRenderPipelineDescriptor *p = [MTLRenderPipelineDescriptor new];
    p.label = withDepth ? @"Pure Metal grading (fast, depth pass)" : @"Pure Metal grading (fast)";
    p.vertexFunction = [lib newFunctionWithName:@"pm_fg_vs"];
    p.fragmentFunction = [lib newFunctionWithName:@"pm_fg_fs" constantValues:cv error:&error];
    p.colorAttachments[0].pixelFormat = format;
    if (withDepth) p.depthAttachmentPixelFormat = MTLPixelFormatDepth32Float;
    id<MTLRenderPipelineState> st = p.fragmentFunction ? [DEV_MTL(d) newRenderPipelineStateWithDescriptor:p error:&error] : nil;
    if (!st) { d->shGradeFastFailed[wd][spec] = 1; return nil; }
    d->shGradeFastPipe[wd][spec] = pm_retain(st);
    return st;
}

static bool draw_grade_fast(PMDevice *d, id<MTLRenderCommandEncoder> e, id<MTLTexture> src, int width, int height, bool withDepth, bool zeroAlpha,
                            uint32_t resolveFrame, float resolveAmp) {
    id<MTLTexture> dtex = ensure_grade_dither_tex(d);
    if (!dtex) return false;
    const float *g = d->shGrade;
    float cExp = g[8] - 1.0f;
    int spec = (fabsf(cExp) > 1e-6f ? 1 : 0) | (g[7] > 1e-6f ? 2 : 0) | (g[0] > 1.12f ? 4 : 0) | (zeroAlpha ? 8 : 0);
    id<MTLRenderPipelineState> pipe = ensure_grade_fast_pipeline(d, d->shResolveFormat, withDepth, spec);
    if (!pipe) return false;
    PMFastGradeU fu;
    fu.wb[0] = g[0]; fu.wb[1] = g[1]; fu.wb[2] = g[2]; fu.wb[3] = g[3] - 1.0f;
    fu.coolDelta[0] = g[7] * (g[4] - 1.0f);
    fu.coolDelta[1] = g[7] * (g[5] - 1.0f);
    fu.coolDelta[2] = g[7] * (g[6] - 1.0f);
    fu.coolDelta[3] = g[0] > 1.12f ? g[0] - 1.12f : 0.0f;
    fu.tone[0] = cExp;
    fu.tone[1] = cExp * 1.3219280948873624f;
    fu.tone[2] = resolveAmp;
    fu.tone[3] = 0.0f;
    uint32_t h = grade_pcg(resolveFrame);
    fu.dither[0] = h & 63u;
    fu.dither[1] = (h >> 8) & 63u;
    fu.dither[2] = fu.dither[3] = 0u;
    [e setRenderPipelineState:pipe];
    [e setViewport:(MTLViewport){ 0.0, 0.0, (double)width, (double)height, 0.0, 1.0 }];
    [e setScissorRect:(MTLScissorRect){ 0, 0, (NSUInteger)width, (NSUInteger)height }];
    [e setCullMode:MTLCullModeNone];
    bind_texture(d, e, PM_STAGE_FRAGMENT, src, 0);
    bind_texture(d, e, PM_STAGE_FRAGMENT, dtex, 1);
    bind_bytes(d, e, PM_STAGE_FRAGMENT, &fu, sizeof(fu), 0);
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    return true;
}

// Builds the resolve pipeline for the 8-bit main target format (RGBA8Unorm) ahead of the first HDR frame, so a failure turns the HDR
// target off before anything is drawn into it. Returns 1 when ready.
PM_EXPORT int pm_shaders_resolve_prepare(PMDevice *d) {
    @autoreleasepool {
        if (d) {
            d->shResolveFailedFormat = MTLPixelFormatInvalid; // a re-enable retries a failed build
            ensure_grade_dither_tex(d);
        }
        return d && ensure_shaders_resolve_pipeline(d, MTLPixelFormatRGBA8Unorm) ? 1 : 0;
    }
}

// Resolves `srcView` (RGBA16Float world, not written) into `dstView` (same size, render target, a format the pipeline exists for) as
// its own render pass, after the world pass is ended with its normal store actions. `frame` (40 floats, see PMShFrame) is copied to
// the device for later phases; `frameIndex` seeds the dither; `ditherAmp` is its amplitude in color units (1/255 normally, 0 for
// tests). `keepDepth` 0 says nothing reads the world depth after this point (the HUD clears it), so the world pass that is ended
// here stores its color (this resolve reads it) but not its depth. The resolve itself is not encoded here when it can be folded: like the
// upscale stretch it stays pending and becomes the first draw of the next pass that loads the 8-bit target (the post effects or the HUD),
// so that target is never stored and reloaded in between; anything else lands it as a pass of its own. Returns 1 when encoded or pending,
// 0 when refused (nothing was encoded: the caller must not use the 8-bit target's contents).
PM_EXPORT int pm_shaders_resolve_graded(PMDevice *d, void *srcView, void *dstView, const float *frame, uint32_t frameIndex, float ditherAmp, int keepDepth,
                                         const float *grade);
PM_EXPORT int pm_shaders_resolve(PMDevice *d, void *srcView, void *dstView, const float *frame, uint32_t frameIndex, float ditherAmp, int keepDepth) {
    return pm_shaders_resolve_graded(d, srcView, dstView, frame, frameIndex, ditherAmp, keepDepth, NULL);
}

// As pm_shaders_resolve, with the phase 6 grading when `grade` is not NULL: 12 floats, white balance gains rgb + vibrance, cool shade tint rgb + strength, contrast + 3 unused
// (see pm_grade). Non-finite or absurd values turn the grading off for this resolve. Graded own passes are named "Pure Metal grading" (PASS-TIMING), and with
// pass timing on the graded resolve is not folded, so its GPU time is measured on its own (timing runs only).
PM_EXPORT int pm_shaders_resolve_graded(PMDevice *d, void *srcView, void *dstView, const float *frame, uint32_t frameIndex, float ditherAmp, int keepDepth,
                                         const float *grade) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!d || !srcView || !dstView) return 0;
        d->shGradeOn = 0;
        d->shLightFresh = d->shCloudFresh = d->shAtSnapFresh = 0; // phase 9: the frame ends; marks the atmosphere pass did not consume never reach the next frame
        if (grade) {
            bool ok = true;
            for (int i = 0; i < 12; i++) ok = ok && isfinite(grade[i]) && grade[i] >= 0.0f && grade[i] <= 4.0f;
            if (ok) {
                memcpy(d->shGrade, grade, sizeof(d->shGrade));
                d->shGradeOn = 1;
            }
        }
        if (d->shDeferredResolveFailed) {
            d->shDeferredResolveFailed = 0;
            return 0;
        }
        id<MTLTexture> src = PM_OBJ(id<MTLTexture>, srcView);
        id<MTLTexture> dst = PM_OBJ(id<MTLTexture>, dstView);
        if (src.pixelFormat != MTLPixelFormatRGBA16Float || src.sampleCount != 1 || src.textureType != MTLTextureType2D
                || !(src.usage & MTLTextureUsageShaderRead) || src.storageMode == MTLStorageModeMemoryless
                || dst.sampleCount != 1 || dst.textureType != MTLTextureType2D || !(dst.usage & MTLTextureUsageRenderTarget)
                || src.width != dst.width || src.height != dst.height) {
            if (!d->shResolveSkipLogged) {
                d->shResolveSkipLogged = 1;
                NSLog(@"Pure Metal: the shaders resolve was refused (%lux%lu %s into %lux%lu %s); logged once",
                      (unsigned long)src.width, (unsigned long)src.height, pf_name(src.pixelFormat),
                      (unsigned long)dst.width, (unsigned long)dst.height, pf_name(dst.pixelFormat));
            }
            return 0;
        }
        if (!ensure_shaders_resolve_pipeline(d, dst.pixelFormat)) return 0;
        if (d->shGradeOn) ensure_grade_dither_tex(d); // ensure Metal 4 residency before current_cb opens
        if (frame) {
            memcpy(&d->shFrame, frame, sizeof(PMShFrame));
        }
        d->shFrame.frameIndex = frameIndex;
        float amp = isfinite(ditherAmp) && ditherAmp > 0.0f ? fminf(ditherAmp, 4.0f / 255.0f) : 0.0f;
        end_blit(d);
        // The world pass that drew `src` is parked: it ends here with its normal store actions (the color is read below). Its depth
        // is not stored when the caller says nothing needs it (same rule and kill switch as the upscale fold).
        if (!keepDepth && d->foldUpscale && d->parked && d->parkedColors[0] && root_texture(d->parkedColors[0]) == root_texture(srcView)) {
            end_parked_store(d, MTLStoreActionDontCare);
        }
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return 0;
        if (d->foldUpscale && !d->passTiming && !d->bgDst && dst.textureType == MTLTextureType2D && dst.mipmapLevelCount == 1
                && (!dst.parentTexture || (dst.parentTexture.width == dst.width && dst.parentTexture.height == dst.height
                    && dst.parentTexture.pixelFormat == dst.pixelFormat && dst.parentTexture.mipmapLevelCount == 1))
                && ensure_shaders_resolve_depth_pipeline(d, dst.pixelFormat)) {
            d->bgDst = pm_retain(PM_OBJ(id<MTLTexture>, root_texture(dstView)));
            d->bgSrc = pm_retain(src);
            d->bgSharp = 0.0f;
            d->bgZeroAlpha = false;
            d->bgResolve = true;
            d->bgFrame = frameIndex;
            d->bgAmp = amp;
            return 1;
        }
        MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
        rp.colorAttachments[0].texture = dst;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        const char *label = d->shGradeOn ? "Pure Metal grading" : "Pure Metal shaders resolve";
        bool timed = !d->m4 && d->passTiming && pass_time_begin(d, cb, rp, label, (int)dst.width, (int)dst.height, false);
        int m4Key = d->m4 && d->passTiming ? pass_time_key(d, label, (int)dst.width, (int)dst.height, false) : -1;
        id<MTLRenderCommandEncoder> e = new_render_encoder(d, cb, rp, label, m4Key);
        if (!e && timed) pass_time_undo(d);
        if (!e) { NSLog(@"Pure Metal: could not create the shaders resolve encoder; the HDR world target turns off"); return 0; } // soft: the device stays healthy
        e.label = d->shGradeOn ? @"Pure Metal grading" : @"Pure Metal shaders resolve";
        d->stats[0]++;
        PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
        d->stats[5] += dst.allocatedSize;
        draw_stretch(d, e, src, (int)dst.width, (int)dst.height, false, 0.0f, false, true, frameIndex, amp);
        PM_IF_M4(d) m4_ts_render_close(d, (id<MTL4RenderCommandEncoder>)e);
        [e endEncoding];
        return 1;
    }
}

// Once a second, from a completion handler: logs the hand-pass breakdown (ms per span, command buffers per span) and resets it.
static void diag_report_pieces(PMDevice *d) {
    uint64_t nowMs = (uint64_t)(CACurrentMediaTime() * 1000.0);
    uint64_t was = atomic_load(&d->txPieceReportedMs);
    if (nowMs - was < 1000 || !atomic_compare_exchange_strong(&d->txPieceReportedMs, &was, nowMs)) return;
    uint64_t spans = atomic_exchange(&d->txPieceSpans, 0);
    if (!spans) return;
    NSMutableString *text = [NSMutableString string];
    int count = atomic_load(&d->txPieceCount);
    for (int i = 0; i < count; i++) {
        uint64_t ns = atomic_exchange(&d->txPieces[i].ns, 0), n = atomic_exchange(&d->txPieces[i].count, 0);
        if (!n) continue;
        [text appendFormat:@" [%s %.2f ms x%.1f]", d->txPieces[i].name, ns / 1e6 / (double)spans, (double)n / (double)spans];
    }
    NSLog(@"Pure Metal temporal hand-pass passes (per span, %llu spans):%@", (unsigned long long)spans, text);
}

// Diagnostics only: commits the frame's command buffer so far as one timed stage (a command buffer's GPU time is the only
// per-stage timing Metal offers for work like MetalFX that is encoded without an encoder we own). The next encoder starts a
// new one; queue order keeps the frame's order. Stages: 0 world flush, 1 motion, 2 hand pass, 3 hand patch, 4 scaler.
static void diag_stage(PMDevice *d, int stage, bool last, int piece) {
    end_blit(d);
    commit_uploads(d);
    id<MTLCommandBuffer> cb = current_cb(d);
    if (!cb) return;
    atomic_fetch_add(&d->handlers, 1);
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        @autoreleasepool {
            double start = done.GPUStartTime, end = done.GPUEndTime;
            if (end > start && start > 0) {
                uint64_t ns = (uint64_t)((end - start) * 1e9);
                atomic_fetch_add(&d->txDiagStats[8 + stage], ns);
                if (piece >= 0) {
                    atomic_fetch_add(&d->txPieces[piece].ns, ns);
                    atomic_fetch_add(&d->txPieces[piece].count, 1);
                }
                if (stage == 0) atomic_store(&d->txChainStart, (uint64_t)(start * 1e9));
                if (stage > 0) atomic_fetch_add(&d->txDiagStats[4], ns);
                if (last) {
                    uint64_t first = atomic_load(&d->txChainStart);
                    uint64_t endNs = (uint64_t)(end * 1e9);
                    if (first && endNs > first) atomic_fetch_add(&d->txDiagStats[7], endNs - first);
                    atomic_fetch_add(&d->txDiagStats[5], 1);
                    atomic_fetch_add(&d->txPieceSpans, 1);
                    diag_report_pieces(d);
                }
            }
            atomic_fetch_sub(&d->handlers, 1);
        }
    }];
    [cb commit];
    PM_ENC_COUNT(PM_ENC_CBS_COMMITTED, 1);
    pm_release(d->cb);
    d->cb = NULL;
    d->passSamples = NULL;
    pm_release(d->passSamplesCb);
    d->passSamplesCb = NULL;
    atomic_fetch_add(&d->txDiagStats[3], 1);
}

// Inside the hand-pass span (puremetal.profile): a new render pass closes the command buffer of the previous one, so each
// pass gets its own GPU time, named by label (when the device has labels), size and whether it has a depth attachment.
static void diag_split_pass(PMDevice *d, const char *label, int width, int height, bool depth) {
    char name[64];
    snprintf(name, sizeof(name), "%s %dx%d%s", label && label[0] ? label : "pass", width, height, depth ? "+d" : "");
    if (d->txPiece >= 0) diag_stage(d, 2, false, d->txPiece);
    int count = atomic_load(&d->txPieceCount), index = -1;
    for (int i = 0; i < count; i++) if (strcmp(d->txPieces[i].name, name) == 0) { index = i; break; }
    if (index < 0) {
        if (count < PM_DIAG_PIECES) {
            strncpy(d->txPieces[count].name, name, sizeof(d->txPieces[count].name) - 1);
            atomic_store(&d->txPieceCount, count + 1);
            index = count;
        } else {
            index = PM_DIAG_PIECES - 1;
        }
    }
    d->txPiece = index;
}

static BOOL temporal_depth_ok(MTLPixelFormat f) {
    return f == MTLPixelFormatDepth32Float || f == MTLPixelFormatDepth32Float_Stencil8;
}

// Before the hand: `params` is 38 floats (36 used by the shader), column-major: inverse of the current unjittered view-projection (16), the
// previous frame's view-projection (16), the current minus previous camera position (xyz) + reactive strength (w), the scaler's output
// size as a fraction of the target (1 = full) and the diagnostics flag. `flags`: bit 0 = allow dynamic scaler, bit 1 = allow reactive mask,
// bit 2 = world alpha was marked after opaque draws. `srcView` is the world color and `dstView` the full-size target (their sizes and
// formats shape the scaler). Returns 1 when motion and depth are ready, 0 when temporal is unavailable, -1 on failure (device error set).
static int temporal_prepare_impl(PMDevice *d, void *depthView, void *srcView, void *specView, void *dstView, const float *params, int flags) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        id<MTLTexture> depth = PM_OBJ(id<MTLTexture>, depthView);
        id<MTLTexture> src = PM_OBJ(id<MTLTexture>, srcView);
        id<MTLTexture> dst = PM_OBJ(id<MTLTexture>, dstView);
        // `spec` is what the scaler is built against: normally the world color (src). With the Shaders HDR world target the world
        // is drawn into RGBA16F but resolved into an 8-bit texture before the scaler runs, so the scaler must be built for that
        // texture (same size, storage and usage) while the reactive mask is still read from the 16F source here.
        id<MTLTexture> spec = specView ? PM_OBJ(id<MTLTexture>, specView) : src;
        d->txPrepared = 0;
        d->txSpan = 0;
        if (spec.width != src.width || spec.height != src.height) return 0;
        if (d->txUnsupported || !temporal_depth_ok(depth.pixelFormat) || !(depth.usage & MTLTextureUsageShaderRead)
                || depth.storageMode == MTLStorageModeMemoryless || depth.width != src.width || depth.height != src.height) return 0;
        end_blit(d);
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return -1;
        if (!ensure_temporal_pipelines(d)) {
            d->txUnsupported = 1;
            return 0;
        }
        float outScale = params[36] > 0.0f ? params[36] : 1.0f;
        int allowDynamic = (flags & 1) != 0;
        int allowReactive = (flags & 2) != 0;
        int reactiveMarked = (flags & 4) != 0;
        if (!ensure_temporal(d, spec, dst, outScale, allowDynamic, allowReactive)) return 0;
        // Builds the in-pass opaque mark pipeline here (for the format the world pass really draws into: src) (with the scaler) so the first marked world pass does not compile it.
        if (d->txReactiveEnabled) (void)ensure_tx_alpha_clear_pipeline(d, src.pixelFormat, depth.pixelFormat);
        d->txDiag = params[37] != 0.0f && !d->m4; // the stage timing commits command buffers mid-frame: Metal 3 only
        if (d->txDiag) {
            diag_stage(d, 0, false, -1);
            cb = current_cb(d);
            if (!cb) return -1;
        }
        float shaderParams[36];
        memcpy(shaderParams, params, sizeof(shaderParams));
        id<MTLComputeCommandEncoder> e = nil;
        id<MTLComputePipelineState> pipe = nil;
        if (d->txReactive) {
            bool canReadSrc = reactiveMarked && (src.usage & MTLTextureUsageShaderRead) != 0;
            // NaN and <= 0 give no mask; the default strength lives in Java.
            float strength = canReadSrc && shaderParams[35] > 0.0f ? fminf(shaderParams[35], 1.0f) : 0.0f;
            shaderParams[35] = strength;
            e = temporal_encoder(
                d, cb, depth, PM_OBJ(id<MTLTexture>, d->txMotion), PM_OBJ(id<MTLTexture>, d->txDepth),
                strength > 0.0f ? src : depth, nil, PM_OBJ(id<MTLTexture>, d->txReactive), false, shaderParams
            );
            pipe = PM_OBJ(id<MTLComputePipelineState>, d->txMotionReactivePipeline);
        } else {
            e = temporal_encoder(
                d, cb, depth, PM_OBJ(id<MTLTexture>, d->txMotion), PM_OBJ(id<MTLTexture>, d->txDepth),
                nil, nil, nil, false, shaderParams
            );
            pipe = PM_OBJ(id<MTLComputePipelineState>, d->txMotionPipeline);
        }
        if (!e) { NSLog(@"Pure Metal: could not create the temporal motion encoder; using bilinear this frame"); return -1; }
        e.label = @"Pure Metal temporal motion";
        d->stats[0]++;
        PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
        if (d->txDiag) atomic_fetch_add(&d->txDiagStats[2], 1);
        dispatch_temporal(e, pipe, depth.width, depth.height);
        [e endEncoding];
        if (d->txDiag) { diag_stage(d, 1, false, -1); d->txSpan = 1; d->txPiece = -1; }
        d->txPrepared = 1;
        return 1;
    }
}

PM_EXPORT int pm_temporal_prepare(PMDevice *d, void *depthView, void *srcView, void *dstView, const float *params, int flags) {
    return temporal_prepare_impl(d, depthView, srcView, NULL, dstView, params, flags);
}

// Same as pm_temporal_prepare with the texture the scaler is built against given separately (see temporal_prepare_impl).
PM_EXPORT int pm_temporal_prepare_spec(PMDevice *d, void *depthView, void *srcView, void *specView, void *dstView, const float *params, int flags) {
    return temporal_prepare_impl(d, depthView, srcView, specView, dstView, params, flags);
}

// At the end of the world: scales `srcView` into `dstView` with the motion and depth from pm_temporal_prepare.
// `handDepthView` (may be NULL) is the world depth after the hand was drawn: where it is above 0 the hand drew, which
// is fixed on screen. flags: 1 = discard history (camera cut, resize, first frame). Jitter is in pixels of the world
// image. Returns 1 when scaled with MetalFX, 0 when nothing was done (caller falls back to bilinear), -1 on failure.
PM_EXPORT int pm_temporal_upscale(PMDevice *d, void *srcView, void *handDepthView, void *dstView, float jitterX, float jitterY, int flags) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!d->txPrepared || !d->txScaler) return 0;
        d->txPrepared = 0;
        d->txSpan = 0; // the hand-pass breakdown ends here (diagnostics)
        id<MTLTexture> src = PM_OBJ(id<MTLTexture>, srcView);
        id<MTLTexture> dst = PM_OBJ(id<MTLTexture>, dstView);
        if (d->txInW != src.width || d->txInH != src.height || d->txDstW != dst.width || d->txDstH != dst.height) return 0;
        end_blit(d);
        if (d->txDiag) { diag_stage(d, 2, false, d->txPiece); d->txPiece = -1; }
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return -1;
        id<MTLFXTemporalScalerBase> scaler = PM_OBJ(id<MTLFXTemporalScalerBase>, d->txScaler);
        id<MTLTexture> colorInput = src;
        BOOL needCopy = d->txDynamic && (src.width != d->txCapW || src.height != d->txCapH
                || (src.usage & scaler.colorTextureUsage) != scaler.colorTextureUsage);
        BOOL canComputeCopy = d->txColorWrite && (src.usage & MTLTextureUsageShaderRead) != 0;
        id<MTLTexture> handTex = handDepthView ? PM_OBJ(id<MTLTexture>, handDepthView) : nil;
        if (handTex && (!temporal_depth_ok(handTex.pixelFormat) || !(handTex.usage & MTLTextureUsageShaderRead)
                || handTex.width != src.width || handTex.height != src.height)) handTex = nil; // unreadable: the hand is left unpatched
        if (handTex) {
            id<MTLTexture> hand = handTex;
            BOOL fuseCopy = needCopy && canComputeCopy;
            BOOL hasReactive = d->txReactive != NULL;
            id<MTLTexture> dstColor = fuseCopy ? PM_OBJ(id<MTLTexture>, d->txColor) : nil;
            id<MTLComputeCommandEncoder> e = temporal_encoder(
                d, cb, hand, PM_OBJ(id<MTLTexture>, d->txMotion), PM_OBJ(id<MTLTexture>, d->txDepth),
                fuseCopy ? src : nil, dstColor, hasReactive ? PM_OBJ(id<MTLTexture>, d->txReactive) : nil, hasReactive, NULL
            );
            if (!e) { NSLog(@"Pure Metal: could not create the temporal hand encoder; using bilinear this frame"); return -1; }
            e.label = fuseCopy ? @"Pure Metal temporal hand+copy" : @"Pure Metal temporal hand";
            d->stats[0]++;
            PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
            if (d->txDiag) atomic_fetch_add(&d->txDiagStats[2], 1);
            id<MTLComputePipelineState> handPipe = fuseCopy
                ? PM_OBJ(id<MTLComputePipelineState>, hasReactive ? d->txHandCopyReactivePipeline : d->txHandCopyPipeline)
                : PM_OBJ(id<MTLComputePipelineState>, hasReactive ? d->txHandReactivePipeline : d->txHandPipeline);
            dispatch_temporal(e, handPipe, hand.width, hand.height);
            [e endEncoding];
            if (fuseCopy) colorInput = dstColor;
            if (d->txDiag) {
                diag_stage(d, 3, false, -1);
                cb = current_cb(d);
                if (!cb) return -1;
            }
        }
        if (needCopy && colorInput == src) {
            id<MTLTexture> dstColor = PM_OBJ(id<MTLTexture>, d->txColor);
            if (canComputeCopy) {
                id<MTLComputeCommandEncoder> e = temporal_encoder(d, cb, src, dstColor, nil, nil, nil, nil, false, NULL);
                if (!e) { NSLog(@"Pure Metal: could not create the temporal color copy encoder; using bilinear this frame"); return -1; }
                e.label = @"Pure Metal temporal color copy";
                d->stats[0]++;
                PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
                if (d->txDiag) atomic_fetch_add(&d->txDiagStats[2], 1);
                dispatch_temporal(e, PM_OBJ(id<MTLComputePipelineState>, d->txCopyPipeline), src.width, src.height);
                [e endEncoding];
            } else {
                id<MTLBlitCommandEncoder> blit = blit_encoder(d, 3);
                if (!blit) { NSLog(@"Pure Metal: could not create the temporal color copy encoder; using bilinear this frame"); return -1; }
                PM_IF_M4(d) m4_blit_deps(d, &d->blitHaz, (id<MTL4ComputeCommandEncoder>)blit, tex_key_ptr(srcView), tex_key_ptr(d->txColor), true);
                [blit copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                           sourceSize:MTLSizeMake(src.width, src.height, 1)
                            toTexture:dstColor destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
                end_blit(d);
                if (d->txDiag) atomic_fetch_add(&d->txDiagStats[2], 1);
            }
            colorInput = dstColor;
            if (d->txDiag) {
                diag_stage(d, 3, false, -1);
                cb = current_cb(d);
                if (!cb) return -1;
            }
        }
        scaler.colorTexture = colorInput;
        scaler.depthTexture = PM_OBJ(id<MTLTexture>, d->txDepth);
        scaler.motionTexture = PM_OBJ(id<MTLTexture>, d->txMotion);
        if (d->txReactive) set_scaler_reactive(scaler, PM_OBJ(id<MTLTexture>, d->txReactive));
        scaler.exposureTexture = PM_OBJ(id<MTLTexture>, d->txExposure);
        scaler.outputTexture = d->txDirect ? dst : PM_OBJ(id<MTLTexture>, d->txOut);
        scaler.inputContentWidth = src.width;
        scaler.inputContentHeight = src.height;
        scaler.jitterOffsetX = jitterX;
        scaler.jitterOffsetY = jitterY;
        scaler.motionVectorScaleX = 1.0f;
        scaler.motionVectorScaleY = 1.0f;
        scaler.preExposure = 1.0f;
        scaler.depthReversed = YES;
        scaler.reset = (flags & 1) != 0 || d->txFresh;
        if (scaler.reset) atomic_fetch_add(&d->txDiagStats[1], 1);
        d->txFresh = 0;
        encode_scaler(d, scaler, cb, true);
        // Encoding has captured these resources; the cached scaler must not own an old world texture between frames.
        scaler.colorTexture = nil;
        scaler.depthTexture = nil;
        scaler.motionTexture = nil;
        if (d->txReactive) set_scaler_reactive(scaler, nil);
        scaler.exposureTexture = nil;
        scaler.outputTexture = nil;
        if (d->txDiag) {
            diag_stage(d, 4, true, -1); // the stretch to the full-size target is folded into the HUD pass, so the scaler ends the span
            if (d->txDirect) atomic_fetch_add(&d->txDiagStats[6], 1);
        }
        if (d->txDirect) return 1;
        // The stretch to the full-size target is folded into the next pass that loads it (the HUD), see pm_pass_begin.
        if (!ensure_upscale_pipeline(d, dst.pixelFormat)) return -1;
        if (d->bgDst) current_cb(d); // an earlier stretch nothing consumed: land it first
        d->bgDst = pm_retain(PM_OBJ(id<MTLTexture>, root_texture(dstView)));
        d->bgSrc = pm_retain(PM_OBJ(id<MTLTexture>, d->txOut));
        d->bgSharp = 0.0f;
        d->bgZeroAlpha = false;
        d->bgResolve = false;
        return 1;
    }
}

// Upscales `src` (the world drawn at render scale) to fill `dst`. `metalfx` asks for MetalFX spatial upscaling (falls
// back to bilinear when unavailable); `sharpness` 0 disables sharpening, up to 1; `keepTemporal` preserves the warm
// temporal scaler across transient bilinear fallbacks and clears its history via txFresh = 1. Returns 1 when MetalFX was
// used, 0 for bilinear, -1 on failure (device error set).
PM_EXPORT int pm_upscale(PMDevice *d, void *srcView, void *dstView, int metalfx, float sharpness, int keepTemporal) {
    PM_ENC_SCOPE(PM_ENC_UPSCALE);
    @autoreleasepool {
        if (!metalfx) reset_metalfx(d);
        if (keepTemporal && !metalfx) {
            d->txPrepared = 0;
            d->txSpan = 0;
            d->txFresh = 1;
        } else {
            reset_temporal(d);
        }
        end_blit(d);
        // The world pass that drew `src` is the last user of its depth: RenderScale.end runs after the world, its post effects and the
        // hand, this path reads only color (MetalFX Temporal has its own entry point and keeps depth), and the next frame clears the
        // world textures first. Same rule as the presented image's last pass; end_parked_actions still keeps depth for opt-in probes.
        // PUREMETAL_UPSCALE_FOLD=0 turns this off too (one kill switch for the whole change).
        if (d->foldUpscale && d->parked && d->parkedColors[0] && root_texture(d->parkedColors[0]) == root_texture(srcView)) end_parked_store(d, MTLStoreActionDontCare);
        id<MTLCommandBuffer> cb = current_cb(d);
        if (!cb) return -1;
        id<MTLTexture> src = PM_OBJ(id<MTLTexture>, srcView);
        id<MTLTexture> dst = PM_OBJ(id<MTLTexture>, dstView);
        id<MTLTexture> fx = metalfx ? metalfx_upscale(d, cb, src, dst) : nil;
        if (!ensure_upscale_pipeline(d, dst.pixelFormat)) return -1;
        // Fold the stretch into the next pass that loads the full-size target (the HUD) as its first draw, so the target is not stored
        // and reloaded in between. Only a plain whole-texture target qualifies (the fold matches by root texture and format); anything
        // else, or a frame where no such pass follows, falls back to a pass of its own (flush_backdrop).
        if (d->foldUpscale && !d->bgDst && dst.textureType == MTLTextureType2D && dst.sampleCount == 1 && dst.mipmapLevelCount == 1
                && (!dst.parentTexture || (dst.parentTexture.width == dst.width && dst.parentTexture.height == dst.height
                    && dst.parentTexture.pixelFormat == dst.pixelFormat && dst.parentTexture.mipmapLevelCount == 1))) {
            d->bgDst = pm_retain(PM_OBJ(id<MTLTexture>, root_texture(dstView)));
            d->bgSrc = pm_retain(fx ? fx : src);
            d->bgSharp = sharpness;
            d->bgZeroAlpha = false;
            d->bgResolve = false;
            return fx ? 1 : 0;
        }
        MTLRenderPassDescriptor *rp = new_pass_descriptor(d);
        rp.colorAttachments[0].texture = dst;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        bool timed = !d->m4 && d->passTiming && pass_time_begin(d, cb, rp, "Pure Metal upscale", (int)dst.width, (int)dst.height, false);
        int m4Key = d->m4 && d->passTiming ? pass_time_key(d, "Pure Metal upscale", (int)dst.width, (int)dst.height, false) : -1;
        id<MTLRenderCommandEncoder> e = new_render_encoder(d, cb, rp, "Pure Metal upscale", m4Key);
        if (!e && timed) pass_time_undo(d);
        if (!e) { set_error(d, @"could not create the upscale encoder"); return -1; }
        e.label = @"Pure Metal upscale";
        d->stats[0]++;
        PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
        d->stats[5] += dst.allocatedSize;
        [e setViewport:(MTLViewport){ 0.0, 0.0, (double)dst.width, (double)dst.height, 0.0, 1.0 }];
        [e setRenderPipelineState:PM_OBJ(id<MTLRenderPipelineState>, d->upscalePipeline)];
        bind_texture(d, e, PM_STAGE_FRAGMENT, fx ? fx : src, 0);
        bind_sampler(d, e, PM_STAGE_FRAGMENT, PM_OBJ(id<MTLSamplerState>, d->upscaleSampler), 0);
        float params[4] = { 1.0f / (float)dst.width, 1.0f / (float)dst.height, sharpness, 0.0f };
        bind_bytes(d, e, PM_STAGE_FRAGMENT, params, sizeof(params), 0);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        PM_IF_M4(d) m4_ts_render_close(d, (id<MTL4RenderCommandEncoder>)e);
        [e endEncoding];
        return fx ? 1 : 0;
    }
}

static void apply_layer_config(PMSurface *s, float slotBoost);
static void present_bind(PMSurface *s, int slot, id<MTLRenderCommandEncoder> e, id<MTLTexture> src, uint32_t height);
static void present_bind_hdr(PMSurface *s, int slot, id<MTLRenderCommandEncoder> e, id<MTLTexture> src, uint32_t height);

// HDR highlights: everything that reads AppKit (the window's screen, its colorspace and EDR headroom) runs here on the main
// thread, from screen-change notifications and a 1 s timer (headroom moves with brightness without any notification). It
// publishes a snapshot: the headroom as an atomic, and the extended linear colorspace of the display under a lock for the present
// queue, which applies it to the layer (the layer must not change while that queue is inside nextDrawable). Nothing else
// touches AppKit, and a normal layer never creates one.
@interface PMHdrWatcher : NSObject {
@public
    pthread_mutex_t lock;
    CGColorSpaceRef pendingSpace;     // extended linear space of the screen, retained; NULL = none could be made
    int pending;                      // pendingSpace is new and not yet applied
    atomic_uint headroomBits;         // float bits, 1.0f = no headroom
    atomic_uint maxHeadroomBits;      // float bits, the most headroom the screen could ever offer (at full range of brightness)
    atomic_int screenNoHdr;           // 1 when the screen cannot do HDR at all (potential headroom <= 1.0): the layer stays untagged
}
- (instancetype)initWithLayer:(CAMetalLayer *)layer;
- (void)refresh;
- (void)stop;
@end

@implementation PMHdrWatcher {
    __weak NSView *_view;
    NSMutableArray *_observers;
    dispatch_source_t _timer;
    CGColorSpaceRef _lastSpace;       // main thread only
    BOOL _published;                  // main thread only
    float _lastHeadroom;              // main thread only
    uint64_t _fastUntilNs;            // main thread only: poll every 100 ms until then
    uint64_t _lastLogNs;              // main thread only
    BOOL _fast;                       // main thread only
    atomic_int _stopped;
}

- (instancetype)initWithLayer:(CAMetalLayer *)layer {
    if (!(self = [super init])) return nil;
    pthread_mutex_init(&lock, NULL);
    float one = 1.0f;
    uint32_t oneBits;
    memcpy(&oneBits, &one, sizeof(oneBits));
    atomic_init(&headroomBits, oneBits);
    atomic_init(&maxHeadroomBits, oneBits);
    atomic_init(&screenNoHdr, 0);
    atomic_init(&_stopped, 0);
    id delegate = layer.delegate;
    _view = [delegate isKindOfClass:[NSView class]] ? (NSView *)delegate : nil;
    __weak PMHdrWatcher *weakSelf = self;
    _observers = [NSMutableArray array];
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSNotificationName name in @[ NSWindowDidChangeScreenNotification, NSWindowDidChangeScreenProfileNotification,
                                       NSApplicationDidChangeScreenParametersNotification ]) {
        [_observers addObject:[center addObserverForName:name object:nil queue:NSOperationQueue.mainQueue
                                              usingBlock:^(NSNotification *note) { [weakSelf noteChange]; [weakSelf refresh]; }]];
    }
    _timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(_timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 4);
    dispatch_source_set_event_handler(_timer, ^{ [weakSelf refresh]; });
    dispatch_resume(_timer);
    if ([NSThread isMainThread]) [self refresh];
    else dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf refresh]; });
    return self;
}

// Main thread: polls every 100 ms for ~3 s after a change, then once a second.
- (void)noteChange {
    _fastUntilNs = pm_now_ns() + 3 * NSEC_PER_SEC;
}

- (void)setPollFast:(BOOL)fast {
    dispatch_source_t timer = _timer;
    if (atomic_load(&_stopped) || !timer || fast == _fast) return;
    _fast = fast;
    uint64_t interval = fast ? NSEC_PER_SEC / 10 : NSEC_PER_SEC;
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, interval), interval, interval / 4);
}

// Main thread.
- (void)refresh {
    if (atomic_load(&_stopped)) return;
    @autoreleasepool {
        NSScreen *screen = _view.window.screen ?: NSScreen.mainScreen;
        CGFloat edr = screen ? screen.maximumExtendedDynamicRangeColorComponentValue : 1.0;
        CGColorSpaceRef base = screen.colorSpace.CGColorSpace;
        CGFloat potentialEdr = screen ? screen.maximumPotentialExtendedDynamicRangeColorComponentValue : 1.0;
        // A screen with no HDR (potential headroom <= 1.0) stays untagged: the extended linear space exists for any RGB profile,
        // but using it there would only change the picture. No extended linear space either: HDR stays off (passthrough present).
        bool noHdr = !(potentialEdr > 1.0);
        CGColorSpaceRef space = (base && !noHdr) ? CGColorSpaceCreateExtendedLinearized(base) : NULL;
        atomic_store_explicit(&screenNoHdr, noHdr ? 1 : 0, memory_order_relaxed);
        float headroom = (space && edr >= 1.0) ? (float)edr : 1.0f;
        float maxHeadroom = potentialEdr >= 1.0 ? (float)potentialEdr : 1.0f;
        uint32_t maxBits;
        memcpy(&maxBits, &maxHeadroom, sizeof(maxBits));
        atomic_store_explicit(&maxHeadroomBits, maxBits, memory_order_relaxed);
        uint32_t bits;
        memcpy(&bits, &headroom, sizeof(bits));
        atomic_store_explicit(&headroomBits, bits, memory_order_relaxed);
        if (headroom != _lastHeadroom) {
            _lastHeadroom = headroom;
            [self noteChange];
        }
        [self setPollFast:pm_now_ns() < _fastUntilNs];
        bool changed = !_published || (space == NULL) != (_lastSpace == NULL) || (space && !CFEqual(space, _lastSpace));
        if (changed) {
            _published = YES;
            uint64_t nowNs = pm_now_ns();
            if (nowNs - _lastLogNs >= NSEC_PER_SEC) {
                _lastLogNs = nowNs;
                NSString *name = space ? CFBridgingRelease(CGColorSpaceCopyName(space)) : nil;
                NSLog(@"Pure Metal: HDR colorspace changed to %@", name ?: (space ? @"(unnamed)" : @"none"));
            }
            if (_lastSpace) CGColorSpaceRelease(_lastSpace);
            _lastSpace = space ? CGColorSpaceRetain(space) : NULL;
            pthread_mutex_lock(&lock);
            if (pendingSpace) CGColorSpaceRelease(pendingSpace);
            pendingSpace = space ? CGColorSpaceRetain(space) : NULL;
            pending = 1;
            pthread_mutex_unlock(&lock);
        }
        if (space) CGColorSpaceRelease(space);
    }
}

// Main thread: observer removal and timer cancel/clear run here, serialized with setPollFast.
- (void)teardownOnMain {
    for (id token in _observers) [NSNotificationCenter.defaultCenter removeObserver:token];
    [_observers removeAllObjects];
    dispatch_source_t timer = _timer;
    _timer = nil;
    if (timer) dispatch_source_cancel(timer);
}

// Any thread. After this the callbacks do nothing; the surface releases its reference afterwards.
// Never blocks: off the main thread the teardown is queued, and the block retains the watcher until it has run.
- (void)stop {
    if (atomic_exchange(&_stopped, 1)) return;
    if ([NSThread isMainThread]) [self teardownOnMain];
    else dispatch_async(dispatch_get_main_queue(), ^{ [self teardownOnMain]; });
}

- (void)dealloc {
    if (_lastSpace) CGColorSpaceRelease(_lastSpace);
    if (pendingSpace) CGColorSpaceRelease(pendingSpace);
    pthread_mutex_destroy(&lock);
}
@end

// hdr bit 1 asks for the experimental HDR highlights layer (RGBA16Float, extended linear version of the display's own colorspace,
// EDR on); if its pipeline cannot be built the layer silently stays the normal BGRA8 one.
PM_EXPORT PMSurface *pm_surface_create(PMDevice *d, void *layer, int hdr) {
    @autoreleasepool {
        CAMetalLayer *l = PM_OBJ(CAMetalLayer *, layer);
        l.device = DEV_MTL(d);
        l.pixelFormat = MTLPixelFormatBGRA8Unorm;
        l.framebufferOnly = YES;
        l.maximumDrawableCount = 3;
        // Nothing behind the game should ever show through (it showed as a white border).
        l.opaque = YES;
        l.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
        char err[256];
        if (!ensure_present_pipeline(d, MTLPixelFormatBGRA8Unorm, err, sizeof(err))) {
            NSLog(@"Pure Metal: present pipeline failed: %s", err);
            return NULL;
        }
        if (hdr) {
            if (ensure_present_pipeline(d, MTLPixelFormatRGBA16Float, err, sizeof(err))) {
                l.pixelFormat = MTLPixelFormatRGBA16Float;
                // Untagged and SDR until the watcher's first snapshot is applied on the present queue.
                l.wantsExtendedDynamicRangeContent = NO;
                l.colorspace = nil;
            } else {
                NSLog(@"Pure Metal: HDR highlights unavailable, using the normal layer: %s", err);
                l.pixelFormat = MTLPixelFormatBGRA8Unorm;
                hdr = 0;
            }
        }
        dispatch_queue_t q = dispatch_queue_create("puremetal.present", dispatch_queue_attr_make_with_qos_class(
            DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        MTLSharedEventListener *listener = q ? [[MTLSharedEventListener alloc] initWithDispatchQueue:q] : nil;
        id<MTLSharedEvent> event = [DEV_MTL(d) newSharedEvent];
        id<MTLCommandQueue> pq = [DEV_MTL(d) newCommandQueue];
        if (!listener || !event || !pq) {
            // Nothing is retained manually yet, so ARC releases whatever was created.
            NSLog(@"Pure Metal: could not create the present queue, event or listener");
            return NULL;
        }
        PMSurface *s = calloc(1, sizeof(PMSurface));
        if (!s) return NULL;
        if (d->m4) {
            s->shownContext = calloc(1, sizeof(PMShownContext));
            if (!s->shownContext) { free(s); return NULL; }
            pthread_mutex_init(&s->shownContext->lock, NULL);
            s->shownContext->surface = s;
            atomic_init(&s->shownContext->refs, 1);
        }
        s->layer = layer;
        s->device = d;
        s->vsync = 1;
        s->hdr = hdr ? 1 : 0;
        s->cfgHdr = s->hdr;
        float one = 1.0f;
        uint32_t oneBits;
        memcpy(&oneBits, &one, sizeof(oneBits));
        atomic_init(&s->hdrBoostBits, oneBits);
        if (hdr) s->hdrWatcher = (__bridge_retained void *)[[PMHdrWatcher alloc] initWithLayer:l];
        pthread_mutex_init(&s->cfgLock, NULL);
        s->sdrPipeline = pm_retain(PM_OBJ(id<MTLRenderPipelineState>, d->presentPipeline));
        if (hdr && d->presentHdrPipeline) s->hdrPipeline = pm_retain(PM_OBJ(id<MTLRenderPipelineState>, d->presentHdrPipeline));
        s->dispatch = (__bridge_retained void *)q;
        s->listener = pm_retain(listener);
        s->event = pm_retain(event);
        pq.label = @"Pure Metal present";
        s->presentQueue = pm_retain(pq);
        PM_IF_M4(d) [PM_OBJ(id<MTL4CommandQueue>, d->m4PresentQueue) addResidencySet:l.residencySet]; // keeps the drawables resident
        // Starts at 0 and is raised to the slot count: libdispatch aborts if a semaphore is freed below its start value.
        dispatch_semaphore_t slots = dispatch_semaphore_create(0);
        for (int i = 0; i < PM_PRESENT_SLOTS; i++) dispatch_semaphore_signal(slots);
        s->slotsFree = (__bridge_retained void *)slots;
        dispatch_semaphore_t depth = dispatch_semaphore_create(0);
        for (int i = 0; i < 2; i++) dispatch_semaphore_signal(depth);
        s->vsyncDepth = (__bridge_retained void *)depth;
        // Two presents may wait for the screen. Stale leases are recoverable after a forced frame is shown.
        pm_credits_init(&s->shown);
        s->waitingSlot = -1;
        return s;
    }
}

// Caller owns the slot (busy=1), so the render thread cannot reuse it while its old allocation is released.
static void drop_stale_staging(PMSurface *s, int slot) {
    uint64_t size = atomic_load(&s->targetSize);
    if (!size || !s->staging[slot]) return;
    id<MTLTexture> texture = PM_OBJ(id<MTLTexture>, s->staging[slot]);
    if (texture.width != (NSUInteger)(size >> 32) || texture.height != (NSUInteger)(uint32_t)size) {
        pm_release(s->staging[slot]);
        s->staging[slot] = NULL;
    }
}

// On the present queue, before it takes the next drawable, so the layer never changes while that thread is inside nextDrawable.
static void apply_layer_config(PMSurface *s, float slotBoost) {
    pthread_mutex_lock(&s->cfgLock);
    int pending = s->cfgPending;
    int width = s->cfgWidth, height = s->cfgHeight, displaySync = s->cfgDisplaySync;
    int hdrPending = s->cfgHdrPending;
    int wantHdr = s->cfgHdr;
    s->cfgPending = 0;
    s->cfgHdrPending = 0;
    pthread_mutex_unlock(&s->cfgLock);
    CAMetalLayer *l = PM_OBJ(CAMetalLayer *, s->layer);
    bool txOpen = false;
    #define PM_BEGIN_TX() do { if (!txOpen) { [CATransaction begin]; [CATransaction setDisableActions:YES]; txOpen = true; } } while (0)
    if (pending) {
        PM_BEGIN_TX();
        bool timing = atomic_load_explicit(&g_traceOn, memory_order_relaxed);
        uint64_t start = timing ? pm_now_ns() : 0;
        if (width > 0 && height > 0) l.drawableSize = CGSizeMake(width, height);
        l.displaySyncEnabled = displaySync ? YES : NO;
        if (timing) pm_atomic_max(&s->device->layerConfigureMaxNs, pm_now_ns() - start);
    }
    if (hdrPending) {
        if (wantHdr && !s->hdr) {
            char err[256];
            if (!s->hdrPipeline && ensure_present_pipeline(s->device, MTLPixelFormatRGBA16Float, err, sizeof(err))) {
                s->hdrPipeline = pm_retain(PM_OBJ(id<MTLRenderPipelineState>, s->device->presentHdrPipeline));
            }
            if (s->hdrPipeline) {
                PMHdrWatcher *watcher = [[PMHdrWatcher alloc] initWithLayer:l];
                bool shuttingDown = false;
                pthread_mutex_lock(&s->cfgLock);
                if (atomic_load(&s->shutdown)) {
                    shuttingDown = true;
                } else {
                    s->hdrWatcher = (__bridge_retained void *)watcher;
                }
                pthread_mutex_unlock(&s->cfgLock);
                if (shuttingDown) {
                    [watcher stop];
                } else {
                    PM_BEGIN_TX();
                    l.pixelFormat = MTLPixelFormatRGBA16Float;
                    l.wantsExtendedDynamicRangeContent = NO;
                    l.colorspace = nil;
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
                    if (@available(macOS 26.0, *)) {
                        l.preferredDynamicRange = CADynamicRangeStandard;
                        l.contentsHeadroom = 0.0;
                    }
#endif
                    s->appliedHeadroom = 0.0f;
                    s->hdr = 1;
                    s->hdrSmoothed = 1.0f;
                    s->hdrSmoothedNs = 0;
                    atomic_store_explicit(&s->hdrLinear, 0, memory_order_relaxed);
                }
            } else {
                NSLog(@"Pure Metal: HDR highlights unavailable, staying on the normal layer: %s", err);
            }
        } else if (!wantHdr && s->hdr) {
            pthread_mutex_lock(&s->cfgLock);
            PMHdrWatcher *oldWatcher = s->hdrWatcher ? (__bridge_transfer PMHdrWatcher *)s->hdrWatcher : nil;
            s->hdrWatcher = NULL;
            pthread_mutex_unlock(&s->cfgLock);
            if (oldWatcher) [oldWatcher stop];
            PM_BEGIN_TX();
            l.pixelFormat = MTLPixelFormatBGRA8Unorm;
            l.wantsExtendedDynamicRangeContent = NO;
            l.colorspace = nil;
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
            if (@available(macOS 26.0, *)) {
                l.preferredDynamicRange = CADynamicRangeStandard;
                l.contentsHeadroom = 0.0;
            }
#endif
            s->appliedHeadroom = 0.0f;
            s->hdr = 0;
            s->hdrSmoothed = 1.0f;
            s->hdrSmoothedNs = 0;
            atomic_store_explicit(&s->hdrLinear, 0, memory_order_relaxed);
        }
    }
    if (s->hdr) {
        pthread_mutex_lock(&s->cfgLock);
        PMHdrWatcher *w = s->hdrWatcher ? (__bridge PMHdrWatcher *)s->hdrWatcher : nil;
        pthread_mutex_unlock(&s->cfgLock);
        float targetHeadroom = slotBoost > 1.0f ? slotBoost : 0.0f;
        bool updatedHeadroom = false;
        if (w) {
            pthread_mutex_lock(&w->lock);
            int spacePending = w->pending;
            CGColorSpaceRef space = w->pendingSpace ? CGColorSpaceRetain(w->pendingSpace) : NULL;
            w->pending = 0;
            pthread_mutex_unlock(&w->lock);
            if (spacePending) {
                PM_BEGIN_TX();
                l.colorspace = space;
                l.wantsExtendedDynamicRangeContent = space ? YES : NO;
                float want = space ? targetHeadroom : 0.0f;
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
                // macOS 26+: preferredDynamicRange requires contentsHeadroom > 1.0 on CAMetalLayer to actually activate EDR.
                if (@available(macOS 26.0, *)) {
                    l.preferredDynamicRange = want > 1.0f ? CADynamicRangeHigh : CADynamicRangeStandard;
                    l.contentsHeadroom = (CGFloat)want;
                }
#endif
                s->appliedHeadroom = want;
                updatedHeadroom = true;
                atomic_store_explicit(&s->hdrLinear, space ? 1 : 0, memory_order_relaxed);
            }
            if (space) CGColorSpaceRelease(space);
        }
        if (!updatedHeadroom && atomic_load_explicit(&s->hdrLinear, memory_order_relaxed) && targetHeadroom != s->appliedHeadroom) {
#if __MAC_OS_X_VERSION_MAX_ALLOWED >= 260000
            if (@available(macOS 26.0, *)) {
                PM_BEGIN_TX();
                l.preferredDynamicRange = targetHeadroom > 1.0f ? CADynamicRangeHigh : CADynamicRangeStandard;
                l.contentsHeadroom = (CGFloat)targetHeadroom;
            }
#endif
            s->appliedHeadroom = targetHeadroom;
        }
    }
    #undef PM_BEGIN_TX
    if (txOpen) {
        [CATransaction commit];
    }
}

// With vsync off, frames that miss a refresh are skipped (like Vulkan's MAILBOX) instead of tearing, which needs display
// sync. That only works while a present can follow a returned drawable within one refresh. At 240 Hz it mostly cannot:
// frames alternated between one and two refreshes and about 170 reached the screen per second. High Refresh Boost
// (allowTearing -1) stops syncing on displays of 200 Hz and up instead, which showed about 235 at 240 Hz and may tear.
// FramePacing.BOOST_REFRESH_NS is the same limit.
#define PM_BOOST_REFRESH_NS 5000000ULL

static PMPacingState pacing_snapshot(PMSurface *s) {
    pthread_mutex_lock(&s->cfgLock);
    PMPacingState snap = s->pacingState;
    pthread_mutex_unlock(&s->cfgLock);
    return snap;
}

static uint64_t pacing_effective_interval(PMPacingState snap) {
    if (!snap.enabled || !snap.refreshNs) return 0;
    return snap.pacingIntervalNs >= snap.refreshNs ? snap.pacingIntervalNs : snap.refreshNs;
}

// Minimum time (seconds) the previous frame stays on screen before the next frame is shown, or 0 when unpaced.
// Uses (k - 0.5) * refresh (half a display refresh before the target multiple), maximizing margin from both refresh
// (k - 1) and refresh k. WindowServer evaluates this against the previous drawable's actual presentedTime, so queued
// frames cannot lock into a period-2 oscillation and late frames are never delayed.
static double pacing_min_duration_for(PMPacingState snap, int vsync) {
    if (!vsync) return 0;
    uint64_t paceNs = pacing_effective_interval(snap);
    if (!paceNs) return 0;
    return (double)(paceNs - snap.refreshNs / 2) / 1e9;
}

static long pacing_credit_timeout_ns(PMPacingState snap, uint64_t lastCommittedPaceNs) {
    uint64_t active = pacing_effective_interval(snap);
    uint64_t pace = active > lastCommittedPaceNs ? active : lastCommittedPaceNs;
    long creditTimeout = pace > 35000000ULL ? (long)(pace * 3) : 100000000L;
    if (creditTimeout > 250000000L) creditTimeout = 250000000L;
    return creditTimeout;
}

// Classifies a gap between two displayed frames against expectedNs + half a display refresh.
// Returns -1 when ignored (missing rate, zero delta, or pause/stalled gap), 1 for a hitch, 0 otherwise.
static int pacing_classify_gap(uint64_t deltaNs, uint64_t refreshNs, uint64_t expectedNs) {
    if (!refreshNs || !deltaNs) return -1;
    uint64_t expected = expectedNs >= refreshNs ? expectedNs : refreshNs;
    uint64_t maxGap = expected + 4 * refreshNs;
    if (maxGap < 250000000ULL) maxGap = 250000000ULL;
    if (deltaNs >= maxGap) return -1;
    return deltaNs > expected + refreshNs / 2 ? 1 : 0;
}

// Must be called with cfgLock held.
static void pacing_reset_history_locked(PMSurface *s) {
    s->pacingState.gen++;
    s->lastShownNs = 0;
    s->lastShownSeq = 0;
    s->skippedMask = 0;
}

static void pacing_record_skipped(PMSurface *s, uint64_t drawableGen, uint64_t presentSeq) {
    if (!presentSeq) return;
    pthread_mutex_lock(&s->cfgLock);
    if (drawableGen == s->pacingState.gen && s->lastShownSeq && presentSeq > s->lastShownSeq) {
        uint64_t delta = presentSeq - s->lastShownSeq - 1;
        if (delta < 64) {
            s->skippedMask |= (1ULL << delta);
        }
    }
    pthread_mutex_unlock(&s->cfgLock);
}

static int pacing_record_shown(PMSurface *s, uint64_t shownNs, uint64_t drawableGen, uint64_t presentSeq) {
    if (!shownNs || !presentSeq) return -1;
    pthread_mutex_lock(&s->cfgLock);
    if (drawableGen != s->pacingState.gen || presentSeq <= s->lastShownSeq || shownNs <= s->lastShownNs) {
        pthread_mutex_unlock(&s->cfgLock);
        return -1;
    }
    uint64_t previous = s->lastShownNs;
    uint64_t prevSeq = s->lastShownSeq;
    uint64_t skippedMask = s->skippedMask;
    uint64_t gapSeqs = prevSeq ? (presentSeq - prevSeq - 1) : 0;
    bool allInterveningSkipped = false;
    if (previous) {
        if (gapSeqs == 0) {
            allInterveningSkipped = true;
        } else if (gapSeqs <= 64) {
            uint64_t needMask = (gapSeqs == 64) ? ~0ULL : ((1ULL << gapSeqs) - 1ULL);
            allInterveningSkipped = (skippedMask & needMask) == needMask;
        }
    }
    uint64_t advance = prevSeq ? (presentSeq - prevSeq) : 0;
    s->lastShownNs = shownNs;
    s->lastShownSeq = presentSeq;
    s->skippedMask = (!prevSeq || advance >= 64) ? 0 : (skippedMask >> advance);
    uint64_t refresh = s->pacingState.refreshNs;
    uint64_t expected = s->pacingState.expectedIntervalNs;
    pthread_mutex_unlock(&s->cfgLock);
    if (!previous || !allInterveningSkipped) return -1;
    return pacing_classify_gap(shownNs - previous, refresh, expected);
}

// Must be called with cfgLock held.
static int surface_display_sync_locked(PMSurface *s, uint64_t refreshNs) {
    if (s->vsync || s->allowTearing == 0) return 1;
    if (s->allowTearing > 0) return 0;
    return !(refreshNs && refreshNs <= PM_BOOST_REFRESH_NS);
}

PM_EXPORT void pm_surface_configure(PMSurface *s, int width, int height, int vsync, int allowTearing) {
    // Only records the layer settings: the present queue can be blocked in a semaphore wait or nextDrawable, and the
    // render thread (the caller) must not wait for it. The present queue applies them before it next takes a drawable.
    atomic_store(&s->targetSize, ((uint64_t)(uint32_t)width << 32) | (uint32_t)height);
    pthread_mutex_lock(&s->cfgLock);
    int prevVsync = s->vsync;
    int prevDisplaySync = surface_display_sync_locked(s, s->pacingState.refreshNs);
    s->vsync = vsync;
    s->allowTearing = allowTearing;
    s->cfgWidth = width;
    s->cfgHeight = height;
    // Vsync only decides whether the render thread waits for a free slot; see surface_display_sync_locked for the layer.
    int displaySync = surface_display_sync_locked(s, s->pacingState.refreshNs);
    s->cfgDisplaySync = displaySync;
    s->cfgPending = 1;
    if (prevVsync != vsync || prevDisplaySync != displaySync) {
        pacing_reset_history_locked(s);
    }
    pthread_mutex_unlock(&s->cfgLock);
    // A free slot's stale staging texture is dropped now; busy ones are dropped when they are released.
    for (int slot = 0; slot < PM_PRESENT_SLOTS; slot++) {
        int expected = 0;
        if (atomic_compare_exchange_strong(&s->slotBusy[slot], &expected, 1)) {
            drop_stale_staging(s, slot);
            atomic_store(&s->slotBusy[slot], 0);
        }
    }
}

static void release_slot(PMSurface *s, int slot) {
    // Busy slots are reclaimed after their present/copy completes, not while a queued frame still needs them.
    drop_stale_staging(s, slot);
    void *direct = atomic_exchange(&s->direct[slot], NULL);
    if (direct) pm_release(direct);
    if (s->slotVsync[slot]) {
        s->slotVsync[slot] = 0;
        dispatch_semaphore_signal((__bridge dispatch_semaphore_t)s->vsyncDepth);
    }
    atomic_store(&s->slotBusy[slot], 0);
    dispatch_semaphore_signal((__bridge dispatch_semaphore_t)s->slotsFree);
}

static void draw_and_present(PMSurface *s, int slot, PMPresentLease lease);
static void drop_waiting(PMSurface *s);

// Runs on s->dispatch after the frame presented last is on screen (or was dropped by the compositor); `shown` has
// already been signalled directly by the presented handler, since with vsync this queue may be blocked waiting on it.
static void frame_shown(PMSurface *s) {
    if (atomic_load(&s->shutdown)) return;
    if (s->waitingSlot >= 0 && PM_OBJ(id<MTLSharedEvent>, s->event).signaledValue > s->slotValue[s->waitingSlot]) {
        // A newer frame is already finished; its own callback (queued behind this one) presents it instead.
        drop_waiting(s);
        return;
    }
    if (s->waitingSlot >= 0) {
        PMPresentLease lease = pm_credits_acquire(&s->shown, 0);
        if (lease.ticket) {
            int slot = s->waitingSlot;
            s->waitingSlot = -1;
            draw_and_present(s, slot, lease);
        }
    }
}

// Runs on s->dispatch once the GPU has finished the frame in `slot`.
// The frame waiting for the screen is always older than the one being handled, so it is dropped whenever a newer
// frame presents directly; otherwise it would be shown after it, jumping back in time.
static void drop_waiting(PMSurface *s) {
    if (s->waitingSlot >= 0) {
        atomic_fetch_add(&s->stats[0], 1);
        release_slot(s, s->waitingSlot);
        s->waitingSlot = -1;
    }
}

static void present_slot(PMSurface *s, int slot, uint64_t value) {
    if (atomic_load(&s->shutdown)) {
        release_slot(s, slot);
        return;
    }
    // The mode the frame was queued with (the render thread may have changed s->vsync since).
    if (s->slotVsync[slot]) {
        drop_waiting(s);
        // FIFO: wait for the screen (bounded, in case the window is hidden and nothing is ever shown).
        long creditTimeout = pacing_credit_timeout_ns(pacing_snapshot(s), pm_credits_max_pace(&s->shown));
        draw_and_present(s, slot, pm_credits_acquire(&s->shown, creditTimeout));
        return;
    }
    if (PM_OBJ(id<MTLSharedEvent>, s->event).signaledValue > value) {
        // A newer frame is already finished; its own callback (queued behind this one) handles it.
        atomic_fetch_add(&s->stats[0], 1);
        release_slot(s, slot);
        return;
    }
    PMPresentLease lease = pm_credits_acquire(&s->shown, 0);
    drop_waiting(s);
    if (!lease.ticket && CACurrentMediaTime() - s->lastPresent < 0.1) {
        // The previous frame is not on screen yet: this one waits (replacing any older waiting frame, above).
        s->waitingSlot = slot;
        return;
    }
    draw_and_present(s, slot, lease);
}

// The present pass runs on the present thread, so on Metal 4 it has its own queue, argument table and per-slot allocator
// (reset here: the slot is free again once its previous present completed).
static id<MTLCommandBuffer> present_cb(PMSurface *s, int slot) {
    PMDevice *d = s->device;
    PM_IF_M4(d) {
        id<MTL4CommandAllocator> alloc = PM_OBJ(id<MTL4CommandAllocator>, d->m4PresentAlloc[slot]);
        id<MTL4CommandBuffer> cb = PM_OBJ(id<MTL4CommandBuffer>, d->m4PresentCb[slot]);
        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        return (id)cb;
    }
    return [PM_OBJ(id<MTLCommandQueue>, s->presentQueue) commandBuffer];
}

static id<MTLRenderCommandEncoder> present_encoder(PMSurface *s, id<MTLCommandBuffer> pcb, MTLRenderPassDescriptor *rp) {
    PM_IF_M4(s->device) return m4_render_encoder(s->device, (id<MTL4CommandBuffer>)pcb, (MTL4RenderPassDescriptor *)rp, s->device->m4PresentTable, false, false, "Pure Metal present", -1);
    return [pcb renderCommandEncoderWithDescriptor:rp];
}

static void present_bind(PMSurface *s, int slot, id<MTLRenderCommandEncoder> e, id<MTLTexture> src, uint32_t height) {
    PMDevice *d = s->device;
    PM_IF_M4(d) {
        id<MTL4ArgumentTable> table = PM_OBJ(id<MTL4ArgumentTable>, d->m4PresentTable);
        id<MTLBuffer> constant = PM_OBJ(id<MTLBuffer>, d->m4PresentConst[slot]);
        memcpy(constant.contents, &height, sizeof(height));
        [table setTexture:src.gpuResourceID atIndex:0];
        [table setAddress:constant.gpuAddress atIndex:0];
        return;
    }
    [e setFragmentTexture:src atIndex:0];
    [e setFragmentBytes:&height length:sizeof(height) atIndex:0];
}

PM_EXPORT float pm_surface_edr_headroom(PMSurface *s);
// HDR layer: the shader reads two float4: (height, boost target, linear flag, unused) and (current EDR headroom, 0, 0, 0).
static void present_bind_hdr(PMSurface *s, int slot, id<MTLRenderCommandEncoder> e, id<MTLTexture> src, uint32_t height) {
    PMDevice *d = s->device;
    int linear = atomic_load_explicit(&s->hdrLinear, memory_order_relaxed);
    float params[8] = { (float)height, 1.0f, linear ? 1.0f : 0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 0.0f };
    if (linear) {
        params[1] = s->slotHdrBoost[slot] >= 1.0f ? s->slotHdrBoost[slot] : 1.0f;
        // The watcher samples AppKit about once a second, so its value steps while macOS ramps EDR; ease toward it per present
        // (time constant ~200 ms). No allocation, no locks.
        float target = pm_surface_edr_headroom(s);
        uint64_t nowNs = pm_now_ns();
        if (s->hdrSmoothedNs == 0 || s->hdrSmoothed < 1.0f) {
            s->hdrSmoothed = target;
        } else {
            float dt = (float)(nowNs - s->hdrSmoothedNs) * 1.0e-9f;
            if (dt > 1.0f) dt = 1.0f;
            s->hdrSmoothed += (target - s->hdrSmoothed) * (1.0f - expf(-dt / 0.2f));
        }
        s->hdrSmoothedNs = nowNs;
        params[4] = s->hdrSmoothed >= 1.0f ? s->hdrSmoothed : 1.0f;
    }
    PM_IF_M4(d) {
        id<MTL4ArgumentTable> table = PM_OBJ(id<MTL4ArgumentTable>, d->m4PresentTable);
        id<MTLBuffer> constant = PM_OBJ(id<MTLBuffer>, d->m4PresentConst[slot]);
        memcpy(constant.contents, params, sizeof(params));
        [table setTexture:src.gpuResourceID atIndex:0];
        [table setAddress:constant.gpuAddress atIndex:0];
        return;
    }
    [e setFragmentTexture:src atIndex:0];
    [e setFragmentBytes:params length:sizeof(params) atIndex:0];
}

// Presents `drawable` after `pcb`; finished(start, end, failure) runs when the GPU is done with it. Metal 4 orders the drawable with
// queue waits and signals around the commit instead of a present call on the command buffer.
// Minimum time (seconds) the previous frame stays on screen before the next frame is shown, or 0 when unpaced.
// Uses (k - 0.5) * refresh (half a display refresh before the target multiple), maximizing margin from both refresh
// (k - 1) and refresh k. WindowServer evaluates this against the previous drawable's actual presentedTime, so queued
// frames cannot lock into a period-2 oscillation and late frames are never delayed.
static void present_commit(PMSurface *s, id<MTLCommandBuffer> pcb, id<CAMetalDrawable> drawable, double minDuration,
                           void (^finished)(CFTimeInterval, CFTimeInterval, NSString *)) {
    PM_IF_M4(s->device) {
        id<MTL4CommandQueue> queue = PM_OBJ(id<MTL4CommandQueue>, s->device->m4PresentQueue);
        id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)pcb;
        [cb endCommandBuffer];
        [queue waitForDrawable:drawable];
        MTL4CommitOptions *options = [MTL4CommitOptions new];
        [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
            @autoreleasepool {
                (void)drawable; // kept alive until the GPU is done with its texture
                finished(feedback.GPUStartTime, feedback.GPUEndTime, feedback.error ? feedback.error.localizedDescription : nil);
            }
        }];
        id<MTL4CommandBuffer> list[1] = { cb };
        [queue commit:list count:1 options:options];
        [queue signalDrawable:drawable];
        if (minDuration > 0) [drawable presentAfterMinimumDuration:minDuration]; else [drawable present];
        return;
    }
    if (minDuration > 0) [pcb presentDrawable:drawable afterMinimumDuration:minDuration]; else [pcb presentDrawable:drawable];
    [pcb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        @autoreleasepool {
            finished(done.GPUStartTime, done.GPUEndTime,
                     done.status == MTLCommandBufferStatusError ? (done.error ? done.error.localizedDescription : @"unknown GPU error") : nil);
        }
    }];
    [pcb commit];
}

// Each callback retires only its own lease. A forced frame may recover stale credits only after it is shown.
static void draw_and_present(PMSurface *s, int slot, PMPresentLease lease) {
    PM_ENC_SCOPE(PM_ENC_PRESENT_THREAD);
    @autoreleasepool {
        CAMetalLayer *l = PM_OBJ(CAMetalLayer *, s->layer);
        trace_ev(7, slot, 0, 0);
        if (!atomic_load(&s->shutdown)) apply_layer_config(s, s->slotHdrBoost[slot]);
        bool timing = atomic_load_explicit(&g_traceOn, memory_order_relaxed);
        uint64_t drawableStart = timing ? pm_now_ns() : 0;
        id<CAMetalDrawable> drawable = atomic_load(&s->shutdown) ? nil : [l nextDrawable];
        if (timing) pm_atomic_max(&s->device->drawableWaitMaxNs, pm_now_ns() - drawableStart);
        trace_ev(8, slot, 0, 0);
        if (!drawable) {
            release_slot(s, slot);
            pm_credits_finish(&s->shown, lease, 0);
            return;
        }
        id<MTLTexture> dst = drawable.texture;
        // If the layer returns an earlier backing image, recover only its matching old lease.
        // Missing IOSurface information leaves the original pacing behavior in place.
        PM_IF_M4(s->device) pm_credits_bind_image(&s->shown, lease, dst.iosurface);
        void *directTexture = atomic_load(&s->direct[slot]);
        id<MTLTexture> src = PM_OBJ(id<MTLTexture>, directTexture ? directTexture : s->staging[slot]);
        NSUInteger w = MIN(src.width, dst.width), h = MIN(src.height, dst.height);
        id<MTLCommandBuffer> pcb = present_cb(s, slot);
        PM_ENC_COUNT(PM_ENC_CBS_CREATED, 1);
        if (!pcb) {
            release_slot(s, slot);
            pm_credits_finish(&s->shown, lease, 0);
            set_error(s->device, @"could not create the present command buffer");
            return;
        }
        MTLRenderPassDescriptor *rp = new_pass_descriptor(s->device);
        rp.colorAttachments[0].texture = dst;
        // The draw covers the whole drawable unless the sizes differ (mid-resize); only then must the rest be cleared.
        rp.colorAttachments[0].loadAction = (w == dst.width && h == dst.height) ? MTLLoadActionDontCare : MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
        id<MTLRenderCommandEncoder> e = present_encoder(s, pcb, rp);
        PM_ENC_COUNT(PM_ENC_ENCODERS, 1);
        if (e) atomic_fetch_add(&s->device->encCounts[5], 1);
        if (!e) {
            PM_IF_M4(s->device) [(id<MTL4CommandBuffer>)pcb endCommandBuffer];
            release_slot(s, slot);
            pm_credits_finish(&s->shown, lease, 0);
            set_error(s->device, @"could not create the present encoder");
            return;
        }
        e.label = @"Pure Metal present";
        [e setViewport:(MTLViewport){ 0.0, 0.0, (double)w, (double)h, 0.0, 1.0 }];
        bool useHdr = s->hdr && dst.pixelFormat == MTLPixelFormatRGBA16Float && s->hdrPipeline != NULL;
        [e setRenderPipelineState:PM_OBJ(id<MTLRenderPipelineState>, useHdr ? s->hdrPipeline : s->sdrPipeline)];
        uint32_t height = (uint32_t)h;
        if (useHdr) present_bind_hdr(s, slot, e, src, height); else present_bind(s, slot, e, src, height);
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [e endEncoding];
        int vsync = s->slotVsync[slot];
        double submitted = s->slotTime[slot];
        PMPacingState pacingSnap = pacing_snapshot(s);
        double minDuration = pacing_min_duration_for(pacingSnap, vsync);
        uint64_t committedPaceNs = minDuration > 0 ? pacing_effective_interval(pacingSnap) : 0;
        uint64_t pacingGen = s->slotPacingGen[slot];
        uint64_t presentSeq = ++s->nextPresentSeq;
        pm_credits_set_pace(&s->shown, lease, committedPaceNs);
        PMShownContext *shownContext = s->shownContext;
        if (shownContext) atomic_fetch_add(&shownContext->refs, 1);
        atomic_fetch_add(&s->onScreenPending, 1);
        [drawable addPresentedHandler:^(id<MTLDrawable> done) {
            @autoreleasepool {
                if (shownContext) {
                    pthread_mutex_lock(&shownContext->lock);
                    if (!shownContext->surface) {
                        pthread_mutex_unlock(&shownContext->lock);
                        shown_context_release(shownContext);
                        return;
                    }
                }
                trace_ev(9, (int64_t)pm_sec_ns(done.presentedTime), 0, 0);
                if (done.presentedTime > 0) {
                    uint64_t shownNs = (uint64_t)(done.presentedTime * 1e9);
                    int hitch = pacing_record_shown(s, shownNs, pacingGen, presentSeq);
                    if (hitch >= 0 && atomic_load(&s->statsEnabled)) {
                        atomic_fetch_add(&s->stats[8], 1);
                        if (hitch > 0) atomic_fetch_add(&s->stats[7], 1);
                    }
                } else {
                    pacing_record_skipped(s, pacingGen, presentSeq);
                }
                if (done.presentedTime > 0 && atomic_load(&s->statsEnabled)) {
                    atomic_fetch_add(&s->stats[3], 1);
                    atomic_fetch_add(&s->stats[4], (uint64_t)((done.presentedTime - submitted) * 1e6));
                }
                pm_credits_finish(&s->shown, lease, done.presentedTime > 0);
                dispatch_async((__bridge dispatch_queue_t)s->dispatch, ^{
                    frame_shown(s);
                    atomic_fetch_sub(&s->onScreenPending, 1);
                });
                if (shownContext) {
                    pthread_mutex_unlock(&shownContext->lock);
                    shown_context_release(shownContext);
                }
            }
        }];
        atomic_fetch_add(&s->stats[2], 1);
        s->lastPresent = CACurrentMediaTime();
        atomic_fetch_add(&s->presentsPending, 1);
        atomic_fetch_add(&s->device->handlers, 1);
        present_commit(s, pcb, drawable, minDuration, ^(CFTimeInterval start, CFTimeInterval end, NSString *failure) {
            // Read before s can be freed: the surface's destroy waits on presentsPending, which drops below.
            PMDevice *dev = s->device;
            trace_ev(6, slot, (int64_t)pm_sec_ns(start), (int64_t)pm_sec_ns(end));
            if (failure) set_error(dev, failure);
            if (!failure && atomic_load(&s->statsEnabled)) {
                double gpu = end - start;
                if (gpu > 0) {
                    atomic_fetch_add(&s->stats[5], (uint64_t)(gpu * 1e6));
                    atomic_fetch_add(&s->stats[6], 1);
                }
            }
            release_slot(s, slot);
            atomic_fetch_sub(&s->presentsPending, 1);
            atomic_fetch_sub(&dev->handlers, 1);
        });
        PM_ENC_COUNT(PM_ENC_CBS_COMMITTED, 1);
    }
}

// Signals `event` once the frame's work so far is done: a command in the buffer on Metal 3; on Metal 4 a queue operation, so it is
// held until pm_submit has committed the frame's buffer.
static void signal_event(PMDevice *d, id<MTLCommandBuffer> cb, id<MTLSharedEvent> event, uint64_t value) {
    PM_IF_M4(d) {
        if (d->m4SignalCount == PM_M4_SIGNALS) { set_error(d, @"too many present signals in one frame"); return; }
        d->m4Signals[d->m4SignalCount].event = (__bridge void *)event;
        d->m4Signals[d->m4SignalCount++].value = value;
        return;
    }
    [cb encodeSignalEvent:event value:value];
}

// One surface semaphore wait, with contention detected explicitly: a non-blocking attempt first, and only when that fails the wait
// is counted as blocked (pm_take_stat 36) and the blocked time is timed (pm_take_stat 35). An uncontended slot costs a single
// attempt and reports nothing. `blockNs` 0 means "do not wait"; returns 0 when the semaphore was acquired.
static int surface_wait_stat(PMDevice *d, void *sem, uint64_t blockNs) {
    dispatch_semaphore_t s = (__bridge dispatch_semaphore_t)sem;
    if (dispatch_semaphore_wait(s, DISPATCH_TIME_NOW) == 0) return 0;
    if (blockNs == 0) return 1;
    uint64_t start = pm_now_ns();
    atomic_fetch_add(&d->surfaceWaitCount, 1);
    int rc = dispatch_semaphore_wait(s, dispatch_time(DISPATCH_TIME_NOW, (int64_t)blockNs));
    atomic_fetch_add(&d->surfaceWaitNs, pm_now_ns() - start);
    return rc == 0 ? 0 : 1;
}

// Copies `texture` into a free staging slot on the frame's command buffer and queues it for presenting (flipped
// vertically like VulkanGpuSurface). With vsync on, waits for a free slot, which paces the game to the display;
// without it, a frame that finds no free slot is simply not shown. Returns 0 without an error when not presented.
PM_EXPORT int pm_surface_blit(PMDevice *d, PMSurface *s, void *texture, char *err, int errCap, int allowDirect) {
    @autoreleasepool {
        id<MTLTexture> src = PM_OBJ(id<MTLTexture>, texture);
        pthread_mutex_lock(&s->cfgLock);
        int vsync = s->vsync;
        uint64_t slotGen = s->pacingState.gen;
        pthread_mutex_unlock(&s->cfgLock);
        // The two waits below pace the render thread to the display; the bench reports their time and how often they blocked.
        if (vsync) {
            if (surface_wait_stat(d, s->vsyncDepth, 1000000000LL) != 0) {
                atomic_fetch_add(&s->stats[1], 1);
                return 0;
            }
        }
        if (surface_wait_stat(d, s->slotsFree, vsync ? 1000000000LL : 0) != 0) {
            if (vsync) dispatch_semaphore_signal((__bridge dispatch_semaphore_t)s->vsyncDepth);
            atomic_fetch_add(&s->stats[1], 1);
            return 0;
        }
        PM_ENC_SCOPE(PM_ENC_PRESENT); // after the semaphore waits above: those block, they are not encode work
        int slot = -1;
        for (int i = 0; i < PM_PRESENT_SLOTS; i++) {
            int expected = 0;
            if (atomic_compare_exchange_strong(&s->slotBusy[i], &expected, 1)) { slot = i; break; }
        }
        if (slot < 0) {
            dispatch_semaphore_signal((__bridge dispatch_semaphore_t)s->slotsFree);
            if (vsync) dispatch_semaphore_signal((__bridge dispatch_semaphore_t)s->vsyncDepth);
            return 0;
        }
        s->slotVsync[slot] = vsync;
        s->slotPacingGen[slot] = slotGen;
        uint32_t boostBits = atomic_load_explicit(&s->hdrBoostBits, memory_order_relaxed);
        float boost = 1.0f;
        memcpy(&boost, &boostBits, sizeof(boost));
        s->slotHdrBoost[slot] = boost;
        // Zero-copy: the present pass samples the frame's own render target. The caller must not write that texture
        // again until pm_surface_texture_busy says the slot is done with it (it rotates to a spare texture instead).
        if (allowDirect && (src.usage & MTLTextureUsageShaderRead) && src.textureType == MTLTextureType2D
            && src.mipmapLevelCount == 1 && src.sampleCount == 1) {
            if (d->parked && d->parkedColors[0] == texture) end_parked_store(d, MTLStoreActionDontCare);
            end_blit(d);
            id<MTLCommandBuffer> cb = current_cb(d);
            if (!cb) {
                release_slot(s, slot);
                pm_copy_string(@"could not create the present command buffer", err, errCap);
                return 0;
            }
            atomic_store(&s->direct[slot], pm_retain(src));
            uint64_t value = ++s->eventValue;
            s->slotValue[slot] = value;
            s->slotTime[slot] = CACurrentMediaTime();
            id<MTLSharedEvent> event = PM_OBJ(id<MTLSharedEvent>, s->event);
            signal_event(d, cb, event, value);
            atomic_fetch_add(&s->pending, 1);
            [event notifyListener:PM_OBJ(MTLSharedEventListener *, s->listener) atValue:value block:^(id<MTLSharedEvent> ev, uint64_t v) {
                present_slot(s, slot, value);
                atomic_fetch_sub(&s->pending, 1);
            }];
            return 2;
        }
        id<MTLTexture> staging = PM_OBJ(id<MTLTexture>, s->staging[slot]);
        if (!staging || staging.width != src.width || staging.height != src.height || staging.pixelFormat != src.pixelFormat) {
            MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src.pixelFormat
                                                                                            width:src.width height:src.height mipmapped:NO];
            desc.storageMode = MTLStorageModePrivate;
            desc.usage = MTLTextureUsageShaderRead;
            staging = [DEV_MTL(d) newTextureWithDescriptor:desc];
            if (!staging) {
                release_slot(s, slot);
                pm_copy_string(@"could not create the present staging texture", err, errCap);
                return 0;
            }
            staging.label = @"Pure Metal present staging";
            pm_release(s->staging[slot]);
            s->staging[slot] = pm_retain(staging);
        }
        // The pass drawing the presented image is the frame's last use of its depth: the next frame clears it
        // before drawing, so it is never written back to memory.
        if (d->parked && d->parkedColors[0] == texture) end_parked_store(d, MTLStoreActionDontCare);
        id<MTLBlitCommandEncoder> blit = blit_encoder(d, 4);
        if (!blit) {
            release_slot(s, slot);
            pm_copy_string(@"could not create the present blit encoder", err, errCap);
            return 0;
        }
        PM_IF_M4(d) m4_blit_deps(d, &d->blitHaz, (id<MTL4ComputeCommandEncoder>)blit, tex_key_ptr(texture), tex_key_ptr(s->staging[slot]), true);
        [blit copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(src.width, src.height, 1) toTexture:staging destinationSlice:0
             destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        end_blit(d);
        uint64_t value = ++s->eventValue;
        s->slotValue[slot] = value;
        s->slotTime[slot] = CACurrentMediaTime();
        id<MTLSharedEvent> event = PM_OBJ(id<MTLSharedEvent>, s->event);
        signal_event(d, current_cb(d), event, value);
        atomic_fetch_add(&s->pending, 1);
        [event notifyListener:PM_OBJ(MTLSharedEventListener *, s->listener) atValue:value block:^(id<MTLSharedEvent> ev, uint64_t v) {
            present_slot(s, slot, value);
            atomic_fetch_sub(&s->pending, 1);
        }];
        return 1;
    }
}

// Copies and resets the seven counters (out[0] to out[6]) described on PMSurface.stats.
PM_EXPORT void pm_surface_take_stats(PMSurface *s, uint64_t *out) {
    atomic_store(&s->statsEnabled, 1);
    for (int i = 0; i < 5; i++) out[i] = atomic_exchange(&s->stats[i], 0);
    out[5] = atomic_exchange(&s->stats[7], 0);
    out[6] = atomic_exchange(&s->stats[8], 0);
}

// Display refresh interval (0 if unknown), target pacing interval and expected display interval under the active FPS limit
// (both >= refreshNs when refreshNs > 0), whether presents are paced (option on and vsync on), and what vsync off does
// (see PMSurface.allowTearing).
PM_EXPORT void pm_surface_set_pacing(PMSurface *s, uint64_t refreshNs, uint64_t pacingIntervalNs,
                                     uint64_t expectedIntervalNs, int pacing, int allowTearing) {
    if (!refreshNs) {
        pacingIntervalNs = 0;
        expectedIntervalNs = 0;
    } else {
        if (pacingIntervalNs < refreshNs) pacingIntervalNs = refreshNs;
        if (expectedIntervalNs < refreshNs) expectedIntervalNs = refreshNs;
    }
    int wantPacing = pacing && refreshNs ? 1 : 0;
    pthread_mutex_lock(&s->cfgLock);
    int prevEnabled = s->pacingState.enabled;
    uint64_t prevRefresh = s->pacingState.refreshNs;
    uint64_t prevPacing = s->pacingState.pacingIntervalNs;
    uint64_t prevExpected = s->pacingState.expectedIntervalNs;
    int prevDisplaySync = surface_display_sync_locked(s, prevRefresh);
    s->pacingState.enabled = wantPacing;
    s->pacingState.refreshNs = refreshNs;
    s->pacingState.pacingIntervalNs = pacingIntervalNs;
    s->pacingState.expectedIntervalNs = expectedIntervalNs;
    // The refresh rate and FPS limit arrive after the first configure and change on display switches, Battery Saver
    // transitions, or Max FPS changes; High Refresh Boost can be toggled at any time.
    s->allowTearing = allowTearing;
    int displaySync = surface_display_sync_locked(s, refreshNs);
    if (prevEnabled != wantPacing || prevRefresh != refreshNs || prevPacing != pacingIntervalNs
            || prevExpected != expectedIntervalNs || prevDisplaySync != displaySync) {
        pacing_reset_history_locked(s);
    }
    if (s->cfgWidth > 0 && s->cfgDisplaySync != displaySync) {
        s->cfgDisplaySync = displaySync;
        s->cfgPending = 1;
    }
    pthread_mutex_unlock(&s->cfgLock);
}

// What the layer was last asked to do: 1 waits for the display refresh, 0 shows each frame as soon as it is ready.
// For the present stats line.
PM_EXPORT int pm_surface_display_sync(PMSurface *s) {
    pthread_mutex_lock(&s->cfgLock);
    int displaySync = s->cfgDisplaySync;
    pthread_mutex_unlock(&s->cfgLock);
    return displaySync;
}

// Requests switching the layer between SDR (BGRA8Unorm) and HDR (RGBA16Float) on the present queue before the next drawable.
PM_EXPORT void pm_surface_set_hdr(PMSurface *s, int enable) {
    pthread_mutex_lock(&s->cfgLock);
    s->cfgHdr = enable ? 1 : 0;
    s->cfgHdrPending = 1;
    pthread_mutex_unlock(&s->cfgLock);
}

// Boost cap for the HDR present pass (1.0 = SDR look). Lock-free, any thread; snapshotted per slot in pm_surface_blit.
PM_EXPORT void pm_surface_set_hdr_boost(PMSurface *s, float boost) {
    uint32_t bits;
    memcpy(&bits, &boost, sizeof(bits));
    atomic_store_explicit(&s->hdrBoostBits, bits, memory_order_relaxed);
}

// 1 when the layer is tagged with the display's extended linear colorspace and EDR is on, 0 while it is untagged (passthrough).
PM_EXPORT int pm_surface_hdr_linear(PMSurface *s) {
    return atomic_load_explicit(&s->hdrLinear, memory_order_relaxed);
}

// 0 = HDR layer not applied yet (or this layer is not HDR), 1 = HDR active, 2 = the screen the window is on has no HDR (layer untagged,
// picture as in SDR). Any thread, safe against live HDR toggling.
PM_EXPORT int pm_surface_hdr_state(PMSurface *s) {
    pthread_mutex_lock(&s->cfgLock);
    PMHdrWatcher *w = s->hdrWatcher ? (__bridge PMHdrWatcher *)s->hdrWatcher : nil;
    pthread_mutex_unlock(&s->cfgLock);
    if (!w) return 0;
    if (atomic_load_explicit(&w->screenNoHdr, memory_order_relaxed)) return 2;
    return atomic_load_explicit(&s->hdrLinear, memory_order_relaxed) ? 1 : 0;
}

// The most EDR headroom the screen could ever offer (maximumPotentialExtendedDynamicRangeColorComponentValue), as last published
// by the main-thread watcher. Any thread, no AppKit.
PM_EXPORT float pm_surface_edr_max(PMSurface *s) {
    pthread_mutex_lock(&s->cfgLock);
    PMHdrWatcher *w = s->hdrWatcher ? (__bridge PMHdrWatcher *)s->hdrWatcher : nil;
    pthread_mutex_unlock(&s->cfgLock);
    if (!w) return 1.0f;
    uint32_t bits = atomic_load_explicit(&w->maxHeadroomBits, memory_order_relaxed);
    float v;
    memcpy(&v, &bits, sizeof(v));
    return v >= 1.0f ? v : 1.0f;
}

// The EDR headroom of the screen the window is on (1.0 = none), as last published by the main-thread watcher. Any thread,
// no AppKit: just an atomic read.
PM_EXPORT float pm_surface_edr_headroom(PMSurface *s) {
    pthread_mutex_lock(&s->cfgLock);
    PMHdrWatcher *w = s->hdrWatcher ? (__bridge PMHdrWatcher *)s->hdrWatcher : nil;
    pthread_mutex_unlock(&s->cfgLock);
    if (!w) return 1.0f;
    uint32_t bits = atomic_load_explicit(&w->headroomBits, memory_order_relaxed);
    float v;
    memcpy(&v, &bits, sizeof(v));
    return v >= 1.0f ? v : 1.0f;
}

// True while a present slot still references this texture (presented without a copy and not yet done with it).
PM_EXPORT int pm_surface_texture_busy(PMSurface *s, void *texture) {
    for (int i = 0; i < PM_PRESENT_SLOTS; i++) {
        if (atomic_load(&s->slotBusy[i]) && atomic_load(&s->direct[i]) == texture) return 1;
    }
    return 0;
}

// Present command buffer GPU time since the last call: out[0] microseconds, out[1] count.
PM_EXPORT void pm_surface_take_present_gpu(PMSurface *s, uint64_t *out) {
    atomic_store(&s->statsEnabled, 1);
    out[0] = atomic_exchange(&s->stats[5], 0);
    out[1] = atomic_exchange(&s->stats[6], 0);
}

static int surface_dispatch_wait(PMSurface *s, uint64_t timeoutNs, void (^block)(void)) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async((__bridge dispatch_queue_t)s->dispatch, ^{
        if (block) block();
        dispatch_semaphore_signal(done);
    });
    return dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)timeoutNs)) == 0;
}

// Returns 1 when fully drained and freed, or 0 when a drain/wait timed out and the surface (and caller's view/device) must be leaked.
PM_EXPORT int pm_surface_destroy(PMSurface *s) {
    PMShownContext *shownContext = s->shownContext;
    @autoreleasepool {
        // From here on callbacks release their slots without presenting, so no new listener or presented handler work starts.
        atomic_store(&s->shutdown, 1);
        pthread_mutex_lock(&s->cfgLock);
        PMHdrWatcher *w = s->hdrWatcher ? (__bridge PMHdrWatcher *)s->hdrWatcher : nil;
        pthread_mutex_unlock(&s->cfgLock);
        if (w) [w stop];
        if (shownContext) {
            pthread_mutex_lock(&shownContext->lock);
            shownContext->surface = NULL;
            pthread_mutex_unlock(&shownContext->lock);
        }
        // Wait for callbacks already running or queued. Frames never submitted never fire, so after a generous wait
        // leak the struct rather than free memory those callbacks may still touch.
        int drained = 0;
        for (int i = 0; i < 5000; i++) {
            if (atomic_load(&s->pending) == 0 && (shownContext || atomic_load(&s->onScreenPending) == 0) && atomic_load(&s->presentsPending) == 0) {
                drained = 1;
                break;
            }
            usleep(1000);
        }
        if (!drained) {
            NSLog(@"Pure Metal: surface frames did not drain; leaking the surface state");
            return 0;
        }
        if (!surface_dispatch_wait(s, 5 * NSEC_PER_SEC, ^{
            if (s->waitingSlot >= 0) { release_slot(s, s->waitingSlot); s->waitingSlot = -1; }
            pthread_mutex_lock(&s->cfgLock);
            PMHdrWatcher *finalWatcher = s->hdrWatcher ? (__bridge_transfer PMHdrWatcher *)s->hdrWatcher : nil;
            s->hdrWatcher = NULL;
            pthread_mutex_unlock(&s->cfgLock);
            if (finalWatcher) [finalWatcher stop];
        })) {
            NSLog(@"Pure Metal: surface present queue did not drain; leaking the surface state");
            return 0;
        }
        // A frame_shown() already inside draw_and_present() before the barrier above may have incremented presentsPending
        // just after the first drain check; now that s->dispatch is fenced with shutdown=1, wait for all feedback handlers.
        drained = 0;
        for (int i = 0; i < 5000; i++) {
            if (atomic_load(&s->pending) == 0 && (shownContext || atomic_load(&s->onScreenPending) == 0) && atomic_load(&s->presentsPending) == 0) {
                drained = 1;
                break;
            }
            usleep(1000);
        }
        if (!drained) {
            NSLog(@"Pure Metal: surface present callbacks did not drain; leaking the surface state");
            return 0;
        }
        if (!s->device->m4) {
            id<MTLCommandBuffer> last = [PM_OBJ(id<MTLCommandQueue>, s->presentQueue) commandBuffer];
            if (!last) {
                NSLog(@"Pure Metal: surface present work did not finish; leaking the surface state");
                return 0;
            }
            dispatch_semaphore_t finished = dispatch_semaphore_create(0);
            [last addCompletedHandler:^(id<MTLCommandBuffer> done) { dispatch_semaphore_signal(finished); }];
            [last commit];
            // Bounded like pm_wait_idle, so a stuck GPU cannot hang shutdown; the leak matches the drain failure above.
            if (dispatch_semaphore_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) != 0) {
                NSLog(@"Pure Metal: surface present work did not finish; leaking the surface state");
                return 0;
            }
        }
        if (!surface_dispatch_wait(s, 5 * NSEC_PER_SEC, nil)) {
            NSLog(@"Pure Metal: surface present queue did not drain after present completion; leaking the surface state");
            return 0;
        }
        PM_IF_M4(s->device) [PM_OBJ(id<MTL4CommandQueue>, s->device->m4PresentQueue) removeResidencySet:PM_OBJ(CAMetalLayer *, s->layer).residencySet];
    }
    for (int i = 0; i < PM_PRESENT_SLOTS; i++) {
        pm_release(s->staging[i]);
        void *direct = atomic_exchange(&s->direct[i], NULL);
        if (direct) pm_release(direct);
    }
    if (s->hdrWatcher) CFRelease(s->hdrWatcher);
    pm_release(s->sdrPipeline);
    pm_release(s->hdrPipeline);
    pm_release(s->presentQueue);
    pm_release(s->event);
    pm_release(s->listener);
    CFRelease(s->dispatch);
    CFRelease(s->slotsFree);
    pm_credits_destroy(&s->shown);
    CFRelease(s->vsyncDepth);
    pthread_mutex_destroy(&s->cfgLock);
    free(s);
    if (shownContext) shown_context_release(shownContext);
    return 1;
}
