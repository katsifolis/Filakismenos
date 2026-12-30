// SPDX-License-Identifier: GPL-2.0-or-later
// A wave64 compute shader with GCN's waterfall loop (s_ff1_i32_b64 over a mask of the lanes
// left, v_readlane, v_cmp, s_andn2) must end and give every lane its own value, also with more
// than two different values in the wave: lanes that are done stop updating their copy of the
// mask, so the lane to read has to come from one still in the loop. The instruction words are
// those of a Hogwarts Legacy light culling shader. Run with all values in each 32-lane
// half, and with different values per half (lane indices of 32 and above are then read). The
// loop budget keeps a failure from hanging the GPU. Run by TestGcnWaveWaterfall (pkg/runtime).

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <stdio.h>
#include <string.h>

#include "gcn_recompiler.h"
#include "ps4_gnm_loop_budget.h"

static uint32_t kCode[] = { // word 0 is set per run
    0,                        // v66 = the lane's value, set by main
    0x7E060280u,              // v_mov_b32 v3, 0
    0xBEBA047Eu,              // s_mov_b64 s[58:59], exec
    0xBE8C143Au,              // loop: s_ff1_i32_b64 s12, s[58:59]
    0x02D41942u,              // v_readlane_b32 vcc_lo, v66, s12
    0xD184003Cu, 0x0002846Au, // v_cmp_eq_u32 s[60:61], vcc_lo, v66
    0xBEBE243Cu,              // s_and_saveexec_b64 s[62:63], s[60:61]
    0xBF880001u,              // s_cbranch_execz +1
    0x7E06026Au,              // v_mov_b32 v3, vcc_lo
    0x8ABA3C3Au,              // s_andn2_b64 s[58:59], s[58:59], s[60:61]
    0x87BA3A3Au,              // s_and_b64 s[58:59], s[58:59], s[58:59]
    0xBEFE043Eu,              // s_mov_b64 exec, s[62:63]
    0xBF85FFF5u,              // s_cbranch_scc1 loop
    0x34020082u,              // v_lshlrev_b32 v1, 2, v0
    0xE0701000u, 0x80000301u, // buffer_store_dword v3, v1, s[0:3], 0 offen
    0xBF810000u,              // s_endpgm
};

// A loop the lanes leave in different iterations: v2 + 1 of them, counted in v60. v_readfirstlane
// of the counter inside the loop is the same in every lane still in it.
static uint32_t kCounterInLoop[] = {
    0x36040083u, // v_and_b32 v2, 3, v0
    0x3A040483u, // v_xor_b32 v2, 3, v2
    0x7E780280u, // v_mov_b32 v60, 0
    0x7E060280u, // v_mov_b32 v3, 0
    0xBEBA047Eu, // s_mov_b64 s[58:59], exec
    0x7E18053Cu, // loop: v_readfirstlane_b32 s12, v60
    0x4A06060Cu, // v_add_i32 v3, vcc, s12, v3
    0x4A787881u, // v_add_i32 v60, vcc, 1, v60
    0x7D86053Cu, // v_cmp_le_u32 vcc, v60, v2
    0x87FE6A7Eu, // s_and_b64 exec, exec, vcc
    0xBF89FFFAu, // s_cbranch_execnz loop
    0xBEFE043Au, // s_mov_b64 exec, s[58:59]
    0x34020082u, // v_lshlrev_b32 v1, 2, v0
    0xE0701000u, 0x80000301u, // buffer_store_dword v3, v1, s[0:3], 0 offen
    0xBF810000u, // s_endpgm
};

// The same loop, the counter read after it: the first lane's, whatever the lane's own is.
static uint32_t kCounterAfterLoop[] = {
    0x36040083u, 0x3A040483u, 0x7E780280u, 0xBEBA047Eu,
    0x4A787881u, // loop: v_add_i32 v60, vcc, 1, v60
    0x7D86053Cu, // v_cmp_le_u32 vcc, v60, v2
    0x87FE6A7Eu, // s_and_b64 exec, exec, vcc
    0xBF89FFFCu, // s_cbranch_execnz loop
    0xBEFE043Au, // s_mov_b64 exec, s[58:59]
    0x7E18053Cu, // v_readfirstlane_b32 s12, v60
    0x7E06020Cu, // v_mov_b32 v3, s12
    0x34020082u, 0xE0701000u, 0x80000301u, 0xBF810000u,
};

