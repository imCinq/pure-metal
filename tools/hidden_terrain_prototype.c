// Offline prototype: finds terrain sections hidden behind solid ground on the CPU, for a camera anywhere within EPS blocks of a point.
//
//   clang -O3 -o hidden tools/hidden_terrain_prototype.c && ./hidden grid.bin 0,0,1 0,0,@142
//
// grid.bin comes from tools/hidden_terrain_world.py. Cameras are x,z,height above ground, or x,z,@y.
//
// The circle around the camera is cut into thin wedges and each wedge is walked outwards in 4 block rings. A wedge carries the set of
// slopes (height change per block) at which a ray can still be travelling. A ring takes away the slopes that meet ground which is solid
// across the whole width of the wedge. A section is kept when any remaining slope passes through its box.
//
// Solid ground is shrunk by EPS blocks on every side. A sight line from a camera moved by up to EPS passes within EPS of the original line, so it
// still meets the ground that was there before shrinking: a section found hidden stays hidden for every such camera.
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define W 1040
#define H 384
#define SN 65
#define SH 24
#define SECTIONS (SH * SN * SN)
#ifndef CELL
#define CELL 2 // width of a solid cell and of a ring
#endif
#ifndef TALL
#define TALL 2 // height of a solid cell
#endif
#define LEVELS (H / TALL)
#define CWORDS ((LEVELS + 63) / 64)
#define SHIFT (CELL == 4 ? 2 : CELL == 2 ? 3 : 4)
#define CW (W / CELL)
#define WEDGES 1024
#define BINS 1024
#define WORDS (BINS / 64)
#define REACH 540
#define MAX_THREADS 4

#define S(x, y, z) (((y) * SN + (z)) * SN + (x))
#define AT(g, x, y, z) g[((size_t)(y) * W + (z)) * W + (x)]

static unsigned char *blocks;
static unsigned faces[SECTIONS];
static unsigned char conn[SECTIONS][6], reached[SECTIONS];
static uint32_t nonEmpty[SN * SN];
static const int D[6][3] = {{0, -1, 0}, {0, 1, 0}, {0, 0, -1}, {0, 0, 1}, {-1, 0, 0}, {1, 0, 0}};

typedef struct { uint64_t bits[CWORDS]; } Column; // bottom to top
static Column *columns;

static double nowMs(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1e3 + t.tv_nsec / 1e6;
}

// ---- What the game keeps after its own cave culling ----

static void scanSections(void) {
    static unsigned char done[4096];
    static int stack[4096];
    for (int sy = 0; sy < SH; sy++) for (int sz = 0; sz < SN; sz++) for (int sx = 0; sx < SN; sx++) {
        unsigned n = 0;
        memset(done, 0, sizeof done);
        for (int i = 0; i < 4096; i++) {
            int x = sx * 16 + (i & 15), z = sz * 16 + (i >> 4 & 15), y = sy * 16 + (i >> 8), c = AT(blocks, x, y, z);
            if (c == 2) done[i] = 1;
            if (c == 0) continue;
            if (c == 4) { n += 4; continue; }
            for (int d = 0; d < 6; d++) {
                int X = x + D[d][0], Y = y + D[d][1], Z = z + D[d][2];
                if (X < 0 || Z < 0 || X >= W || Z >= W || Y < 0 || Y >= H) continue;
                int o = AT(blocks, X, Y, Z);
                n += c == 1 ? o == 0 : o != 2;
            }
        }
        int s = S(sx, sy, sz);
        faces[s] = n;
        if (n) nonEmpty[sz * SN + sx] |= 1u << sy;
        for (int i = 0; i < 4096; i++) {
            if (done[i]) continue;
            int top = 0, touched = 0;
            stack[top++] = i;
            done[i] = 1;
            while (top) {
                int j = stack[--top];
                for (int d = 0; d < 6; d++) {
                    int X = (j & 15) + D[d][0], Y = (j >> 8) + D[d][1], Z = (j >> 4 & 15) + D[d][2];
                    if ((X | Y | Z) & ~15) { touched |= 1 << d; continue; }
                    int k = Y << 8 | Z << 4 | X;
                    if (!done[k]) { done[k] = 1; stack[top++] = k; }
                }
            }
            for (int d = 0; d < 6; d++) if (touched >> d & 1) conn[s][d] |= touched;
        }
    }
}

