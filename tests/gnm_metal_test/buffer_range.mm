// SPDX-License-Identifier: GPL-2.0-or-later
// Range checks of buffer loads (buffer_range_pass.cpp): a load past the end of its V# returns 0, dword by dword, whatever
// the size of the V# proves about the record it belongs to. Vector loads at 32-byte records, scalar loads at a constant
// address, and a buffer the shader also writes. Run by TestGcnBufferRange (pkg/runtime).

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <stdio.h>
#include <string.h>

#include <string>
#include <vector>

#include "gcn_recompiler.h"
#include "ps4_gnm_loop_budget.h"

static const uint32_t kSrcAddr = 0x600000, kDstAddr = 0x700000, kBound = 65536;

static const uint32_t kCode[] = {
    0xC2840108u,              // s_buffer_load_dwordx4 s[8:11], s[0:3], 8 (bytes 32 to 47)
    0x34020085u,              // v_lshlrev_b32 v1, 5, v0 (the lane * 32)
    0x4A0202FFu, 0xFFFFFFC0u, // v_add_i32 v1, vcc, -64, v1: the first two lanes wrap below the buffer
    0x34040087u,              // v_lshlrev_b32 v2, 7, v0
    0xE0381000u, 0x80000401u, // buffer_load_dwordx4 v[4:7], v1, s[0:3], 0 offen
    0xE0381010u, 0x80000801u, // buffer_load_dwordx4 v[8:11], v1, s[0:3], 0 offen offset:16
    0xE0301014u, 0x80000901u, // buffer_load_dword v9, v1, s[0:3], 0 offen offset:20 (alone, it could move past the store)
    0, 0,                     // written: buffer_store_dword v0, v1, s[0:3], 0 offen offset:20
    0xE0381010u, 0x80001001u, // buffer_load_dwordx4 v[16:19], v1, s[0:3], 0 offen offset:16
    0x7E180208u, 0x7E1A0209u, 0x7E1C020Au, 0x7E1E020Bu, // v_mov_b32 v[12:15], s[8:11]
    0xE0781000u, 0x80010402u, // buffer_store_dwordx4 v[4:7], v2, s[4:7], 0 offen
    0xE0781010u, 0x80010802u, // buffer_store_dwordx4 v[8:11], v2, s[4:7], 0 offen offset:16
    0xE0781020u, 0x80010C02u, // buffer_store_dwordx4 v[12:15], v2, s[4:7], 0 offen offset:32
    0xE0781030u, 0x80011002u, // buffer_store_dwordx4 v[16:19], v2, s[4:7], 0 offen offset:48
    0xBF810000u,              // s_endpgm
};

