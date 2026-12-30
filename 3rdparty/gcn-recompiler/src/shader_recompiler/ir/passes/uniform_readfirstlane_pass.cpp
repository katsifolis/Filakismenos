// SPDX-FileCopyrightText: Copyright 2026 PS4Recomp contributors
// SPDX-License-Identifier: GPL-2.0-or-later

// PS4Recomp: removes the v_readfirstlane of wave64 compute shaders (run as 32-wide subgroups)
// whose operand is the same in every lane that executes it. Without this, one such read in a
// light loop makes PredicateWave64Pass run the whole loop in lock step over the workgroup, with
// barriers at every branch.
//
// Runs on the unstructured program in SSA form, where a loop counter still is a phi. A phi in the
// header of a natural loop is the same in all lanes that run one iteration together when the loop
// is entered by one edge, the value it is entered with is uniform there, and every back edge
// brings the same uniform value. This holds only inside the loop: lanes leave it in different
// iterations, so a value computed from the phi counts only where its use is in the loop too.
//
// With EXEC empty at the read, GCN returns lane 0's register, which can be older than the value
// this leaves. No lane is active then that could use it.

#include <algorithm>
#include <unordered_map>
#include <unordered_set>
#include <vector>
#include "shader_recompiler/frontend/control_flow_graph.h"
#include "shader_recompiler/info.h"
#include "shader_recompiler/ir/basic_block.h"
#include "shader_recompiler/ir/passes/ir_passes.h"
#include "shader_recompiler/ir/passes/wave_uniformity.h"
#include "shader_recompiler/ir/program.h"
#include "shader_recompiler/profile.h"
#include "shader_recompiler/runtime_info.h"

