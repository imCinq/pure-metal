#pragma once

static uint32_t rng_state = 12345u;
static uint32_t rnd(void) {
    rng_state ^= rng_state << 13;
    rng_state ^= rng_state >> 17;
    rng_state ^= rng_state << 5;
    return rng_state;
}
static double rndf(void) { return (double)(rnd() >> 8) / 16777216.0; }

static int filled_at(const int win[3], const uint32_t filled[8], int lx, int lz) {
    uint32_t ix = ((uint32_t)(win[0] >> 4) + (uint32_t)(lx >> 4)) & 15u;
    uint32_t iz = ((uint32_t)(win[2] >> 4) + (uint32_t)(lz >> 4)) & 15u;
    uint32_t bit = iz * 16u + ix;
    return (filled[bit >> 5] >> (bit & 31)) & 1;
}

static int ref_box(const uint8_t *boxes, int id, const double ro[3], const double inv[3], const double dd[3], double tLo, const double nIn[3], double *tHit, double n[3]) {
    int found = 0;
    double best = 1e30;
    for (int i = 0; i < 3; i++) {
        const uint8_t *b = &boxes[(id * 3 + i) * 6];
        double mn[3] = { b[0] / 16.0, b[1] / 16.0, b[2] / 16.0 }, mx[3] = { b[3] / 16.0, b[4] / 16.0, b[5] / 16.0 };
        if (mx[0] <= mn[0] || mx[1] <= mn[1] || mx[2] <= mn[2]) continue;
        double lo[3], hi[3];
        for (int a = 0; a < 3; a++) {
            double t0 = (mn[a] - ro[a]) * inv[a], t1 = (mx[a] - ro[a]) * inv[a];
            lo[a] = fmin(t0, t1); hi[a] = fmax(t0, t1);
        }
        double tn = fmax(fmax(lo[0], lo[1]), lo[2]), tf = fmin(fmin(hi[0], hi[1]), hi[2]);
        if (tn <= tf && tf >= tLo) {
            double th = fmax(tn, tLo);
            if (th < best) {
                best = th;
                double nn[3] = { nIn[0], nIn[1], nIn[2] };
                if (tn > tLo) {
                    int ax = (lo[0] >= lo[1] && lo[0] >= lo[2]) ? 0 : (lo[1] >= lo[2] ? 1 : 2);
                    nn[0] = nn[1] = nn[2] = 0;
                    nn[ax] = dd[ax] > 0 ? -1.0 : (dd[ax] < 0 ? 1.0 : 0.0);
                }
                memcpy(n, nn, sizeof(nn));
                found = 1;
            }
        }
    }
    *tHit = best;
    return found;
}