static bool Run(uint32_t size, bool written) {
    std::vector<uint32_t> code(kCode, kCode + sizeof(kCode) / 4);
    code[11] = written ? 0xE0701014u : 0xBF800000u;
    code[12] = written ? 0x80000001u : 0xBF800000u; // or s_nop
    gcn_runtime_info rt;
    gcn_compile_desc d;
    gcn_shader* sh = NULL;
    char err[256];
    memset(&rt, 0, sizeof(rt));
    memset(&d, 0, sizeof(d));
    rt.hw_stage = d.hw_stage = GCN_HW_CS;
    rt.sw_stage = d.sw_stage = GCN_SW_COMPUTE;
    rt.num_allocated_vgprs = 68;
    rt.num_user_data = 8;
    rt.cs.workgroup_size[0] = 64;
    rt.cs.workgroup_size[1] = rt.cs.workgroup_size[2] = 1;
    d.code = code.data();
    d.code_size = (uint32_t)(code.size() * 4);
    d.code_addr = 0x1000;
    d.user_data[0] = kSrcAddr;
    d.user_data[2] = size;
    d.user_data[4] = kDstAddr;
    d.user_data[6] = 64 * 128;
    d.user_data[3] = d.user_data[7] = 4 | (5 << 3) | (6 << 6) | (7 << 9) | (4 << 12) | (4 << 15);
    d.runtime = &rt;
    d.flags = GCN_COMPILE_EMIT_MSL | GCN_COMPILE_ALLOW_NO_FOOTER;
    if (gcn_compile(&d, &sh, err, sizeof(err)) != GCN_OK || !gcn_shader_msl(sh)) {
        fprintf(stderr, "FAIL: compile: %s\n", sh ? gcn_shader_msl_error(sh) : err);
        return false;
    }
    const std::string msl = ps4gnm::AddLoopBudget(gcn_shader_msl(sh), 1000u, false, 0);
    // The checks are gone where the size allows it: every record, and the constant address
    const bool pointers = msl.find(": &srt_flatbuf") != std::string::npos;
    if (pointers != (size != 0 && size % 16 == 0) && size != 0) {
        fprintf(stderr, "FAIL: size %u: records %s\n%s\n", size, pointers ? "used" : "not used", msl.c_str());
        return false;
    }

    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    NSError* e = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:@(msl.c_str()) options:nil error:&e];
    id<MTLComputePipelineState> pso =
        lib ? [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"main0"] error:&e] : nil;
    if (!pso) {
        fprintf(stderr, "FAIL: msl: %s\n%s\n", e.localizedDescription.UTF8String, msl.c_str());
        return false;
    }
    // What is bound goes on past the end of the V#, so that a missing check shows
    id<MTLBuffer> src = [dev newBufferWithLength:kBound options:MTLResourceStorageModeShared];
    id<MTLBuffer> dst = [dev newBufferWithLength:kBound options:MTLResourceStorageModeShared];
    id<MTLBuffer> null = [dev newBufferWithLength:kBound options:MTLResourceStorageModeShared]; // zeros
    uint32_t* in = (uint32_t*)src.contents;
    for (uint32_t i = 0; i < kBound / 4; ++i) in[i] = 0x1000 + i;
    memset(dst.contents, 0xFF, dst.length);

    gcn_shader_info info;
    gcn_shader_get_info(sh, &info);
    std::vector<uint32_t> flat(info.flatbuf_size_dw);
    gcn_shader_build_flatbuf(sh, d.user_data, NULL, NULL, flat.data(), flat.size());
    gcn_push_data push;
    memset(&push, 0, sizeof(push));
    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:pso];
    for (uint32_t i = 0; i < info.num_buffers; ++i) {
        gcn_buffer_binding b;
        uint32_t v[4];
        gcn_shader_get_buffer(sh, i, &b);
        gcn_shader_fetch_buffer_sharp(sh, i, flat.data(), d.code_addr, v);
        if (b.type == GCN_BUFFER_GUEST) push.buf_sizes[b.buffer_slot] = v[2];
        for (uint32_t k = 0; k < b.num_msl_buffers; ++k) {
            if (b.type == GCN_BUFFER_FLATBUF) [enc setBytes:flat.data() length:flat.size() * 4 atIndex:b.msl_buffers[k]];
            else [enc setBuffer:v[0] == kDstAddr ? dst : size ? src : null offset:0 atIndex:b.msl_buffers[k]];
        }
    }
    if (info.msl_push_constant_buffer >= 0)
        [enc setBytes:&push length:sizeof(push) atIndex:info.msl_push_constant_buffer];
    [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    gcn_shader_destroy(sh);
    if (cb.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "FAIL: command buffer: %s\n", cb.error.localizedDescription.UTF8String);
        return false;
    }

    const uint32_t* out = (const uint32_t*)dst.contents;
    for (uint32_t lane = 0; lane < 64; ++lane)
        for (uint32_t i = 0; i < 16; ++i) {
            // dwords 0-7: the record; 8-11: the constant address; 12-15: the record's second half after the store
            const uint32_t at = i >= 8 && i < 12 ? i * 4 : lane * 32 - 64 + (i < 8 ? i : i - 8) * 4;
            uint32_t want = at / 4 < size / 4 ? 0x1000 + at / 4 : 0;
            if (written && i == 13 && want) want = lane;
            if (out[lane * 32 + i] == want) continue;
            fprintf(stderr, "FAIL: size %u%s lane %u dword %u: 0x%x, want 0x%x\n", size, written ? " written" : "", lane, i,
                    out[lane * 32 + i], want);
            return false;
        }
    return true;
}

int main() {
    // All in range; ends between records; inside a 32-byte record; inside a vector; inside the constant load; null
    for (uint32_t size : {4096u, 1024u, 1008u, 1000u, 40u, 0u})
        for (bool written : {false, true}) {
            @autoreleasepool {
                if (!Run(size, written)) return 1;
            }
        }
    puts("Buffer ranges: PASSED");
    return 0;
}