// The counter steps by a different amount in the two halves of the wave: not the same in every lane.
static uint32_t kLaneCounter[] = {
    0x2C140085u, // v_lshrrev_b32 v10, 5, v0
    0x4A141481u, // v_add_i32 v10, vcc, 1, v10
    0x7E040283u, // v_mov_b32 v2, 3
    0x7E780280u, 0x7E060280u, 0xBEBA047Eu,
    0x7E18053Cu, // loop: v_readfirstlane_b32 s12, v60
    0x4A06060Cu, // v_add_i32 v3, vcc, s12, v3
    0x4A78790Au, // v_add_i32 v60, vcc, v10, v60
    0x7D86053Cu, // v_cmp_le_u32 vcc, v60, v2
    0x87FE6A7Eu, 0xBF89FFFAu, 0xBEFE043Au, 0x34020082u, 0xE0701000u, 0x80000301u, 0xBF810000u,
};

constexpr uint32_t kOutput = 0x600000; // guest address of the output V#, 4096 bytes
constexpr uint32_t kApart = kOutput + 4096, kOverlap = kApart - 4; // input V#s, 4096 bytes too

static void SetBuffer(uint32_t v[4], uint32_t address) {
    v[0] = address;
    v[1] = 0;
    v[2] = 4096;
    v[3] = 4 | (5 << 3) | (6 << 6) | (7 << 9) | (4 << 12) | (4 << 15);
}

// A translation made for an input V# apart from the output may rely on that: it must not serve a
// dispatch whose V#s overlap. One made for overlapping V#s serves both.
static bool CheckReuse(const gcn_shader* sh, const gcn_runtime_info& rt, const uint32_t user_data[16], uint32_t input) {
    void* data = NULL;
    size_t size = 0;
    gcn_shader* cached = NULL;
    char err[256];
    if (gcn_shader_serialize(sh, &data, &size) != GCN_OK ||
        gcn_shader_deserialize(data, size, 0x1000, &cached, err, sizeof(err)) != GCN_OK) {
        return false;
    }
    const gcn_read_guest_fn no_memory = [](auto...) { return false; };
    bool ok = true;
    for (const gcn_shader* s : {sh, (const gcn_shader*)cached}) {
        for (uint32_t other : {kApart, kOverlap}) {
            uint32_t ud[16];
            memcpy(ud, user_data, sizeof(ud));
            SetBuffer(ud + 4, other);
            ok &= gcn_shader_is_compatible(s, ud, &rt, no_memory, NULL) == (other == kApart || input == kOverlap);
        }
    }
    gcn_shader_destroy(cached);
    gcn_free(data);
    return ok;
}

// The same, with the test for lanes left at the top of the loop. One wave's vote decides for the
// workgroup, two waves leave the loop in different iterations.
static uint32_t kTopTest[] = {
    0x2C140085u, 0x4A141481u, 0x7E040283u, 0x7E780280u, 0x7E060280u, 0xBEBA047Eu,
    0x7D86053Cu, 0x87FE6A7Eu, // loop: v_cmp_le_u32 vcc, v60, v2 ; s_and_b64 exec, exec, vcc
    0xBF880004u,              // s_cbranch_execz +4
    0x7E18053Cu, 0x4A06060Cu, 0x4A78790Au,
    0xBF82FFF9u,              // s_branch loop
    0xBEFE043Au, 0x34020082u, 0xE0701000u, 0x80000301u, 0xBF810000u,
};

