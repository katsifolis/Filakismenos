// SPDX-License-Identifier: GPL-2.0-or-later
// Real runtime/PM4 ordering regression; run with scripts/test-gnm-fence-order.sh.
#import <Metal/Metal.h>
#include "recomp_runtime.h"
#include "ps4_gnm_draw.h"
#include "ps4_gnm_metal.h"
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
extern "C" uint64_t ps4_gnm_take_cp_cpu_ns(void);
static void Check(bool ok, const char* message) {
    if (!ok) { fprintf(stderr, "FAIL: %s\n", message); std::abort(); }
}
static void CheckIndirectOffsets(GuestContext* ctx, uint64_t base) {
    const uint32_t shader = base + 0x4000, indices = base + 0x5000, args = base + 0x6000;
    // Export s0, s1, 0, 1 as the position. No hardware vertex fetch or fragment shader.
    uint32_t vs[20] = {0xbeeb03ff, 4, 0x7e060200, 0x7e040201, 0x7e020280, 0x7e0002f2,
                       0xf80008cf, 0x00010203, 0xbf810000, 0xbf800000};
    memcpy(vs + 10, "OrbShdr\x01", 8);
    vs[12] = 40 << 8;
    vs[14] = 0x123456;
    memcpy(ctx->mem_base + shader, vs, sizeof(vs));
    const uint16_t ib[] = {0, 1, 2};
    const uint32_t rec[] = {3, 1, 0, 1, 2};
    memcpy(ctx->mem_base + indices, ib, sizeof(ib));
    memcpy(ctx->mem_base + indices + 256, rec, sizeof(rec));
    const uint32_t packets[] = {
        0xc0017900, 0x242, 4,                        // triangle list
        0xc0047600, 0x48, shader >> 8, 0, 1, 4,      // VS, two user SGPRs
        0xc0012600, indices, 0, 0xc0001300, 3,       // index base and size
        0xc0021100, 1, args, 0,                      // indirect base
        0xc0032500, 0, 0x4c, 0x4d, 0,               // indexed indirect
        0xc0027600, 0x4c, 0, 0,                     // overwrite both SGPRs
    };
    memcpy(ctx->mem_base + base, packets, sizeof(packets));
    for (bool overwrite : {true, false}) {
        Check(ps4draw::GpuDma(false, false, indices + 256, 0, false, args, sizeof(rec)), "GPU writes arguments");
        const auto before = ps4draw::GetEncodeCounts();
        const auto waits = ps4draw::GetGuestMemoryStats().waits;
        const auto fallbacks = ps4draw::IndirectFallbacks(ps4draw::IndirectFallback::UserSgpr);
        const uint32_t size = sizeof(packets) - (overwrite ? 0 : 16);
        Check(ps4_gnm_metal_process_command_buffers(ctx, 1, &base, &size, nullptr, nullptr) == 0, "indirect packets");
        const auto after = ps4draw::GetEncodeCounts();
        Check(after.indirect_sgprs == before.indirect_sgprs + overwrite, "GPU offset draw count");
        Check(ps4draw::IndirectFallbacks(ps4draw::IndirectFallback::UserSgpr) == fallbacks + !overwrite,
              "only live SGPRs require CPU fallback");
        // RunGfxQueue submits once at the end. A CPU read would submit the copy separately.
        Check(!overwrite || (after.committed == before.committed + 1 && ps4draw::GetGuestMemoryStats().waits == waits),
              "indirect draw drained the argument writer");
        Check(after.render_passes > before.render_passes && !ps4draw::SkippedCount(), "indirect draw encoded");
        ps4draw::Flush(true);
    }

    // Replace the SGPR overwrite with another draw from the same argument page.
    uint32_t next[] = {0xc0032500, 32, 0x4c, 0x4d, 0};
    const uint32_t prefix = sizeof(packets) - 4 * sizeof(uint32_t);
    const uint32_t size = prefix + sizeof(next);
    memcpy(ctx->mem_base + args + 32, rec, sizeof(rec));
    // The second draw replaces the SGPRs, unless it is predicated and may not run.
    for (bool predicated : {true, false}) {
        next[0] = 0xc0032500 | predicated;
        memcpy(ctx->mem_base + base + prefix, next, sizeof(next));
        const auto before = ps4draw::GetEncodeCounts();
        const auto fallbacks = ps4draw::IndirectFallbacks(ps4draw::IndirectFallback::UserSgpr);
        Check(ps4_gnm_metal_process_command_buffers(ctx, 1, &base, &size, nullptr, nullptr) == 0, "paired indirect draws");
        const auto after = ps4draw::GetEncodeCounts();
        Check(ps4draw::IndirectFallbacks(ps4draw::IndirectFallback::UserSgpr) == fallbacks + 1 + predicated && !ps4draw::SkippedCount(),
              "only draws with live SGPRs read them on the CPU");
        Check(after.indirect_sgprs == before.indirect_sgprs + !predicated, "the next draw replaces both SGPRs");
        Check(after.indirect_rechecks_saved == before.indirect_rechecks_saved + (predicated && !getenv("PS4_GNM_SYNC_ENCODE")),
              "second read can overlap async encoding");
        ps4draw::Flush(true);
    }
}

