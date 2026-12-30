// SPDX-License-Identifier: GPL-2.0-or-later
// PS4Recomp - whether a draw fits the permutation of its program that an earlier draw fitted, decided from the
// flattened user data without building the draw's specialization again
// (gcn_shader_find_compatible_flat in 3rdparty/gcn-recompiler/src/api/gcn_recompiler.cpp).
#pragma once

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <vector>

#include "gcn_recompiler.h"

namespace ps4gnm_fit {

// The library compares a shader's StageSpecialization with the one of the draw, a pure function of
// the shader, the runtime info and the V#/T#/S#s in the flattened user data for the stages Init
// takes (specialization.h: ForEachSharp, FillImageSpecialization, ProvenBufferRange,
// WrittenBuffersApart, Compare). A draw fits if everything that function reads is as in a draw
// that did:
//  - the runtime info, byte for byte;
//  - V#: dwords 1 (stride, swizzle) and 3, the address modulo 4, and whether it has records.
//    Other addresses and sizes only matter to compute shaders, below;
//  - T#: the formats, dword 3 (swizzle, levels, tiling, type), the depth, and whether the address
//    is 0. Not the address itself, the width, the height or the pitch;
//  - S#: all of it. A custom border color is read from guest memory: no such draw is remembered.
// Compute shaders are also specialized on what a V#'s size proves (BufferRange): whether it
// reaches a constant and how many low bits are 0 up to a limit, both monotone in the size and in
// the number of low zero bits. The sizes of all draws that fitted gave the shader's own answers, so
// one between two of them gives the same. And on written and read-only buffers sharing no dword
// (needs_buffers_apart), which is computed for each dispatch.
// Not taken: geometry and tessellation, fetch shaders (guest memory is read), T# tables (their
// entries depend on what is mapped) and FMasks (gcn_recompiler.h does not say where they are).
class ShaderFit {
public:
    void Init(const gcn_shader* sh, const gcn_shader_info& info, uint64_t code_addr,
              const std::vector<gcn_buffer_binding>& bufs, const std::vector<gcn_image_binding>& imgs,
              const std::vector<gcn_sampler_binding>& samps) {
        *this = ShaderFit();
        sh_ = sh;
        code_addr_ = code_addr;
        num_samplers_ = (uint32_t)samps.size();
        flat_dw_ = std::max<uint32_t>(info.flatbuf_size_dw, 16);
        compute_ = info.hw_stage == GCN_HW_CS && info.sw_stage == GCN_SW_COMPUTE;
        usable_ = (compute_ || (info.hw_stage == GCN_HW_PS && info.sw_stage == GCN_SW_FRAGMENT) ||
                   (info.hw_stage == GCN_HW_VS && info.sw_stage == GCN_SW_VERTEX && !info.has_fetch_shader &&
                    !info.fetch_shader_inlined)) &&
                  !info.num_image_tables && !info.num_fmasks;
        bool written = false, read_only = false;
        for (uint32_t i = 0; i < bufs.size(); ++i) {
            const gcn_buffer_binding& b = bufs[i];
            const bool guest = b.type == GCN_BUFFER_GUEST;
            const bool plain = guest && b.sharp.kind == 0 && b.post_op == GCN_POSTOP_NONE;
            if (plain) {
                static constexpr uint32_t kMask[4] = {3, 0xFFFF0000u, 0, ~0u};
                AddWords(b.sharp, 4, kMask);
                sizes_.push_back({b.sharp.offsets[0]});
            } else {
                AddWords(b.sharp, 4, kAll);
            }
            if (!guest) continue;
            ranges_.push_back({i, b.sharp.offsets[0], plain, b.is_written});
            (b.is_written ? written : read_only) = true;
        }
        if (!compute_ || !written || !read_only) ranges_.clear(); // always apart
        for (const gcn_image_binding& im : imgs) {
            static constexpr uint32_t kMask[8] = {0, 0x3FF00000u, 0, ~0u, 0x1FFFu, 0, 0, 0};
            const bool plain = im.sharp.kind == 0;
            AddWords(im.sharp, im.is_r128 ? 4 : 8, plain ? kMask : kAll);
            if (plain) addrs_.push_back({im.sharp.offsets[0]});
        }
        for (const gcn_sampler_binding& s : samps) AddWords(s.sharp, 4, kAll);
    }

    // `flat`: the draw's flattened user data, built with this shader's SRT program.
    bool Matches(const uint32_t* flat, const gcn_runtime_info& rt) const {
        if (draws_.empty()) return false;
        Compared(flat);
        for (uint32_t k = 0; k < draws_.size(); ++k) {
            const Draw& d = draws_[(last_ + k) % draws_.size()];
            if (memcmp(d.compared.data(), compared_.data(), compared_.size() * 4) != 0 ||
                memcmp(&rt, &d.rt, sizeof(rt)) != 0)
                continue;
            if (!SizesFit(flat) || (d.apart && !Apart(flat))) return false;
            last_ = (last_ + k) % draws_.size();
            return true;
        }
        return false;
    }

