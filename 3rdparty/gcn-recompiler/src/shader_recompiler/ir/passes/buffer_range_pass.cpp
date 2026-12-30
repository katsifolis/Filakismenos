// SPDX-FileCopyrightText: Copyright 2026 PS4Recomp contributors
// SPDX-License-Identifier: GPL-2.0-or-later

// Range checks of buffer loads, one per record instead of one per dword.
//
// A load past the end of its buffer returns 0, dword by dword. Without robust buffer access
// (Metal) the shader checks every dword itself, with a select of the index and one of the value,
// which also keeps the host compiler from joining the dwords of a vector or a struct. Two facts
// about the size of the V# (ProvenBufferRange, part of the specialization) make most of it
// unnecessary without changing any result:
//  - A load at a constant address lies in the buffer: no check.
//  - The size is a multiple of the record 1 << record_shift: of an address split into a base that
//    is a multiple of the record and a constant offset inside of it, base + offset is in range if
//    and only if base is. Loads that share a base are rewritten to that form and flagged
//    (BufferInstInfo::record); the backend reads them through one pointer, to the record or, past
//    the end, to a record of zeros behind the flattened user data.
//
// A buffer with loads of the first kind only, in a shader that writes no buffer
// (BufferResource::const_only), is declared in Metal's constant address space with the size those
// loads need (EmitContext::DefineBuffers). Nothing can change it while the shader runs, so the
// host compiler may read it once per dispatch or draw, before the first thread, also what the
// guest loads in a branch or after a barrier: with `device` it repeats those loads per thread.
// Not in vertex shaders: reading ahead costs a little per draw, and theirs are many and small
// (a pass of 1,400 draws: 3 % more vertex time on M4).

#include <algorithm>
#include <bit>
#include <map>
#include <optional>
#include <tuple>
#include <unordered_map>
#include <vector>

#include "shader_recompiler/ir/ir_emitter.h"
#include "shader_recompiler/ir/operand_helper.h"
#include "shader_recompiler/ir/passes/ir_passes.h"
#include "shader_recompiler/ir/program.h"
#include "shader_recompiler/profile.h"

namespace Shader::Optimization {

namespace {

// A flatbuf binding is added for the zero record only while the stage has Metal slots to spare.
constexpr size_t MaxBuffersToAddFlatbuf = 16;

struct LoadShape {
    IR::Type type; // of an element; the address counts elements
    u32 size_log2; // bytes of an element
    u32 elements;
};

std::optional<LoadShape> GetLoadShape(const IR::Inst& inst) {
    switch (inst.GetOpcode()) {
    case IR::Opcode::LoadBufferU8:
        return LoadShape{IR::Type::U8, 0, 1};
    case IR::Opcode::LoadBufferU16:
        return LoadShape{IR::Type::U16, 1, 1};
    case IR::Opcode::ReadConstBuffer:
    case IR::Opcode::LoadBufferU32:
        return LoadShape{IR::Type::U32, 2, 1};
    case IR::Opcode::LoadBufferU32x2:
        return LoadShape{IR::Type::U32, 2, 2};
    case IR::Opcode::LoadBufferU32x3:
        return LoadShape{IR::Type::U32, 2, 3};
    case IR::Opcode::LoadBufferU32x4:
        return LoadShape{IR::Type::U32, 2, 4};
    case IR::Opcode::LoadBufferF32:
        return LoadShape{IR::Type::F32, 2, 1};
    case IR::Opcode::LoadBufferF32x2:
        return LoadShape{IR::Type::F32, 2, 2};
    case IR::Opcode::LoadBufferF32x3:
        return LoadShape{IR::Type::F32, 2, 3};
    case IR::Opcode::LoadBufferF32x4:
        return LoadShape{IR::Type::F32, 2, 4};
    case IR::Opcode::LoadBufferU64:
        return LoadShape{IR::Type::U64, 3, 1};
    default:
        return std::nullopt;
    }
}

// Address arithmetic as value-numbered nodes, all modulo 2^32 like the instructions they stand for.
class AddressTree {
public:
    struct Split { // address == base + offset
        u32 base;
        u32 offset;
    };

    Split SplitAddress(const IR::Value& value) {
        if (value.IsImmediate()) {
            return {Zero(), value.U32()};
        }
        IR::Inst* const inst = value.Inst();
        if (const auto it = splits.find(inst); it != splits.end()) {
            return it->second;
        }
        const Split split = SplitInst(inst);
        splits.emplace(inst, split);
        return split;
    }

    // Known zero bits at the bottom of a node.
    u32 Alignment(u32 node) const {
        return nodes[node].align;
    }

