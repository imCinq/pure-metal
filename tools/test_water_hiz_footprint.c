// Portable geometry test. No Metal required: cc -O2 tools/test_water_hiz_footprint.c -lm -o /tmp/pm-foot && /tmp/pm-foot
// Only checks float32 texel coordinates and the reduction footprint, not Metal lowering or GPU time.
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

int main(void) {
    long positions = 0;
    for (int n = 1; n <= 16384; ++n) {
        int dst = n == 1 ? 1 : n / 2;
        for (int p = 0; p < dst; ++p) {
            float uv = ((p + 0.5f) * 2.0f) / n;
            int lo = (int)floorf(uv * n - 0.5f);
            int hi = lo + 1 + (2 * p + 3 == n);
            if (hi >= n) hi = n - 1; // clamp to edge
            int refHi = p + 1 == dst ? n - 1 : 2 * p + 1;
            if (lo != 2 * p || hi != refHi) {
                fprintf(stderr, "footprint mismatch: source %d output %d: %d..%d vs %d..%d\n", n, p, lo, hi, 2 * p, refHi);
                return EXIT_FAILURE;
            }
            positions++;
        }
    }
    // A shifted gather includes the extra row or column; the single corner read completes the Cartesian product.
    for (int x = 1; x <= 3; x++) for (int y = 1; y <= 3; y++) {
        unsigned mask = 0, ref = 0;
        for (int u = 0; u < x; u++) for (int v = 0; v < y; v++) ref |= 1u << (u + 3 * v);
        for (int g = 0; g < 3; g++) {
            if ((g == 1 && x != 3) || (g == 2 && y != 3)) continue;
            for (int u = 0; u <= 1; u++) for (int v = 0; v <= 1; v++) {
                int i = x == 1 ? 0 : u + (g == 1);
                int j = y == 1 ? 0 : v + (g == 2);
                mask |= 1u << (i + 3 * j);
            }
        }
        if (x == 3 && y == 3) mask |= 1u << 8;
        if (mask != ref) { fprintf(stderr, "footprint mismatch: %dx%d\n", x, y); return EXIT_FAILURE; }
    }
    int w = 2940, h = 1846;
    long reads = 0, gathers = 0, corners = 0;
    for (int level = 1; level < 7; level++) {
        reads += w * h;
        gathers += (w / 2) * (h / 2) + (w % 2) * (h / 2) + (h % 2) * (w / 2);
        corners += (w % 2) * (h % 2);
        w /= 2; h /= 2;
    }
    printf("PASS %ld axis positions and all 9 footprint shapes\n", positions);
    printf("2940x1846: %ld reads vs %ld gathers + %ld reads (source calls only, not GPU time)\n", reads, gathers, corners);
    return EXIT_SUCCESS;
}
