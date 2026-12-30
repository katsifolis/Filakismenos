// SPDX-License-Identifier: GPL-2.0-or-later

package disasm

import (
	"math"
	"slices"

	"golang.org/x/arch/x86/x86asm"
)

// Which RSP- and RBP-based accesses no other thread can take part in.
//
// x86 keeps the loads and the stores of a thread in order. The lifter has to do the same for memory
// that other threads see, and need not for the thread's own stack. But the stack is seen by others
// as soon as they have an address in it: a function that puts a counter into its frame, hands its
// address to worker threads and waits until it is zero needs the order of that load. And RBP is a
// general register in functions without a frame pointer.
//
// This pass follows, forwards through the blocks of a function, how far RSP and RBP are below the
// value RSP had at the entry, and the general registers that may hold an address of the frame. The
// frame counts as shared from the first instruction on at which such an address may leave the
// registers: it is stored, pushed, moved to a vector register, or in a register at a call. An
// access is private only if its address is surely in the frame of this function (below the return
// address) and the frame is not shared yet. Accesses before that point need no order of their own:
// what makes the address known to another thread is an ordered store, which no earlier access
// passes. One shared address shares the whole frame, since nothing tells where its object ends.
//
// It is conservative: a register that is not surely in the frame makes the access shared (so RBP
// used as a pointer, and the frame of another function in a part of it that was split off), and an
// instruction not listed in step shares the frame if it names a register with a frame address. It
// relies on the ABI for one thing: a callee keeps RBP and RSP.
//
// The pass also finds the accesses that are aligned if RSP is a multiple of 8 at the entry, which
// every PUSH, CALL and RET keeps: they never cross a 16-byte boundary, so the lifter need not test
// for one. A distance that is not a multiple of 8 is not followed.

// notFrame is the distance of a register that is not surely in the frame of the function.
const notFrame = math.MaxInt64

// frameState is what is known at one point of a function.
type frameState struct {
	// The value of RSP and RBP less that of RSP at the entry (where the return address is), or
	// more than that if the register was rounded down. Never above 0: that is notFrame.
	sp, bp int64
	holds  uint16 // the registers that may hold an address of the frame, bit gprFamily-1; RSP always
	shared bool   // such an address may be known elsewhere
}

const (
	bitRAX = 1 << 0
	bitRCX = 1 << 1
	bitRDX = 1 << 2
	bitRBX = 1 << 3
	bitRSP = 1 << 4
	bitRBP = 1 << 5
	// calleeSaved: RBX, RSP, RBP, R12-R15 (isCalleeSaved)
	calleeSaved = bitRBX | bitRSP | bitRBP | 0xf000
)

// gprBit is the bit of the general register a names in frameState.holds, 0 if it is something else.
func gprBit(a x86asm.Arg) uint16 {
	if r, ok := a.(x86asm.Reg); ok {
		if f := gprFamily(r); f != 0 {
			return 1 << (f - 1)
		}
	}
	return 0
}

func isGPR64(a x86asm.Arg) bool {
	r, ok := a.(x86asm.Reg)
	return ok && r >= x86asm.RAX && r <= x86asm.R15
}

func isGPR32(a x86asm.Arg) bool {
	r, ok := a.(x86asm.Reg)
	return ok && r >= x86asm.EAX && r <= x86asm.R15L
}

// height is the distance of the 64-bit register a, notFrame if it is not RSP or RBP.
func (s *frameState) height(a x86asm.Arg) int64 {
	switch a {
	case x86asm.RSP:
		return s.sp
	case x86asm.RBP:
		return s.bp
	}
	return notFrame
}

// moved is the distance h changed by d.
func moved(h, d int64) int64 {
	if h == notFrame || d%8 != 0 || h < -1<<40 || h+d > 0 {
		return notFrame
	}
	return h + d
}

// set gives the register a value: holds says whether it may be an address of the frame, h is its distance.
func (s *frameState) set(reg x86asm.Arg, holds bool, h int64) {
	bit := gprBit(reg)
	switch {
	case holds:
		s.holds |= bit
	case isGPR64(reg) || isGPR32(reg): // a narrower write keeps the rest
		s.holds &^= bit
	}
	switch bit {
	case bitRSP:
		s.sp = h
		s.holds |= bitRSP
	case bitRBP:
		s.bp = h
	}
}