    // `node` plus the multiple `offset` of its alignment.
    u32 AddConstant(u32 node, u32 offset) {
        return offset ? Make(Op::AddImm, node, offset, {}) : node;
    }

    // Instructions for `node` in front of the emitter's insertion point. Only the leaves are
    // instructions of the program: they dominate the load whose address led to them.
    IR::U32 Build(IR::IREmitter& ir, u32 index, std::unordered_map<u32, IR::U32>& built) const {
        if (const auto it = built.find(index); it != built.end()) {
            return it->second;
        }
        const Node& node = nodes[index];
        const IR::U32 value = [&]() -> IR::U32 {
            switch (node.op) {
            case Op::Zero:
                return ir.Imm32(0U);
            case Op::Leaf:
                return IR::U32{IR::Value{node.inst}};
            case Op::Add:
                return IR::U32{ir.IAdd(Build(ir, node.a, built), Build(ir, node.b, built))};
            case Op::AddImm:
                return IR::U32{ir.IAdd(Build(ir, node.a, built), ir.Imm32(node.b))};
            case Op::MulImm:
                return std::has_single_bit(node.b)
                           ? IR::U32{ir.ShiftLeftLogical(Build(ir, node.a, built),
                                                         ir.Imm32(u32(std::countr_zero(node.b))))}
                           : IR::U32{ir.IMul(Build(ir, node.a, built), ir.Imm32(node.b))};
            case Op::ShrImm:
                return IR::U32{ir.ShiftRightLogical(Build(ir, node.a, built), ir.Imm32(node.b))};
            case Op::SarImm:
                return IR::U32{ir.ShiftRightArithmetic(Build(ir, node.a, built), ir.Imm32(node.b))};
            }
            UNREACHABLE();
        }();
        built.emplace(index, value);
        return value;
    }

private:
    enum class Op : u32 { Zero, Leaf, Add, AddImm, MulImm, ShrImm, SarImm };
    struct Node {
        Op op;
        u32 a; // node
        u32 b; // node (Add) or constant
        IR::Inst* inst;
        u32 align;
    };

    u32 Zero() {
        return Make(Op::Zero, 0, 0, {});
    }

    u32 Make(Op op, u32 a, u32 b, IR::Inst* inst) {
        if (op == Op::Add) {
            if (nodes[a].op == Op::Zero) {
                return b;
            }
            if (nodes[b].op == Op::Zero) {
                return a;
            }
            if (a > b) {
                std::swap(a, b);
            }
        }
        const auto [it, is_new] = numbers.try_emplace({op, a, b, inst}, u32(nodes.size()));
        if (is_new) {
            nodes.push_back({op, a, b, inst, KnownAlignment(op, a, b, inst)});
        }
        return it->second;
    }

    u32 KnownAlignment(Op op, u32 a, u32 b, const IR::Inst* inst) const {
        switch (op) {
        case Op::Zero:
            return 32;
        case Op::Leaf:
            return inst->GetOpcode() == IR::Opcode::BitwiseAnd32 && inst->Arg(1).IsImmediate()
                       ? u32(std::countr_zero(inst->Arg(1).U32()))
                       : 0;
        case Op::Add:
            return std::min(nodes[a].align, nodes[b].align);
        case Op::AddImm:
            return std::min(nodes[a].align, u32(std::countr_zero(b)));
        case Op::MulImm:
            return std::min(nodes[a].align + u32(std::countr_zero(b)), 32U);
        case Op::ShrImm:
        case Op::SarImm:
            return nodes[a].align > b ? nodes[a].align - b : 0;
        }
        UNREACHABLE();
    }

    Split Leaf(IR::Inst* inst) {
        return {Make(Op::Leaf, 0, 0, inst), 0};
    }

