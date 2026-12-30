// SPDX-FileCopyrightText: Copyright 2026 shadPS4 Emulator Project
// SPDX-License-Identifier: GPL-2.0-or-later

#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <optional>
#include <unordered_map>
#include <unordered_set>
#include <vector>
#include "shader_recompiler/info.h"
#include "shader_recompiler/ir/microinstruction.h"
#include "shader_recompiler/ir/value.h"

namespace Shader::Optimization {

// PS4Recomp: whether every lane of a wave holds the same value. Conservative: a value is uniform
// only when nothing it is computed from can differ between lanes: lane and invocation ids,
// per-lane attributes, phis, cross-lane operations (including per-lane tests of 64-bit masks,
// i.e. EXEC), and memory other lanes may write (workgroup memory, guest memory, images, buffers
// the shader writes, atomics). User data and buffer loads (vector or scalar) are uniform when
// their address is, if nothing can write the memory during the dispatch: the buffers the CPU
// fills (the flattened user data, clip planes) always; other buffers only when the shader writes
// no buffer and no guest memory (buffer atomics count as writes), or when no buffer it writes
// overlaps one it only reads (WrittenBuffersApart): that depends on the V#s, so a translation that
// used it is only valid for dispatches whose V#s are apart too (Info::needs_buffers_apart). Like
// the renderer's hazard tracking this compares guest addresses. Images do not count: the
// renderer binds every image as a Metal texture of its own, never as a view of a guest buffer, so
// an image store cannot change what a buffer load reads during the dispatch. Otherwise a store
// through another binding
// (two V#s over one buffer), through a V# loaded at run time, or from another workgroup could
// land between the loads of the two 32-lane halves of a wave, which on Metal read memory at
// different times where GCN's one wave-wide load gives every lane the same value; an `if` on such
// a value around a barrier would then hang the GPU. Writes by other GPU work running at the same
// time are a race in the guest program and are not considered. A value made of invocation ids is
// uniform when the bits that differ between lanes are shifted or masked out (LaneBitsOf): the 32
// pixel tile of an 8x8 workgroup, (group * 8 + local) >> 5. Everything it calls uniform is also
// the same in every wave of the workgroup.
class WaveUniformity {
public:
    // `scalar_state_` (predicate_wave64_pass.cpp): scalar registers, SCC, the VCC halves, M0 and
    // the results of v_readlane / v_readfirstlane count as the same in every lane of a wave, as
    // they are where scalar register writes are masked per wave. Such values can differ between
    // waves, so with it IsUniform says "the same in every lane of each wave".
    // `wave_gotos` (with scalar_state): the structurizer's goto variables that hold one value per
    // wave (predicate_wave64_pass.cpp masks their writes per wave).
    // `uniform_phis` (uniform_readfirstlane_pass.cpp): phis that count as uniform. IsUniform then
    // only speaks of lanes that execute the value's block together.
    // `workgroup_size`: of the shader, or nullptr (invocation ids then count as unbounded).
    explicit WaveUniformity(Info& info_, const std::array<u32, 3>* workgroup_size_,
                            bool scalar_state_ = false,
                            const std::unordered_set<u32>* wave_gotos_ = nullptr,
                            const std::unordered_set<const IR::Inst*>* uniform_phis_ = nullptr)
        : info{info_}, workgroup_size{workgroup_size_}, scalar_state{scalar_state_}, wave_gotos{wave_gotos_},
          uniform_phis{uniform_phis_}, writes_memory{WritesMemory(info_)},
          writes_only_apart{writes_memory && WritesOnlyGuestBuffers(info_) &&
                            WrittenBuffersApart(info_.buffers, info_)} {}

    // The shader may write memory a buffer binding reads: a buffer it writes (other than the
    // renderer's own fault, GDS and workgroup memory buffers, which no V# reaches; buffer atomics
    // mark their buffer written), or guest memory through V#s loaded at run time.
    static bool WritesMemory(const Info& info) {
        if (info.uses_guest_memory) {
            return true;
        }
        for (const BufferResource& b : info.buffers) {
            if (b.is_written && (b.buffer_type == BufferType::Guest || b.buffer_type == BufferType::BdaPagetable)) {
                return true;
            }
        }
        return false;
    }

