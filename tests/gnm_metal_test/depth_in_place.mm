// SPDX-License-Identifier: GPL-2.0-or-later
// A depth target read in place (ps4gnm::DepthValueView) returns the bits its R32Float copy, made by the
// renderer's own depth2color pass, returns: reads inside and outside the texture, filtered samples with
// every address mode and border color, and gathers, in compute, vertex and fragment shaders.
#include "ps4_gnm_depth_companion.h"
#include "ps4_gnm_util_passes.h"
#include <random>
#include <stdio.h>
#include <string>
#include <string.h>
#include <vector>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "FAIL line %d: %s\n", __LINE__, #x); return 1; } } while (0)

static const char* kSource = R"(
#include <metal_stdlib>
using namespace metal;
struct V { float4 pos [[position]]; };
vertex V full(uint i [[vertex_id]]) { V o; o.pos = float4(float2((i << 1) & 2, i & 2) * 2.0 - 1.0, 0, 1); return o; }
struct D { float d [[depth(any)]]; };
fragment D fill(V in [[stage_in]], device const uint* v [[buffer(0)]], constant uint& w [[buffer(1)]]) {
    uint2 p = uint2(in.pos.xy);
    return {as_type<float>(v[p.y * w + p.x])};
}
// 32 values per pixel and sampler: what a translated shader can ask of a 2D float image
static void all(texture2d<float> t, sampler s, uint2 p, thread float4 (&o)[8]) {
    float2 size = float2(t.get_width(), t.get_height());
    // from a quarter of the texture outside to a quarter outside at the other end
    float2 uv = ((float2(p) + float2(fract(p.x * 0.37f), fract(p.y * 0.61f))) / size - 0.5f) * 1.5f + 0.5f;
    o[0] = t.read(p);
    o[1] = t.read(p * 2);                 // half of them outside
    o[2] = t.sample(s, uv, level(0));
    o[3] = t.sample(s, uv, level(0), int2(-3, 2));
    o[4] = t.gather(s, uv);
    o[5] = t.gather(s, uv, int2(1, -1), component::y);
    o[6] = t.gather(s, uv, int2(0), component::z);
    o[7] = t.gather(s, uv, int2(0), component::w);
}
kernel void cs(texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], device float4* out [[buffer(0)]],
               uint2 p [[thread_position_in_grid]]) {
    float4 o[8];
    all(t, s, p, o);
    for (uint i = 0; i < 8; ++i) out[(p.y * t.get_width() + p.x) * 8 + i] = o[i];
}
fragment void ps(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], device float4* out [[buffer(0)]]) {
    uint2 p = uint2(in.pos.xy);
    float4 o[8];
    all(t, s, p, o);
    for (uint i = 0; i < 8; ++i) out[(p.y * t.get_width() + p.x) * 8 + i] = o[i];
}
vertex void vs(uint i [[vertex_id]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], device float4* out [[buffer(0)]]) {
    uint w = t.get_width();
    float4 o[8];
    all(t, s, uint2(i % w, i / w), o);
    for (uint k = 0; k < 8; ++k) out[i * 8 + k] = o[k];
}
)";

