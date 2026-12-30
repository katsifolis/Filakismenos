// SPDX-License-Identifier: GPL-2.0-or-later
// A GCN sample of a cube image filters over the edges of its faces whatever the S#'s clamp modes
// (DISABLE_CUBE_WRAP = 0). image_sample_l at the middle of every face and on its four edges, with a
// repeating S#, from a cube whose texels hold a linear function of their position: the value on an
// edge is the mean of the two texels beside it, one of each face.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include "gcn_recompiler.h"

static const uint32_t k_code[] = {
    0xE03C2000u, 0x80030100u, // buffer_load_dwordx3 v[1:3], v0, s[12:15], 0 idxen: s, t, face
    0xBF8C0000u,              // s_waitcnt 0
    0x7E080280u,              // v_mov_b32 v4, 0: LOD
    0xF0904100u, 0x00400501u, // image_sample_l v5, v[1:4], s[0:7], s[8:11] dmask:0x1 da
    0xBF8C0000u,              // s_waitcnt 0
    0xE070200Cu, 0x80030500u, // buffer_store_dword v5, v0, s[12:15], 0 idxen offset:12
    0xBF810000u,              // s_endpgm
};
enum { kSize = 8, kPoints = 30 };

// The position on the cube [-1, 1]^3 of (u, v) in [-1, 1] on a face (+x -x +y -y +z -z).
static void Position(int face, float u, float v, float p[3]) {
    const float t[6][3] = {{1, -v, -u}, {-1, -v, u}, {u, 1, v}, {u, -1, -v}, {u, -v, 1}, {-u, -v, -1}};
    memcpy(p, t[face], sizeof(t[face]));
}
static float Value(const float p[3]) { return p[0] + 10 * p[1] + 100 * p[2]; }