static void CheckAsyncCompute(GuestContext* ctx, uint64_t base, id<MTLSharedEvent> gate) {
    using namespace ps4draw;
    Check(AsyncComputeOn(), "second queue enabled");
    const uint32_t src = base, dst = base + 4096, result = base + 8192, code = base + 12288;
    // One lane stores its local ID to the buffer in s[0:3].
    uint32_t cs[16] = {0xbeeb03ff, 2, 0x7e020280, 0xe0701000, 0x80000001, 0xbf810000};
    memcpy(cs + 6, "OrbShdr\x01", 8);
    cs[8] = 24 << 8;
    cs[10] = 0x1234;
    memcpy(ctx->mem_base + code, cs, sizeof(cs));
    static uint32_t regs[0x10000];
    regs[0x2e07] = regs[0x2e08] = regs[0x2e09] = 1;
    regs[0x2e0c] = code >> 8;
    regs[0x2e12] = 1;
    regs[0x2e13] = 4 << 1;
    regs[0x2e40] = result;
    regs[0x2e42] = 4096;
    regs[0x2e43] = 4 | (5 << 3) | (6 << 6) | (7 << 9) | (4 << 12) | (4 << 15);
    memset(ctx->mem_base + result, 0xff, 4096);
    const auto before = GetAsyncComputeCounts();
    DebugGpuWait((__bridge void*)gate, 1);
    Check(GpuDma(false, true, 0, 0x52525252, false, src, 4096), "graphics producer");
    std::atomic<bool> produced{false}, later{false};
    AfterGpu([&] { produced = true; }, kQueueGfx);
    JoinQueues(kQueueCompute);
    Flush(false);
    // Later graphics must not delay the compute consumer of the first submission.
    DebugGpuWait((__bridge void*)gate, 2);
    AfterGpu([&] { later = true; }, kQueueGfx);
    std::atomic<bool> done{false};
    Check(GpuDma(false, false, src, 0, false, dst, 4096, kQueueCompute), "compute copy");
    Dispatch(ctx, regs, 1, 1, 1, 0, "asc", kQueueCompute);
    AfterGpu([&] {
        Check(produced && !later, "only the producer label is ready");
        done = true;
    }, kQueueCompute);
    FlushCompute();
    GetEncodeCounts();
    const auto after = GetAsyncComputeCounts();
    Check(after.eligible == before.eligible + 2 && !SkippedCount(), "copy and dispatch on second queue");
    Check(after.cross_waits == before.cross_waits + 1 && !done, "one GPU wait for producer");
    gate.signaledValue = 1;
    const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
    while (!done && std::chrono::steady_clock::now() < deadline) std::this_thread::yield();
    const bool overlapped = done;
    gate.signaledValue = 2;
    Flush(true);
    Check(overlapped, "compute finished while later graphics was blocked");
    Check(later, "later graphics completed after release");
    Check(!memcmp(ctx->mem_base + src, ctx->mem_base + dst, 4096) && ctx->mem_base[src] == 0x52, "copy saw producer");
    Check(*(uint32_t*)(ctx->mem_base + result) == 0, "compute shader wrote result");

    DebugGpuWaitQueue((__bridge void*)gate, 3, kQueueCompute);
    Check(GpuDma(false, true, 0, 0x37373737, false, src, 4096, kQueueCompute), "compute producer");
    JoinQueues(kQueueGfx);
    Check(GpuDma(false, false, src, 0, false, dst, 4096), "graphics consumer");
    Flush(false);
    GetEncodeCounts();
    Check(GetAsyncComputeCounts().cross_waits == after.cross_waits + 1, "graphics waits for compute");
    gate.signaledValue = 3;
    Flush(true);
    Check(ctx->mem_base[dst] == 0x37, "graphics read compute output");

    JoinQueues(kQueueCompute, true);
    JoinQueues(kQueueCompute);
    Check(GpuDma(false, true, 0, 0, false, src, 4096, kQueueCompute), "unknown producer fallback");
    FlushCompute();
    Flush(true);
    Check(GetAsyncComputeCounts().joined == after.joined + 1, "known wait cannot cancel unknown dependency");

    // Load texel (0,0) from s[0:7] and store its red channel to s[8:11].
    const uint32_t image = base - 16384;
    uint32_t load[20] = {0xbeeb03ff, 4, 0x7e020280, 0xf0000100, 0, 0xbf8c0f70,
                         0xe0701000, 0x80020001, 0xbf810000, 0xbf800000};
    memcpy(load + 10, "OrbShdr\x01", 8);
    load[12] = 40 << 8;
    load[14] = 0x1235;
    memcpy(ctx->mem_base + code + 256, load, sizeof(load));
    regs[0x2e0c] = (code + 256) >> 8;
    regs[0x2e13] = 12 << 1;
    memcpy(regs + 0x2e48, regs + 0x2e40, 16);
    regs[0x2e40] = image >> 8;
    regs[0x2e41] = 10 << 20;
    regs[0x2e42] = 3 | (3 << 14);
    regs[0x2e43] = 4 | (5 << 3) | (6 << 6) | (7 << 9) | (13 << 20) | (9u << 28);
    regs[0x2e44] = 7 << 13;
    memset(ctx->mem_base + image, 0xff, 16384);
    memset(ctx->mem_base + result, 0xaa, 8);
    const auto start = GetAsyncComputeCounts();
    DebugGpuWaitQueue((__bridge void*)gate, 4, kQueueCompute);
    Dispatch(ctx, regs, 1, 1, 1, 0, "asc", kQueueCompute);
    GetEncodeCounts();
    memset(ctx->mem_base + image, 0, 16384);
    NotifyGuestWrite(image, 16384, false, 0);
    regs[0x2e48] += 4;
    Dispatch(ctx, regs, 1, 1, 1, 0, "asc", kQueueCompute);
    FlushCompute();
    GetEncodeCounts();
    gate.signaledValue = 4;
    Flush(true);
    Check(GetAsyncComputeCounts().eligible == start.eligible + 2 && !SkippedCount(), "async sampled dispatches");
    const auto* pixels = (const float*)(ctx->mem_base + result);
    Check(pixels[0] == 1.f && pixels[1] == 0.f, "in-flight texture survives guest refresh");
    Check(GpuDma(false, true, 0, 0xffffffff, false, image, 16384), "pending texture producer");
    regs[0x2e48] += 4;
    Dispatch(ctx, regs, 1, 1, 1, 0, "asc", kQueueCompute);
    FlushCompute();
    Flush(true);
    Check(GetAsyncComputeCounts().joined == start.joined + 1 && pixels[2] == 1.f,
          "GPU-written image stays on Main and sees the fill");
    printf("PASS asynchronous compute dependency and overlap\n");
}