namespace Shader::Optimization {
namespace {

using BlockSet = std::unordered_set<const IR::Block*>;

// A register waterfall partitions EXEC by index. Each lane can do its relative reads
// in order with its own index in the first iteration.
bool CollapseRegisterGather(const IR::Program& program, const IR::Inst& read) {
    using Gcn::Opcode;
    using Gcn::OperandField;
    const auto* head = read.GetParent()->cfg_block;
    if (!head || head->cond != IR::Condition::Execnz || !read.Arg(1).IsPhi() ||
        head->end_index < head->begin_index + 2 || head->end_index > head->begin_index + 3) {
        return false;
    }
    const auto* body = head->branch_true;
    auto* tail = head->branch_false;
    if (!body || !tail || body->cond != IR::Condition::True || body->branch_true != tail ||
        body->num_predecessors != 1 || body->begin_index > body->end_index ||
        tail->branch_true != head || tail->num_predecessors != 2 ||
        (tail->cond != IR::Condition::Scc1 && tail->cond != IR::Condition::Execnz) ||
        tail->end_index != tail->begin_index + 1) {
        return false;
    }
    for (u32 i = body->begin_index; i <= body->end_index; ++i) {
        if (program.ins_list[i].opcode != Opcode::V_MOVRELS_B32) return false;
    }
    // Match EXEC & (first(index) == index), then subtract exactly these lanes.
    const auto* exec = read.Arg(1).Inst();
    const auto* match = head->ir_block->branch_cond.Inst()->Arg(0).TryInst();
    if (exec->GetParent() != head->ir_block || exec->NumArgs() != 2 || !match ||
        match->GetOpcode() != IR::Opcode::LogicalAnd || match->Arg(0) != read.Arg(1)) {
        return false;
    }
    const auto* eq = match->Arg(1).TryInst();
    const size_t back = exec->PhiBlock(0) == tail->ir_block ? 0 : 1;
    const auto* remain = exec->Arg(back).TryInst();
    if (!eq || eq->GetOpcode() != IR::Opcode::IEqual32 || eq->Arg(0).TryInst() != &read ||
        eq->Arg(1) != read.Arg(0) || !remain || tail->ir_block->branch_cond.Inst()->Arg(0).TryInst() != remain) {
        return false;
    }
    // Only the index, mask bookkeeping and VGPR reads. No other work may be serialized.
    const auto& first = program.ins_list[head->begin_index];
    const auto& cmp = program.ins_list[head->begin_index + 1];
    const auto& last = program.ins_list[head->end_index];
    const auto& next = program.ins_list[tail->begin_index];
    if (first.opcode != Opcode::V_READFIRSTLANE_B32 || first.src[0].field != OperandField::VectorGPR ||
        next.dst[0].field != OperandField::ExecLo) {
        return false;
    }
    if (head->end_index == head->begin_index + 2) {
        if (first.dst[0].field != OperandField::M0 || last.opcode != Opcode::S_AND_SAVEEXEC_B64 ||
            (cmp.opcode != Opcode::V_CMP_EQ_U32 && cmp.opcode != Opcode::V_CMP_EQ_I32) ||
            next.opcode != Opcode::S_XOR_B64 || remain->GetOpcode() != IR::Opcode::LogicalXor ||
            remain->Arg(0).TryInst() != match || remain->Arg(1) != read.Arg(1)) {
            return false;
        }
    } else {
        const auto& mov = program.ins_list[head->begin_index + 2];
        if (mov.opcode != Opcode::S_MOV_B32 || mov.dst[0].field != OperandField::M0 ||
            mov.src[0].code != first.dst[0].code || last.opcode != Opcode::S_ANDN2_B64 ||
            (cmp.opcode != Opcode::V_CMPX_EQ_U32 && cmp.opcode != Opcode::V_CMPX_EQ_I32) ||
            next.opcode != Opcode::S_MOV_B64 || remain->GetOpcode() != IR::Opcode::LogicalAnd) {
            return false;
        }
        // The separate remaining-lanes mask must start and advance in sync with EXEC.
        const auto* neg = remain->Arg(1).TryInst();
        const auto* mask = remain->Arg(0).TryInst();
        if (!neg || neg->GetOpcode() != IR::Opcode::LogicalNot || neg->Arg(0).TryInst() != match ||
            !mask || mask->GetOpcode() != IR::Opcode::Phi || mask->GetParent() != head->ir_block ||
            mask->NumArgs() != 2 || mask->PhiBlock(back) != tail->ir_block ||
            mask->Arg(back).TryInst() != remain || mask->Arg(1 - back) != exec->Arg(1 - back)) {
            return false;
        }
    }
    // The final M0, VCC and saved mask can differ. Only the gathered VGPRs may escape.
    for (const auto* block : {head->ir_block, body->ir_block, tail->ir_block}) {
        for (const IR::Inst& inst : block->Instructions()) {
            if (block == tail->ir_block && inst.GetOpcode() == IR::Opcode::Phi &&
                inst.GetRegTag().type == IR::RegType::VectorReg) {
                continue;
            }
            for (const auto& use : inst.Uses()) {
                const auto* user = use.user->GetParent();
                if (user != head->ir_block && user != body->ir_block && user != tail->ir_block) {
                    return false;
                }
            }
        }
    }
    tail->ir_block->branch_cond.Inst()->SetArg(0, IR::Value{false});
    return true;
}

// The blocks that reach `from` without passing `stop` (`from` included).
BlockSet ReachedFrom(const IR::Block* from, const IR::Block* stop) {
    BlockSet seen{from};
    std::vector<const IR::Block*> work{from};
    while (!work.empty()) {
        const IR::Block* block = work.back();
        work.pop_back();
        for (const IR::Block* pred : block->ImmPredecessors()) {
            if (pred != stop && seen.insert(pred).second) {
                work.push_back(pred);
            }
        }
    }
    return seen;
}

struct Loop {
    const IR::Block* entry{}; // the one predecessor outside the loop
    std::vector<const IR::Block*> latches;
    BlockSet blocks; // the header included
};

// The natural loop with this header, entry == nullptr when there is none or it has several entries.
Loop LoopOf(const IR::Block* header, const IR::Block* start) {
    Loop loop;
    loop.blocks.insert(header);
    u32 entries = 0;
    for (const IR::Block* pred : header->ImmPredecessors()) {
        if (pred == header) {
            loop.latches.push_back(pred);
            continue;
        }
        const BlockSet above = ReachedFrom(pred, header);
        if (above.contains(start)) {
            loop.entry = pred; // reached without the header
            ++entries;
        } else {
            loop.latches.push_back(pred);
            loop.blocks.insert(above.begin(), above.end());
        }
    }
    if (entries != 1 || loop.latches.empty()) {
        loop.entry = nullptr;
    }
    return loop;
}

class UniformReads {
public:
    explicit UniformReads(const IR::Program& program, const std::array<u32, 3>& workgroup_size_)
        : info{program.info}, workgroup_size{workgroup_size_} {
        const IR::Block* const start = program.blocks.front();
        for (const IR::Block* block : program.blocks) {
            if (block == start || block->ImmPredecessors().size() < 2) {
                continue;
            }
            Loop loop = LoopOf(block, start);
            if (!loop.entry) {
                continue;
            }
            loops.emplace(block, std::move(loop));
            for (const IR::Inst& inst : block->Instructions()) {
                if (inst.GetOpcode() == IR::Opcode::Phi) {
                    phis.insert(&inst);
                }
            }
        }
        // All of them are taken for uniform, those that contradict it are removed until none does.
        for (bool changed = true; changed;) {
            changed = false;
            WaveUniformity uniformity{info, &workgroup_size, false, nullptr, &phis};
            std::vector<const IR::Inst*> failed;
            for (const IR::Inst* phi : phis) {
                if (!PhiHolds(*phi, uniformity)) {
                    failed.push_back(phi);
                }
            }
            for (const IR::Inst* phi : failed) {
                phis.erase(phi);
                changed = true;
            }
        }
    }