// Check both the generated barrier count and all lane results on Metal. With `input`, s[4:7] is a
// V# at that guest address, dword i of which holds 10 + i.
static int Run(uint32_t* code, size_t code_bytes, uint32_t first, uint32_t (*want)(uint32_t), const char* what,
               int want_barriers = -1, uint32_t threads = 64, uint32_t scratch_limit = 32768,
               uint32_t groups = 1, uint32_t lds = 0, uint32_t rows = 1, uint32_t input = 0) {
    code[0] = first;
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
        rt.num_user_data = input ? 8 : 4;
        rt.cs.shared_memory_size = lds;
        rt.cs.tgid_enable[0] = groups > 1;
        rt.cs.workgroup_size[0] = threads / rows;
        rt.cs.workgroup_size[1] = rows;
        rt.cs.workgroup_size[2] = 1;
        d.hw_stage = GCN_HW_CS;
        d.sw_stage = GCN_SW_COMPUTE;
        d.code = code;
        d.code_size = (uint32_t)code_bytes;
        d.code_addr = 0x1000;
        SetBuffer(d.user_data, kOutput);
        if (input) SetBuffer(d.user_data + 4, input);
        d.runtime = &rt;
        gcn_profile profile;
        gcn_profile_default_metal(&profile);
        profile.max_shared_memory_size = scratch_limit;
        d.profile = &profile;
        d.flags = GCN_COMPILE_EMIT_MSL | GCN_COMPILE_ALLOW_NO_FOOTER;
        if (gcn_compile(&d, &sh, err, sizeof(err)) != GCN_OK || !gcn_shader_msl(sh)) {
            fprintf(stderr, "FAIL: compile: %s\n", sh ? gcn_shader_msl_error(sh) : err);
            return 1;
        }
        int barriers = 0;
        for (const char* p = gcn_shader_msl(sh); (p = strstr(p, "threadgroup_barrier(")); ++p) ++barriers;
        if (lds) {
            int wide = 0;
            for (const char* p = gcn_shader_msl(sh); (p = strstr(p, "mem_flags::mem_device")); ++p) ++wide;
            if (wide != 2) { // Guest s_barrier and the unpredicated read.
                fprintf(stderr, "FAIL: %s: %d device barriers, want 2\n", what, wide);
                return 1;
            }
        }
        if (want_barriers >= 0 && barriers != want_barriers) {
            fprintf(stderr, "FAIL: %s: %d barriers, want %d\n", what, barriers, want_barriers);
            return 1;
        }
        if (input && !CheckReuse(sh, rt, d.user_data, input)) {
            fprintf(stderr, "FAIL: %s: the translation serves the wrong dispatches\n", what);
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
        id<MTLBuffer> out = [dev newBufferWithLength:8192 options:MTLResourceStorageModeShared];
        memset(out.contents, 0xFF, out.length);
        for (uint32_t i = 0; input && i < 64; ++i) ((uint32_t*)out.contents)[(input - kOutput) / 4 + i] = 10 + i;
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
                uint32_t at = kOutput;
                gcn_buffer_binding bb;
                for (uint32_t i = 0; gcn_shader_get_buffer(sh, i, &bb); ++i)
                    if (input && !bb.is_written && bb.type == GCN_BUFFER_GUEST && bb.num_msl_buffers &&
                        bb.msl_buffers[0] == b.index)
                        at = input;
                [enc setBuffer:out offset:at - kOutput atIndex:b.index];
            }
        }
        [enc dispatchThreadgroups:MTLSizeMake(groups, 1, 1) threadsPerThreadgroup:MTLSizeMake(threads / rows, rows, 1)];
        [enc endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        if (cb.status != MTLCommandBufferStatusCompleted) {
            fprintf(stderr, "FAIL: command buffer: %s\n", cb.error.localizedDescription.UTF8String);
            return 1;
        }
        const uint32_t* r = (const uint32_t*)out.contents;
        for (uint32_t i = 0; i < threads * groups; ++i)
            if (r[i] != want(i)) {
                fprintf(stderr, "FAIL: %s: lane %u got %u, want %u\n", what, i, r[i], want(i));
                return 1;
            }
        printf("wave waterfall: %s: every lane got its value\n", what);
        gcn_shader_destroy(sh);
    }
    return 0;
}

