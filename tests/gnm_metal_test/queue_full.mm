// More work than the encoder queue holds (16384 jobs), with labels that a WRITE_DATA overwrites: the fence
// actions queue jobs themselves while the encoder needs their lock.
#import <Metal/Metal.h>
#include "ps4_gnm_draw.h"
#include "ps4_gnm_metal.h"
#include "recomp_runtime.h"
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <unistd.h>
static double Now() { return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now().time_since_epoch()).count(); }
static void Run(int frames) {
    @autoreleasepool {
        GuestContext* ctx = recomp_init_runtime(0x20000000, nullptr, 0, "queue_full");
        if (!ctx || !ps4draw::Init(ctx) || ps4_gnm_metal_init(ctx) != 0) { printf("FAIL: init\n"); _exit(1); }
        constexpr uint32_t kSlots = 16, kFills = 3000, kSlotBytes = 0x20000;
        const uint64_t mem = recomp_vm_alloc(ctx, kSlots * kSlotBytes + 0x40000);
        const auto at = [&](uint64_t a) { return (uint32_t*)(ctx->mem_base + a); };
        const uint64_t scratch = mem + kSlots * kSlotBytes, label = scratch + 0x30000, twice = label + 0x1000;
        memset(at(mem), 0, kSlots * kSlotBytes + 0x40000);
        std::atomic<int> f{0};
        std::thread([&] { // no progress for 10 s: hung
            for (uint32_t last = ~0u;;) {
                sleep(10);
                const uint32_t v = __atomic_load_n(at(label), __ATOMIC_ACQUIRE);
                if (v == last) { printf("FAIL: hung at frame %d, label %u\n", f.load(), v); fflush(stdout); usleep(100000); _exit(1); }
                last = v;
            }
        }).detach();
        const auto wait = [&](uint32_t v) { while ((int32_t)(__atomic_load_n(at(label), __ATOMIC_ACQUIRE) - v) < 0) usleep(50); };
        for (; f < frames; ++f) {
            if (f >= (int)kSlots) wait(f - kSlots + 1);
            const uint64_t cb = mem + (f % kSlots) * kSlotBytes;
            uint32_t* p = at(cb);
            uint32_t n = 0, pair = 0;
            for (uint32_t i = 0; i < kFills; ++i) {
                const uint32_t dst = (uint32_t)scratch + (i % 0x1000) * 32;
                for (uint32_t w : {0xc0055000u, 2u << 29, 0x01010101u * (i & 255), 0u, dst, 0u, 32u}) p[n++] = w;
                if (i % 50 == 0) {
                    const uint32_t l = (uint32_t)twice + 8 * pair++;
                    for (uint32_t w : {0xc0044700u, 0x14u, l, 1u << 29, 2u * f + 1, 0u}) p[n++] = w;
                    for (uint32_t w : {0xc0033700u, 5u << 8, l, 0u, 2u * f + 2}) p[n++] = w;
                }
            }
            for (uint32_t w : {0xc0044700u, 0x14u, (uint32_t)label, 1u << 29, (uint32_t)f + 1, 0u}) p[n++] = w;
            const uint32_t size = n * 4;
            if (size > kSlotBytes) { printf("FAIL: size\n"); _exit(1); }
            ps4_gnm_metal_process_command_buffers(ctx, 1, &cb, &size, nullptr, nullptr);
        }
        wait(frames);
        ps4_gnm_metal_wait_gpu_idle();
        for (uint32_t k = 0; k < kFills / 50; ++k)
            if (*at(twice + 8 * k) != 2u * frames) { printf("FAIL: value %u holds %u, not %u\n", k, *at(twice + 8 * k), 2u * frames); fflush(stdout); usleep(100000); _exit(1); }
        printf("PASS queue_full: %d frames\n", frames);
        fflush(stdout);
        usleep(100000);
        _exit(0);
    }
}
int main(int argc, char** argv) {
    std::thread(Run, argc > 1 ? atoi(argv[1]) : 300).detach();
    ps4_host_run_main_loop();
}