    // The V#s bound to the shader name all the memory it writes.
    static bool WritesOnlyGuestBuffers(const Info& info) {
        return !info.uses_guest_memory && std::ranges::none_of(info.buffers, [](const BufferResource& b) {
            return b.is_written && b.buffer_type == BufferType::BdaPagetable;
        });
    }

    bool IsUniform(const IR::Value& value) {
        if (value.IsImmediate()) {
            return true;
        }
        IR::Inst* const root = value.Inst();
        if (const auto it = known.find(root); it != known.end()) {
            return it->second;
        }
        // Post-order walk: an instruction is decided once its arguments are, or by itself.
        stack.clear();
        stack.push_back({root, 0});
        while (!stack.empty()) {
            Frame& top = stack.back();
            IR::Inst* const inst = top.inst;
            if (top.next_arg == 0) {
                if (const std::optional<bool> own = OwnUniformity(*inst)) {
                    known[inst] = *own;
                    stack.pop_back();
                    continue;
                }
            }
            std::optional<bool> decided;
            while (top.next_arg < inst->NumArgs()) {
                const IR::Value arg = inst->Arg(top.next_arg);
                if (!arg.IsImmediate()) {
                    const auto it = known.find(arg.Inst());
                    if (it == known.end()) {
                        break; // decide the argument first
                    }
                    if (!it->second) {
                        decided = false;
                        break;
                    }
                }
                ++top.next_arg;
            }
            if (!decided && top.next_arg < inst->NumArgs()) {
                IR::Inst* const arg_inst = inst->Arg(top.next_arg).Inst();
                stack.push_back({arg_inst, 0}); // invalidates `top`
                continue;
            }
            if (!decided.value_or(true) && CanDropLaneBits(inst->GetOpcode())) {
                decided = LaneBitsOf(IR::Value{inst}, MaxLaneBitsDepth).varying == 0;
            }
            known[inst] = decided.value_or(true);
            stack.pop_back();
        }
        return known.at(root);
    }

private:
    struct Frame {
        IR::Inst* inst;
        size_t next_arg;
    };