    // The library found that the draw fits this shader (and Matches did not know it).
    void Accept(const uint32_t* flat, const gcn_runtime_info& rt) {
        if (!usable_) return;
        for (uint32_t i = 0; i < num_samplers_ && rt.ta_bc_base; ++i) {
            uint32_t s[4] = {};
            gcn_shader_fetch_sampler_sharp(sh_, i, flat, s);
            if (s[3] >> 30 == 3) return; // a custom border color
        }
        for (Size& z : sizes_) {
            const uint32_t* v = &flat[z.at];
            if (!HasRecords(v)) continue; // the library does not compare it then
            const uint32_t size = Bytes(v), low = LowZeros(size);
            z.lo = std::min(z.lo, size);
            z.hi = std::max(z.hi, size);
            z.low_lo = std::min(z.low_lo, low);
            z.low_hi = std::max(z.low_hi, low);
        }
        Compared(flat);
        Draw d{compared_, rt, Apart(flat)}; // apart false: the shader does not need them apart
        for (uint32_t k = 0; k < draws_.size(); ++k)
            if (draws_[k].compared == d.compared && memcmp(&draws_[k].rt, &rt, sizeof(rt)) == 0) { // other sizes
                last_ = k;
                draws_[k] = std::move(d);
                return;
            }
        if (draws_.size() < kDraws) {
            last_ = (uint32_t)draws_.size();
            draws_.push_back(std::move(d));
        } else {
            last_ = (last_ + 1) % kDraws;
            draws_[last_] = std::move(d);
        }
    }

private:
    struct Word {
        uint32_t at, mask;
    };
    struct Addr { // a T#
        uint32_t at;
    };
    struct Draw { // a draw that fitted
        std::vector<uint32_t> compared; // Compared() of it
        gcn_runtime_info rt;
        bool apart;
    };
    static constexpr uint32_t kDraws = 8; // the last ones are remembered: draws of a program alternate between a few
    struct Size { // a V#, and the sizes of the draws that fitted
        uint32_t at;
        uint32_t lo = ~0u, hi = 0, low_lo = ~0u, low_hi = 0;
    };
    struct Range { // a guest buffer of a compute shader
        uint32_t index, at;
        bool plain, written;
    };
    static constexpr uint32_t kAll[8] = {~0u, ~0u, ~0u, ~0u, ~0u, ~0u, ~0u, ~0u};

    void AddWords(const gcn_sharp_fetch& f, uint32_t n, const uint32_t* mask) {
        for (uint32_t i = 0; i < n && f.kind < 2; ++i) { // kind 2: always null
            if (f.kind == 1 && !((f.load_mask >> i) & 1)) continue; // an immediate
            const uint32_t at = f.kind == 0 ? f.offsets[0] + i : f.offsets[i];
            if (at >= flat_dw_) usable_ = false;
            else if (mask[i]) words_.push_back({at, mask[i]});
        }
    }
    static bool HasAddress(const uint32_t* t) { return (t[0] | (t[1] & 0x3Fu)) != 0; }
    static bool HasRecords(const uint32_t* v) { return v[2] != 0 && v[3] >> 30 == 0; }
    static uint32_t Bytes(const uint32_t* v) {
        const uint32_t stride = (v[1] >> 16) & 0x3FFFu;
        return stride ? stride * v[2] : v[2];
    }
    static uint32_t LowZeros(uint32_t size) { return size ? (uint32_t)__builtin_ctz(size) : 0; }

    // What two draws must have in common, into compared_: the words, which T#s have an address, which V#s records.
    void Compared(const uint32_t* flat) const {
        compared_.resize(words_.size() + addrs_.size() + sizes_.size());
        uint32_t* o = compared_.data();
        for (const Word& w : words_) *o++ = flat[w.at] & w.mask;
        for (const Addr& a : addrs_) *o++ = HasAddress(&flat[a.at]);
        for (const Size& z : sizes_) *o++ = HasRecords(&flat[z.at]);
    }
    bool SizesFit(const uint32_t* flat) const {
        if (!compute_) return true;
        for (const Size& z : sizes_) {
            const uint32_t* v = &flat[z.at];
            if (!HasRecords(v)) continue;
            const uint32_t size = Bytes(v), low = LowZeros(size);
            if (size < z.lo || size > z.hi || low < z.low_lo || low > z.low_hi) return false;
        }
        return true;
    }

    // WrittenBuffersApart (resource.h). No ranges: true.
    bool Apart(const uint32_t* flat) const {
        uint64_t wr[64][2], rd[64][2];
        uint32_t nw = 0, nr = 0;
        for (const Range& r : ranges_) {
            uint32_t fetched[4];
            const uint32_t* v = &flat[r.at];
            if (!r.plain) {
                gcn_shader_fetch_buffer_sharp(sh_, r.index, flat, code_addr_, fetched);
                v = fetched;
            }
            uint64_t base = 1, bytes = 0; // the null V#
            if (v[3] >> 30 == 0) {
                const uint32_t stride = (v[1] >> 16) & 0x3FFFu;
                base = v[0] | (uint64_t)(v[1] & 0xFFu) << 32;
                bytes = (uint64_t)(stride ? stride : 1) * v[2];
            }
            uint64_t* o = r.written ? wr[nw++] : rd[nr++];
            o[0] = base & ~3ull;
            o[1] = (base + bytes + 3) & ~3ull;
        }
        for (uint32_t i = 0; i < nw; ++i)
            for (uint32_t k = 0; k < nr; ++k)
                if (wr[i][0] < rd[k][1] && rd[k][0] < wr[i][1]) return false;
        return true;
    }

    const gcn_shader* sh_ = nullptr;
    uint64_t code_addr_ = 0;
    uint32_t flat_dw_ = 0, num_samplers_ = 0;
    bool usable_ = false, compute_ = false;
    std::vector<Word> words_;
    std::vector<Addr> addrs_;
    std::vector<Size> sizes_;
    std::vector<Range> ranges_;
    std::vector<Draw> draws_;
    mutable uint32_t last_ = 0; // of draws_: the one looked at first
    mutable std::vector<uint32_t> compared_;
};

} // namespace ps4gnm_fit