    Split SplitInst(IR::Inst* inst) {
        const auto constant = [&](size_t i) { return inst->Arg(i).IsImmediate(); };
        switch (inst->GetOpcode()) {
        case IR::Opcode::IAdd32: {
            const Split a = SplitAddress(inst->Arg(0));
            const Split b = SplitAddress(inst->Arg(1));
            return {Make(Op::Add, a.base, b.base, {}), a.offset + b.offset};
        }
        case IR::Opcode::IMul32: {
            if (constant(0) == constant(1)) {
                return Leaf(inst);
            }
            const u32 k = inst->Arg(constant(0) ? 0 : 1).U32();
            return Multiply(SplitAddress(inst->Arg(constant(0) ? 1 : 0)), k);
        }
        case IR::Opcode::ShiftLeftLogical32:
            if (!constant(1) || inst->Arg(1).U32() > 31) {
                return Leaf(inst);
            }
            return Multiply(SplitAddress(inst->Arg(0)), 1U << inst->Arg(1).U32());
        case IR::Opcode::BitwiseAnd32: {
            if (!constant(1)) {
                return Leaf(inst);
            }
            // A mask of bits the base does not have
            const u32 mask = inst->Arg(1).U32();
            const Split a = SplitAddress(inst->Arg(0));
            return u32(std::bit_width(mask)) <= Alignment(a.base) ? Split{Zero(), a.offset & mask}
                                                                 : Leaf(inst);
        }
        case IR::Opcode::ShiftRightLogical32:
        case IR::Opcode::ShiftRightArithmetic32: {
            if (!constant(1) || inst->Arg(1).U32() > 31) {
                return Leaf(inst);
            }
            const u32 k = inst->Arg(1).U32();
            const Split a = SplitAddress(inst->Arg(0));
            const u32 align = std::min(Alignment(a.base), 31U);
            if (align < k) {
                return Leaf(inst);
            }
            // The part of the offset below the alignment of the base never carries into it.
            const u32 inside = a.offset & ((1U << align) - 1);
            const u32 base = AddConstant(a.base, a.offset - inside);
            const Op op = inst->GetOpcode() == IR::Opcode::ShiftRightLogical32 ? Op::ShrImm
                                                                               : Op::SarImm;
            return {k ? Make(op, base, k, {}) : base, inside >> k};
        }
        default:
            return Leaf(inst);
        }
    }

    Split Multiply(const Split& a, u32 k) {
        if (k == 0 || nodes[a.base].op == Op::Zero) {
            return {Zero(), a.offset * k};
        }
        if (nodes[a.base].op == Op::MulImm && nodes[a.base].b * k != 0) {
            return {Make(Op::MulImm, nodes[a.base].a, nodes[a.base].b * k, {}), a.offset * k};
        }
        return {k == 1 ? a.base : Make(Op::MulImm, a.base, k, {}), a.offset * k};
    }