// A non-power-of-two register range. Each group selects a different register,
// including the first index past the end and indices that alias valid low bits.
static int RelativeRead() {
    uint32_t code[61 * 2 + 9];
    unsigned n = 0;
    for (uint32_t v = 7; v < 68; ++v) {
        code[n++] = 0x3A0000FFu | (v << 17); // v_xor_b32 vN, literal, v0
        code[n++] = v * 0x726159BDu;
    }
    for (uint32_t w : {0xBEFC0304u, 0x7E048707u, // m0 = group id, v2 = v[7 + m0]
                       0x34020082u, 0x7E080204u, 0x34080884u, 0x4A020304u, // v1 = global id * 4
                       0xE0701000u, 0x80000201u, 0xBF810000u})
        code[n++] = w;
    const auto want = [](uint32_t i) {
        const uint32_t v = 7 + i / 4;
        return (i & 3u) ^ (v < 68 ? v * 0x726159BDu : 0u);
    };
    return Run(code, sizeof(code), code[0], want, "relative register read", 0, 4, 32768, 128);
}

static int RegisterGather() {
    uint32_t gather[] = {
        0x2C020083u, 0x36020283u, // v1 = (lane >> 3) & 3
        0x3A060081u, 0x3A080082u, 0x3A0A0083u, 0x3A0C0084u, // v3..6 = lane XOR 1..4
        0xBEB8047Eu, 0xBEBA047Eu, // save EXEC and initialize the remaining mask
        0x7E180501u, 0xD1A4003Cu, 0x0002020Cu, // s12 = first(v1), cmpx_eq s[60:61], s12, v1
        0xBEFC030Cu, 0x8ABA3C3Au, // m0 = s12, s[58:59] &= ~s[60:61]
        0x7E048703u, 0xBEFE043Au, 0xBF85FFF8u, // v2 = v[3 + m0], restore remaining, repeat
        0xBEFE0438u, 0x7E040302u, // restore EXEC, keep v2
        0x34020082u, 0xE0701000u, 0x80000201u, 0xBF810000u,
    };
    const auto want = [](uint32_t i) { return i ^ (1u + ((i >> 3) & 3u)); };
    if (Run(gather, sizeof(gather), gather[0], want, "remaining-mask gather", 0)) return 1;
    gather[17] = 0x7E04027Cu; // read the last M0 after the loop, which prevents collapsing it
    if (Run(gather, sizeof(gather), gather[0], [](uint32_t) { return 3u; }, "live gather index", 2)) return 1;
    uint32_t saved[] = {
        0x2C020083u, 0x36020283u, 0x3A060081u, 0x3A080082u, 0x3A0A0083u, 0x3A0C0084u,
        0xBEBA047Eu, 0x7EF80501u, 0x7D84027Cu, 0xBEBC246Au, // first, compare, save EXEC
        0x7E048703u, 0x89FE3C7Eu, 0xBF89FFFAu, 0xBEFE043Au, // read, XOR EXEC, repeat, restore
        0x34020082u, 0xE0701000u, 0x80000201u, 0xBF810000u,
    };
    if (Run(saved, sizeof(saved), saved[0], want, "saved-EXEC gather", 0, 128)) return 1;
    uint32_t pair[] = {
        0x2C020083u, 0x36020283u, 0x3A060081u, 0x3A080082u, 0x3A0A0083u, 0x3A0C0084u, 0x3A0E0085u,
        0xBEBA047Eu, 0x7EF80501u, 0x7D84027Cu, 0xBEBC246Au,
        0x7E048703u, 0x7E108704u, // v2 = v[3 + m0], v8 = v[4 + m0]
        0x89FE3C7Eu, 0xBF89FFF9u, 0xBEFE043Au, 0x4A041102u, // restore, v2 += v8
        0x34020082u, 0xE0701000u, 0x80000201u, 0xBF810000u,
    };
    const auto sum = [](uint32_t i) {
        const uint32_t j = (i >> 3) & 3u;
        return (i ^ (1u + j)) + (i ^ (2u + j));
    };
    if (Run(pair, sizeof(pair), pair[0], sum, "two relative reads", 0, 128)) return 1;
    pair[12] = 0x7E100302u; // v8 = v2, so the body is no longer just relative reads
    return Run(pair, sizeof(pair), pair[0], [](uint32_t i) { return 2u * (i ^ (1u + ((i >> 3) & 3u))); },
               "mixed gather body", 2);
}