int main() {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            fprintf(stderr, "Metal device unavailable\n");
            return 77;
        }
        ps4gnm::GnmUtil util;
        std::string why;
        ps4gnm::MakeGnmUtil(dev, &util, &why);
        CHECK(util.depth2color);
        NSError* e = nil;
        id<MTLLibrary> lib = [dev newLibraryWithSource:[NSString stringWithUTF8String:kSource] options:nil error:&e];
        if (!lib) fprintf(stderr, "%s\n", e.localizedDescription.UTF8String);
        CHECK(lib);
        id<MTLCommandQueue> q = [dev newCommandQueue];
        const uint32_t W = 160, H = 90;
        std::mt19937 rng(1);
        std::vector<uint32_t> v(W * H);
        for (auto& x : v) {
            switch (rng() % 8) {
            case 0: x = 0; break;
            case 1: x = 0x3f800000; break;             // 1
            case 2: x = rng() % 0x00800000; break;     // denormal
            case 3: x = 0x7fc00000 | rng() % 64; break; // NaN: whatever the depth buffer keeps of it
            default: x = rng() % 0x3f800001;
            }
        }
        id<MTLBuffer> values = [dev newBufferWithBytes:v.data() length:v.size() * 4 options:0];
        const MTLPixelFormat formats[] = {MTLPixelFormatDepth32Float, MTLPixelFormatDepth32Float_Stencil8};
        std::vector<id<MTLSamplerState>> samplers;
        for (MTLSamplerAddressMode mode : {MTLSamplerAddressModeClampToEdge, MTLSamplerAddressModeRepeat, MTLSamplerAddressModeMirrorRepeat,
                                           MTLSamplerAddressModeClampToZero, MTLSamplerAddressModeClampToBorderColor})
            for (int border = 0; border < (mode == MTLSamplerAddressModeClampToBorderColor ? 3 : 1); ++border)
                for (int linear = 0; linear < 2; ++linear) {
                    MTLSamplerDescriptor* sd = [MTLSamplerDescriptor new];
                    sd.sAddressMode = sd.tAddressMode = sd.rAddressMode = mode;
                    sd.borderColor = (MTLSamplerBorderColor)border;
                    sd.minFilter = sd.magFilter = linear ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
                    samplers.push_back([dev newSamplerStateWithDescriptor:sd]);
                }
        size_t compared = 0, nans = 0;
        int bad = 0;
        // a render pass stores no NaN in a depth target; a copy from a buffer (third round) can
        for (int round = 0; round < 3; ++round) {
            const MTLPixelFormat f = formats[round & 1];
            const bool stencil = f == MTLPixelFormatDepth32Float_Stencil8, blit = round == 2;
            MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:W height:H mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            id<MTLTexture> depth = [dev newTextureWithDescriptor:td];
            CHECK(ps4gnm::DepthReadsAsR32Float(depth));
            id<MTLTexture> view = ps4gnm::DepthValueView(depth);
            CHECK(view);
            td.pixelFormat = MTLPixelFormatR32Float;
            CHECK(!ps4gnm::DepthReadsAsR32Float([dev newTextureWithDescriptor:td]));
            id<MTLTexture> copy = [dev newTextureWithDescriptor:td];
            MTLRenderPipelineDescriptor* pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [lib newFunctionWithName:@"full"];
            pd.fragmentFunction = [lib newFunctionWithName:@"fill"];
            pd.depthAttachmentPixelFormat = f;
            if (stencil) pd.stencilAttachmentPixelFormat = f;
            id<MTLRenderPipelineState> fill = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
            CHECK(fill);
            MTLDepthStencilDescriptor* dd = [MTLDepthStencilDescriptor new];
            dd.depthCompareFunction = MTLCompareFunctionAlways;
            dd.depthWriteEnabled = YES;
            id<MTLCommandBuffer> cb = [q commandBuffer];
            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor new];
            rp.depthAttachment.texture = depth;
            rp.depthAttachment.loadAction = MTLLoadActionClear;
            rp.depthAttachment.storeAction = MTLStoreActionStore;
            if (stencil) {
                rp.stencilAttachment.texture = depth;
                rp.stencilAttachment.storeAction = MTLStoreActionStore;
            }
            id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
            [re setRenderPipelineState:fill];
            [re setDepthStencilState:[dev newDepthStencilStateWithDescriptor:dd]];
            [re setFragmentBuffer:values offset:0 atIndex:0];
            [re setFragmentBytes:&W length:4 atIndex:1];
            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [re endEncoding];
            if (blit) {
                id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
                [be copyFromBuffer:values sourceOffset:0 sourceBytesPerRow:W * 4 sourceBytesPerImage:W * H * 4
                        sourceSize:MTLSizeMake(W, H, 1) toTexture:depth destinationSlice:0 destinationLevel:0
                 destinationOrigin:MTLOriginMake(0, 0, 0)];
                [be endEncoding];
            }
            rp = [MTLRenderPassDescriptor new];
            rp.colorAttachments[0].texture = copy;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            re = [cb renderCommandEncoderWithDescriptor:rp];
            [re setRenderPipelineState:util.depth2color];
            [re setFragmentTexture:depth atIndex:0];
            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [re endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            CHECK(!cb.error);

            id<MTLComputePipelineState> cs = [dev newComputePipelineStateWithFunction:[lib newFunctionWithName:@"cs"] error:&e];
            pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [lib newFunctionWithName:@"full"];
            pd.fragmentFunction = [lib newFunctionWithName:@"ps"];
            pd.rasterSampleCount = 1;
            id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
            pd = [MTLRenderPipelineDescriptor new];
            pd.vertexFunction = [lib newFunctionWithName:@"vs"];
            pd.rasterizationEnabled = NO;
            id<MTLRenderPipelineState> vs = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
            CHECK(cs && ps && vs);
            const size_t bytes = (size_t)W * H * 8 * 16;
            id<MTLBuffer> out[2] = {[dev newBufferWithLength:bytes options:0], [dev newBufferWithLength:bytes options:0]};
            for (size_t si = 0; si < samplers.size(); ++si)
                for (int stage = 0; stage < 3; ++stage) {
                    cb = [q commandBuffer];
                    for (int k = 0; k < 2; ++k) {
                        id<MTLTexture> t = k ? view : copy;
                        if (stage == 0) {
                            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
                            [ce setComputePipelineState:cs];
                            [ce setTexture:t atIndex:0];
                            [ce setSamplerState:samplers[si] atIndex:0];
                            [ce setBuffer:out[k] offset:0 atIndex:0];
                            [ce dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                            [ce endEncoding];
                            continue;
                        }
                        rp = [MTLRenderPassDescriptor new];
                        rp.renderTargetWidth = W;
                        rp.renderTargetHeight = H;
                        rp.defaultRasterSampleCount = 1;
                        re = [cb renderCommandEncoderWithDescriptor:rp];
                        [re setRenderPipelineState:stage == 1 ? ps : vs];
                        if (stage == 1) {
                            [re setFragmentTexture:t atIndex:0];
                            [re setFragmentSamplerState:samplers[si] atIndex:0];
                            [re setFragmentBuffer:out[k] offset:0 atIndex:0];
                            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                        } else {
                            [re setVertexTexture:t atIndex:0];
                            [re setVertexSamplerState:samplers[si] atIndex:0];
                            [re setVertexBuffer:out[k] offset:0 atIndex:0];
                            [re drawPrimitives:MTLPrimitiveTypePoint vertexStart:0 vertexCount:W * H];
                        }
                        [re endEncoding];
                    }
                    [cb commit];
                    [cb waitUntilCompleted];
                    CHECK(!cb.error);
                    const uint32_t* a = (const uint32_t*)out[0].contents;
                    const uint32_t* b = (const uint32_t*)out[1].contents;
                    size_t wrong[8][4] = {}, first = SIZE_MAX;
                    for (size_t i = 0; i < bytes / 4; ++i) {
                        nans += (a[i] & 0x7fffffff) > 0x7f800000;
                        if (a[i] == b[i]) continue;
                        wrong[(i >> 2) & 7][i & 3]++;
                        if (first == SIZE_MAX) first = i;
                    }
                    compared += bytes / 4;
                    if (first == SIZE_MAX) continue;
                    bad++;
                    fprintf(stderr, "format %lu blit %d sampler %zu stage %d: first [%zu] copy %08x in place %08x;", (unsigned long)f, blit, si, stage,
                            first, a[first], b[first]);
                    for (int op = 0; op < 8; ++op)
                        for (int c = 0; c < 4; ++c)
                            if (wrong[op][c]) fprintf(stderr, " op %d.%c %zu", op, "xyzw"[c], wrong[op][c]);
                    fprintf(stderr, "\n");
                }
        }
        printf("%zu values compared (%zu NaN), %d of %zu cases differ\n", compared, nans, bad, samplers.size() * 9);
        return bad ? 1 : 0;
    }
}
