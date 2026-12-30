// Host test for the shader loop budget (ps4_gnm_loop_budget.h): the rewritten MSL compiles,
// leaves its loops when the budget is used up, logs it, and leaves short loops alone. The loops
// of the test shader also end by themselves, so a broken budget cannot hang the GPU. Run by
// TestMetalShaderLoopBudget (pkg/runtime).

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <assert.h>
#include <stdio.h>
#include <string.h>

#include "ps4_gnm_loop_budget.h"

static const char* kSource = R"(#include <metal_stdlib>
using namespace metal;

kernel void main0(device uint* out [[buffer(0)]], uint3 id [[thread_position_in_threadgroup]])
{
    uint b = 0u;
    while (b < 5u)
    {
        b++;
    }
    uint c = 0u;
    do
    {
        c++;
    } while (c < 7u);
    uint a = 0u;
    for (;;)
    {
        if (a >= 100000u)
        {
            break;
        }
        a++;
    }
    uint e = 0u;
    for (;;)
    {
        e++;
        if (e < 100000u)
        {
            continue;
        }
        break;
    }
    uint d = 0u;
    for (uint i = 0u; i < 3000u; i++)
    {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        d++;
    }
    uint f = 0u;
    for (;;)
    {
        switch (f)
        {
            case 100000u:
            {
                break;
            }
            default:
            {
                f++;
                continue;
            }
        }
        break;
    }
    uint g = 0u;
    for (;;)
    {
        for (uint k = 0u; k < 3u; k++)
        {
            g++;
        }
        break;
    }
    if (id.x == 0u)
    {
        out[0] = a;
        out[1] = b;
        out[2] = c;
        out[3] = d;
        out[4] = e;
        out[5] = f;
        out[6] = g;
    }
}
)";

// Loops as SPIRV-Cross writes the recompiler's. The first two count to a limit from a buffer and get
// their budget in the exit test; the second keeps the check at its `continue` that does not count. The
// others must keep all checks: one counts in steps of two, one runs inside another loop.
static const char* kCounted = R"(#include <metal_stdlib>
using namespace metal;

kernel void main0(device uint* out [[buffer(0)]], constant uint* limit [[buffer(1)]], uint id [[thread_position_in_grid]])
{
    uint _20 = 0u;
    uint _21;
    uint _23;
    uint _10 = 0u;
    for (;;)
    {
        if (!(_10 < limit[id]))
        {
            _23 = _20;
            break;
        }
        else
        {
            _21 = _10 + 1u;
            if ((_10 & 3u) == 1u)
            {
                _10 = _21;
                continue;
            }
            uint _22 = _20 + (_10 ^ id);
            _20 = _22;
            _10 = _21;
            continue;
        }
    }
    out[id * 4u] = _23;
    uint _31;
    uint _33 = 0u;
    uint _30 = 0u;
    for (;;)
    {
        if (!(_30 < limit[id]))
        {
            break;
        }
        _33++;
        if (_33 > 70000u)
        {
            break;
        }
        _31 = _30 + 1u;
        if (_30 == 5u)
        {
            continue;
        }
        _30 = _31;
        continue;
    }
    out[id * 4u + 1u] = _33;
    uint _41;
    uint _40 = 0u;
    for (;;)
    {
        if (!(_40 < limit[id]))
        {
            break;
        }
        _41 = _40 + 2u;
        _40 = _41;
        continue;
    }
    out[id * 4u + 2u] = _40;
    uint _53 = 0u;
    for (uint i = 0u; i < 3u; i++)
    {
        uint _51;
        uint _50 = 0u;
        for (;;)
        {
            if (!(_50 < min(limit[id], 4u)))
            {
                break;
            }
            _53++;
            _51 = _50 + 1u;
            _50 = _51;
            continue;
        }
    }
    out[id * 4u + 3u] = _53;
}
)";