static int NestedSelect() {
    uint32_t code[] = {
        0x7D8600A0u, // vcc = 32 <= v0
        0x7E040285u, // v2 = 5
        0x00060087u, 0x00080489u, // v3 = vcc ? v0 : 7, v4 = vcc ? v2 : 9
        0x00060704u, // v3 = vcc ? v3 : v4
        0x34020082u, 0xE0701000u, 0x80000301u, 0xBF810000u,
    };
    return Run(code, sizeof(code), code[0], [](uint32_t i) { return i >= 32 ? i : 9u; },
               "nested selects on both arms", 0);
}

static int PairedFirstLane() {
    uint32_t code[] = {
        0x3A040083u, // v2 = v0 XOR 3
        0x7D8600A0u, 0xBEBA246Au, // save EXEC and select local indices >= 32
        0x7E180500u, 0x7E1A0502u, // s12 = first(v0), s13 = first(v2)
        0xBEFE043Au, 0x7E06020Cu, 0x4A06060Du, // restore EXEC, v3 = s12 + s13
        0x34020082u, 0xE0701000u, 0x80000301u, 0xBF810000u,
    };
    const auto want = [](uint32_t i) { return i < 64 ? 67u : 131u; };
    if (Run(code, sizeof(code), code[0], want, "paired first lanes", 1, 96)) return 1;
    return Run(code, sizeof(code), code[0], want, "paired reads without spare scratch", 4, 96, 32);
}

// The counter loop of kCounterInLoop with a v_readfirstlane of a dword loaded at the counter. The
// load gives every lane the same value unless the shader's own store can change it.
static int LoadedValue() {
    uint32_t code[] = {
        0x36040083u, 0x3A040483u, 0x7E780280u, 0x7E060280u, 0xBEBA047Eu,
        0x34087882u,              // loop: v_lshlrev_b32 v4, 2, v60
        0xE0301000u, 0x80010504u, // buffer_load_dword v5, v4, s[4:7], 0 offen
        0x7E180505u,              // v_readfirstlane_b32 s12, v5
        0x4A06060Cu, 0x4A787881u, 0x7D86053Cu, 0x87FE6A7Eu,
        0xBF89FFF7u,              // s_cbranch_execnz loop
        0xBEFE043Au, 0x34020082u, 0xE0701000u, 0x80000301u, 0xBF810000u,
    };
    const auto want = [](uint32_t i) { const uint32_t n = (i & 3u) ^ 3u; return n * (n + 1) / 2 + 10 * (n + 1); };
    if (Run(code, sizeof(code), code[0], want, "value loaded from a buffer apart", 0, 64, 32768, 1, 0, 1, kApart)) return 1;
    return Run(code, sizeof(code), code[0], want, "value loaded from a buffer the shader writes", 2, 64, 32768, 1, 0, 1,
               kOverlap);
}

