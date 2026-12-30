// SPDX-License-Identifier: GPL-2.0-or-later
// A BGRA8 color target sampled through an RGBA8 T# reads the same values, without the PixelFormatView usage that
// turns off its lossless compression. Real runtime; the usage is read where Metal makes the view of the target.
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include "recomp_runtime.h"
#include "ps4_gnm_draw.h"
#include "ps4_gnm_metal.h"
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>
static void Check(bool ok, const char* message) {
    if (!ok) { fprintf(stderr, "FAIL: %s\n", message); std::abort(); }
}
static constexpr uint32_t W = 512, H = 512; // smaller than 256 * 256 is never compressed
static int g_views, g_format_views; // views of the target; of them on a texture with PixelFormatView
static void CountViews(Class c) {
    const SEL sel = @selector(newTextureViewWithPixelFormat:textureType:levels:slices:swizzle:);
    Method m = class_getInstanceMethod(c, sel);
    Check(m != nullptr, "view method found");
    typedef id (*Fn)(id, SEL, MTLPixelFormat, MTLTextureType, NSRange, NSRange, MTLTextureSwizzleChannels) __attribute__((ns_returns_retained));
    const Fn old = (Fn)method_getImplementation(m);
    class_replaceMethod(c, sel, imp_implementationWithBlock(^id(id<MTLTexture> self, MTLPixelFormat f, MTLTextureType t, NSRange l, NSRange s,
                                                                 MTLTextureSwizzleChannels w) __attribute__((ns_returns_retained)) {
        if (self.width == W && self.height == H && self.pixelFormat == MTLPixelFormatBGRA8Unorm) {
            ++g_views;
            g_format_views += (self.usage & MTLTextureUsagePixelFormatView) != 0;
        }
        return old(self, sel, f, t, l, s, w);
    }), method_getTypeEncoding(m));
}
static GuestContext* ctx;
static uint64_t surf, cmd, vs_addr, ps_addr, ib_addr, store_addr, look_addr, out_addr;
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
static void Draw() { // fills the target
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
    reg(0x69, 0x08e, {0xf, 0xf});
    reg(0x69, 0x090, {0x80000000, extent});
    reg(0x69, 0x094, {0x80000000, extent});
    reg(0x69, 0x0b4, {0, Bits(1.f)});
    reg(0x69, 0x10f, {Bits(256.f), Bits(256.f), Bits(-256.f), Bits(256.f), Bits(1.f), 0});
    reg(0x69, 0x1b3, {2, 2});
    reg(0x69, 0x1c4, {0, 9});
    reg(0x69, 0x1e0, {0});
    reg(0x69, 0x200, {0});
    reg(0x69, 0x202, {0xcc0010});
    reg(0x69, 0x206, {0x43f});
    // 8_8_8_8 unorm, component swap ALT: blue in the first byte
    reg(0x69, 0x318, {(uint32_t)(surf >> 8), W / 8 - 1, W * H / 64 - 1, 0, 0x828, 0x1ce, 0, 0, 0, 0, 0});
    p.insert(p.end(), {0xc0001000, extent}); // the size of the surface
    reg(0x76, 0x008, {(uint32_t)(ps_addr >> 8), 0, 0, 0});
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
}
static uint32_t Word1(uint32_t nfmt) { return 10 << 20 | nfmt << 26; } // 8_8_8_8
// The texel in the middle through a T# of number format `nfmt` and destination selects `sel`.
static bool Reads(uint32_t nfmt, uint32_t sel, std::vector<float> want) {
    Run(look_addr, 1, 2, {(uint32_t)(surf >> 8), Word1(nfmt), 0x70000000 | (W - 1) | (H - 1) << 14, 0x90e00000 | sel, (W - 1) << 13, 0, 0, 0,
                          (uint32_t)out_addr, 16 << 16 | (uint32_t)(out_addr >> 32), 2, 0xfac | 7 << 12 | 14 << 15, 0x92, 0xfff000, 0, 0});
    ps4draw::Flush(true);
    Check(!ps4draw::SkippedCount(), "sampled");
    float t[4];
    memcpy(t, ctx->mem_base + out_addr + 16, sizeof(t));
    fprintf(stderr, "[bgra-view] format %u, select %03x: %.4f %.4f %.4f %.4f\n", nfmt, sel, t[0], t[1], t[2], t[3]);
    for (int i = 0; i < 4; ++i)
        if (std::fabs(t[i] - want[i]) > 1.f / 255) return false;
    return true;
}
int main() {
    @autoreleasepool {
        setenv("PS4_GNM_SYNC_COMPILE", "1", 1);
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        MTLTextureDescriptor* td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:4 height:4 mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        CountViews(object_getClass([dev newTextureWithDescriptor:td]));
        ctx = recomp_init_runtime(0x20000000, nullptr, 0, "bgra_view");
        Check(ctx && ps4draw::Init(ctx) && ps4_gnm_metal_init(ctx) == 0, "real runtime initialized");
        const uint64_t mem = recomp_vm_alloc(ctx, 0x400000);
        Check(mem != 0, "guest allocation available");
        surf = (mem + 0xfffff) & ~0xfffffull;
        cmd = surf + 0x100000; vs_addr = cmd + 0x4000; ps_addr = cmd + 0x5000; ib_addr = cmd + 0x6000;
        store_addr = cmd + 0x7000; look_addr = cmd + 0x8000; out_addr = cmd + 0xc000;
        Code(vs_addr, {0x36020081, 0x7e020d01, 0x100202f6, 0x060202f3,             // x = 4 * (index & 1) - 1
                       0x36040082, 0x7e040d02, 0x100404f4, 0x060404f3,             // y = 2 * (index & 2) - 1
                       0x7e060280, 0x7e0802f2, 0xf80008cf, 0x04030201, 0xbf810000}, 0x323456);
        Code(ps_addr, {0x7e0002f2, 0x7e0202f0, 0x7e040280, 0x7e0602ff, 0x3e800000, // mrt0 = (1, .5, 0, .25)
                       0xf800180f, 0x03020100, 0xbf810000}, 0x323457);
        Code(look_addr, {0x7e060c10, 0x7e0a0210, 0x100206f0, 0x100406f0,             // v1 = v2 = .5 * float(s16); v5 = s16
                         0xf09c0f00, 0x00600801, 0xbf8c0000,                         // v[8:11] = sample_lz(v1, v2)
                         0xe01c2000, 0x80020805, 0xbf810000}, 0x323458);             // s[8:11][v5] = v[8:11]
        Code(store_addr, {0x7e0202ff, W / 2, 0x7e0402ff, H / 2,                      // the texel in the middle
                          0x7e1002ff, 0x3e800000, 0x7e1202f2, 0x7e1402f0, 0x7e160280, // = (.25, 1, .5, 0)
                          0xf0200f00, 0x00000801, 0xbf810000}, 0x323459);
        const uint16_t ib[] = {0, 1, 2};
        memcpy(ctx->mem_base + ib_addr, ib, sizeof(ib));
        const float half = .5f, linear = .2140f; // sRGB decoded
        Draw();
        Check(Reads(0, 0xf2e, {1, half, 0, .25f}), "RGBA8 with red and blue selected crosswise: what was drawn");
        Check(Reads(0, 0xfac, {0, half, 1, .25f}), "RGBA8 as it is: the bytes in memory order");
        Check(Reads(9, 0xf2e, {1, linear, 0, .25f}), "sRGB: decoded, alpha as it is");
        Draw(); // a pass that knows the views of the target
        Check(Reads(0, 0xf2e, {1, half, 0, .25f}), "after another pass");
        fprintf(stderr, "[bgra-view] views %d, of them on a PixelFormatView texture %d\n", g_views, g_format_views);
        Check(g_views > 0, "the target was read through a view");
        const int format_views = g_format_views;

        Run(store_addr, 1, 1, {(uint32_t)(surf >> 8), Word1(0), 0x70000000 | (W - 1) | (H - 1) << 14, 0x90e00fac, (W - 1) << 13, 0, 0, 0});
        ps4draw::Flush(true); // no packet orders the two dispatches
        Check(Reads(0, 0xfac, {.25f, 1, half, 0}), "an RGBA8 storage image writes the bytes in memory order");
        Check(Reads(0, 0xf2e, {half, 1, .25f, 0}), "and crosswise");
        Check(format_views == 0, "no PixelFormatView usage for sampled views");
        printf("[bgra-view] OK\n");
    }
    return 0;
}
