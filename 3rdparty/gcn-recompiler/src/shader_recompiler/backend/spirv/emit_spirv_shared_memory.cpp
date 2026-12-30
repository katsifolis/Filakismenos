// SPDX-FileCopyrightText: Copyright 2021 yuzu Emulator Project
// SPDX-License-Identifier: GPL-2.0-or-later

#include <algorithm>
#include <bit>
#include <limits>

#include "shader_recompiler/backend/spirv/emit_spirv_instructions.h"
#include "shader_recompiler/backend/spirv/spirv_emit_context.h"
#include "shader_recompiler/ir/microinstruction.h"
#include "shader_recompiler/runtime_info.h"

namespace Shader::Backend::SPIRV {

namespace {

/// PS4Recomp: an upper bound of an unsigned 32-bit value in every invocation, from the workgroup
/// size, constants and operations that cannot wrap within the bounds of their arguments. The
/// largest u32 when nothing is known (loop phis, memory, user data).
u32 UpperBound(const std::array<u32, 3>& wg, const IR::Value& value, u32 depth = 10) {
    constexpr u32 Unknown = std::numeric_limits<u32>::max();
    if (value.IsImmediate()) {
        return value.Type() == IR::Type::U32 ? value.U32() : Unknown;
    }
    if (depth == 0) {
        return Unknown;
    }
    const IR::Inst* const inst = value.Inst();
    const auto arg = [&](size_t i) { return UpperBound(wg, inst->Arg(i), depth - 1); };
    const auto fits = [](u64 v) { return v < Unknown ? static_cast<u32>(v) : Unknown; };
    const auto below = [&](size_t i, u32 limit) {
        return inst->Arg(i).IsImmediate() && inst->Arg(i).U32() < limit;
    };
    switch (inst->GetOpcode()) {
    case IR::Opcode::GetAttributeU32:
        switch (inst->Arg(0).Attribute()) {
        case IR::Attribute::LocalInvocationId:
            return below(1, 3) ? wg[inst->Arg(1).U32()] - 1 : Unknown;
        case IR::Attribute::LocalInvocationIndex:
            return wg[0] * wg[1] * wg[2] - 1;
        default:
            return Unknown;
        }
    case IR::Opcode::IAdd32:
        return fits(u64{arg(0)} + arg(1));
    case IR::Opcode::IMul32:
        return fits(u64{arg(0)} * arg(1));
    case IR::Opcode::ShiftLeftLogical32:
        return below(1, 32) ? fits(u64{arg(0)} << inst->Arg(1).U32()) : Unknown;
    case IR::Opcode::ShiftRightLogical32:
        return below(1, 32) ? arg(0) >> inst->Arg(1).U32() : Unknown;
    case IR::Opcode::BitwiseAnd32:
    case IR::Opcode::UMin32:
        return std::min(arg(0), arg(1));
    case IR::Opcode::UMax32:
        return std::max(arg(0), arg(1));
    case IR::Opcode::BitwiseOr32:
    case IR::Opcode::BitwiseXor32: // no bit above the highest one of either argument
        return static_cast<u32>((u64{1} << std::bit_width(arg(0) | arg(1))) - 1);
    case IR::Opcode::SelectU32:
        return std::max(arg(1), arg(2));
    case IR::Opcode::BitFieldUExtract:
        return below(1, 32) && below(2, 32)
                   ? std::min(arg(0) >> inst->Arg(1).U32(), (1u << inst->Arg(2).U32()) - 1)
                   : Unknown;
    case IR::Opcode::BitFieldSExtract: { // the low bits of a value whose sign bit there is clear
        if (!below(1, 1) || !below(2, 33) || inst->Arg(2).U32() == 0) {
            return Unknown;
        }
        const u32 bound = arg(0);
        return bound < (1u << (inst->Arg(2).U32() - 1)) ? bound : Unknown;
    }
    default:
        return Unknown;
    }
}

/// The index of the element of 1 << shift bytes at a byte offset of the shared memory.
/// PS4Recomp: the constant of `(base + constant) >> shift` is added after the shift when it is a
/// multiple of the element size and the sum cannot wrap, which gives the same index: base >> shift
/// is then shared by the accesses, and the constant becomes part of the load's address. The Metal
/// compiler does not do it (it does not know that the sum cannot wrap).
Id SharedIndex(EmitContext& ctx, const IR::Value& offset, u32 shift) {
    const Id shift_id{ctx.ConstU32(shift)};
    if (!offset.IsImmediate() && offset.Inst()->GetOpcode() == IR::Opcode::IAdd32) {
        const IR::Inst* const add = offset.Inst();
        const size_t imm = add->Arg(0).IsImmediate() ? 0 : 1;
        const IR::Value base{add->Arg(1 - imm)};
        if (add->Arg(imm).IsImmediate() && !base.IsImmediate()) {
            const u32 constant = add->Arg(imm).U32();
            const u64 bound = UpperBound(ctx.runtime_info.hw.cs.workgroup_size, base);
            if (constant % (1u << shift) == 0 &&
                bound + constant < std::numeric_limits<u32>::max()) {
                return ctx.OpIAdd(ctx.U32[1],
                                  ctx.OpShiftRightLogical(ctx.U32[1], ctx.Def(base), shift_id),
                                  ctx.ConstU32(constant >> shift));
            }
        }
    }
    return ctx.OpShiftRightLogical(ctx.U32[1], ctx.Def(offset), shift_id);
}

} // namespace

Id EmitLoadSharedU16(EmitContext& ctx, const IR::Value& offset) {
    const Id index{SharedIndex(ctx, offset, 1)};
    const Id pointer = ctx.EmitSharedMemoryAccess(ctx.shared_u16, ctx.shared_memory_u16, index);
    return ctx.OpLoad(ctx.U16, pointer);
}

Id EmitLoadSharedU32(EmitContext& ctx, const IR::Value& offset) {
    const Id index{SharedIndex(ctx, offset, 2)};
    const Id pointer = ctx.EmitSharedMemoryAccess(ctx.shared_u32, ctx.shared_memory_u32, index);
    return ctx.OpLoad(ctx.U32[1], pointer);
}

Id EmitLoadSharedU64(EmitContext& ctx, const IR::Value& offset) {
    const Id index{SharedIndex(ctx, offset, 3)};
    const Id pointer = ctx.EmitSharedMemoryAccess(ctx.shared_u64, ctx.shared_memory_u64, index);
    return ctx.OpLoad(ctx.U64, pointer);
}

void EmitWriteSharedU16(EmitContext& ctx, const IR::Value& offset, Id value) {
    const Id index{SharedIndex(ctx, offset, 1)};
    const Id pointer = ctx.EmitSharedMemoryAccess(ctx.shared_u16, ctx.shared_memory_u16, index);
    ctx.OpStore(pointer, value);
}

void EmitWriteSharedU32(EmitContext& ctx, const IR::Value& offset, Id value) {
    const Id index{SharedIndex(ctx, offset, 2)};
    const Id pointer = ctx.EmitSharedMemoryAccess(ctx.shared_u32, ctx.shared_memory_u32, index);
    ctx.OpStore(pointer, value);
}

void EmitWriteSharedU64(EmitContext& ctx, const IR::Value& offset, Id value) {
    const Id index{SharedIndex(ctx, offset, 3)};
    const Id pointer = ctx.EmitSharedMemoryAccess(ctx.shared_u64, ctx.shared_memory_u64, index);
    ctx.OpStore(pointer, value);
}

} // namespace Shader::Backend::SPIRV