int main(int argc, char** argv) {
    if (argc != 3) return 2;
    @autoreleasepool {
        const unsigned op = (unsigned)strtoul(argv[1], nullptr, 16), bits = atoi(argv[2]);
        if (bits != 32 && bits != 64) return 2;
        if (op == 0x47 && bits == 32) setenv("PS4_GNM_SYNC_COMPILE", "1", 1);
        GuestContext* ctx = recomp_init_runtime(0x20000000, nullptr, 0, "fence_order");
        Check(ctx && ps4draw::Init(ctx), "real runtime and Metal backend initialized");
        Check(ps4_gnm_metal_init(ctx) == 0, "command processor initialized");
        const uint64_t memory = recomp_vm_alloc(ctx, 0x10000);
        Check(memory != 0, "guest allocation available");
        const uint64_t label = memory + 4096, destination = memory + 8192;
        memset(ctx->mem_base + label, 0, 16);
        memset(ctx->mem_base + destination, 0, 4096);
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        id<MTLSharedEvent> gate = [device newSharedEvent];
        Check(gate != nil, "GPU gate created");
        if (op == 0x47 && bits == 32 && getenv("PS4_GNM_ASYNC_COMPUTE") && !strcmp(getenv("PS4_GNM_ASYNC_COMPUTE"), "1"))
            CheckAsyncCompute(ctx, memory + 0xc000, [device newSharedEvent]);
        ps4draw::DebugGpuWait((__bridge void*)gate, 1);
        const uint64_t boundary = (memory + 0xbfff) & ~uint64_t{0x3fff};
        Check(ps4draw::GpuDma(false, true, 0, 0, false, boundary, 256), "fill on following page");
        Check(!ps4draw::IndirectArgsNeedSync(boundary - 16, false), "record ends on page boundary");
        Check(ps4draw::IndirectArgsNeedSync(boundary - 16, true), "indexed record crosses into pending fill");
        Check(!ps4draw::IndirectArgsNeedSync(destination, true), "record ready before GPU fill");
        Check(ps4draw::GpuDma(false, true, 0, 0x5a5a5a5a, false, destination, 4096), "real GPU fill queued");
        Check(ps4draw::IndirectArgsNeedSync(destination, true), "queued GPU fill invalidates earlier check");
        Check(!ps4draw::IndirectArgsNeedSync(destination - 16, false), "adjacent indirect record is ready");
        Check(ps4draw::IndirectArgsNeedSync(destination - 16, true), "indexed record overlaps GPU fill");
        uint32_t* packet = (uint32_t*)(ctx->mem_base + memory);
        const uint32_t lo = 0x12345678, hi = 0x9abcdef0;
        unsigned payload;
        if (op == 0x47) {
            payload = 5;
            packet[1] = 0x14; packet[2] = (uint32_t)label;
            packet[3] = (uint32_t)(label >> 32) | ((bits == 64 ? 2u : 1u) << 29);
            packet[4] = lo; packet[5] = hi;
        } else if (op == 0x49) {
            payload = 6;
            packet[1] = 0x14; packet[2] = (bits == 64 ? 2u : 1u) << 29;
            packet[3] = (uint32_t)label; packet[4] = (uint32_t)(label >> 32);
            packet[5] = lo; packet[6] = hi;
        } else if (op == 0x48) {
            payload = bits == 64 ? 5 : 4;
            packet[1] = 0x2f; packet[2] = (uint32_t)label;
            packet[3] = (uint32_t)(label >> 32) | (2u << 29);
            packet[4] = lo; packet[5] = hi;
        } else return 2;
        packet[0] = 0xc0000000u | ((payload - 1) << 16) | (op << 8);
        const uint32_t size = (payload + 1) * 4;
        Check(ps4_gnm_metal_process_command_buffers(ctx, 1, &memory, &size, nullptr, nullptr) == 0,
              "PM4 completion packet processed");
        Check(ps4_gnm_take_cp_cpu_ns() > 0 && ps4_gnm_take_cp_cpu_ns() == 0, "CP thread time recorded and reset");
        ps4draw::Flush(false);
        Check(ps4draw::IndirectArgsNeedSync(label, false), "pending completion can write indirect arguments");
        Check(!ps4draw::IndirectArgsNeedSync(label + 8, true), "unrelated completion does not block arguments");
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
        Check(__atomic_load_n((uint64_t*)(ctx->mem_base + label), __ATOMIC_ACQUIRE) == 0,
              "completion label remains hidden while preceding GPU work is gated");
        Check(*(uint32_t*)(ctx->mem_base + destination) == 0, "GPU work has not bypassed the gate");
        std::atomic<bool> running{false}, release{false};
        ps4draw::AfterGpu([&] {
            running = true;
            while (!release) std::this_thread::yield();
        });
        Check(ps4draw::IndirectArgsNeedSync(label + 8, true), "unknown callback may write any record");
        gate.signaledValue = 1;
        const auto limit = std::chrono::steady_clock::now() + std::chrono::seconds(2);
        while (!running && std::chrono::steady_clock::now() < limit) std::this_thread::yield();
        Check(running && ps4draw::IndirectArgsNeedSync(label, false), "callback still running after GPU completion");
        release = true;
        ps4draw::Flush(true);
        Check(!ps4draw::IndirectArgsNeedSync(destination, true), "completed fill no longer blocks arguments");
        const uint64_t expected = lo | (bits == 64 ? (uint64_t)hi << 32 : 0);
        const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(2);
        while (__atomic_load_n((uint64_t*)(ctx->mem_base + label), __ATOMIC_ACQUIRE) != expected &&
               std::chrono::steady_clock::now() < deadline) std::this_thread::yield();
        Check(__atomic_load_n((uint64_t*)(ctx->mem_base + label), __ATOMIC_ACQUIRE) == expected,
              "completion label published after GPU completion");
        for (unsigned i = 0; i < 4096; ++i)
            Check(ctx->mem_base[destination + i] == 0x5a, "GPU fill visible before completion label");
        if (getenv("PS4_GNM_METAL") && !strcmp(getenv("PS4_GNM_METAL"), "4")) {
            const uint64_t later = destination + 4096;
            ps4draw::DebugGpuWait((__bridge void*)gate, 2);
            Check(ps4draw::GpuDma(false, true, 0, 0x11111111, false, destination, 20), "record fill queued");
            Check(ps4draw::IndirectArgsNeedSync(destination, true, true), "unsubmitted writer needs a drain");
            ps4draw::Flush(false);
            ps4draw::DebugGpuWait((__bridge void*)gate, 3);
            Check(ps4draw::GpuDma(false, true, 0, 0x22222222, false, later, 20), "later fill queued");
            ps4draw::Flush(false);
            Check(ps4draw::IndirectArgsNeedSync(destination, true), "record writer still gated");
            std::thread signal([gate] {
                std::this_thread::sleep_for(std::chrono::milliseconds(10));
                gate.signaledValue = 2;
            });
            Check(!ps4draw::IndirectArgsNeedSync(destination, true, true), "waited only for the record writer");
            signal.join();
            Check(*(uint32_t*)(ctx->mem_base + destination) == 0x11111111, "record visible on return");
            Check(ps4draw::IndirectArgsNeedSync(later, true), "later submission still gated");
            gate.signaledValue = 3;
            ps4draw::Flush(true);
            Check(*(uint32_t*)(ctx->mem_base + later) == 0x22222222, "later fill completed");
            const auto before = ps4draw::GetEncodeCounts();
            Check(ps4draw::GpuDma(false, true, 0, 0x12345678, false, destination, 4096), "pattern fill");
            ps4draw::ComputeBarrier(ps4draw::kQueueGfx);
            Check(ps4draw::GpuDma(false, false, destination, 0, false, later, 4096), "copy after fill");
            Check(ps4draw::GpuDma(false, true, 0, 0x33333333, false, destination, 4096), "overwrite source");
            Check(ps4draw::GpuDma(false, false, later, 0, false, destination, 2048), "partial overwrite");
            ps4draw::Flush(true);
            for (unsigned i = 0; i < 1024; ++i) {
                Check(((uint32_t*)(ctx->mem_base + later))[i] == 0x12345678, "copy before source overwrite");
                Check(((uint32_t*)(ctx->mem_base + destination))[i] == (i < 512 ? 0x12345678 : 0x33333333),
                      "dependent DMA writes ordered");
            }
            const auto after = ps4draw::GetEncodeCounts();
            Check(after.compute_encoders == before.compute_encoders + 1, "dependent DMA shares one compute encoder");
            Check(after.compute_barriers == before.compute_barriers + 3, "one barrier between each DMA pair");
        }
        if (op == 0x47 && bits == 32) CheckIndirectOffsets(ctx, memory);
        printf("PASS packet=%02x bits=%u GPU fill and completion order\n", op, bits);
        // Backend teardown precedes guest-memory teardown at normal process exit.
    }
}
