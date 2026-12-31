// clang -Wall -Werror tools/test_present_hold.c -o /tmp/pm-present-hold && /tmp/pm-present-hold
#include "../src/main/native/present_hold.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>

int main(void) {
    PMPresentHold h = {0};
    double r60 = 1 / 60.0;
    assert(fabs(pm_hold_for(&h, 1, r60, 1) - 0.8 * r60) < 1e-3);
    assert(pm_hold_for(&h, 1, r60, 0) == 0); // nothing queued: never hold, or the game locks to 30 FPS
    assert(pm_hold_for(&h, 1, r60, 2) == 0);
    assert(pm_hold_for(&h, 1, 0, 1) == 0);   // refresh rate unknown
    for (double hz = 24; hz <= 240; hz++) {
        double hold = pm_hold_for(&h, 1, 1 / hz, 1);
        assert(hold >= 0 && hold <= 0.8 / hz + 1e-9 && (hold == 0 || 2 / hz - hold >= PM_HOLD_LEAD - 1e-9));
        if (hz > 100) assert(hold == 0);
    }
    pm_hold_shown(&h, 10, 1);
    assert(pm_hold_for(&h, 10, r60, 1) > 0); // one miss is not enough
    pm_hold_shown(&h, 13, 1);                // too long after the first
    assert(pm_hold_for(&h, 13, r60, 1) > 0);
    pm_hold_shown(&h, 14, 1);
    assert(pm_hold_for(&h, 14, r60, 1) == 0 && pm_hold_for(&h, 23.9, r60, 1) == 0);
    assert(pm_hold_for(&h, 24.1, r60, 1) > 0); // resumes
    puts("PASS: present hold");
}
