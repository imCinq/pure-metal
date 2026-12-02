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

static double pacing_min_duration(PMSurface *s) {
    return pacing_min_duration_for(pacing_snapshot(s), 1);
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
        s.lastShownNs = 500000000000ULL;
        pm_surface_set_pacing(&s, r120, pace30on120, pace30on120, 1, 0);
        assert(s.lastShownNs == 0);
        require_near(pacing_min_duration(&s), (double)(pace30on120 - r120 / 2) / 1e9, 1e-6, "120Hz 60->30");
        pm_surface_set_pacing(&s, r120, pace60on120, pace60on120, 1, 0);
        assert(s.lastShownNs == 0);
        require_near(pacing_min_duration(&s), (double)(pace60on120 - r120 / 2) / 1e9, 1e-6, "120Hz 30->60");
        s.lastShownNs = 600000000000ULL;
        pm_surface_set_pacing(&s, r60, pace30on60, pace30on60, 1, 0);
        assert(s.lastShownNs == 0);
        require_near(pacing_min_duration(&s), (double)(pace30on60 - r60 / 2) / 1e9, 1e-6, "120Hz->60Hz transition");
        pm_surface_set_pacing(&s, r60, pace30on60, pace30on60, 0, 0);
        assert(pacing_min_duration(&s) == 0.0);
        pm_surface_set_pacing(&s, r60, pace30on60, pace30on60, 1, 0);
        require_near(pacing_min_duration(&s), (double)(pace30on60 - r60 / 2) / 1e9, 1e-6, "re-enabled 30 on 60");
        // Queued non-vsync frames must ignore FIFO minimum duration even when pacing is enabled.
        assert(pacing_min_duration_for(pacing_snapshot(&s), 0) == 0.0);

        // 9b. Pacing enable toggle, vsync toggle, displaySync toggle, and pacingIntervalNs change all bump gen & reset history.
        pm_surface_configure(&s, 1280, 720, 1, 0);
        pm_surface_set_pacing(&s, r120, pace60on120, pace60on120, 1, 0);
        uint64_t gOn = pacing_snapshot(&s).gen;
        assert(pacing_record_shown(&s, 400000000ULL, gOn, 10) == -1);
        assert(s.lastShownNs == 400000000ULL && s.lastShownSeq == 10);
        // Disable pacing at identical refreshNs/expectedIntervalNs/pacingIntervalNs: must bump gen and reject gOn callback.
        pm_surface_set_pacing(&s, r120, pace60on120, pace60on120, 0, 0);
        uint64_t gOff = pacing_snapshot(&s).gen;
        assert(gOff != gOn && s.lastShownNs == 0 && s.lastShownSeq == 0 && s.skippedMask == 0);
        assert(pacing_record_shown(&s, 400000000ULL + 3 * r120, gOn, 11) == -1);
        assert(s.lastShownNs == 0 && s.lastShownSeq == 0);
        // Re-enable pacing and test vsync toggle via pm_surface_configure.
        pm_surface_set_pacing(&s, r120, pace60on120, pace60on120, 1, 0);
        uint64_t gVsyncOn = pacing_snapshot(&s).gen;
        assert(gVsyncOn != gOff);
        assert(pacing_record_shown(&s, 500000000ULL, gVsyncOn, 20) == -1);
        pm_surface_configure(&s, 1280, 720, 0, 1);
        uint64_t gVsyncOff = pacing_snapshot(&s).gen;
        assert(gVsyncOff != gVsyncOn && s.lastShownNs == 0 && s.lastShownSeq == 0);
        assert(pacing_record_shown(&s, 500000000ULL + 3 * r120, gVsyncOn, 21) == -1);
        // Changing pacingIntervalNs while expectedIntervalNs & refreshNs stay equal (120Hz: pace 2R->1R while expected stays 2R).
        pm_surface_set_pacing(&s, r120, r120, pace60on120, 1, 0);
        uint64_t gPaceDiff = pacing_snapshot(&s).gen;
        assert(gPaceDiff != gVsyncOff);
        assert(pacing_record_shown(&s, 600000000ULL, gPaceDiff, 30) == -1);
        pm_surface_set_pacing(&s, r120, pace60on120, pace60on120, 1, 0);
        assert(pacing_snapshot(&s).gen != gPaceDiff && s.lastShownNs == 0);

        // 10. Credit timeouts gate on pacing enabled and preserve slow committed frames across cap switches.
        PMPacingState offSlow = { .enabled = 0, .refreshNs = r60, .pacingIntervalNs = 100000000ULL, .expectedIntervalNs = 100000000ULL, .gen = 1 };
        assert(pacing_credit_timeout_ns(offSlow, 0) == 100000000L);
        assert(pacing_credit_timeout_ns(offSlow, 100000000ULL) == 250000000L);
        PMPacingState on20 = { .enabled = 1, .refreshNs = r60, .pacingIntervalNs = 3 * r60, .expectedIntervalNs = 3 * r60, .gen = 2 };
        assert(pacing_credit_timeout_ns(on20, 0) == (long)(9 * r60));
        PMPacingState on60 = { .enabled = 1, .refreshNs = r60, .pacingIntervalNs = r60, .expectedIntervalNs = r60, .gen = 3 };
        assert(pacing_credit_timeout_ns(on60, 100000000ULL) == 250000000L);

        // 11. Stale generation callbacks, out-of-order presented timestamps, and unresolved gaps must not poison hitch stats.
        pm_surface_set_pacing(&s, r60, pace30on60, pace30on60, 1, 0);
        uint64_t gen30 = pacing_snapshot(&s).gen;
        assert(pacing_record_shown(&s, 1000000000ULL, gen30, 1) == -1);
        pm_surface_set_pacing(&s, r60, r60, r60, 1, 0);
        uint64_t gen60 = pacing_snapshot(&s).gen;
        assert(gen60 != gen30 && s.lastShownNs == 0 && s.lastShownSeq == 0);
        // Late 30 FPS drawable from gen30 must be dropped and must not re-seed lastShownNs.
        assert(pacing_record_shown(&s, 1033333334ULL, gen30, 2) == -1);
        assert(s.lastShownNs == 0 && s.lastShownSeq == 0);
        assert(pacing_record_shown(&s, 1066666668ULL, gen30, 3) == -1);
        // Out-of-order T -> T+2R (seq 3 before seq 2) -> T+R must advance anchor without counting a false hitch.
        const uint64_t t0 = 1100000000ULL;
        assert(pacing_record_shown(&s, t0, gen60, 1) == -1);
        assert(s.lastShownNs == t0 && s.lastShownSeq == 1);
        assert(pacing_record_shown(&s, t0 + 2 * r60, gen60, 3) == -1);
        assert(s.lastShownNs == t0 + 2 * r60 && s.lastShownSeq == 3);
        assert(pacing_record_shown(&s, t0 + r60, gen60, 2) == -1);
        assert(s.lastShownNs == t0 + 2 * r60 && s.lastShownSeq == 3);
        assert(pacing_record_shown(&s, t0 + 3 * r60, gen60, 4) == 0);
        assert(s.lastShownNs == t0 + 3 * r60 && s.lastShownSeq == 4);
        assert(pacing_record_shown(&s, t0 + 5 * r60, gen60, 5) == 1);

        // 11c. Confirmed skipped drawables (presentedTime == 0) must keep valid hitch classification across skips while unresolved gaps stay excluded.
        pm_surface_set_pacing(&s, r60, pace30on60, pace30on60, 1, 0);
        pm_surface_set_pacing(&s, r60, r60, r60, 1, 0);
        uint64_t gSkip = pacing_snapshot(&s).gen;
        assert(gSkip != gen60 && s.lastShownNs == 0 && s.lastShownSeq == 0);
        uint64_t ts = 2000000000ULL;
        // Single confirmed skip -> 2R gap is flagged as a hitch (1).
        assert(pacing_record_shown(&s, ts, gSkip, 1) == -1);
        pacing_record_skipped(&s, gSkip, 2);
        assert(pacing_record_shown(&s, ts + 2 * r60, gSkip, 3) == 1);
        // Single confirmed skip -> 1R gap is classified as non-hitch (0).
        pacing_record_skipped(&s, gSkip, 4);
        assert(pacing_record_shown(&s, ts + 3 * r60, gSkip, 5) == 0);
        // Multiple confirmed skips arriving out of order (seq 7 skipped before seq 6) -> 3R gap flagged as hitch (1).
        pacing_record_skipped(&s, gSkip, 7);
        pacing_record_skipped(&s, gSkip, 6);
        assert(pacing_record_shown(&s, ts + 6 * r60, gSkip, 8) == 1);
        // Unresolved non-skipped callback (seq 9 never skipped, seq 10 arrives first) still returns -1 and does not misclassify.
        assert(pacing_record_shown(&s, ts + 8 * r60, gSkip, 10) == -1);
        assert(pacing_record_shown(&s, ts + 7 * r60, gSkip, 9) == -1);
        // Skip from a stale generation must not affect active generation's mask.
        pacing_record_skipped(&s, gSkip - 1, 11);
        assert(s.skippedMask == 0);
        assert(pacing_record_shown(&s, ts + 9 * r60, gSkip, 12) == -1);

        // 11b. Credit turnover on one slot must not evict a slow credit's pace timeout on the other slot.
        PMPresentCredits c;
        pm_credits_init(&c);
        PMPresentLease slow = pm_credits_acquire(&c, 0);
        assert(slow.ticket != 0);
        pm_credits_set_pace(&c, slow, 3 * r60);
        assert(pm_credits_max_pace(&c) == 3 * r60);
        for (int i = 0; i < 3; i++) {
            PMPresentLease fast = pm_credits_acquire(&c, 0);
            assert(fast.ticket != 0);
            pm_credits_set_pace(&c, fast, r60);
            assert(pm_credits_max_pace(&c) == 3 * r60);
            assert(pacing_credit_timeout_ns(on60, pm_credits_max_pace(&c)) == (long)(9 * r60));
            pm_credits_finish(&c, fast, 1);
            assert(pm_credits_max_pace(&c) == 3 * r60);
            assert(pacing_credit_timeout_ns(on60, pm_credits_max_pace(&c)) == (long)(9 * r60));
        }
        pm_credits_finish(&c, slow, 1);
        assert(pm_credits_max_pace(&c) == 0);
        pm_credits_destroy(&c);

        // 12. Hitch gap classification across caps, 1-refresh slips, and pause gaps (>= 250 ms).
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

        // 13. Concurrent pm_surface_set_pacing writer + pacing_min_duration reader must only see exact published tuples.
        typedef struct { uint64_t r; uint64_t p; int enabled; } PacingTuple;
        static const PacingTuple configs[8] = {
            { r60, r60, 0 },
            { r60, r60, 1 },
            { r60, 2 * r60, 1 },
            { r60, 3 * r60, 1 },
            { r60, 4 * r60, 1 },
            { r120, r120, 1 },
            { r120, 2 * r120, 1 },
            { r120, 4 * r120, 1 },
        };
        const double validDurations[8] = {
            0.0,
            (double)(r60 - r60 / 2) / 1e9,
            (double)(2 * r60 - r60 / 2) / 1e9,
            (double)(3 * r60 - r60 / 2) / 1e9,
            (double)(4 * r60 - r60 / 2) / 1e9,
            (double)(r120 - r120 / 2) / 1e9,
            (double)(2 * r120 - r120 / 2) / 1e9,
            (double)(4 * r120 - r120 / 2) / 1e9,
        };
        atomic_int stop = 0;
        PMSurface *sp = &s;
        atomic_int *stopPtr = &stop;
        dispatch_semaphore_t readerReady = dispatch_semaphore_create(0);
        dispatch_semaphore_t writerDone = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            dispatch_semaphore_wait(readerReady, DISPATCH_TIME_FOREVER);
            for (int i = 0; i < 40000; i++) {
                PacingTuple t = configs[i % 8];
                pm_surface_set_pacing(sp, t.r, t.p, t.p, t.enabled, 0);
            }
            atomic_store(stopPtr, 1);
            dispatch_semaphore_signal(writerDone);
        });
        uint64_t reads = 0;
        pm_surface_set_pacing(&s, configs[0].r, configs[0].p, configs[0].p, configs[0].enabled, 0);
        dispatch_semaphore_signal(readerReady);
        while (!atomic_load(&stop)) {
            double d = pacing_min_duration(&s);
            int matched = 0;
            for (size_t k = 0; k < 8; k++) {
                if (fabs(d - validDurations[k]) < 5e-10) {
                    matched = 1;
                    break;
                }
            }
            assert(matched);
            reads++;
        }
        assert(reads > 0);
        dispatch_semaphore_wait(writerDone, DISPATCH_TIME_FOREVER);

        pthread_mutex_destroy(&s.cfgLock);
        puts("PASS smooth frame pacing minimum durations, cap/refresh transitions, hitch classifier, and concurrency");
    }
    return 0;
}
