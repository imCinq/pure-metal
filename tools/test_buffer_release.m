// Regression test for native MTLBuffer autorelease leaks (issue #6): runs on a pthread with no draining @autoreleasepool,
// matching the JVM render thread.
// clang -fobjc-arc -O2 -Wall -Werror -arch arm64 -mmacosx-version-min=14.0 \
//   -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface \
//   tools/test_buffer_release.m -o /tmp/pm-buffer-release && MTL_DEBUG_LAYER=1 /tmp/pm-buffer-release
#import "../src/main/native/puremetal.m"
#include <assert.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

static uint64_t phys_footprint_bytes(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count);
    assert(kr == KERN_SUCCESS);
    return (uint64_t)info.phys_footprint;
}

static void drain_metal4(PMDevice *d, void *scratchA, void *scratchB, uint64_t *seq) {
    if (!d->m4) return;
    // Commit the current frame so its shared-event listener advances m4Done past every grave entry tagged at targetFrame,
    // then run m4_sync deterministically instead of relying on commit-feedback vs. listener scheduling order.
    uint64_t targetFrame = d->m4Seq;
    pm_copy_buffer(d, scratchA, 0, scratchB, 0, 16);
    pm_submit(d, ++(*seq));
    assert(pm_wait(d, *seq, 5000000000LL) != 0 && !pm_device_failed(d));
    struct timespec deadline;
    clock_gettime(CLOCK_REALTIME, &deadline);
    deadline.tv_sec += 5;
    pthread_mutex_lock(&d->lock);
    int rc = 0;
    while (atomic_load(&d->m4Done) < targetFrame && rc == 0) {
        rc = pthread_cond_timedwait(&d->cond, &d->lock, &deadline);
    }
    pthread_mutex_unlock(&d->lock);
    assert(atomic_load(&d->m4Done) >= targetFrame);
    @autoreleasepool {
        if (@available(macOS 26.0, *)) {
            m4_sync(d, false);
        }
    }
}

typedef struct {
    int wantMetal4;
} SuiteArg;

static void *run_suite_thread(void *rawArg) {
    // Intentionally NO @autoreleasepool on this pthread: mimics the JVM render thread where no pool drains until thread exit.
    int wantMetal4 = ((SuiteArg *)rawArg)->wantMetal4;
    const char *tag = wantMetal4 ? "Metal 4" : "Metal 3";
    PMDevice *d = pm_device_create(0, wantMetal4);
    if (!d) {
        printf("SKIP %s: Metal unavailable\n", tag);
        return NULL;
    }

    char reason[256];
    memset(reason, 0x55, sizeof(reason));
    int enc = pm_metal4_encoding(d, reason, (int)sizeof(reason));
    assert(enc == d->m4);
    assert(reason[sizeof(reason) - 1] == 0);

    if (wantMetal4 && !d->m4) {
        printf("SKIP %s: Metal 4 unavailable (%s)\n", tag, reason);
        pm_device_destroy(d);
        return NULL;
    }

    printf("Testing %s (m4=%d)...\n", tag, d->m4);
    const uint64_t bufSize = 1ULL << 20; // 1 MiB
    uint64_t seq = 0;

    // Warm up queues, allocators, and scratch buffers before capturing baseline.
    void *src = pm_buffer_create(d, bufSize);
    void *dst = pm_buffer_create(d, bufSize);
    assert(src && dst);
    memset(pm_buffer_contents(src), 0x5A, bufSize);
    pm_copy_buffer_early(d, src, 0, dst, 0, bufSize);
    pm_submit(d, ++seq);
    assert(pm_wait(d, seq, 5000000000LL) != 0 && !pm_device_failed(d));
    drain_metal4(d, src, dst, &seq);

    uint64_t baseAlloc = pm_device_allocated_size(d);
    uint64_t baseFootprint = phys_footprint_bytes();

    // 1. CPU-written create -> multiple pm_buffer_contents calls -> release (160 x 1 MiB).
    const int cpuCount = 160;
    for (int i = 0; i < cpuCount; i++) {
        void *b = pm_buffer_create(d, bufSize);
        assert(b != NULL);
        void *p0 = pm_buffer_contents(b);
        void *p1 = pm_buffer_contents(b);
        void *p2 = pm_buffer_contents(b);
        assert(p0 != NULL && p0 == p1 && p1 == p2);
        memset(p0, (int)(i & 0xFF), bufSize);
        pm_release(b);
        if (d->m4 && ((i + 1) % 8 == 0)) {
            drain_metal4(d, src, dst, &seq);
        }
    }
    drain_metal4(d, src, dst, &seq);

    uint64_t afterCpuAlloc = pm_device_allocated_size(d);
    uint64_t afterCpuFootprint = phys_footprint_bytes();
    int64_t cpuAllocDelta = (int64_t)afterCpuAlloc - (int64_t)baseAlloc;
    int64_t cpuFootDelta = (int64_t)afterCpuFootprint - (int64_t)baseFootprint;
    printf("  CPU 160x1MiB: allocDelta=%.2f MiB, footprintDelta=%.2f MiB\n",
           cpuAllocDelta / 1048576.0, cpuFootDelta / 1048576.0);
    assert(cpuAllocDelta < (int64_t)(8ULL << 20));
    assert(cpuFootDelta < (int64_t)(48ULL << 20));

    // 2. GPU-written via pm_copy_buffer_early -> submit -> wait -> release (80 x 1 MiB).
    const int gpuCount = 80;
    for (int i = 0; i < gpuCount; i++) {
        void *b = pm_buffer_create(d, bufSize);
        assert(b != NULL);
        uint8_t *ptr = (uint8_t *)pm_buffer_contents(b);
        assert(ptr != NULL);
        pm_copy_buffer_early(d, src, 0, b, 0, bufSize);
        pm_submit(d, ++seq);
        assert(pm_wait(d, seq, 5000000000LL) != 0 && !pm_device_failed(d));
        assert(ptr[0] == 0x5A && ptr[bufSize - 1] == 0x5A);
        pm_release(b);
    }
    drain_metal4(d, src, dst, &seq);

    uint64_t afterGpuAlloc = pm_device_allocated_size(d);
    uint64_t afterGpuFootprint = phys_footprint_bytes();
    int64_t gpuAllocDelta = (int64_t)afterGpuAlloc - (int64_t)baseAlloc;
    int64_t gpuFootDelta = (int64_t)afterGpuFootprint - (int64_t)baseFootprint;
    printf("  GPU 80x1MiB:  allocDelta=%.2f MiB, footprintDelta=%.2f MiB\n",
           gpuAllocDelta / 1048576.0, gpuFootDelta / 1048576.0);
    assert(gpuAllocDelta < (int64_t)(8ULL << 20));
    assert(gpuFootDelta < (int64_t)(48ULL << 20));

    pm_release(src);
    pm_release(dst);
    pm_device_destroy(d);
    printf("PASS %s\n", tag);
    return NULL;
}

static void run_suite(int wantMetal4) {
    SuiteArg arg = { .wantMetal4 = wantMetal4 };
    pthread_t t;
    assert(pthread_create(&t, NULL, run_suite_thread, &arg) == 0);
    assert(pthread_join(t, NULL) == 0);
}

int main(void) {
    run_suite(0);
    run_suite(1);
    return 0;
}
