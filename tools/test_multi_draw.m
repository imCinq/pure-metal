// Check the actual batching loops without a GPU. A nil encoder discards draw calls.
// clang -fobjc-arc -O2 -Wall -Werror -framework Metal -framework MetalFX -framework QuartzCore
//   -framework Foundation -framework AppKit -framework IOSurface tools/test_multi_draw.m -o /tmp/pm-multi-draw
#include "../src/main/native/puremetal.m"
#include <assert.h>

int main(void) {
    PMDevice *d = calloc(1, sizeof(*d));
    assert(d);
    const int indexed[] = {0, 3, 0, 3, 3, 0};
    const int vertices[] = {0, 3, 3, 3};
    for (int instances = 1; instances <= 2; instances++) {
        int expected = instances == 1 ? 1 : 2;
        assert(pm_pass_multi_draw_indexed(d, 0, indexed, 2, instances, 7) == expected);
        assert(pm_pass_multi_draw(d, 0, vertices, 2, instances, 7) == expected);
    }
    const int partial[] = {0, 2, 2, 4};
    assert(pm_pass_multi_draw(d, 0, partial, 2, 1, 0) == 2);
    assert(pm_pass_multi_draw(d, 1, vertices, 2, 1, 0) == 2);
    const int firsts[] = {0, 3}, counts[] = {3, 3}, bases[] = {0, 0};
    const uint64_t offsets[] = {0, 6};
    d->indexType = MTLIndexTypeUInt16;
    assert(pm_pass_multi_draw_separate(d, 0, firsts, counts, 2) == 2);
    assert(pm_pass_multi_draw_indexed_separate(d, 0, offsets, counts, bases, 2) == 1);
    free(d);
    return 0;
}