// join adds what is known on another path to s and reports whether that changed s.
func (s *frameState) join(o frameState) bool {
	old := *s
	s.sp, s.bp = max(s.sp, o.sp), max(s.bp, o.bp)
	s.holds |= o.holds
	s.shared = s.shared || o.shared
	return *s != old
}

// access reports whether the memory operand of in is in the part of the stack that only this
// function knows about, and whether it is a multiple of its size if RSP was one of 8 at the entry.
func (s *frameState) access(in *x86asm.Inst) (private, aligned bool) {
	for _, a := range in.Args {
		if m, ok := a.(x86asm.Mem); ok {
			h, disp, size := s.height(m.Base), int64(int32(m.Disp)), int64(in.MemBytes)
			if h == notFrame || m.Segment != 0 || size == 0 {
				return false, false
			}
			return !s.shared && s.holds&gprBit(m.Index) == 0 && h+disp+size <= 0,
				m.Index == 0 && size <= 8 && disp%size == 0
		}
	}
	return false, false
}

// step follows the effect of in.
func (s *frameState) step(in *x86asm.Inst) {
	dst, src := in.Args[0], in.Args[1]
	var named uint16 // the general registers among the operands
	for _, a := range in.Args {
		named |= gprBit(a)
	}
	leak := func(regs uint16) { s.shared = s.shared || s.holds&regs != 0 }
	slot := int64(8)
	if in.DataSize == 16 {
		slot = 2
	}
	_, toMem := dst.(x86asm.Mem)
	switch op := in.Op; op {
	case x86asm.CMP, x86asm.TEST, x86asm.BT, x86asm.NOP, x86asm.JMP, x86asm.RET, x86asm.UD2, x86asm.INT:
	case x86asm.CALL, x86asm.SYSCALL:
		kept := uint16(bitRSP)
		if s.bp != notFrame {
			kept |= bitRBP
		}
		leak(^kept)
		s.holds &= calleeSaved
	case x86asm.PUSH, x86asm.PUSHF, x86asm.PUSHFQ:
		leak(named)
		s.sp = moved(s.sp, -slot)
	case x86asm.POP, x86asm.POPF, x86asm.POPFQ:
		s.sp = moved(s.sp, slot)
		if named != 0 {
			s.set(dst, false, notFrame)
		}
	case x86asm.LEAVE:
		s.sp = moved(s.bp, 8)
		s.set(x86asm.RBP, false, notFrame)
	case x86asm.LEA:
		m := src.(x86asm.Mem)
		h := int64(notFrame)
		if m.Index == 0 && isGPR64(dst) {
			h = moved(s.height(m.Base), int64(int32(m.Disp)))
		}
		s.set(dst, s.holds&(gprBit(m.Base)|gprBit(m.Index)) != 0, h)
	case x86asm.MOV, x86asm.MOVZX, x86asm.MOVSX, x86asm.MOVSXD:
		if toMem || gprBit(dst) == 0 {
			leak(named)
			return
		}
		h := int64(notFrame)
		if op == x86asm.MOV && isGPR64(dst) {
			h = s.height(src)
		}
		s.set(dst, s.holds&gprBit(src) != 0, h)
	case x86asm.ADD, x86asm.SUB, x86asm.AND, x86asm.OR, x86asm.XOR, x86asm.ADC, x86asm.SBB,
		x86asm.INC, x86asm.DEC, x86asm.NEG, x86asm.NOT, x86asm.SHL, x86asm.SHR, x86asm.SAR:
		if toMem {
			leak(named)
			return
		}
		if (op == x86asm.XOR || op == x86asm.SUB) && dst == src {
			s.set(dst, false, notFrame)
			return
		}
		h := s.height(dst)
		imm, isImm := src.(x86asm.Imm)
		switch {
		case isImm && op == x86asm.ADD:
			h = moved(h, int64(imm))
		case isImm && op == x86asm.SUB:
			h = moved(h, -int64(imm))
		case isImm && op == x86asm.AND && imm < 0: // rounds down
		default:
			h = notFrame
		}
		s.set(dst, s.holds&named != 0, h)
	default:
		if isJcc(op) {
			return
		}
		if isSetcc(op) || isCmovcc(op) || op == x86asm.IMUL && src != nil {
			s.set(dst, s.holds&named != 0, notFrame)
			return
		}
		switch op {
		case x86asm.IMUL, x86asm.MUL, x86asm.DIV, x86asm.IDIV, x86asm.CDQ, x86asm.CQO, x86asm.CWD, x86asm.CBW, x86asm.CWDE, x86asm.CDQE,
			x86asm.CMPXCHG, x86asm.STOSB, x86asm.STOSW, x86asm.STOSD, x86asm.STOSQ, x86asm.PCMPESTRI, x86asm.PCMPESTRM,
			x86asm.VPCMPESTRI, x86asm.VPCMPESTRM, x86asm.MULX:
			named |= bitRAX | bitRDX
		case x86asm.CMPXCHG8B, x86asm.CMPXCHG16B:
			named |= bitRAX | bitRDX | bitRBX | bitRCX
		case x86asm.ENTER:
			s.sp, s.bp = notFrame, notFrame
			s.holds |= bitRBP
		}
		leak(named)
		if named&bitRSP != 0 {
			s.sp = notFrame
		}
		if named&bitRBP != 0 {
			s.bp = notFrame
		}
	}
}