// The counting loop gives what it gives without a budget, up to the budget, and stops there.
static void CountedLoops(id<MTLDevice> dev) {
    const std::string msl = ps4gnm::AddLoopBudget(kCounted, 1000u, false, 0);
    const auto count = [&](const char* what) {
        size_t n = 0;
        for (size_t p = 0; (p = msl.find(what, p)) != std::string::npos; ++p) ++n;
        return n;
    };
    assert(count("if (!(_10 < min(uint(limit[id]), 1000u)))") == 1 && count("if (!(_30 < min(uint(limit[id]), 1000u)))") == 1);
    assert(count("min(uint(") == 2);
    const size_t stuck = msl.find("if (_30 == 5u)");
    const std::string kept = msl.substr(stuck, msl.find("continue;", stuck) - stuck); // up to the `continue` that does not count
    assert(kept.find("if (ps4LoopBudget <= 1u)") != std::string::npos);
    assert(ps4gnm::AddLoopBudget(kCounted, 1000u, true, 0).find("min(uint(") == std::string::npos); // to be named in the log
    const uint32_t limits[8] = {0, 1, 2, 3, 6, 700, 1000, 0xffffffffu};
    uint32_t got[2][32];
    for (int budget = 0; budget < 2; ++budget) {
        // without the budget: the limits it would not reach
        uint32_t lim[8];
        for (int i = 0; i < 8; ++i) lim[i] = budget || limits[i] <= 1000 ? limits[i] : 1000;
        NSError* e = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:@(budget ? msl.c_str() : kCounted) options:nil error:&e];
        if (!lib) fprintf(stderr, "%s\n%s\n", e.localizedDescription.UTF8String, msl.c_str());
        assert(lib);
        id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"main0"] error:&e];
        assert(pso);
        id<MTLBuffer> out = [dev newBufferWithLength:sizeof(got[0]) options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setComputePipelineState:pso];
        [enc setBuffer:out offset:0 atIndex:0];
        [enc setBytes:lim length:sizeof(lim) atIndex:1];
        [enc dispatchThreads:MTLSizeMake(8, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted);
        memcpy(got[budget], out.contents, sizeof(got[0]));
    }
    for (int i = 0; i < 8; ++i) {
        printf("limit %u: counted %u (no budget %u), others %u %u %u\n", limits[i], got[1][i * 4], got[0][i * 4], got[1][i * 4 + 1],
               got[1][i * 4 + 2], got[1][i * 4 + 3]);
        assert(got[0][i * 4] == got[1][i * 4]);
        if (limits[i] > 5) assert(got[1][i * 4 + 1] > 5 && got[1][i * 4 + 1] <= 1006); // stuck at 5: left by the budget
    }
}

int main() {
    @autoreleasepool {
        CountedLoops(MTLCreateSystemDefaultDevice());
        if (@available(macOS 15.0, *)) {
            id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
            assert(dev);
            NSError* e = nil;
            MTLLogStateDescriptor* ld = [MTLLogStateDescriptor new];
            ld.bufferSize = 4096;
            // a virtual GPU has no shader logs: the loops are cut off there all the same
            id<MTLLogState> logs = [dev newLogStateWithDescriptor:ld error:&e];
            if (!logs) printf("no shader log: %s\n", e.localizedDescription.UTF8String);
            const std::string msl = ps4gnm::AddLoopBudget(kSource, 1000u, logs != nil, 0x1234u);
            assert(ps4gnm::AddLoopBudget(kSource, 0u, true, 0) == kSource);

            MTLCompileOptions* opt = [MTLCompileOptions new];
            opt.enableLogging = logs != nil;
            id<MTLLibrary> lib = [dev newLibraryWithSource:@(msl.c_str()) options:opt error:&e];
            if (!lib) fprintf(stderr, "%s\n%s\n", e.localizedDescription.UTF8String, msl.c_str());
            assert(lib);
            id<MTLComputePipelineState> pso =
                [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"main0"] error:&e];
            assert(pso);

            __block int exhausted = 0;
            [logs addLogHandler:^(NSString*, NSString*, MTLLogLevel, NSString* message) {
                if ([message containsString:@"shader loop budget exhausted (msl 0000000000001234 loop 2)"]) exhausted++;
            }];
            MTLCommandQueueDescriptor* qd = [MTLCommandQueueDescriptor new];
            if (logs) qd.logState = logs;
            id<MTLCommandQueue> queue = [dev newCommandQueueWithDescriptor:qd];

            id<MTLBuffer> out = [dev newBufferWithLength:28 options:MTLResourceStorageModeShared];
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
            [enc setComputePipelineState:pso];
            [enc setBuffer:out offset:0 atIndex:0];
            [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 1, 1)];
            [enc endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            assert(cb.status == MTLCommandBufferStatusCompleted);

            const uint32_t* r = (const uint32_t*)out.contents;
            printf("loops %u %u %u %u %u %u %u, %d log messages\n", r[0], r[1], r[2], r[3], r[4], r[5], r[6], exhausted);
            assert(r[0] == 988);  // cut off: the budget of 1000 minus the 12 iterations before it
            assert(r[1] == 5);    // short loops run to their end
            assert(r[2] == 7);
            assert(r[4] == 1);    // the budget is spent: one iteration, whose `continue` leaves the loop
            assert(r[5] == 0);    // a loop with a switch is left at its head
            assert(r[6] == 1);    // nested loops too
            assert(r[3] == 1000);  // barrier loops have a budget of their own
            assert(!logs || exhausted > 0);
            puts("[gnm-loop-budget-test] PASSED");
        } else {
            puts("[gnm-loop-budget-test] SKIPPED: needs macOS 15");
        }
    }
    return 0;
}