    // `value` is the same in every lane that executes `block` together.
    bool IsUniformIn(const IR::Value& value, const IR::Block* block) const {
        WaveUniformity uniformity{info, &workgroup_size, false, nullptr, &phis};
        return IsUniformIn(value, block, uniformity);
    }

private:
    bool IsUniformIn(const IR::Value& value, const IR::Block* block, WaveUniformity& uniformity) const {
        if (!uniformity.IsUniform(value)) {
            return false;
        }
        if (value.IsImmediate()) {
            return true;
        }
        std::unordered_set<const IR::Inst*> seen{value.Inst()};
        std::vector<const IR::Inst*> work{value.Inst()};
        while (!work.empty()) {
            const IR::Inst* inst = work.back();
            work.pop_back();
            if (inst->GetOpcode() == IR::Opcode::Phi) {
                // its own operands are PhiHolds' business
                if (!loops.at(inst->GetParent()).blocks.contains(block)) {
                    return false;
                }
                continue;
            }
            for (size_t i = 0; i < inst->NumArgs(); ++i) {
                const IR::Value arg = inst->Arg(i);
                if (!arg.IsImmediate() && seen.insert(arg.Inst()).second) {
                    work.push_back(arg.Inst());
                }
            }
        }
        return true;
    }

    bool PhiHolds(const IR::Inst& phi, WaveUniformity& uniformity) const {
        const Loop& loop = loops.at(phi.GetParent());
        IR::Value next{};
        for (size_t i = 0; i < phi.NumArgs(); ++i) {
            const IR::Block* pred = phi.PhiBlock(i);
            const IR::Value arg = phi.Arg(i);
            if (!IsUniformIn(arg, pred, uniformity)) {
                return false;
            }
            if (pred == loop.entry) {
                continue;
            }
            if (!next.IsEmpty() && next != arg) {
                return false;
            }
            next = arg;
        }
        return true;
    }

    Info& info;
    const std::array<u32, 3>& workgroup_size;
    std::unordered_map<const IR::Block*, Loop> loops; // by header
    std::unordered_set<const IR::Inst*> phis;
};

// Removes the pure instructions without uses. DeadCodeEliminationPass cannot run before the phis
// are lowered: it drops register writes without uses, and a phi tagged with a register is lowered
// to a read of that register.
void RemoveUnusedValues(IR::Program& program) {
    for (IR::Block* block : program.post_order_blocks) {
        for (auto it = block->end(); it != block->begin();) {
            IR::Inst& inst = *--it;
            if (inst.GetOpcode() != IR::Opcode::Phi && inst.Type() != IR::Type::Void && !inst.HasUses() &&
                !inst.MayHaveSideEffects()) {
                inst.Invalidate();
            }
        }
    }
}

} // Anonymous namespace

void UniformReadFirstLanePass(IR::Program& program, const RuntimeInfo& runtime_info,
                              const Profile& profile) {
    const auto [size_x, size_y, size_z] = runtime_info.hw.cs.workgroup_size;
    if (program.info.hw_stage != HwStage::Compute || profile.subgroup_size >= 64 ||
        size_x * size_y * size_z <= 32) {
        return;
    }
    std::vector<IR::Inst*> reads;
    for (IR::Block* block : program.blocks) {
        for (IR::Inst& inst : block->Instructions()) {
            if (inst.GetOpcode() == IR::Opcode::ReadFirstLane) {
                reads.push_back(&inst);
            }
        }
    }
    if (reads.empty()) {
        return;
    }
    // A resolved read can make the operand of another one uniform.
    for (bool changed = true; changed;) {
        changed = false;
        const UniformReads uniform{program, runtime_info.hw.cs.workgroup_size};
        std::vector<IR::Inst*> replaced;
        std::erase_if(reads, [&](IR::Inst* read) {
            if (!CollapseRegisterGather(program, *read) &&
                !uniform.IsUniformIn(read->Arg(0), read->GetParent())) {
                return false;
            }
            replaced.push_back(read);
            return true;
        });
        for (IR::Inst* read : replaced) {
            program.resolved_lane_reads.insert(read->GetParent());
            read->ReplaceUsesWithAndRemove(read->Arg(0));
            changed = true;
        }
    }
    if (!program.resolved_lane_reads.empty()) {
        // What was computed from the reads can be constant now, and its other users dead: they
        // must not make PredicateWave64Pass take a mask for one that is read.
        ConstantPropagationPass(program.post_order_blocks);
        RemoveUnusedValues(program);
    }
}

} // namespace Shader::Optimization
