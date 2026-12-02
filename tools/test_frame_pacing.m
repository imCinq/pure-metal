// clang -fobjc-arc -O1 -fsanitize=address -g -Wall -Werror -arch arm64 -mmacosx-version-min=14.0 \
//   -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit -framework IOSurface \
//   tools/test_frame_pacing.m -o /tmp/pm-pacing-test && /tmp/pm-pacing-test
#import "../src/main/native/puremetal.m"
#include <assert.h>
#include <math.h>
#include <stdio.h>

static void require_near(double actual, double expected, double eps, const char *label) {
    if (fabs(actual - expected) > eps) {
        fprintf(stderr, "FAIL %s: actual=%.6f expected=%.6f\n", label, actual, expected);
        abort();
    }
}

int main(void) {
    @autoreleasepool {
        PMSurface s;
        memset(&s, 0, sizeof(s));
        pthread_mutex_init(&s.cfgLock, NULL);

        const uint64_t r60 = 16666667ULL;  // 60 Hz
        const uint64_t r120 = 8333333ULL;  // 120 Hz

        // 1. Unpaced (pacing=0) or unknown refresh (refreshNs=0) returns 0.0.
        pm_surface_set_pacing(&s, 0, r60, r60, 1, 0);
        assert(pacing_min_duration(&s) == 0.0);
        pm_surface_set_pacing(&s, r60, r60, r60, 0, 0);
        assert(pacing_min_duration(&s) == 0.0);

        // 2. 60 Hz uncapped: (r60 - r60/2) (~8.333 ms).
        pm_surface_set_pacing(&s, r60, r60, r60, 1, 0);
        require_near(pacing_min_duration(&s), (double)(r60 - r60 / 2) / 1e9, 1e-6, "60 Hz uncapped min duration");

        // 3. 120 Hz uncapped: (r120 - r120/2) (~4.167 ms).
        pm_surface_set_pacing(&s, r120, r120, r120, 1, 0);
        require_near(pacing_min_duration(&s), (double)(r120 - r120 / 2) / 1e9, 1e-6, "120 Hz uncapped min duration");

        // 4. 60 FPS on 120 Hz: ~12.500 ms, strictly inside (r120, 2 * r120).
        const uint64_t pace60on120 = 2 * r120;
        pm_surface_set_pacing(&s, r120, pace60on120, pace60on120, 1, 0);
        double d60on120 = pacing_min_duration(&s);
        require_near(d60on120, (double)(pace60on120 - r120 / 2) / 1e9, 1e-6, "60 FPS on 120 Hz");
        assert(d60on120 > r120 / 1e9 && d60on120 < pace60on120 / 1e9);

        // 5. 30 FPS on 60 Hz: ~25.000 ms, strictly inside (r60, 2 * r60).
        const uint64_t pace30on60 = 2 * r60;
        pm_surface_set_pacing(&s, r60, pace30on60, pace30on60, 1, 0);
        double d30on60 = pacing_min_duration(&s);
        require_near(d30on60, (double)(pace30on60 - r60 / 2) / 1e9, 1e-6, "30 FPS on 60 Hz");
        assert(d30on60 > r60 / 1e9 && d30on60 < pace30on60 / 1e9);

        // 6. 30 FPS on 120 Hz: ~29.167 ms, strictly inside (3 * r120, 4 * r120).
        const uint64_t pace30on120 = 4 * r120;
        pm_surface_set_pacing(&s, r120, pace30on120, pace30on120, 1, 0);
        double d30on120 = pacing_min_duration(&s);
        require_near(d30on120, (double)(pace30on120 - r120 / 2) / 1e9, 1e-6, "30 FPS on 120 Hz");
        assert(d30on120 > 3.0 * (r120 / 1e9) && d30on120 < pace30on120 / 1e9);

        // 7. 40 FPS on 120 Hz: ~20.833 ms, strictly inside (2 * r120, 3 * r120).
        const uint64_t pace40on120 = 3 * r120;
        pm_surface_set_pacing(&s, r120, pace40on120, pace40on120, 1, 0);
        double d40on120 = pacing_min_duration(&s);
        require_near(d40on120, (double)(pace40on120 - r120 / 2) / 1e9, 1e-6, "40 FPS on 120 Hz");
        assert(d40on120 > 2.0 * (r120 / 1e9) && d40on120 < pace40on120 / 1e9);

        // 8. Clamping: pacingIntervalNs < refreshNs clamps up to refreshNs (~0.5 * refreshNs).
        pm_surface_set_pacing(&s, r60, r120, r120, 1, 0);
        require_near(pacing_min_duration(&s), (double)(r60 - r60 / 2) / 1e9, 1e-6, "clamped min duration");

        // 9. Cap and refresh transitions update pacing_min_duration() immediately and reset lastShownNs on interval changes.
        pm_surface_set_pacing(&s, r120, pace60on120, pace60on120, 1, 0);
        atomic_store(&s.lastShownNs, 500000000000ULL);
        pm_surface_set_pacing(&s, r120, pace30on120, pace30on120, 1, 0);
        assert(atomic_load(&s.lastShownNs) == 0);
        require_near(pacing_min_duration(&s), (double)(pace30on120 - r120 / 2) / 1e9, 1e-6, "120Hz 60->30");
        pm_surface_set_pacing(&s, r120, pace60on120, pace60on120, 1, 0);
        assert(atomic_load(&s.lastShownNs) == 0);
        require_near(pacing_min_duration(&s), (double)(pace60on120 - r120 / 2) / 1e9, 1e-6, "120Hz 30->60");
        atomic_store(&s.lastShownNs, 600000000000ULL);
        pm_surface_set_pacing(&s, r60, pace30on60, pace30on60, 1, 0);
        assert(atomic_load(&s.lastShownNs) == 0);
        require_near(pacing_min_duration(&s), (double)(pace30on60 - r60 / 2) / 1e9, 1e-6, "120Hz->60Hz transition");
        pm_surface_set_pacing(&s, r60, pace30on60, pace30on60, 0, 0);
        assert(pacing_min_duration(&s) == 0.0);
        pm_surface_set_pacing(&s, r60, pace30on60, pace30on60, 1, 0);
        require_near(pacing_min_duration(&s), (double)(pace30on60 - r60 / 2) / 1e9, 1e-6, "re-enabled 30 on 60");

        // 10. Hitch gap classification across caps, 1-refresh slips, and pause gaps (>= 250 ms).
        assert(pacing_classify_gap(r60, r60, r60) == 0);
        assert(pacing_classify_gap(2 * r60, r60, r60) == 1);
        assert(pacing_classify_gap(2 * r120, r120, 2 * r120) == 0);
        assert(pacing_classify_gap(3 * r120, r120, 2 * r120) == 1);
        assert(pacing_classify_gap(2 * r60, r60, 2 * r60) == 0);
        assert(pacing_classify_gap(3 * r60, r60, 2 * r60) == 1);
        assert(pacing_classify_gap(4 * r120, r120, 4 * r120) == 0);
        assert(pacing_classify_gap(5 * r120, r120, 4 * r120) == 1);
        // 45 FPS on 60 Hz alternates 1R and 2R (expected = 2R); 3R is a hitch.
        assert(pacing_classify_gap(r60, r60, 2 * r60) == 0);
        assert(pacing_classify_gap(2 * r60, r60, 2 * r60) == 0);
        assert(pacing_classify_gap(3 * r60, r60, 2 * r60) == 1);
        // 10 FPS on 60 Hz (expected = 6R); 7R is a hitch.
        assert(pacing_classify_gap(6 * r60, r60, 6 * r60) == 0);
        assert(pacing_classify_gap(7 * r60, r60, 6 * r60) == 1);
        // Pause gaps >= 250 ms are ignored (-1).
        assert(pacing_classify_gap(250000000ULL, r60, r60) == -1);
        assert(pacing_classify_gap(250000000ULL, r60, 2 * r60) == -1);
        assert(pacing_classify_gap(250000000ULL, r120, 4 * r120) == -1);
        assert(pacing_classify_gap(250000000ULL, r60, 6 * r60) == -1);

        // 11. Concurrent pm_surface_set_pacing writer + pacing_min_duration reader under ASan.
        atomic_int stop = 0;
        PMSurface *sp = &s;
        atomic_int *stopPtr = &stop;
        dispatch_semaphore_t writerDone = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            const uint64_t rates[] = { r60, r120 };
            const uint64_t paces60[] = { r60, 2 * r60, 3 * r60, 4 * r60 };
            const uint64_t paces120[] = { r120, 2 * r120, 4 * r120 };
            for (int i = 0; i < 20000; i++) {
                uint64_t r = rates[i & 1];
                uint64_t p = (i & 1) ? paces120[i % 3] : paces60[i % 4];
                pm_surface_set_pacing(sp, r, p, p, (i % 7) != 0, 0);
            }
            atomic_store(stopPtr, 1);
            dispatch_semaphore_signal(writerDone);
        });
        const double minValid = (double)(r120 - r120 / 2) / 1e9;
        const double maxValid = (double)(4 * r60 - r60 / 2) / 1e9;
        while (!atomic_load(&stop)) {
            double d = pacing_min_duration(&s);
            assert(d == 0.0 || (d >= minValid - 1e-9 && d <= maxValid + 1e-9));
        }
        dispatch_semaphore_wait(writerDone, DISPATCH_TIME_FOREVER);

        pthread_mutex_destroy(&s.cfgLock);
        puts("PASS smooth frame pacing minimum durations, cap/refresh transitions, hitch classifier, and concurrency");
    }
    return 0;
}