    std::vector<Node> nodes;
    std::map<std::tuple<Op, u32, u32, IR::Inst*>, u32> numbers;
    std::unordered_map<const IR::Inst*, Split> splits;
};

struct RecordLoad {
    IR::Inst* inst;
    LoadShape shape;
    u32 handle;
    AddressTree::Split address;
};

// A load's record of at most 1 << shift bytes: its base and the load's place inside of it.
struct RecordSlot {
    u32 base;       // node
    u32 offset;     // elements
    u64 byte_mask;  // bytes of the record the load reads
};

std::optional<RecordSlot> GetRecordSlot(AddressTree& tree, const RecordLoad& load, u32 shift) {
    if (shift <= load.shape.size_log2) {
        return std::nullopt;
    }
    const u32 length = 1U << std::min(tree.Alignment(load.address.base), shift - load.shape.size_log2);
    const u32 offset = load.address.offset & (length - 1);
    if (offset + load.shape.elements > length) {
        return std::nullopt;
    }
    const u32 bytes = load.shape.elements << load.shape.size_log2;
    return RecordSlot{
        .base = tree.AddConstant(load.address.base, load.address.offset - offset),
        .offset = offset,
        .byte_mask = ((u64{1} << bytes) - 1) << (offset << load.shape.size_log2),
    };
}

// The bytes read of every record, by buffer, element size and base.
using RecordMap = std::map<std::tuple<u32, u32, u32>, u64>;

// One element alone is as cheap with its own check, a pointer to its record is not shared.
bool IsShared(u64 byte_mask, u32 size_log2) {
    return std::popcount(byte_mask) > (1 << size_log2);
}

} // Anonymous namespace

void BufferRangePass(IR::Program& program, const Profile& profile) {
    Info& info = program.info;
    const bool plain_vertex =
        info.hw_stage == HwStage::Vertex && info.sw_stage == SwStage::Vertex;
    if ((info.hw_stage != HwStage::Compute && info.hw_stage != HwStage::Fragment &&
         !plain_vertex) ||
        info.uses_guest_memory ||
        !profile.needs_buffer_bounds_checks || profile.needs_buffer_offsets) {
        return;
    }

    AddressTree tree;
    std::vector<RecordLoad> loads;
    const bool writes_buffers =
        std::ranges::any_of(info.buffers, [](const BufferResource& desc) {
            return desc.is_written && desc.buffer_type == BufferType::Guest;
        });
    for (BufferResource& desc : info.buffers) {
        desc.const_only =
            desc.buffer_type == BufferType::Guest && !writes_buffers && !plain_vertex;
    }
    for (IR::Block* const block : program.blocks) {
        for (IR::Inst& inst : block->Instructions()) {
            const auto shape = GetLoadShape(inst);
            if (!shape) {
                if (inst.GetOpcode() == IR::Opcode::LoadBufferFormatF32) {
                    info.buffers[inst.Arg(IR::LoadBufferArgs::Handle).U32()].const_only = false;
                }
                continue;
            }
            const u32 handle = inst.Arg(IR::LoadBufferArgs::Handle).U32();
            BufferResource& desc = info.buffers[handle];
            if (desc.buffer_type != BufferType::Guest) {
                continue;
            }
            const IR::Value address = inst.Arg(IR::LoadBufferArgs::Address);
            if (address.IsImmediate()) {
                const u64 end = (u64{address.U32()} + shape->elements) << shape->size_log2;
                if (end <= MaxBufferConstBytes) {
                    desc.const_bytes = std::max(desc.const_bytes, u32(end));
                    continue;
                }
                desc.const_only = false;
                continue;
            }
            desc.const_only = false;
            if (shape->size_log2 <= 2) {
                loads.push_back({&inst, *shape, handle, tree.SplitAddress(address)});
            }
        }
    }

    if (!info.has_flatbuf && info.buffers.size() >= MaxBuffersToAddFlatbuf) {
        return;
    }
    RecordMap records;
    for (const RecordLoad& load : loads) {
        if (const auto slot = GetRecordSlot(tree, load, MaxBufferRecordShift)) {
            records[{load.handle, load.shape.size_log2, slot->base}] |= slot->byte_mask;
        }
    }
    bool any = false;
    for (const auto& [key, byte_mask] : records) {
        const auto [handle, size_log2, base] = key;
        if (IsShared(byte_mask, size_log2)) {
            u8& shift = info.buffers[handle].record_shift;
            shift = std::max(shift, u8(std::bit_width(u32(std::bit_width(byte_mask)) - 1)));
            any = true;
        }
    }
    if (!any) {
        return;
    }

    // The same for every permutation, whatever the sizes of its buffers: they share a layout.
    if (!info.has_flatbuf) {
        info.buffers.push_back({
            .used_types = IR::Type::U32,
            .buffer_type = BufferType::Flatbuf,
        });
        info.has_flatbuf = true;
    }
    constexpr u32 zero_record_dwords = (1U << MaxBufferRecordShift) / sizeof(u32);
    info.zero_record_dw = info.srt_info.flattened_bufsize_dw;
    info.srt_info.flattened_bufsize_dw += zero_record_dwords;
    info.flattened_ud_buf.resize(info.srt_info.flattened_bufsize_dw);
    const auto flatbuf = std::ranges::find(info.buffers, BufferType::Flatbuf, &BufferResource::buffer_type);

    // Again, with records no longer than the size of each buffer proves
    std::vector<u32> shifts;
    for (const BufferResource& desc : info.buffers) {
        shifts.push_back(ProvenBufferRange(desc, desc.GetSharp(info)).record_shift);
    }
    records.clear();
    std::unordered_map<const IR::Inst*, std::pair<const RecordLoad*, RecordSlot>> slots;
    for (const RecordLoad& load : loads) {
        if (const auto slot = GetRecordSlot(tree, load, shifts[load.handle])) {
            records[{load.handle, load.shape.size_log2, slot->base}] |= slot->byte_mask;
            slots.emplace(load.inst, std::pair{&load, *slot});
        }
    }
    for (IR::Block* const block : program.blocks) {
        std::unordered_map<u32, IR::U32> built; // what this part of the block has computed
        for (IR::Inst& inst : block->Instructions()) {
            switch (inst.GetOpcode()) {
            case IR::Opcode::PredicatedBegin:
            case IR::Opcode::PredicatedEnd:
            case IR::Opcode::PredicatedEndU32:
            case IR::Opcode::PredicatedEndU64:
            case IR::Opcode::PredicatedEndF32:
                built.clear();
                continue;
            default:
                break;
            }
            const auto it = slots.find(&inst);
            if (it == slots.end()) {
                continue;
            }
            const auto& [load, slot] = it->second;
            const u32 size_log2 = load->shape.size_log2;
            if (!IsShared(records[{load->handle, size_log2, slot.base}], size_log2)) {
                continue;
            }
            IR::IREmitter ir{*block, IR::Block::InstructionList::s_iterator_to(inst)};
            const IR::U32 base = tree.Build(ir, slot.base, built);
            inst.SetArg(IR::LoadBufferArgs::Address, ir.IAdd(base, ir.Imm32(slot.offset)));
            auto flags = inst.Flags<IR::BufferInstInfo>();
            flags.record.Assign(1);
            inst.SetFlags(flags);
            flatbuf->used_types |= load->shape.type;
        }
    }
    DeadCodeEliminationPass(program);
}

} // namespace Shader::Optimization