static void walkSections(const double cam[3]) {
    static int queue[SECTIONS];
    static unsigned char from[SECTIONS], went[SECTIONS];
    memset(reached, 0, sizeof reached);
    memset(from, 0, sizeof from);
    memset(went, 0, sizeof went);
    int cx = (int)cam[0] / 16, cy = (int)cam[1] / 16, cz = (int)cam[2] / 16;
    int head = 0, tail = 0, start = S(cx, cy, cz);
    reached[start] = 1;
    queue[tail++] = start;
    while (head < tail) {
        int s = queue[head++], x = s % SN, z = s / SN % SN, y = s / SN / SN;
        for (int d = 0; d < 6; d++) {
            if (went[s] >> (d ^ 1) & 1) continue;
            int X = x + D[d][0], Y = y + D[d][1], Z = z + D[d][2];
            if (X < 0 || Z < 0 || Y < 0 || X >= SN || Z >= SN || Y >= SH) continue;
            if (s != start) {
                int ok = 0;
                for (int e = 0; e < 6; e++) if (from[s] >> e & 1) ok |= conn[s][e ^ 1] >> d & 1;
                if (!ok) continue;
            }
            int t = S(X, Y, Z), ok = 1;
            if (abs(x - cx) > 3 || abs(y - cy) > 3 || abs(z - cz) > 3) {
                int o[3] = {x * 16, y * 16, z * 16}, c[3] = {cx * 16 + 8, cy * 16 + 8, cz * 16 + 8}, axis = d < 2 ? 1 : d < 4 ? 2 : 0;
                double q[3], v[3], len = 0;
                for (int k = 0; k < 3; k++) {
                    q[k] = o[k] + ((k == axis ? c[k] > o[k] : c[k] < o[k]) ? 16 : 0);
                    v[k] = cam[k] - q[k];
                    len += v[k] * v[k];
                }
                len = sqrt(len);
                for (;;) {
                    double r = 0;
                    for (int k = 0; k < 3; k++) r += (cam[k] - q[k]) * (cam[k] - q[k]);
                    if (r <= 3600) break;
                    for (int k = 0; k < 3; k++) q[k] += v[k] / len * 28;
                    if (q[1] < 0 || q[1] >= H) break;
                    int a = (int)floor(q[0] / 16), b = (int)floor(q[1] / 16), e = (int)floor(q[2] / 16);
                    if (a < 0 || e < 0 || a >= SN || e >= SN || !reached[S(a, b, e)]) { ok = 0; break; }
                }
            }
            if (!ok) continue;
            from[t] |= 1 << d;
            if (reached[t]) continue;
            reached[t] = 1;
            went[t] = went[s] | 1 << d;
            queue[tail++] = t;
        }
    }
}

// ---- The prototype ----

static void buildColumns(void) {
    columns = calloc(CW * CW, sizeof(Column));
    for (int cz = 0; cz < CW; cz++) for (int cx = 0; cx < CW; cx++) for (int cy = 0; cy < LEVELS; cy++) {
        int solid = 1;
        for (int i = 0; solid && i < CELL * CELL * TALL; i++)
            solid = AT(blocks, cx * CELL + i % CELL, cy * TALL + i / (CELL * CELL), cz * CELL + i / CELL % CELL) == 2;
        if (solid) columns[cz * CW + cx].bits[cy >> 6] |= 1ull << (cy & 63);
    }
}

static double wedgeCos[WEDGES + 1], wedgeSin[WEDGES + 1];

static inline double slopeBin(double s) { return (s / (1 + fabs(s)) + 1) * (BINS / 2); }

static inline void clearBins(uint64_t *m, int a, int b) { // [a, b)
    if (a < 0) a = 0;
    if (b > BINS) b = BINS;
    if (a >= b) return;
    int i = a >> 6, j = (b - 1) >> 6;
    uint64_t first = ~0ull << (a & 63), last = ~0ull >> (63 - ((b - 1) & 63));
    if (i == j) { m[i] &= ~(first & last); return; }
    m[i] &= ~first;
    for (int k = i + 1; k < j; k++) m[k] = 0;
    m[j] &= ~last;
}