static bool Run(id<MTLDevice> dev, bool disable_wrap) {
    gcn_runtime_info rt;
    gcn_compile_desc d;
    gcn_profile p;
    memset(&rt, 0, sizeof(rt));
    memset(&d, 0, sizeof(d));
    gcn_profile_default_metal(&p);
    rt.hw_stage = d.hw_stage = GCN_HW_CS;
    rt.sw_stage = d.sw_stage = GCN_SW_COMPUTE;
    rt.num_allocated_vgprs = 8;
    rt.num_user_data = 16;
    rt.cs.workgroup_size[0] = 32;
    rt.cs.workgroup_size[1] = rt.cs.workgroup_size[2] = 1;
    d.code = k_code;
    d.code_size = sizeof(k_code);
    d.code_addr = 0x1000;
    uint32_t* ud = d.user_data;
    ud[0] = 0x100000u >> 8;                                 // T#: 32 float, 8x8, cube, one level
    ud[1] = (4u << 20) | (7u << 26);
    ud[2] = (kSize - 1) | ((kSize - 1) << 14);
    ud[3] = 4u | (8u << 20) | (11u << 28);
    ud[4] = (kSize - 1) << 13;
    ud[5] = 5u << 13;
    ud[8] = disable_wrap ? 1u << 28 : 0;                    // S#: repeat, bilinear
    ud[10] = (1u << 20) | (1u << 22);
    ud[12] = 0x600000u;                                     // V#: stride 16
    ud[13] = 16u << 16;
    ud[14] = 32;
    ud[15] = 4 | (5 << 3) | (6 << 6) | (7 << 9) | (7 << 12) | (4 << 15);
    d.runtime = &rt;
    d.profile = &p;
    d.flags = GCN_COMPILE_EMIT_MSL | GCN_COMPILE_ALLOW_NO_FOOTER;
    gcn_shader* sh = NULL;
    char err[256] = "";
    if (gcn_compile(&d, &sh, err, sizeof(err)) != GCN_OK || !gcn_shader_msl(sh)) {
        fprintf(stderr, "FAIL: compile: %s\n", sh ? gcn_shader_msl_error(sh) : err);
        return false;
    }
    NSString* msl = @(gcn_shader_msl(sh));
    gcn_shader_destroy(sh);
    NSError* e = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:msl options:nil error:&e];
    MTLComputePipelineReflection* refl = nil;
    id<MTLComputePipelineState> pso =
        lib ? [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"main0"]
                                               options:MTLPipelineOptionBindingInfo | MTLPipelineOptionBufferTypeInfo
                                            reflection:&refl
                                                 error:&e]
            : nil;
    if (!pso) {
        fprintf(stderr, "FAIL: %s\n%s\n", e.localizedDescription.UTF8String, msl.UTF8String);
        return false;
    }

    id<MTLTexture> cube =
        [dev newTextureWithDescriptor:[MTLTextureDescriptor textureCubeDescriptorWithPixelFormat:MTLPixelFormatR32Float
                                                                                            size:kSize
                                                                                       mipmapped:NO]];
    for (int f = 0; f < 6; ++f) {
        float px[kSize * kSize], pos[3];
        for (int i = 0; i < kSize * kSize; ++i) {
            Position(f, (i % kSize * 2 + 1.f) / kSize - 1, (i / kSize * 2 + 1.f) / kSize - 1, pos);
            px[i] = Value(pos);
        }
        [cube replaceRegion:MTLRegionMake2D(0, 0, kSize, kSize) mipmapLevel:0 slice:f withBytes:px
                bytesPerRow:kSize * 4 bytesPerImage:0];
    }
    MTLSamplerDescriptor* sd = [MTLSamplerDescriptor new];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeRepeat;

    id<MTLBuffer> buf = [dev newBufferWithLength:32 * 16 options:MTLResourceStorageModeShared];
    float want[kPoints];
    for (int i = 0; i < kPoints; ++i) {
        const float uv[5][2] = {{0, 0}, {-1, 0.5f}, {1, 0.5f}, {0.5f, -1}, {0.5f, 1}};
        const float u = uv[i % 5][0], v = uv[i % 5][1];
        float pos[3];
        Position(i / 5, u, v, pos);
        if (i % 5)
            for (float& c : pos)
                if (fabsf(c) == 1) c *= 1 - 0.5f / kSize;
        want[i] = Value(pos);
        const float in[4] = {1.5f + u / 2, 1.5f + v / 2, float(i / 5), -1};
        memcpy((char*)buf.contents + i * 16, in, 16);
    }

    id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    [enc setComputePipelineState:pso];
    MTLTextureType type = MTLTextureType2D;
    for (id<MTLBinding> b in refl.bindings) {
        if (b.type == MTLBindingTypeTexture) {
            type = ((id<MTLTextureBinding>)b).textureType;
            [enc setTexture:[cube newTextureViewWithPixelFormat:cube.pixelFormat textureType:type
                                                         levels:NSMakeRange(0, 1) slices:NSMakeRange(0, 6)]
                    atIndex:b.index];
        } else if (b.type == MTLBindingTypeSampler) {
            [enc setSamplerState:[dev newSamplerStateWithDescriptor:sd] atIndex:b.index];
        } else if (b.type == MTLBindingTypeBuffer && [b.name isEqualToString:@"push_data"]) {
            uint8_t push[4096] = {};
            MTLStructMember* sizes = [((id<MTLBufferBinding>)b).bufferStructType memberByName:@"buf_sizes"];
            for (NSUInteger i = 0; sizes && i < sizes.arrayType.arrayLength; ++i) {
                const uint32_t n = 32 * 16;
                memcpy(push + sizes.offset + 4 * i, &n, 4);
            }
            [enc setBytes:push length:((id<MTLBufferBinding>)b).bufferDataSize atIndex:b.index];
        } else if (b.type == MTLBindingTypeBuffer) {
            [enc setBuffer:buf offset:0 atIndex:b.index];
        }
    }
    [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        fprintf(stderr, "FAIL: command buffer: %s\n", cb.error.localizedDescription.UTF8String);
        return false;
    }
    if (disable_wrap) { // the filter ends at the edge: not a cube for Metal
        if (type != MTLTextureType2DArray) fprintf(stderr, "FAIL: DISABLE_CUBE_WRAP: texture type %lu\n", type);
        return type == MTLTextureType2DArray;
    }
    int bad = 0;
    for (int i = 0; i < kPoints; ++i) {
        const float got = ((const float*)buf.contents)[i * 4 + 3];
        if (fabsf(got - want[i]) <= 0.5f) continue;
        fprintf(stderr, "FAIL: face %d %s: %g, want %g\n", i / 5, i % 5 ? "edge" : "middle", got, want[i]);
        ++bad;
    }
    return bad == 0;
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        const bool edges = Run(dev, false), ends = Run(dev, true);
        if (!edges || !ends) return 1;
    }
    puts("cube samples filter over the edges of the faces");
    return 0;
}
