// SPDX-License-Identifier: GPL-2.0-or-later
// The index of a shared memory access with a constant offset: added after the shift where base + offset cannot wrap,
// before it where it can. And the clamp modifier: Metal's precise::clamp, 0 for NaN. Run by TestGcnSharedIndex.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <math.h>
#include <stdio.h>
#include <string.h>

#include "gcn_recompiler.h"
#include "ps4_gnm_loop_budget.h"

static uint32_t kCode[] = {
    0xBEFC03C1u,              // s_mov_b32 m0, -1
    0x34020082u,              // v_lshlrev_b32 v1, 2, v0 (the lane)
    0xD8340000u, 0x00000101u, // ds_write_b32 v1, v1
    0xD8340100u, 0x00000001u, // ds_write_b32 v1, v0 offset:256
    0xD8D80100u, 0x02000001u, // ds_read_b32 v2, v1 offset:256
    0xE0301C00u, 0x80000301u, // buffer_load_dword v3, v1, s[0:3], 0 offen offset:3072 (-256)
    0x4A060303u,              // v_add_i32 v3, vcc, v3, v1
    0xD8D80100u, 0x04000003u, // ds_read_b32 v4, v3 offset:256: wraps to v1
    0xE0301800u, 0x80000501u, // buffer_load_dword v5, v1, s[0:3], 0 offen offset:2048
    0xD2100806u, 0x00020AF2u, // v_mul_f32 v6, 1.0, v5 clamp
    0xE0701000u, 0x80000201u, // buffer_store_dword v2, v1, s[0:3], 0 offen
    0xE0701100u, 0x80000401u, // buffer_store_dword v4, v1, s[0:3], 0 offen offset:256
    0xE0701200u, 0x80000601u, // buffer_store_dword v6, v1, s[0:3], 0 offen offset:512
    0xBF810000u,              // s_endpgm
};

static const float kValues[12] = {NAN, -NAN, INFINITY, -INFINITY, 0.0f, -1.0f, 0.25f, 0.999f, 1.0f, 1.001f, 1e30f, -1e30f};

int main() {
    @autoreleasepool {
        gcn_runtime_info rt;
        gcn_compile_desc d;
        gcn_shader* sh = NULL;
        char err[256];
        memset(&rt, 0, sizeof(rt));
        memset(&d, 0, sizeof(d));
        rt.hw_stage = GCN_HW_CS;
        rt.sw_stage = GCN_SW_COMPUTE;
        rt.num_allocated_vgprs = 68;
        rt.num_user_data = 4;
        rt.cs.shared_memory_size = 1024;
        rt.cs.workgroup_size[0] = 64;
        rt.cs.workgroup_size[1] = rt.cs.workgroup_size[2] = 1;
        d.hw_stage = GCN_HW_CS;
        d.sw_stage = GCN_SW_COMPUTE;
        d.code = kCode;
        d.code_size = sizeof(kCode);
        d.code_addr = 0x1000;
        d.user_data[0] = 0x600000;
        d.user_data[2] = 4096;
        d.user_data[3] = 4 | (5 << 3) | (6 << 6) | (7 << 9) | (4 << 12) | (4 << 15);
        d.runtime = &rt;
        d.flags = GCN_COMPILE_EMIT_MSL | GCN_COMPILE_ALLOW_NO_FOOTER;
        if (gcn_compile(&d, &sh, err, sizeof(err)) != GCN_OK || !gcn_shader_msl(sh)) {
            fprintf(stderr, "FAIL: compile: %s\n", sh ? gcn_shader_msl_error(sh) : err);
            return 1;
        }
        // the offset of the proven accesses is added to the index, the one that can wrap to the address
        if (!strstr(gcn_shader_msl(sh), ">> 2u) + 64u") || !strstr(gcn_shader_msl(sh), "+ 256u) >> 2u]")) {
            fprintf(stderr, "FAIL: shared memory indices\n%s\n", gcn_shader_msl(sh));
            return 1;
        }
        const std::string msl = ps4gnm::AddLoopBudget(gcn_shader_msl(sh), 1000u, false, 0);

        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        NSError* e = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:@(msl.c_str()) options:nil error:&e];
        if (!lib) {
            fprintf(stderr, "FAIL: msl: %s\n%s\n", e.localizedDescription.UTF8String, msl.c_str());
            return 1;
        }
        MTLComputePipelineReflection* refl = nil;
        id<MTLComputePipelineState> pso =
            [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"main0"]
                                             options:MTLPipelineOptionBindingInfo | MTLPipelineOptionBufferTypeInfo
                                          reflection:&refl
                                               error:&e];
        if (!pso) {
            fprintf(stderr, "FAIL: pipeline: %s\n", e.localizedDescription.UTF8String);
            return 1;
        }
        id<MTLBuffer> out = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        memset(out.contents, 0xFF, out.length);
        const uint32_t* r = (const uint32_t*)out.contents;
        float* x = (float*)out.contents + 512;
        for (uint32_t i = 0; i < 64; ++i) {
            x[i] = kValues[i % 12];
            ((int32_t*)out.contents)[768 + i] = -256;
        }
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        [enc setComputePipelineState:pso];
        for (id<MTLBinding> b in refl.bindings) {
            if (b.type == MTLBindingTypeThreadgroupMemory) continue;
            if (b.type != MTLBindingTypeBuffer) continue;
            if ([b.name isEqualToString:@"push_data"]) {
                // no buffer offsets; every buffer is 4096 bytes long
                uint8_t push[1024] = {};
                MTLStructMember* sizes = [((id<MTLBufferBinding>)b).bufferStructType memberByName:@"buf_sizes"];
                for (NSUInteger i = 0; sizes && i < sizes.arrayType.arrayLength; ++i) {
                    const uint32_t n = 4096;
                    memcpy(push + sizes.offset + 4 * i, &n, 4);
                }
                [enc setBytes:push length:((id<MTLBufferBinding>)b).bufferDataSize atIndex:b.index];
            } else {
                [enc setBuffer:out offset:0 atIndex:b.index];
            }
        }
        [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "FAIL: command buffer: %s\n", cb.error.localizedDescription.UTF8String);
            return 1;
        }
        for (uint32_t i = 0; i < 64; ++i) {
            const float v = kValues[i % 12], want = v > 0.0f ? fminf(v, 1.0f) : 0.0f;
            float got;
            memcpy(&got, &r[128 + i], 4);
            if (r[i] == i && r[64 + i] == 4 * i && got == want) continue;
            fprintf(stderr, "FAIL: lane %u: %u, %u, clamp(%g) = %g\n", i, r[i], r[64 + i], v, got);
            return 1;
        }
        gcn_shader_destroy(sh);
    }
    puts("shared memory indices and clamp: PASSED");
    return 0;
}