static inline int anyBins(const uint64_t *m, int a, int b) { // [a, b)
    if (a < 0) a = 0;
    if (b > BINS) b = BINS;
    if (a >= b) return 0;
    int i = a >> 6, j = (b - 1) >> 6;
    uint64_t first = ~0ull << (a & 63), last = ~0ull >> (63 - ((b - 1) & 63));
    if (i == j) return (m[i] & first & last) != 0;
    if (m[i] & first) return 1;
    for (int k = i + 1; k < j; k++) if (m[k]) return 1;
    return (m[j] & last) != 0;
}

// First bit at or after i that is set (flip 0) or clear (flip ~0), or LEVELS.
static inline int nextBit(const uint64_t *m, int i, uint64_t flip) {
    if (i >= LEVELS) return LEVELS;
    int k = i >> 6;
    uint64_t v = (m[k] ^ flip) & ~0ull << (i & 63);
    while (!v) { if (++k == CWORDS) return LEVELS; v = m[k] ^ flip; }
    int n = k * 64 + __builtin_ctzll(v);
    return n < LEVELS ? n : LEVELS;
}

typedef struct { double cam[3], eps; int first, step; uint32_t seen[SN * SN]; } Work;

static void *wedges(void *p) {
    Work *w = p;
    memset(w->seen, 0, sizeof w->seen);
    const double eps = w->eps;
    const double widen = 1 / cos(M_PI / WEDGES);
    for (int i = w->first; i < WEDGES; i += w->step) {
        uint64_t open[WORDS];
        memset(open, 255, sizeof open);
        double ac = wedgeCos[i], as = wedgeSin[i], bc = wedgeCos[i + 1], bs = wedgeSin[i + 1];
        double loC = fmin(ac, bc), hiC = fmax(ac, bc), loS = fmin(as, bs), hiS = fmax(as, bs);
        for (int r0 = 0; r0 < REACH; r0 += CELL) {
            int r1 = r0 + CELL;
            double outer = r1 * widen;
            // Box around this ring piece. Wedge edges line up with the axes, so each wedge stays in one quadrant.
            double left = w->cam[0] + (loC < -1e-9 ? loC * outer : loC * r0), right = w->cam[0] + (hiC > 1e-9 ? hiC * outer : hiC * r0);
            double back = w->cam[2] + (loS < -1e-9 ? loS * outer : loS * r0), front = w->cam[2] + (hiS > 1e-9 ? hiS * outer : hiS * r0);
            int x0 = (int)floor(left / CELL - 1e-6), x1 = (int)floor(right / CELL + 1e-6);
            int z0 = (int)floor(back / CELL - 1e-6), z1 = (int)floor(front / CELL + 1e-6);
            if (x1 < 0 || z1 < 0 || x0 >= CW || z0 >= CW) break;
            int edge = x0 < 0 || z0 < 0 || x1 >= CW || z1 >= CW;
            if (x0 < 0) x0 = 0;
            if (z0 < 0) z0 = 0;
            if (x1 >= CW) x1 = CW - 1;
            if (z1 >= CW) z1 = CW - 1;
            double inv0 = 1 / fmax(r0, 1e-3), inv1 = 1.0 / r1;
            // Sections first: a ray reaches the front of a section before anything in this ring stops it.
            for (int sz = z0 >> SHIFT; sz <= z1 >> SHIFT; sz++) for (int sx = x0 >> SHIFT; sx <= x1 >> SHIFT; sx++) {
                uint32_t todo = nonEmpty[sz * SN + sx] & ~w->seen[sz * SN + sx];
                while (todo) {
                    int y = __builtin_ctz(todo);
                    todo &= todo - 1;
                    double lo = y * 16 - w->cam[1], hi = lo + 16;
                    int a = (int)floor(slopeBin(lo * (lo < 0 ? inv0 : inv1)) - 1e-6), b = (int)floor(slopeBin(hi * (hi > 0 ? inv0 : inv1)) + 1e-6) + 1;
                    if (anyBins(open, a, b)) w->seen[sz * SN + sx] |= 1u << y;
                }
            }
            if (edge) continue;
            if (eps > 0) { // solid across the margin too
                x0 = (int)floor((left - eps) / CELL - 1e-6);
                x1 = (int)floor((right + eps) / CELL + 1e-6);
                z0 = (int)floor((back - eps) / CELL - 1e-6);
                z1 = (int)floor((front + eps) / CELL + 1e-6);
                if (x0 < 0 || z0 < 0 || x1 >= CW || z1 >= CW) continue;
            }
            uint64_t solid[CWORDS];
            memset(solid, 255, sizeof solid);
            for (int z = z0; z <= z1; z++) for (int x = x0; x <= x1; x++) for (int k = 0; k < CWORDS; k++) solid[k] &= columns[z * CW + x].bits[k];
            // Runs of solid cells: any ray whose height is inside one somewhere in this ring has met solid ground.
            for (int at = 0; (at = nextBit(solid, at, 0)) < LEVELS;) {
                int top = nextBit(solid, at, ~0ull);
                double lo = at * TALL + eps - w->cam[1], hi = top * TALL - eps - w->cam[1];
                at = top;
                if (lo >= hi) continue;
                clearBins(open, (int)ceil(slopeBin(lo * (lo < 0 ? inv0 : inv1)) + 1e-6), (int)floor(slopeBin(hi * (hi > 0 ? inv0 : inv1)) - 1e-6));
            }
            uint64_t any = 0;
            for (int k = 0; k < WORDS; k++) any |= open[k];
            if (!any) break;
        }
    }
    return NULL;
}

