// How long a finished frame waits for a newer one before it is handed to macOS (VSync off, display sync on).
// Present dispatch queue only, all times in seconds.
#pragma once

// A frame handed over while another one is queued reaches the screen two refreshes after the last one shown. It has to be
// handed over this long before that. At 60 Hz a lead of 18 ms still missed no refresh; from 100 Hz up nothing is held.
#define PM_HOLD_LEAD 0.020
#define PM_HOLD_WINDOW 2.0   // this many seconds with PM_HOLD_MISSES missed refreshes stop the holding
#define PM_HOLD_MISSES 2
#define PM_HOLD_PAUSE 10.0   // for this long

typedef struct { double firstMiss, pausedUntil; int misses; } PMPresentHold;

// Every shown frame: missed = it came later than the refresh after the previous one.
static inline void pm_hold_shown(PMPresentHold *h, double now, int missed) {
    if (!missed || now < h->pausedUntil) return;
    if (!h->misses || now - h->firstMiss > PM_HOLD_WINDOW) { h->firstMiss = now; h->misses = 0; }
    if (++h->misses >= PM_HOLD_MISSES) { h->pausedUntil = now + PM_HOLD_PAUSE; h->misses = 0; }
}

// queued: frames handed over but not shown yet. With none, a frame must go out at once or every second refresh is missed.
static inline double pm_hold_for(const PMPresentHold *h, double now, double refresh, int queued) {
    if (refresh <= 0 || queued != 1 || now < h->pausedUntil) return 0;
    double hold = 2 * refresh - PM_HOLD_LEAD, most = 0.8 * refresh;
    return hold <= 0 ? 0 : hold < most ? hold : most;
}
