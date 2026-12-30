// SPDX-License-Identifier: GPL-2.0-or-later
// Eviction policy of the sampled texture cache (ps4_gnm_membudget.c) with a modelled clock.
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "ps4_gnm_membudget.h"

#define CHECK(c) do { if (!(c)) { fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #c); exit(1); } } while (0)
#define SEC 1000000000ull
#define MB (1ull << 20)

static ps4_texcache_item items[40000];

static ps4_texcache_policy policy(const char *tex_mb) {
    ps4_gpumem_policy gp;
    memset(&gp, 0, sizeof(gp));
    gp.budget = 10650 * MB;
    gp.mem_total = 16ull << 30;
    ps4_texcache_policy p;
    ps4_texcache_policy_init(&p, &gp, tex_mb, NULL);
    return p;
}

// n textures of `bytes`, the i-th last used i ms after second 1 in command buffer i.
static uint64_t fill(uint64_t n, uint64_t bytes) {
    for (uint64_t i = 0; i < n; ++i) items[i] = (ps4_texcache_item){SEC + i * 1000000ull, i, bytes, i};
    return n * bytes;
}

// Many small textures stay far below the byte budget: the count alone makes the oldest go.
static void count_over(void) {
    const ps4_texcache_policy p = policy(NULL);
    const uint64_t n = p.max_count + 1, total = fill(n, 16384);
    CHECK(total < p.budget);
    CHECK(!ps4_texcache_evict_due(&p, total, p.max_count, 0));
    CHECK(ps4_texcache_evict_due(&p, total, n, 0));
    uint64_t freed = 0;
    const uint64_t k = ps4_texcache_select(items, n, total, &p, 0, 100 * SEC, UINT64_MAX, &freed);
    CHECK(k > 0 && k <= 64 && freed == k * 16384);
    for (uint64_t i = 0; i < k; ++i) CHECK(items[i].id == i); // least recently used first
}

// A cache fed with new textures every frame stops growing, and everything recent stays.
static void steady_state(void) {
    const ps4_texcache_policy p = policy(NULL);
    uint64_t n = 0, peak = 0, next = 0;
    for (uint64_t frame = 0; frame < 18000; ++frame) { // 10 minutes at 30 FPS
        const uint64_t now = SEC + frame * 33333333ull;
        for (int i = 0; i < 4; ++i) items[n++] = (ps4_texcache_item){now, frame, 16384, next++};
        if (n > peak) peak = n;
        if (frame % 3 || !ps4_texcache_evict_due(&p, n * 16384, n, 0)) continue;
        uint64_t freed = 0;
        const uint64_t k = ps4_texcache_select(items, n, n * 16384, &p, 0, now, frame, &freed);
        for (uint64_t i = 0; i < k; ++i) CHECK(now - items[i].last_ns >= p.keep_ns);
        memmove(items, items + k, (n - k) * sizeof(*items));
        n -= k;
    }
    CHECK(peak <= p.max_count + 12);
    CHECK(n >= p.max_count / 10 * 9);
}

// Textures used recently, or by a command buffer still running, stay however many there are.
static void in_use(void) {
    const ps4_texcache_policy p = policy(NULL);
    const uint64_t n = p.max_count * 2, total = fill(n, 4096);
    uint64_t freed = 0;
    CHECK(ps4_texcache_select(items, n, total, &p, 0, SEC + n * 1000000ull, 9, &freed) == 10 && freed == 10 * 4096);
    fill(n, 4096);
    CHECK(ps4_texcache_select(items, n, total, &p, 0, SEC + p.keep_ns - 1, UINT64_MAX, &freed) == 0 && freed == 0);
}

// Over the byte budget only: evicts down to 90% of the bytes, as before the count limit.
static void bytes_over(void) {
    const ps4_texcache_policy p = policy("100");
    const uint64_t total = fill(101, MB);
    uint64_t freed = 0;
    CHECK(p.budget == 100 * MB);
    CHECK(ps4_texcache_select(items, 101, total, &p, 0, 100 * SEC, UINT64_MAX, &freed) == 11 && freed == 11 * MB);
}

// "0" turns both limits off; pressure on GPU memory still evicts.
static void unlimited(void) {
    const ps4_texcache_policy p = policy("0");
    const uint64_t n = 20000, total = fill(n, 16384);
    CHECK(!ps4_texcache_evict_due(&p, total, n, 0));
    CHECK(ps4_texcache_evict_due(&p, total, n, 1));
}

int main(int argc, char **argv) {
    static const struct { const char *name; void (*fn)(void); } cases[] = {
        {"count-over", count_over}, {"steady-state", steady_state}, {"in-use", in_use},
        {"bytes-over", bytes_over}, {"unlimited", unlimited},
    };
    for (size_t i = 0; argc == 2 && i < sizeof(cases) / sizeof(*cases); ++i)
        if (!strcmp(argv[1], cases[i].name)) {
            cases[i].fn();
            printf("PASS %s\n", cases[i].name);
            return 0;
        }
    fprintf(stderr, "unknown case\n");
    return 2;
}