// v_readfirstlane of (group * n + lane) >> shift: the same in every lane only when the lane's bits
// are shifted out and cannot carry into the ones left.
static int LaneBits() {
    uint32_t code[] = {
        0x9307C004u,                           // s_mul_i32 s7, s4, 64
        0x4A060007u, 0x2C060686u,              // v3 = (s7 + v0) >> 6
        0x7E180503u, 0x7E06020Cu,              // s12 = first(v3), v3 = s12
        0x9306C004u, 0x4A020006u, 0x34020282u, // v1 = (s4 * 64 + v0) * 4
        0xE0701000u, 0x80000301u, 0xBF810000u,
    };
    if (Run(code, sizeof(code), code[0], [](uint32_t i) { return i / 64; }, "lane bits shifted out", 0, 64, 32768, 4)) return 1;
    if (Run(code, sizeof(code), 0x9307A004u, [](uint32_t i) { return i / 64 / 2; }, // s4 * 32
            "lane bits that carry", 1, 64, 32768, 4)) return 1;
    code[2] = 0x2C060685u; // >> 5
    if (Run(code, sizeof(code), 0x9307C004u, [](uint32_t i) { return i / 64 * 2; }, "a lane bit left", 1, 64, 32768, 4)) return 1;
    // the base computed in more steps than LaneBitsOf follows, as a tile position loaded from a list is
    uint32_t deep[] = {
        0x89078104u, 0x93078307u, 0x89078207u, 0x93078507u, 0x89078407u, // s7 = (((s4 ^ 1) * 3 ^ 2) * 5) ^ 4
        0x9307C007u, 0x4A060007u, 0x2C060686u, // v3 = (s7 * 64 + v0) >> 6
        0x7E180503u, 0x7E06020Cu, 0x9306C004u, 0x4A020006u, 0x34020282u, 0xE0701000u, 0x80000301u, 0xBF810000u,
    };
    if (Run(deep, sizeof(deep), deep[0], [](uint32_t i) { return ((((i / 64) ^ 1u) * 3 ^ 2u) * 5) ^ 4u; },
            "lane bits shifted out of a long expression", 0, 64, 32768, 4)) return 1;
    uint32_t varies[] = {
        0x3A040081u, 0x4A040483u, 0x3A040482u, 0x4A040485u, 0x3A040484u, // v2 = (((v0 ^ 1) + 3 ^ 2) + 5) ^ 4
        0x34040486u, 0x4A060102u, 0x2C060686u, // v3 = ((v2 << 6) + v0) >> 6
        0x7E180503u, 0x7E06020Cu, 0x9306C004u, 0x4A020006u, 0x34020282u, 0xE0701000u, 0x80000301u, 0xBF810000u,
    };
    return Run(varies, sizeof(varies), varies[0], [](uint32_t) { return 15u; }, "a long expression of the lane", 1, 64, 32768, 4);
}

// The mask of a compare spilled to two lanes of a VGPR and read back, in code only some lanes run.
static int SpilledMask() {
    uint32_t code[] = {
        0x36040081u,              // v_and_b32 v2, 1, v0
        0x7E060280u,              // v_mov_b32 v3, 0
        0x7E820280u,              // v_mov_b32 v65, 0
        0x7D840480u,              // v_cmp_eq_u32 vcc, 0, v2
        0xBEBA246Au,              // s_and_saveexec_b64 s[58:59], vcc
        0xBF880008u,              // s_cbranch_execz +8
        0xD188003Cu, 0x000200B0u, // v_cmp_gt_u32 s[60:61], 48, v0
        0x0483003Cu, 0x0483023Du, // v_writelane_b32 v65, s60, 0 ; v65, s61, 1
        0x027D0141u, 0x027F0341u, // v_readlane_b32 s62, v65, 0 ; s63, v65, 1
        0xD2000003u, 0x00FA0087u, // v_cndmask_b32 v3, 7, v0, s[62:63]
        0xBEFE043Au,              // s_mov_b64 exec, s[58:59]
        0x34020082u, 0xE0701000u, 0x80000301u, 0xBF810000u,
    };
    const auto own = [](uint32_t i) { return i & 1 ? 0u : i < 48 ? i : 7u; };
    if (Run(code, sizeof(code), code[0], own, "spilled mask", 0)) return 1;
    code[17] = 0x80004101u; // store v65 instead: lanes 0 and 1 hold the wave's mask
    return Run(code, sizeof(code), code[0],
               [](uint32_t i) { return i == 0 ? 0x55555555u : i == 1 ? 0x5555u : 0u; }, "spilled mask that is stored", 2);
}