    // Uniformity decided by the instruction itself, or nullopt when its arguments decide it.
    std::optional<bool> OwnUniformity(const IR::Inst& inst) const {
        if (inst.MayHaveSideEffects()) {
            return false;
        }
        if (uniform_phis && inst.GetOpcode() == IR::Opcode::Phi) {
            return uniform_phis->contains(&inst);
        }
        if (scalar_state) {
            switch (inst.GetOpcode()) {
            case IR::Opcode::GetScalarRegister:
            case IR::Opcode::GetScc:
            case IR::Opcode::GetVccLo:
            case IR::Opcode::GetVccHi:
            case IR::Opcode::GetM0:
            case IR::Opcode::ReadLane:
            case IR::Opcode::ReadFirstLane:
            case IR::Opcode::WaveAny:
                return true;
            case IR::Opcode::GetGotoVariable:
                if (wave_gotos && wave_gotos->contains(inst.Arg(0).U32())) {
                    return true;
                }
                break;
            default:
                break;
            }
        }
        switch (inst.GetOpcode()) {
        case IR::Opcode::LoadBufferU8:
        case IR::Opcode::LoadBufferU16:
        case IR::Opcode::LoadBufferU32:
        case IR::Opcode::LoadBufferU32x2:
        case IR::Opcode::LoadBufferU32x3:
        case IR::Opcode::LoadBufferU32x4:
        case IR::Opcode::LoadBufferU64:
        case IR::Opcode::LoadBufferF32:
        case IR::Opcode::LoadBufferF32x2:
        case IR::Opcode::LoadBufferF32x3:
        case IR::Opcode::LoadBufferF32x4:
        case IR::Opcode::LoadBufferFormatF32:
        case IR::Opcode::ReadConstBuffer: {
            // memory nothing writes during the dispatch: decided by the address
            const IR::Value binding = inst.Arg(0);
            if (!binding.IsImmediate() || binding.U32() >= info.buffers.size()) {
                return false;
            }
            const BufferResource& b = info.buffers[binding.U32()];
            if (b.is_written) {
                return false;
            }
            const bool cpu_filled = b.buffer_type == BufferType::Flatbuf || b.buffer_type == BufferType::ClipPlanes;
            if (!cpu_filled && writes_memory) {
                if (!writes_only_apart || b.buffer_type != BufferType::Guest) {
                    return false;
                }
                info.needs_buffers_apart = true;
            }
            return std::nullopt;
        }
        case IR::Opcode::LoadGuestU32:
        case IR::Opcode::ImageSampleRaw:
        case IR::Opcode::ImageSampleImplicitLod:
        case IR::Opcode::ImageSampleExplicitLod:
        case IR::Opcode::ImageSampleDrefImplicitLod:
        case IR::Opcode::ImageSampleDrefExplicitLod:
        case IR::Opcode::ImageGather:
        case IR::Opcode::ImageGatherDref:
        case IR::Opcode::ImageQueryDimensions:
        case IR::Opcode::ImageQueryLod:
        case IR::Opcode::ImageGradient:
        case IR::Opcode::ImageRead:
        case IR::Opcode::GetAttributeU1:
        case IR::Opcode::GetScc:
        case IR::Opcode::GetExec:
        case IR::Opcode::GetVcc:
        case IR::Opcode::GetVccLo:
        case IR::Opcode::GetVccHi:
        case IR::Opcode::GetM0:
        case IR::Opcode::GetScalarRegister:
        case IR::Opcode::GetVectorRegister:
        case IR::Opcode::GetVirtualRegister:
        case IR::Opcode::GetGotoVariable:
        case IR::Opcode::GetPatch:
        case IR::Opcode::GetTessGenericAttribute:
        case IR::Opcode::ReadTcsGenericOuputAttribute:
        case IR::Opcode::Phi:
        case IR::Opcode::LaneId:
        case IR::Opcode::WarpId:
        case IR::Opcode::QuadBroadcast:
        case IR::Opcode::QuadAny:
        case IR::Opcode::Shuffle:
        case IR::Opcode::ShuffleXor:
        case IR::Opcode::ReadFirstLane:
        case IR::Opcode::ReadLane:
        case IR::Opcode::WriteLane:
        case IR::Opcode::Ballot:
        case IR::Opcode::BallotFindLsb:
        case IR::Opcode::InverseBallot:
        case IR::Opcode::GroupAny:
        case IR::Opcode::MaskedBitCount32:
        case IR::Opcode::DataAppend:
        case IR::Opcode::DataConsume:
        case IR::Opcode::LoadSharedU16:
        case IR::Opcode::LoadSharedU32:
        case IR::Opcode::LoadSharedU64:
            return false;
        case IR::Opcode::WorkgroupAny:
            // the same result in every invocation of the workgroup (predicate_wave64_pass.cpp)
            return true;
        case IR::Opcode::GetAttribute:
        case IR::Opcode::GetAttributeU32: {
            const IR::Attribute attr = inst.Arg(0).Attribute();
            return attr == IR::Attribute::WorkgroupId || attr == IR::Attribute::WorkgroupIndex;
        }
        default:
            return std::nullopt;
        }
    }

    // The bits of a 32-bit value that can differ between the lanes of a workgroup, and those that
    // are 0 in every lane.
    struct LaneBits {
        u32 varying;
        u32 zero;
    };
    static constexpr u32 MaxLaneBitsDepth = 6; // bounds the walk of shared operands

    static bool CanDropLaneBits(IR::Opcode op) {
        return op == IR::Opcode::ShiftRightLogical32 || op == IR::Opcode::BitwiseAnd32 ||
               op == IR::Opcode::BitFieldUExtract || op == IR::Opcode::BitFieldSExtract;
    }

