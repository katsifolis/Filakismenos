// SPDX-License-Identifier: GPL-2.0-or-later
// A compute fill of a color target's memory with one constant texel is a clear of the target, not an upload.
// Real runtime; the uploads are counted at Metal's buffer to texture copy, the texels read by a compute shader.
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include "recomp_runtime.h"
#include "ps4_gnm_draw.h"
#include "ps4_gnm_fill_shader.h"
#include "ps4_gnm_metal.h"
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
static void Check(bool ok, const char* message) {
    if (!ok) { fprintf(stderr, "FAIL: %s\n", message); std::abort(); }
}
static std::atomic<int> g_uploads{0};
static void CountUploads(Class c) {
    const SEL sel = @selector(copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:);
    Method m = class_getInstanceMethod(c, sel);
    Check(m != nullptr, "copy method found");
    using Fn = void (*)(id, SEL, id, NSUInteger, NSUInteger, NSUInteger, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin);
    const Fn old = (Fn)method_getImplementation(m);
    class_replaceMethod(c, sel, imp_implementationWithBlock(^(id self, id<MTLBuffer> b, NSUInteger o, NSUInteger r, NSUInteger i,
                                                               MTLSize s, id<MTLTexture> t, NSUInteger sl, NSUInteger l, MTLOrigin at) {
        ++g_uploads;
        old(self, sel, b, o, r, i, s, t, sl, l, at);
    }), method_getTypeEncoding(m));
}
static GuestContext* ctx;
static uint64_t surf, cmd, vs_addr, ps_addr, ib_addr, fill_addr, look_addr, data, out_addr;
static constexpr uint32_t W = 256, H = 240, kBytes = W * 256 * 8; // 16 rows of padding
static uint32_t Bits(float x) { uint32_t u; memcpy(&u, &x, 4); return u; }
static void Code(uint64_t at, std::vector<uint32_t> w, uint32_t hash) { // the code, then its OrbShdr footer
    w.insert(w.begin(), {0xbeeb03ff, 0});
    const uint32_t len = (uint32_t)w.size();
    while (w.size() & 1) w.push_back(0xbf800000);
    w[1] = (uint32_t)w.size() / 2 - 1;
    w.resize(w.size() + 8);
    uint32_t* f = &w[w.size() - 8];
    memcpy(f, "OrbShdr\x01", 8);
    f[2] = len * 4 << 8; f[4] = hash;
    memcpy(ctx->mem_base + at, w.data(), w.size() * 4);
}
static void Run(uint64_t code, uint32_t threads, uint32_t groups, std::vector<uint32_t> ud) {
    static uint32_t regs[0x10000];
    regs[0x2e07] = threads; regs[0x2e08] = regs[0x2e09] = 1;
    regs[0x2e0c] = (uint32_t)(code >> 8);
    regs[0x2e12] = 1;
    regs[0x2e13] = (uint32_t)ud.size() << 1 | 1 << 7; // user SGPRs, thread group ID x
    memcpy(regs + 0x2e40, ud.data(), ud.size() * 4);
    ps4draw::Dispatch(ctx, regs, groups, 1, 1, 0, "test", ps4draw::kQueueGfx);
}
static constexpr uint32_t kUint = 4 | 4 << 12 | 4 << 15; // R32_UINT
// dst[i] = src[i & (n - 1)] for i < dwords
static void Copy(uint64_t dst, uint32_t dwords, uint64_t src, uint32_t n) {
    static uint32_t slot = 0; // constants of their own: the GPU reads them later
    const uint64_t at = data + 0x1000 + (slot++ & 255) * 16;
    const uint32_t c[2] = {dwords, n - 1};
    memcpy(ctx->mem_base + at, c, sizeof(c));
    Run(fill_addr, 64, (dwords + 63) / 64, {(uint32_t)dst, 4 << 16 | (uint32_t)(dst >> 32), dwords, kUint,
                                            (uint32_t)src, 4 << 16 | (uint32_t)(src >> 32), n, kUint,
                                            (uint32_t)at, 16 << 16 | (uint32_t)(at >> 32), 1, 0x20077fac});
}
static void Fill(uint64_t dst, uint32_t bytes, std::vector<uint32_t> value) {
    static uint32_t slot = 0;
    const uint64_t src = data + (slot++ & 255) * 16;
    memcpy(ctx->mem_base + src, value.data(), value.size() * 4);
    Copy(dst, bytes / 4, src, (uint32_t)value.size());
}
// A draw to the target that covers no pixel: the pass alone. Returns the uploads since `from`.
// `second`: another target of the same kind.
static int Draw(int from, uint32_t info = 0x730, uint64_t second = 0) { // 16_16_16_16 float
    std::vector<uint32_t> p;
    auto reg = [&](uint32_t op, uint32_t r, std::initializer_list<uint32_t> v) {
        p.push_back(0xc0000000 | (uint32_t)v.size() << 16 | op << 8);
        p.push_back(r);
        p.insert(p.end(), v);
    };
    const uint32_t extent = W | H << 16;
    reg(0x69, 0x00c, {0, extent});
    reg(0x69, 0x010, {0, 0});
    reg(0x69, 0x081, {0x80000000, extent});
    reg(0x69, 0x08e, {second ? 0xffu : 0xfu, second ? 0xffu : 0xfu});
    reg(0x69, 0x090, {0x80000000, extent});
    reg(0x69, 0x094, {0x80000000, extent});
    reg(0x69, 0x0b4, {0, Bits(1.f)});
    reg(0x69, 0x10f, {Bits(128.f), Bits(128.f), Bits(-120.f), Bits(120.f), Bits(1.f), 0});
    reg(0x69, 0x1b3, {2, 2});
    reg(0x69, 0x1c4, {0, second ? 0x99u : 9u});
    reg(0x69, 0x1e0, {0});
    reg(0x69, 0x200, {0});
    reg(0x69, 0x202, {0xcc0010});
    reg(0x69, 0x206, {0x43f});
    reg(0x69, 0x318, {(uint32_t)(surf >> 8), W / 8 - 1, W * 256 / 64 - 1, 0, info, 0x1ce, 0, 0, 0, 0, 0});
    p.insert(p.end(), {0xc0001000, extent}); // the size of the surface
    reg(0x69, 0x327, {(uint32_t)(second >> 8), W / 8 - 1, W * 256 / 64 - 1, 0, second ? info : 0, 0x1ce, 0, 0, 0, 0, 0});
    if (second) p.insert(p.end(), {0xc0001000, extent});
    reg(0x76, 0x008, {(uint32_t)((second ? ps_addr + 0x800 : ps_addr) >> 8), 0, 0, 0});
    const uint32_t draw[] = {
        0xc0017900, 0x242, 4,
        0xc0047600, 0x48, (uint32_t)(vs_addr >> 8), 0, 1, 4,
        0xc0012600, (uint32_t)ib_addr, (uint32_t)(ib_addr >> 32), 0xc0001300, 3,
        0xc0033500, 3, 0, 3, 0,
    };
    p.insert(p.end(), draw, draw + sizeof(draw) / 4);
    memcpy(ctx->mem_base + cmd, p.data(), p.size() * 4);
    const uint32_t size = (uint32_t)p.size() * 4;
    const auto passes = ps4draw::GetEncodeCounts().render_passes;
    Check(ps4_gnm_metal_process_command_buffers(ctx, 1, &cmd, &size, nullptr, nullptr) == 0, "packets");
    Check(ps4draw::GetEncodeCounts().render_passes == passes + 1 && !ps4draw::SkippedCount(), "one pass");
    ps4draw::Flush(true);
    return g_uploads - from;
}
struct Texels { float t[2][4]; }; // the first one and one in the middle
static Texels Look() {
    Run(look_addr, 1, 2, {(uint32_t)(surf >> 8), 0x1cc00000, 0x70000000 | (W - 1) | (H - 1) << 14, 0x90e00fac, (W - 1) << 13, 0, 0, 0,
                          (uint32_t)out_addr, 16 << 16 | (uint32_t)(out_addr >> 32), 2, 0xfac | 7 << 12 | 14 << 15, 0x92, 0xfff000, 0, 0});
    ps4draw::Flush(true);
    Check(!ps4draw::SkippedCount(), "sampled");
    Texels t;
    memcpy(&t, ctx->mem_base + out_addr, sizeof(t));
    return t;
}
static bool Is(const float* t, uint32_t w0, uint32_t w1) { // bit by bit: -0 is not 0
    const uint16_t h[4] = {(uint16_t)w0, (uint16_t)(w0 >> 16), (uint16_t)w1, (uint16_t)(w1 >> 16)};
    for (int i = 0; i < 4; ++i) {
        __fp16 x;
        memcpy(&x, &h[i], 2);
        if (Bits((float)x) != Bits(t[i])) return false;
    }
    return true;
}
static bool All(uint32_t w0, uint32_t w1) {
    const Texels t = Look();
    return Is(t.t[0], w0, w1) && Is(t.t[1], w0, w1);
}
// Every half but the NaNs as a clear color of RGBA16F.
static void CheckHalves(id<MTLDevice> dev) {
    std::vector<uint16_t> want;
    for (uint32_t h = 0; h < 65536; ++h)
        if ((h & 0x7fff) <= 0x7c00) want.push_back((uint16_t)h);
    while (want.size() & 3) want.push_back(0);
    const uint32_t n = (uint32_t)want.size() / 4;
    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLBuffer> out = [dev newBufferWithLength:n * 8 options:MTLResourceStorageModeShared];
    MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:1 height:1 mipmapped:NO];
    td.textureType = MTLTextureType2DArray;
    td.arrayLength = 1024;
    td.usage = MTLTextureUsageRenderTarget;
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> t = [dev newTextureWithDescriptor:td];
    for (uint32_t at = 0; at < n; at += 1024) @autoreleasepool {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        const uint32_t count = std::min(1024u, n - at);
        for (uint32_t i = 0; i < count; ++i) {
            double c[4];
            for (int k = 0; k < 4; ++k) { __fp16 x; memcpy(&x, &want[(at + i) * 4 + k], 2); c[k] = (float)x; }
            MTLRenderPassDescriptor* rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = t;
            rp.colorAttachments[0].slice = i;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(c[0], c[1], c[2], c[3]);
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            [[cb renderCommandEncoderWithDescriptor:rp] endEncoding];
        }
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        for (uint32_t i = 0; i < count; ++i)
            [b copyFromTexture:t sourceSlice:i sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(1, 1, 1)
                      toBuffer:out destinationOffset:(at + i) * 8 destinationBytesPerRow:8 destinationBytesPerImage:8];
        [b endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        Check(!cb.error, "clears ran");
    }
    Check(!memcmp(out.contents, want.data(), n * 8), "a clear color holds every half exactly");
}
// The fill's code as it is, and with EXEC written in front of the store: not proven.
static void CheckExec(std::vector<uint32_t> code) {
    const uint32_t ud[16] = {0x10000, 4 << 16, 64, kUint, 0x20000, 4 << 16, 2, kUint, 0x30000, 16 << 16, 1, 0x20077fac};
    const uint32_t c[2] = {64, 1};
    const auto read = [&](uint64_t at, uint32_t* w) {
        if (at >= 0x40000 && at < 0x40000 + code.size() * 4) *w = code[(at - 0x40000) / 4];
        else if (at >= 0x30000 && at < 0x30008) *w = c[(at - 0x30000) / 4];
        else if (at >= 0x20000 && at < 0x20008) *w = 7;
        else return false;
        return true;
    };
    ps4gnm::ConstantFill f;
    Check(ps4gnm::ProveConstantFill(ud, 12, 1, 64, 0x40000, read, &f) && f.addr == 0x10000 && f.bytes == 256, "the fill is proven");
    for (uint32_t w : {0xbefe0380u, 0xbeff0380u, 0x937ec00cu, 0xc23f0900u}) { // s_mov, s_mul, s_buffer_load to EXEC
        auto with = code;
        with.insert(with.begin(), w);
        std::swap(code, with);
        Check(!ps4gnm::ProveConstantFill(ud, 12, 1, 64, 0x40000, read, &f), "a fill that writes EXEC is not proven");
        std::swap(code, with);
    }
}
int main() {
    @autoreleasepool {
        setenv("PS4_GNM_SYNC_COMPILE", "1", 1);
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        CheckHalves(dev);
        ctx = recomp_init_runtime(0x20000000, nullptr, 0, "color_fill");
        Check(ctx && ps4draw::Init(ctx) && ps4_gnm_metal_init(ctx) == 0, "real runtime initialized");
        const uint64_t mem = recomp_vm_alloc(ctx, 0x400000);
        Check(mem != 0, "guest allocation available");
        surf = (mem + 0xfffff) & ~0xfffffull;
        cmd = surf + 0x100000; vs_addr = cmd + 0x4000; ps_addr = cmd + 0x5000; ib_addr = cmd + 0x6000;
        fill_addr = cmd + 0x7000; look_addr = cmd + 0x8000; data = cmd + 0x9000; out_addr = cmd + 0xc000;
        Code(vs_addr, {0x7e060200, 0x7e040201, 0x7e020280, 0x7e0002f2, 0xf80008cf, 0x00010203, 0xbf810000}, 0x223456);
        Code(ps_addr, {0x7e000280, 0xf800180f, 0, 0xbf810000}, 0x223457); // mrt0 = 0
        Code(ps_addr + 0x800, {0x7e000280, 0xf800000f, 0, 0xf800181f, 0, 0xbf810000}, 0x22345a); // mrt0 = mrt1 = 0
        const std::vector<uint32_t> fill = {0xc2068900, 0xc2070901, 0x930fc00c, 0x4a04000f, 0xbf8c0000, 0x7da8040d, 0xbf880006, 0x3606040e,
                                            0xe0002000, 0x80010403, 0xbf8c0000, 0xe0102000, 0x80000402, 0xbf810000};
        CheckExec(fill);
        Code(fill_addr, fill, 0x223458);
        Code(look_addr, {0x7e060c10, 0x7e0a0210, 0x100206f0, 0x100406f0,             // v1 = v2 = .5 * float(s16); v5 = s16
                         0xf09c0f00, 0x00600801, 0xbf8c0000,                         // v[8:11] = sample_lz(v1, v2)
                         0xe01c2000, 0x80020805, 0xbf810000}, 0x223459);             // s[8:11][v5] = v[8:11]
        const uint16_t ib[] = {0, 1, 2};
        memcpy(ctx->mem_base + ib_addr, ib, sizeof(ib));
        {
            id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
            id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
            CountUploads(object_getClass(e));
            [e endEncoding];
            if (@available(macOS 26.0, *)) {
                id<MTL4CommandBuffer> c4 = [dev newCommandBuffer];
                [c4 beginCommandBufferWithAllocator:[dev newCommandAllocator]];
                id<MTL4ComputeCommandEncoder> e4 = [c4 computeCommandEncoder];
                if (object_getClass(e4) != object_getClass(e)) CountUploads(object_getClass(e4));
                [e4 endEncoding];
                [c4 endCommandBuffer];
            }
        }
        const uint32_t A0 = 0x40003c00, A1 = 0x44004200, B0 = 0, B1 = 0x3c000000; // (1, 2, 3, 4), (0, 0, 0, 1)
        const auto start = [&] { // the target holds A, drawn to since
            Fill(surf, kBytes, {A0, A1});
            Draw(0);
            Check(All(A0, A1), "the target holds the first fill");
            return (int)g_uploads;
        };
        Draw(0);
        int n = start();
        Fill(surf, kBytes, {B0, B1});
        const int uploads = Draw(n);
        Check(All(B0, B1), "the target holds the fill");
        fprintf(stderr, "[color-fill] uploads for a whole constant fill: %d\n", uploads);
        Check(uploads == 0, "a whole constant fill is a clear, no upload");
        const uint32_t* g = (const uint32_t*)(ctx->mem_base + surf);
        for (uint32_t i = 0; i < kBytes / 4; ++i) Check(g[i] == (i & 1 ? B1 : B0), "guest memory holds the fill");
        n = g_uploads;
        Check(Draw(n) == 0 && All(B0, B1), "once: the next pass keeps the texture");

        n = start();
        Fill(surf, kBytes, {0x80000001, 0xfc007bff}); // the smallest denormal, -0, the largest half, -infinity
        Check(Draw(n) == 0 && All(0x80000001, 0xfc007bff), "halves a clear holds exactly");
        n = start();
        Fill(surf, kBytes, {B0, 0x3c007e01});
        Check(Draw(n) > 0, "a NaN is uploaded");
        n = start();
        Fill(surf, kBytes - 8, {B0, B1});
        Check(Draw(n) > 0 && All(B0, B1), "a fill without the last bytes of the padding is uploaded");
        n = start();
        Fill(surf, kBytes / 2, {B0, B1});
        Check(Draw(n) == 0 && All(A0, A1), "a fill of a part of the texels leaves the texture");
        n = start();
        Fill(surf, kBytes, {B0, B1, A0, A1});
        Check(Draw(n) > 0 && Is(Look().t[0], B0, B1), "two different texels are uploaded");
        n = start();
        Fill(surf, kBytes, {B0, B1});
        Fill(surf, 8, {A0, A1});
        Check(Draw(n) > 0, "a write in between: uploaded");
        const Texels t = Look();
        Check(Is(t.t[0], A0, A1) && Is(t.t[1], B0, B1), "with what it wrote");
        n = start();
        Fill(surf, kBytes, {B0, B1});
        Copy(out_addr, 2, surf, 2);
        Check(Draw(n) > 0 && All(B0, B1), "a read as a buffer in between: uploaded");
        n = start();
        Fill(surf, kBytes, {B0, B1});
        Check(All(B0, B1) && g_uploads > n, "a read as a texture in between: uploaded for it");
        n = g_uploads;
        Check(Draw(n) == 0 && All(B0, B1), "and not again");
        n = start();
        Fill(surf, kBytes, {B0, B1});
        ps4draw::Flush(true);
        Check(Draw(n) > 0 && All(B0, B1), "the CPU could have written in between: uploaded");
        n = start();
        Fill(surf, kBytes, {B0, B1});
        ps4draw::NotifyGuestWrite(surf, 64, false, 0);
        Check(Draw(n) > 0 && All(B0, B1), "the CPU wrote in between: uploaded");
        // With 16 works recorded and the GPU idle, the renderer commits at the start of the next job: between
        // the fill and the draw. That tells the guest nothing; a fence before the draw does.
        const auto split = [&](bool fence) {
            const int from = start();
            for (int i = 0; i < 15; ++i) Copy(out_addr + 0x100, 1, data, 1);
            Fill(surf, kBytes, {B0, B1});
            if (fence) ps4draw::AfterGpu([] {});
            const uint64_t commits = ps4draw::GetEncodeCounts().committed;
            const int uploads = Draw(from);
            Check(ps4draw::GetEncodeCounts().committed > commits + 1, "a commit between the fill and the draw");
            Check(All(B0, B1), "the target holds the fill after a commit");
            return uploads;
        };
        Check(split(false) == 0, "a commit of the renderer's own in between: still a clear");
        Check(split(true) > 0, "a fence in between: uploaded");
        n = start();
        Fill(surf, kBytes, {B0, B1});
        Check(Draw(n, 0x72c) > 0, "another format (32_32 float) on the same memory: uploaded");
        // two targets in one fill: both hold it
        n = start();
        Draw(0, 0x730, surf + kBytes);
        Fill(surf, 2 * kBytes, {B0, B1});
        Draw(n, 0x730, surf + kBytes);
        Check(All(B0, B1), "two targets in one fill: the first holds it");
        surf += kBytes;
        Check(All(B0, B1), "two targets in one fill: the second holds it");
        surf -= kBytes;
        // the last fill lies below the target
        const uint64_t low = surf;
        surf += 0x200000;
        n = start();
        Fill(surf, kBytes, {B0, B1});
        Fill(low, kBytes, {A0, A1});
        Check(Draw(n) > 0 && All(B0, B1), "a fill below the target is not its clear");
        printf("[color-fill] OK\n");
    }
    return 0;
}