// A scalar register written from a v_readfirstlane in code only the wave's upper half runs, read
// after it: the lower half has to see the write too.
static int ScalarAfterScope() {
    uint32_t code[] = {
        0xBE8C0380u,              // s_mov_b32 s12, 0
        0x7E040204u,              // v_mov_b32 v2, s4
        0x7D8600A0u, 0xBEBA246Au, // v_cmp_le_u32 vcc, 32, v0 ; s_and_saveexec_b64 s[58:59], vcc
        0xBF880001u,              // s_cbranch_execz +1
        0x7E180502u,              // v_readfirstlane_b32 s12, v2
        0xBEFE043Au,              // s_mov_b64 exec, s[58:59]
        0x7E06020Cu,              // v_mov_b32 v3, s12
        0x9306C004u, 0x4A020006u, 0x34020282u, // v1 = (s4 * 64 + v0) * 4
        0xE0701000u, 0x80000301u, 0xBF810000u,
    };
    return Run(code, sizeof(code), code[0], [](uint32_t i) { return i / 64; }, "scalar read after its scope", -1, 64, 32768, 4);
}

static int SharedWrites() {
    uint32_t tile[] = {
        0x1204008cu, 0x120602ffu, 288u, // v2 = x * 12, v3 = y * 288
        0x4a040503u, 0x4a080090u,       // v2 += v3, v4 = x + 16
        0x34020283u, 0x4a000101u,       // v0 = x + 8 * y
        0xbeba047eu, 0x7da80898u, 0xbf880004u, // save EXEC, if 24 > v4
        0xd8340000u, 0x00000002u, 0xd8340004u, 0x00000002u,
        0xbefe043au, 0xbf8a0000u,       // restore EXEC, s_barrier
        0xd8d80004u, 0x03000002u,       // read back the second channel
        0x34020082u, 0xe0701000u, 0x80000301u, 0xbf810000u,
    };
    if (Run(tile, sizeof(tile), tile[0], [](uint32_t i) { return i; },
            "8x8 RGB tile", 3, 64, 32768, 1, 2560, 8)) return 1;
    // Each store gives every lane an address of its own, but the second one writes the address
    // another lane wrote before: their order shows.
    uint32_t ring[] = {
        0x34040082u,                           // v2 = v0 << 2
        0x4a080081u, 0x360808bfu, 0x34080882u, // v4 = ((v0 + 1) & 63) << 2
        0x7e0a02ffu, 1000u,                    // v5 = 1000
        0xbeba047eu, 0x7da800c0u, 0xbf880004u, // save EXEC, if 64 > v0
        0xd8340000u, 0x00000502u,              // ds_write_b32 v2, v5
        0xd8340000u, 0x00000004u,              // ds_write_b32 v4, v0
        0xbefe043au, 0xbf8a0000u,              // restore EXEC, s_barrier
        0xd8d80000u, 0x03000002u,              // ds_read_b32 v3, v2
        0x34020082u, 0xe0701000u, 0x80000301u, 0xbf810000u,
    };
    if (Run(ring, sizeof(ring), ring[0], [](uint32_t i) { return (i + 63) & 63; },
            "LDS stores to a neighbour's address", 4, 64, 32768, 1, 512)) return 1;
    // Lanes 2n and 2n + 1 compute the same address, only the even one stores.
    uint32_t even[] = {
        0x360a0081u, 0x2c040081u, 0x34040482u, // v5 = v0 & 1, v2 = (v0 >> 1) << 2
        0x7d840a80u, 0xbeba246au, 0xbf880004u, // if v5 == 0
        0xd8340000u, 0x00000002u, 0xd8340100u, 0x00000002u, // ds_write_b32 v2, v0 ; offset:256
        0xbefe043au, 0xbf8a0000u,              // restore EXEC, s_barrier
        0xd8d80100u, 0x03000002u,              // ds_read_b32 v3, v2 offset:256
        0x34020082u, 0xe0701000u, 0x80000301u, 0xbf810000u,
    };
    if (Run(even, sizeof(even), even[0], [](uint32_t i) { return i & ~1u; },
            "LDS stores of the even lanes", 4, 64, 32768, 1, 512)) return 1;
    even[1] = 0x3604009eu; // v2 = v0 & 30: even lanes of the two halves share an address
    if (Run(even, sizeof(even), even[0], [](uint32_t i) { return (i & 30u) | 32u; },
            "LDS stores of both halves to one address", 7, 64, 32768, 1, 512)) return 1;
    uint32_t code[] = {
        0x360400bfu,              // v2 = v0 & 63
        0x34040482u,              // v2 <<= 2
        0xbeba047eu,              // save EXEC
        0x7da800c0u, 0xbf880004u, // if 64 > v0
        0xd8340000u, 0x00000002u, // ds_write_b32 v2, v0
        0xd8340100u, 0x00000002u, // ds_write_b32 v2, v0 offset:256
        0xbefe043au, 0xbf8a0000u, // restore EXEC, s_barrier
        0xd8d80100u, 0x03000002u, // ds_read_b32 v3, v2 offset:256
        0x34020082u, 0xe0701000u, 0x80000301u, 0xbf810000u,
    };
    if (Run(code, sizeof(code), code[0], [](uint32_t i) { return i; },
            "disjoint LDS", 3, 64, 32768, 1, 512)) return 1;
    if (Run(code, sizeof(code), 0x3604009fu, [](uint32_t i) { return i | 32u; },
            "overlapping LDS", 6, 64, 32768, 1, 512)) return 1;
    code[3] = 0x7da800a0u; // Only the lower half writes. The group vote is required.
    return Run(code, sizeof(code), 0x3604009fu, [](uint32_t i) { return i & 31u; },
               "partial LDS", 7, 64, 32768, 1, 512);
}