    LaneBits LaneBitsOf(const IR::Value& value, u32 depth) const {
        constexpr LaneBits any{~0u, 0};
        if (value.IsImmediate()) {
            return {0, value.Type() == IR::Type::U32 ? ~value.U32() : 0};
        }
        const IR::Inst& inst = *value.Inst();
        const IR::Opcode op = inst.GetOpcode();
        if (op == IR::Opcode::GetAttributeU32 && workgroup_size &&
            inst.Arg(0).Attribute() == IR::Attribute::LocalInvocationId) {
            const u32 bits = std::bit_ceil((*workgroup_size)[inst.Arg(1).U32()]) - 1;
            return {bits, ~bits};
        }
        std::optional<bool> own = OwnUniformity(inst);
        if (!own && depth == 0) {
            // too deep to look at its bits: none varies if IsUniform decided that already
            const auto it = known.find(value.Inst());
            own = it != known.end() && it->second;
        }
        if (own) {
            return *own ? LaneBits{0, 0} : any;
        }
        const auto arg = [&](size_t i) { return LaneBitsOf(inst.Arg(i), depth - 1); };
        const auto low_zeros = [](const LaneBits& b) { return u32(std::countr_one(b.zero)); };
        const auto shl = [](u32 v, u32 n) { return n < 32 ? v << n : 0; };
        switch (op) {
        case IR::Opcode::IAdd32: {
            const LaneBits a = arg(0), b = arg(1);
            const u32 varying = a.varying | b.varying;
            if ((~a.zero & ~b.zero) == 0) {
                return {varying, a.zero & b.zero}; // no carries: a | b
            }
            // a carry can change every bit from the lowest varying one up
            const u32 zero = shl(1, std::min(low_zeros(a), low_zeros(b))) - 1;
            return {varying ? ~0u << std::countr_zero(varying) : 0, zero};
        }
        case IR::Opcode::IMul32: {
            const LaneBits a = arg(0), b = arg(1);
            const auto low_varying = [](const LaneBits& x) {
                return x.varying ? u32(std::countr_zero(x.varying)) : 32u;
            };
            // a change of a multiple of 2^n in one factor changes the product by a multiple of
            // 2^n times the other factor
            const u32 low = std::min(low_varying(a) + low_zeros(b), low_varying(b) + low_zeros(a));
            return {shl(~0u, low), shl(1, low_zeros(a) + low_zeros(b)) - 1};
        }
        case IR::Opcode::BitwiseAnd32: {
            const LaneBits a = arg(0), b = arg(1);
            const u32 zero = a.zero | b.zero;
            return {(a.varying | b.varying) & ~zero, zero};
        }
        case IR::Opcode::ShiftLeftLogical32:
        case IR::Opcode::ShiftRightLogical32: {
            if (!inst.Arg(1).IsImmediate() || inst.Arg(1).U32() >= 32) {
                break;
            }
            const u32 n = inst.Arg(1).U32();
            const LaneBits a = arg(0);
            return op == IR::Opcode::ShiftLeftLogical32
                       ? LaneBits{a.varying << n, ~(~a.zero << n)}
                       : LaneBits{a.varying >> n, ~(~a.zero >> n)};
        }
        case IR::Opcode::BitFieldUExtract:
        case IR::Opcode::BitFieldSExtract: {
            if (!inst.Arg(1).IsImmediate() || !inst.Arg(2).IsImmediate()) {
                break;
            }
            const u32 offset = inst.Arg(1).U32(), count = inst.Arg(2).U32();
            if (count == 0 || count > 32 || offset > 32 - count) {
                break;
            }
            const u32 field = ~0u >> (32 - count);
            const LaneBits a = arg(0);
            const u32 varying = (a.varying >> offset) & field;
            const u32 ones = (~a.zero >> offset) & field;
            const u32 sign = 1u << (count - 1);
            if (op == IR::Opcode::BitFieldUExtract || !(ones & sign)) {
                return {varying, ~ones};
            }
            return varying & sign ? any : LaneBits{varying, 0};
        }
        default:
            break;
        }
        for (size_t i = 0; i < inst.NumArgs(); ++i) {
            if (arg(i).varying) {
                return any;
            }
        }
        return {0, 0};
    }

    Info& info;
    const std::array<u32, 3>* const workgroup_size;
    const bool scalar_state;
    const std::unordered_set<u32>* wave_gotos;
    const std::unordered_set<const IR::Inst*>* uniform_phis;
    const bool writes_memory; // WritesMemory(info)
    const bool writes_only_apart; // the memory it writes is not what its other bindings read
    std::unordered_map<IR::Inst*, bool> known;
    std::vector<Frame> stack;
};

} // namespace Shader::Optimization