static double findSeen(const double cam[3], double eps, int threads, uint32_t *seen) {
    static Work work[MAX_THREADS];
    pthread_t id[MAX_THREADS];
    double t = nowMs();
    for (int i = 0; i < threads; i++) {
        memcpy(work[i].cam, cam, sizeof work[i].cam);
        work[i].eps = eps;
        work[i].first = i;
        work[i].step = threads;
        if (i) pthread_create(&id[i], NULL, wedges, &work[i]);
    }
    wedges(&work[0]);
    for (int i = 1; i < threads; i++) pthread_join(id[i], NULL);
    memcpy(seen, work[0].seen, sizeof work[0].seen);
    for (int i = 1; i < threads; i++) for (int k = 0; k < SN * SN; k++) seen[k] |= work[i].seen[k];
    return nowMs() - t;
}

// ---- Check: rays from moved cameras straight at the sections called hidden ----

typedef struct { const double *cam; const int *list; int count, first, step, rays; double eps; long cast, wrong; uint64_t rng; } Check;

static double rnd(uint64_t *s) {
    *s ^= *s << 13; *s ^= *s >> 7; *s ^= *s << 17;
    return (double)(*s >> 11) / 9007199254740992.0;
}

// 1 when the segment gets into the section without meeting an opaque block.
static int arrives(const double a[3], const double b[3], int section) {
    double v[3], next[3], inc[3];
    int i[3], st[3];
    for (int k = 0; k < 3; k++) {
        v[k] = b[k] - a[k];
        if (fabs(v[k]) < 1e-9) v[k] = 1e-9;
        i[k] = (int)floor(a[k]);
        st[k] = v[k] < 0 ? -1 : 1;
        inc[k] = fabs(1 / v[k]);
        next[k] = ((v[k] < 0 ? i[k] : i[k] + 1) - a[k]) / v[k];
    }
    for (;;) {
        if (i[0] < 0 || i[2] < 0 || i[0] >= W || i[2] >= W || i[1] < 0) return 0;
        if (i[1] < H) {
            if (S(i[0] >> 4, i[1] >> 4, i[2] >> 4) == section) return 1;
            if (AT(blocks, i[0], i[1], i[2]) == 2) return 0;
        }
        int k = next[0] < next[1] ? (next[0] < next[2] ? 0 : 2) : (next[1] < next[2] ? 1 : 2);
        if (next[k] > 1) return 0;
        i[k] += st[k];
        next[k] += inc[k];
    }
}