int main() {
    if (SharedWrites()) return 1;
    if (LoadedValue() || LaneBits() || SpilledMask() || ScalarAfterScope()) return 1;
    if (NestedSelect()) return 1;
    if (PairedFirstLane()) return 1;
    if (RelativeRead() || RegisterGather()) return 1;
    // v_and_b32 v66, 7, v0: each half holds all eight values
    if (Run(kCode, sizeof(kCode), 0x36840087u, [](uint32_t i) { return i & 7u; }, "values in both halves")) return 1;
    // v_lshrrev_b32 v66, 3, v0: values 4..7 are in lanes 32-63 only
    if (Run(kCode, sizeof(kCode), 0x2C840083u, [](uint32_t i) { return i >> 3; }, "values per half")) return 1;
    // Exercise a partial upper subgroup and a second wave with different lane values.
    for (uint32_t threads : {48u, 128u})
        if (Run(kCode, sizeof(kCode), 0x2C840083u, [](uint32_t i) { return i >> 3; },
                threads == 48 ? "partial wave" : "two waves", 4, threads)) return 1;
    if (Run(kCode, sizeof(kCode), 0x2C840083u, [](uint32_t i) { return i >> 3; },
            "only one scratch slot", 8, 64, 16)) return 1;
    if (Run(kCode, sizeof(kCode), 0x2C840083u, [](uint32_t i) { return i >> 3; },
            "packed scratch slots", 5, 64, 56)) return 1;
    if (Run(kCode, sizeof(kCode), 0x2C840083u, [](uint32_t i) { return i >> 3; },
            "last wave has no upper half", 4, 96)) return 1;
    const auto in_loop = [](uint32_t i) { const uint32_t n = (i & 3u) ^ 3u; return n * (n + 1) / 2; };
    if (Run(kCounterInLoop, sizeof(kCounterInLoop), kCounterInLoop[0], in_loop, "counter read in its loop", 0)) return 1;
    if (Run(kCounterAfterLoop, sizeof(kCounterAfterLoop), kCounterAfterLoop[0], [](uint32_t) { return 4u; },
            "counter read after its loop", 1))
        return 1;
    const auto steps = [](uint32_t i) { return i < 32 ? 6u : i < 64 ? 1u : i < 96 ? 3u : 0u; };
    if (Run(kTopTest, sizeof(kTopTest), kTopTest[0], steps, "loop left at its top", 2)) return 1;
    if (Run(kTopTest, sizeof(kTopTest), kTopTest[0], steps, "loop two waves leave at different times", 3, 128)) return 1;
    return Run(kLaneCounter, sizeof(kLaneCounter), kLaneCounter[0], [](uint32_t i) { return i < 32 ? 6u : 1u; },
               "counter that differs between lanes", 2);
}
