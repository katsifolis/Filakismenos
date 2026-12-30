// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <algorithm>
#include <cstdint>

namespace ps4gnm {

// What a dispatch writes, as far as its code proves it: dword k of guest [addr, addr + bytes) becomes
// value[k & 3], and nothing else is written.
struct ConstantFill {
    uint64_t addr = 0, bytes = 0;
    uint32_t value[4] = {};
};

// Follows the GCN code of a compute shader (GFX7) whose threads differ only in their index
// i = group * threads per group + thread, for the few instructions a fill
//     if (i < count) dst[i] = src[i & mask];
// is made of. Anything else (another instruction, operand, format or loop) returns false: not proven,
// never guessed. IsBufferFill (ps4_gnm_buffer_fill.h) only looks at the bindings: enough for metadata,
// not for the texels of a surface.
// ud: the `user` user SGPRs; the X thread group ID is the SGPR behind them. `read(addr, &dword)`: guest memory that no pending GPU work writes.
template <class Read>
bool ProveConstantFill(const uint32_t ud[16], uint32_t user, uint32_t groups, uint32_t group_threads, uint64_t code,
                       Read read, ConstantFill* out) {
    enum Kind : uint8_t { Unknown, Const, Group, Thread, Index, Masked, Loaded };
    struct Val { // Const: c; Group: group * c; Thread: thread in its group; Masked: i & c; Loaded: src[i & mask]
        Kind k = Unknown;
        uint32_t c = 0;
    };
    Val s[256], v[256]; // by source operand: 128 to 192 are the integers 0 to 64
    for (uint32_t i = 0; i <= 64; ++i) s[128 + i] = {Const, i};
    const uint32_t threads = groups * group_threads;
    if (user > 16 || !groups || !group_threads || threads / group_threads != groups) return false;
    for (uint32_t i = 0; i < user; ++i) s[i] = {Const, ud[i]};
    s[user] = {Group, 1};
    v[0] = {Thread, 0};
    uint32_t limit = threads; // EXEC: the threads with i < limit
    uint32_t mask = 0, value[4] = {};
    uint64_t src_lo = 0, src_hi = 0;
    // four SGPRs as the V# of R32_UINT elements without swizzling: raw dwords
    const auto elements = [&](uint32_t r, uint64_t* base, uint32_t* count) {
        for (uint32_t i = 0; i < 4; ++i)
            if (r + i >= 104 || s[r + i].k != Const) return false;
        const uint32_t w1 = s[r + 1].c, w3 = s[r + 3].c;
        *base = s[r].c | (uint64_t)(w1 & 0xff) << 32;
        *count = s[r + 2].c;
        return (w1 >> 16) == 4 && !(*base & 3) && (w3 & 7) == 4 && (w3 >> 12 & 7) == 4 && (w3 >> 15 & 15) == 4 &&
               !(w3 >> 23 & 1) && !(w3 >> 30);
    };
    const auto below = [&](const Val& a, const Val& b) { // v_cmpx_gt_u32 a, b
        if (a.k != Const || b.k != Index) return false;
        limit = std::min(limit, a.c);
        return true;
    };
    for (uint32_t pc = 0; pc < 64; ++pc) {
        uint32_t w, x = 0;
        if (!read(code + pc * 4ull, &w)) return false;
        const uint32_t src0 = w & 0x1ff;
        if (w >> 23 == 0x17f) { // SOPP
            const uint32_t op = w >> 16 & 127;
            if (op == 0 || op == 12) continue;     // s_nop, s_waitcnt
            if (op != 8 || w & 0x8000 || !read(code + (pc + 1 + (w & 0xffff)) * 4ull, &x) || x != 0xbf810000)
                return false; // s_cbranch_execz to an s_endpgm: threads without EXEC store nothing either way
        } else if ((w & 0xff80ff00) == 0xbe800300) { // s_mov_b32
            if ((w >> 16 & 127) >= 126) return false; // EXEC
            Val a = s[w & 255];
            if ((w & 255) == 255) {
                if (!read(code + ++pc * 4ull, &x)) return false;
                a = {Const, x};
            }
            s[w >> 16 & 127] = a;
        } else if (w >> 23 == 0x126) { // s_mul_i32
            Val a = s[w & 255], b = s[w >> 8 & 255];
            if (a.k == Const) std::swap(a, b);
            if (a.k != Group || a.c != 1 || b.k != Const || (w >> 16 & 127) >= 126) return false;
            s[w >> 16 & 127] = {Group, b.c};
        } else if ((w & 0xffc00100) == 0xc2000100) { // s_buffer_load_dword with an immediate offset
            const uint32_t r = (w >> 9 & 63) * 2, at = (w & 255) * 4;
            for (uint32_t i = 0; i < 4; ++i)
                if (r + i >= 104 || s[r + i].k != Const) return false;
            const uint64_t base = s[r].c | (uint64_t)(s[r + 1].c & 0xff) << 32;
            const uint64_t stride = s[r + 1].c >> 16 & 0x3fff, size = (stride ? stride : 1) * s[r + 2].c;
            if (base & 3 || at + 4 > size || (w >> 15 & 127) >= 126 || !read(base + at, &x)) return false;
            s[w >> 15 & 127] = {Const, x};
        } else if (w >> 25 == 0x25 || w >> 25 == 0x1b) { // v_add_i32, v_and_b32
            const Val a = src0 < 256 ? s[src0] : v[src0 - 256], b = v[w >> 9 & 255];
            if (w >> 25 == 0x25) {
                if (a.k != Group || a.c != group_threads || b.k != Thread) return false;
                s[106] = s[107] = {}; // VCC: the carry
                v[w >> 17 & 255] = {Index, 0};
            } else {
                if (a.k != Const || b.k != Index) return false;
                v[w >> 17 & 255] = {Masked, a.c};
            }
        } else if (w >> 17 == 0x3ed4) { // v_cmpx_gt_u32
            if (src0 >= 255 || !below(s[src0], v[w >> 9 & 255])) return false;
            s[106] = s[107] = {};
        } else if ((w & 0xffffff00) == 0xd1a80000) { // the same as VOP3, no modifiers
            if (!read(code + ++pc * 4ull, &x) || x >> 18 || (x & 0x1ff) >= 255 || (x >> 9 & 0x1ff) < 256 ||
                (w & 255) > 106 || !below(s[x & 0x1ff], v[(x >> 9 & 0x1ff) - 256]))
                return false;
            s[w & 255] = s[(w & 255) + 1] = {};
        } else if (w == 0xe0002000 || w == 0xe0102000) { // buffer_load_format_x, buffer_store_format_x: idxen only
            uint64_t base;
            uint32_t count;
            if (!read(code + ++pc * 4ull, &x) || x >> 21 != 0x400 || !elements((x >> 16 & 31) * 4, &base, &count)) return false;
            const Val at = v[x & 255];
            Val& data = v[x >> 8 & 255];
            if (w == 0xe0002000) {
                if (at.k != Masked || src_hi || at.c > 3 || (at.c & (at.c + 1)) || at.c >= count) return false;
                mask = at.c;
                src_lo = base, src_hi = base + (mask + 1) * 4;
                for (uint32_t i = 0; i < 4; ++i)
                    if (!read(base + (i & mask) * 4, &value[i])) return false;
                data = {Loaded, 0};
                continue;
            }
            if (at.k != Index || data.k != Loaded) return false;
            const uint64_t bytes = std::min(limit, count) * 4ull;
            // the one store, the last instruction but waits; the source is not written by it
            do {
                if (!read(code + ++pc * 4ull, &w)) return false;
            } while (w >> 16 == 0xbf8c);
            if (w != 0xbf810000 || !bytes || (base < src_hi && src_lo < base + bytes)) return false;
            *out = {base, bytes, {value[0], value[1], value[2], value[3]}};
            return true;
        } else {
            return false;
        }
    }
    return false;
}

} // namespace ps4gnm