static void *check(void *p) {
    Check *c = p;
    for (int n = c->first; n < c->count; n += c->step) {
        int s = c->list[n], bad = 0;
        double o[3] = {(s % SN) * 16, (s / SN / SN) * 16, (s / SN % SN) * 16};
        for (int r = 0; r < c->rays; r++) {
            double a[3], b[3], d[3], len;
            do {
                len = 0;
                for (int k = 0; k < 3; k++) { d[k] = rnd(&c->rng) * 2 - 1; len += d[k] * d[k]; }
            } while (len > 1 || len < 1e-6);
            // Half of the cameras sit on the edge of the allowed distance, where a mistake would show first.
            double scale = r & 1 ? c->eps / sqrt(len) : c->eps;
            for (int k = 0; k < 3; k++) { a[k] = c->cam[k] + d[k] * scale; b[k] = o[k] + rnd(&c->rng) * 16; }
            if (r % 4 < 2) b[1] = o[1] + 15.99; // tops of sections peek over ridges first
            c->cast++;
            // A camera inside a block is not a real view.
            if (AT(blocks, (int)a[0], (int)a[1], (int)a[2]) == 2) continue;
            if (arrives(a, b, s)) { bad = 1; break; }
        }
        c->wrong += bad;
    }
    return NULL;
}

int main(int argc, char **argv) {
    blocks = malloc((size_t)W * W * H);
    FILE *f = argc > 2 ? fopen(argv[1], "rb") : NULL;
    if (!f || fread(blocks, 1, (size_t)W * W * H, f) != (size_t)W * W * H) { fprintf(stderr, "usage: hidden grid.bin x,z,height ...\n"); return 1; }
    fclose(f);
    int rays = getenv("RAYS") ? atoi(getenv("RAYS")) : 400;
    for (int i = 0; i <= WEDGES; i++) { wedgeCos[i] = cos(2 * M_PI * i / WEDGES); wedgeSin[i] = sin(2 * M_PI * i / WEDGES); }
    scanSections();
    static const double margins[] = {0, 0.5, 1, 2};
    buildColumns();
    long wrong = 0;
    printf("%-14s %6s | %7s %8s | %7s %7s | %8s %6s\n", "camera", "margin", "hidden", "sections", "1 thr", "4 thr", "rays", "wrong");
    for (int m = 0; m < 4; m++) {
        double eps = margins[m];
        for (int n = 2; n < argc; n++) {
            int wx, wz, h, absolute = sscanf(argv[n], "%d,%d,@%d", &wx, &wz, &h) == 3;
            if (!absolute && sscanf(argv[n], "%d,%d,%d", &wx, &wz, &h) != 3) return 1;
            int x = wx + 512, z = wz + 512, y = H - 1;
            while (y > 0 && (AT(blocks, x, y, z) == 0 || AT(blocks, x, y, z) >= 3)) y--;
            double cam[3] = {x + 0.37, absolute ? h + 64.62 : y + 1 + h + 0.62, z + 0.53};
            walkSections(cam);
            static uint32_t seen[SN * SN], again[SN * SN];
            double one = 1e9, four = 1e9;
            for (int k = 0; k < 5; k++) { one = fmin(one, findSeen(cam, eps, 1, seen)); four = fmin(four, findSeen(cam, eps, 4, again)); }
            if (memcmp(seen, again, sizeof seen)) { printf("thread results differ\n"); return 1; }
            static int list[SECTIONS];
            int count = 0;
            double all = 0, hidden = 0;
            for (int s = 0; s < SECTIONS; s++) {
                if (!reached[s] || !faces[s] || hypot((s % SN) * 16 + 8 - cam[0], (s / SN % SN) * 16 + 8 - cam[2]) > 512) continue;
                all += faces[s];
                if (seen[s % (SN * SN)] >> (s / SN / SN) & 1) continue;
                hidden += faces[s];
                list[count++] = s;
            }
            pthread_t id[6];
            Check c[6];
            long cast = 0, bad = 0;
            for (int k = 0; k < 6; k++) {
                c[k] = (Check){cam, list, count, k, 6, rays, eps, 0, 0, 0x9E3779B97F4A7C15ull * (k + 1 + 7 * n + 99 * m)};
                pthread_create(&id[k], NULL, check, &c[k]);
            }
            for (int k = 0; k < 6; k++) { pthread_join(id[k], NULL); cast += c[k].cast; bad += c[k].wrong; }
            wrong += bad;
            printf("%-14s %6.1f | %6.1f%% %8d | %4.1f ms %4.1f ms | %7.1fM %6ld\n", argv[n], eps, 100 * hidden / all, count, one, four, cast / 1e6, bad);
            fflush(stdout);
        }
    }
    printf(wrong ? "FAILED: %ld hidden sections can be seen\n" : "ok: no hidden section can be seen\n", wrong);
    return wrong != 0;
}