// AnalyzeStackPrivate sets Instruction.StackPrivate and StackAligned for every instruction of fn (see
// the comment at the top of the file). pads are the blocks the unwinder enters. Exported for the
// lifter's litmus tests, which run it on their sequences.
func AnalyzeStackPrivate(fn *Function, pads []uint64) {
	if fn == nil || len(fn.Blocks) == 0 {
		return
	}
	in := make(map[uint64]*frameState, len(fn.Blocks)) // before each block; absent: not reached
	reach := func(addr uint64, s frameState) bool {
		if old := in[addr]; old != nil {
			return old.join(s)
		}
		if fn.Blocks[addr] == nil {
			return false
		}
		in[addr] = &s
		return true
	}
	reach(fn.EntryAddr, frameState{bp: notFrame, holds: bitRSP})
	for _, pad := range pads {
		reach(pad, frameState{sp: notFrame, bp: notFrame, holds: 0xffff, shared: true})
	}
	succs := make(map[uint64][]uint64, len(fn.Blocks))
	var open []uint64 // blocks ending in an indirect jump without a table: it may go to any block
	for _, addr := range fn.BlockOrder {
		b := fn.Blocks[addr]
		if b == nil {
			continue
		}
		s, _ := blockSuccessors(fn, b, nil)
		if n := len(b.Insts); n > 0 && b.Insts[n-1].Inst.Op == x86asm.JMP {
			if _, direct := b.Insts[n-1].Inst.Args[0].(x86asm.Rel); !direct {
				if len(fn.JumpTables[b.Insts[n-1].Address]) == 0 {
					open = append(open, addr)
				}
				for _, ts := range fn.JumpTables { // the lifter also dispatches to the other tables' targets
					s = append(s, ts...)
				}
			}
		}
		succs[addr] = s
	}
	out := make(map[uint64]frameState, len(open)) // after the blocks of open
	for changed := true; changed; {
		changed = false
		for _, addr := range fn.BlockOrder {
			if in[addr] == nil {
				continue
			}
			s, b := *in[addr], fn.Blocks[addr]
			for k := range b.Insts {
				i := &b.Insts[k]
				i.StackPrivate, i.StackAligned = s.access(&i.Inst)
				s.step(&i.Inst)
			}
			for _, t := range succs[addr] {
				changed = reach(t, s) || changed
			}
			if slices.Contains(open, addr) {
				out[addr] = s
			}
		}
		// A block has its code for one height of the stack. (A tail call, with the frame gone, can
		// only get to the entry.)
		for _, from := range open {
			for _, addr := range fn.BlockOrder {
				if s, to := out[from], in[addr]; in[from] != nil && to != nil && to.sp == s.sp {
					changed = to.join(s) || changed
				}
			}
		}
		if changed {
			continue
		}
		var rest []uint64 // only such a jump can get there
		for _, addr := range fn.BlockOrder {
			if b := fn.Blocks[addr]; b != nil && in[addr] == nil && !isPadding(b) {
				rest = append(rest, addr)
			}
		}
		for _, from := range open {
			for _, addr := range rest {
				if in[from] != nil && !slices.Contains(rest, from) {
					changed = reach(addr, out[from]) || changed
				}
			}
		}
	}
}

// isPadding reports whether b does nothing.
func isPadding(b *BasicBlock) bool {
	return !slices.ContainsFunc(b.Insts, func(in Instruction) bool { return in.Inst.Op != x86asm.NOP })
}
