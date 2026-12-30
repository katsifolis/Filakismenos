// Kept offsets of an indirect draw against the CPU's writes to its record, a blank flip against the command
// buffer before it, and kept offsets of a GPU that was given up. kept_order fence|write|flip|lost; plain: the same for
// an indirect draw without kept offsets (known to fail, as before them)
#import <Metal/Metal.h>
#include "ps4_gnm_draw.h"
#include "ps4_gnm_metal.h"
#include "ps4_videoout.h"
#include "recomp_runtime.h"
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <unistd.h>
extern "C" int32_t ps4_videoout_submit_flip(GuestContext*, int32_t, int32_t, uint32_t, int64_t, int);
static GuestContext* ctx;
static int bad = 0;
static uint32_t* At(uint64_t a) { return (uint32_t*)(ctx->mem_base + a); }
static void Check(bool ok, const char* m) { if (!ok) { printf("FAIL: %s\n", m); fflush(stdout); usleep(100000); _exit(1); } }
static void Submit(uint64_t cb, uint32_t dw) {
    const uint32_t s = dw * 4;
    ps4_gnm_metal_process_command_buffers(ctx, 1, &cb, &s, nullptr, nullptr);
}
static void Run(const char* what) {
    @autoreleasepool {
        ctx = recomp_init_runtime(0x20000000, nullptr, 0, "kept_order");
        Check(ctx && ps4draw::Init(ctx) && ps4_gnm_metal_init(ctx) == 0, "init");
        const uint64_t mem = recomp_vm_alloc(ctx, 0x40000);
        memset(At(mem), 0, 0x40000);
        id<MTLSharedEvent> gate = [MTLCreateSystemDefaultDevice() newSharedEvent];
        const uint64_t shader = mem + 0x1000, indices = mem + 0x2000, staging = mem + 0x4000, args = mem + 0x8000,
                       out1 = mem + 0xc000, out2 = mem + 0x10000, cb = mem + 0x14000;
        const bool fence = !strcmp(what, "fence"), plain = !strcmp(what, "plain"), write = plain || !strcmp(what, "write");
        if (!strcmp(what, "flip")) {
            const int32_t h = sceVideoOutOpen(0, 0, 0, nullptr);
            Check(h > 0, "VideoOut handle");
            OrbisVideoOutFlipStatus st = {};
            for (uint32_t f = 1; f <= 5; ++f) {
                ps4draw::DebugGpuWait((__bridge void*)gate, f);
                uint32_t p[] = {0xc0055000, 2u << 29, 0x01010101u * f, 0, (uint32_t)out1, 0, 64};
                memcpy(At(cb), p, sizeof(p));
                Submit(cb, 7);
                std::thread([&] { ps4_videoout_submit_flip(ctx, h, -1, 1, f, 1); }).detach();
                usleep(100000);
                sceVideoOutGetFlipStatus(h, &st);
                const bool early = st.num >= f;
                gate.signaledValue = f;
                for (int i = 0; i < 2000 && st.num < f; ++i) { usleep(1000); sceVideoOutGetFlipStatus(h, &st); }
                if (early || st.num != f || st.flipArg != f || At(out1)[0] != 0x01010101u * f) { ++bad; printf("flip %u: early %d, count %llu\n", f, early, (unsigned long long)st.num); }
            }
        } else {
            uint32_t vs[24] = {0xbeeb03ff, 6, 0x7e000200, 0x7e020201, 0x7e040280, 0x7e0602f2, 0xe0700000, 0x80010000,
                               0xe0700004, 0x80010100, 0xf80008cf, 0x03020202, 0xbf810000, 0xbf800000};
            memcpy(vs + 14, "OrbShdr\x01", 8);
            vs[16] = 56 << 8; vs[18] = 0x123499;
            memcpy(At(shader), vs, sizeof(vs));
            const uint16_t ib[] = {0, 1, 2};
            memcpy(At(indices), ib, sizeof(ib));
            const uint32_t before = ps4draw::GetEncodeCounts().indirect_sgprs;
            for (uint32_t f = 1; f <= 8; ++f) {
                const uint32_t v0 = 7 + f, v1 = 100 + f;
                const uint32_t rec[] = {3, 1, 0, fence ? 1u : v0, v1};
                memcpy(At(staging), rec, sizeof(rec));
                memset(At(out1), 0, 16);
                memset(At(out2), 0, 16);
                if (strcmp(what, "lost")) ps4draw::DebugGpuWait((__bridge void*)gate, f);
                else Check(ps4_gnm_metal_debug_stall_gpu() == 0, "stall");
                uint32_t* p = At(cb);
                uint32_t n = 0;
                const auto put = [&](std::initializer_list<uint32_t> w) { for (uint32_t x : w) p[n++] = x; };
                if (write) memcpy(At(args), rec, sizeof(rec)); // there already: nothing else holds the WRITE_DATA back
                else put({0xc0055000, 0, (uint32_t)staging, 0, (uint32_t)args, 0, 20});
                if (fence) put({0xc0044700, 0x14, (uint32_t)args + 12, 1u << 29, v0, 0,
                                0xc0053c00, 3 | (1 << 4), (uint32_t)args + 12, 0, v0, 0xffffffff, 10});
                put({0xc0017900, 0x242, 4, 0xc0047600, 0x48, (uint32_t)(shader >> 8), 0, 1, 16,
                     0xc0047600, 0x50, (uint32_t)out1, 0, 4096, 4 | (5 << 3) | (6 << 6) | (7 << 9) | (4 << 12) | (4 << 15),
                     0xc0012600, (uint32_t)indices, 0, 0xc0001300, 3, 0xc0021100, 1, (uint32_t)args, 0,
                     0xc0032500, 0, 0x4c, 0x4d, 0});
                if (plain) put({0xc0027600, 0x4c, 0, 0}); // no kept offsets: only the draw reads the record
                if (write) put({0xc0043700, 5u << 8, (uint32_t)args + 12, 0, 0x7001, 0x7002});
                if (strcmp(what, "lost")) put({0xc0027600, 0x50, (uint32_t)out2, 0, 0xc0012d00, 3, 2});
                std::thread open([&] { usleep(60000); if (strcmp(what, "lost")) gate.signaledValue = f; });
                Submit(cb, n);
                open.join();
                ps4_gnm_metal_wait_gpu_idle();
                if (!strcmp(what, "lost")) {
                    uint32_t v[2] = {};
                    Check(ps4draw::GetEncodeCounts().indirect_sgprs == before + 1, "kept draw");
                    Check(!ps4draw::ReadKeptOffsets(1, v), "a copy the GPU never made is not used");
                    break;
                }
                if (At(out1)[0] != v0 || At(out1)[1] != v1) ++bad, printf("%u: draw used %u %u, not %u %u\n", f, At(out1)[0], At(out1)[1], v0, v1);
                if (!plain && (At(out2)[0] != v0 || At(out2)[1] != v1)) ++bad, printf("%u: registers held %u %u, not %u %u\n", f, At(out2)[0], At(out2)[1], v0, v1);
            }
            if (strcmp(what, "lost")) Check(ps4draw::GetEncodeCounts().indirect_sgprs == before + 8, "the draws kept their offsets");
        }
        printf("%s kept_order %s\n", bad ? "FAIL" : "PASS", what);
        fflush(stdout);
        usleep(100000);
        _exit(bad != 0);
    }
}
int main(int argc, char** argv) {
    std::thread(Run, argc > 1 ? argv[1] : "fence").detach();
    ps4_host_run_main_loop();
}
