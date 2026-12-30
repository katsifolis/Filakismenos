package disasm

import (
	"golang.org/x/arch/x86/x86asm"
)

// Liveness of the upper parts of the vector registers across the blocks of a function.
//
// An x86 scalar operation keeps the lanes above its element (from the first source in the VEX
// form) and a VEX.128 operation clears bits 255:128, while an ARM64 scalar operation clears
// everything above its element and the YMM upper halves live in registers of their own. The
// lifter needs extra instructions for both, and it must save an upper half it uses as a scratch
// register. None of that is needed for bits nobody reads again: compiled float code mostly uses
// lane 0 only. This pass computes, per instruction, the parts that are dead after it.
//
// It is conservative: every part is live at a call, at a return, at any branch out of the
// function or to an unknown target, around an instruction whose effect is not listed in
// vecLiveBefore, and an instruction reads all parts of its sources unless a rule below says
// which lanes it uses. Lane 0 is not tracked (it counts as live).

// VecParts is a set of parts of the 16 vector registers: bit vecMid+n, vecHigh+n or vecYmm+n
// for register n.
type VecParts uint64

const (
	vecMid  = 0  // bits 63:32
	vecHigh = 16 // bits 127:64
	vecYmm  = 32 // bits 255:128
	vecAll  = VecParts(1<<48 - 1)
	vecYmms = VecParts(0xffff << vecYmm)
)

// vecIndex returns the number of an XMM or YMM register.
func vecIndex(a x86asm.Arg) (n uint, ymm, ok bool) {
	r, ok := a.(x86asm.Reg)
	switch {
	case ok && r >= x86asm.X0 && r <= x86asm.X15:
		return uint(r - x86asm.X0), false, true
	case ok && r >= x86asm.Y0 && r <= x86asm.Y15:
		return uint(r - x86asm.Y0), true, true
	}
	return 0, false, false
}

// UpperDead reports that nothing reads the bits of vector register r above its low 32 bits, or
// above its low 64 bits (double), up to bit 127, before they are written again.
func (in *Instruction) UpperDead(r x86asm.Reg, double bool) bool {
	n, _, ok := vecIndex(r)
	return ok && in.VecDead>>(vecHigh+n)&1 != 0 && (double || in.VecDead>>(vecMid+n)&1 != 0)
}

// YmmDead returns, as bit n for register n, the YMM registers whose bits 255:128 nothing reads
// after the instruction before they are written again.
func (in *Instruction) YmmDead() uint16 { return uint16(in.VecDead >> vecYmm) }

// vecShuffle gives the source of each 32-bit lane of a shuffle's 128-bit result: 0-3 from the
// first source operand, 4-7 from the second, vecNoLane for a zero or a memory operand.
type vecShuffle [4]uint8

const vecNoLane = 0xff

// shuffleOf decodes the shuffles with fixed lanes or an immediate. For a YMM operand the same
// lanes are used in each 128-bit half.
func shuffleOf(inst x86asm.Inst) (sh vecShuffle, ok bool) {
	var imm uint8
	hasImm := false
	for _, a := range inst.Args {
		if v, isImm := a.(x86asm.Imm); isImm {
			imm, hasImm = uint8(v), true
		}
	}
	pd := func(s uint8) vecShuffle { // two selector bits, one per 64-bit lane
		return vecShuffle{imm & 1 * 2, imm&1*2 + 1, s + imm>>1&1*2, s + imm>>1&1*2 + 1}
	}
	switch inst.Op {
	case x86asm.VPSHUFD, x86asm.VPERMILPS:
		return vecShuffle{imm & 3, imm >> 2 & 3, imm >> 4 & 3, imm >> 6 & 3}, hasImm
	case x86asm.VSHUFPS:
		return vecShuffle{imm & 3, imm >> 2 & 3, 4 + imm>>4&3, 4 + imm>>6&3}, hasImm
	case x86asm.VPERMILPD:
		return pd(0), hasImm && inst.Args[0] != nil && !isYmmReg(inst.Args[0])
	case x86asm.VSHUFPD:
		return pd(4), hasImm && !isYmmReg(inst.Args[0])
	case x86asm.VUNPCKLPS, x86asm.VPUNPCKLDQ:
		return vecShuffle{0, 4, 1, 5}, true
	case x86asm.VUNPCKHPS, x86asm.VPUNPCKHDQ:
		return vecShuffle{2, 6, 3, 7}, true
	case x86asm.VUNPCKLPD, x86asm.VPUNPCKLQDQ, x86asm.VMOVLHPS:
		return vecShuffle{0, 1, 4, 5}, true
	case x86asm.VUNPCKHPD, x86asm.VPUNPCKHQDQ:
		return vecShuffle{2, 3, 6, 7}, true
	case x86asm.VMOVHLPS:
		return vecShuffle{6, 7, 2, 3}, true
	case x86asm.VMOVSLDUP:
		return vecShuffle{0, 0, 2, 2}, true
	case x86asm.VMOVSHDUP:
		return vecShuffle{1, 1, 3, 3}, true
	case x86asm.VMOVDDUP:
		return vecShuffle{0, 1, 0, 1}, true
	case x86asm.VINSERTPS:
		sh = vecShuffle{0, 1, 2, 3}
		if _, _, isReg := vecIndex(inst.Args[2]); isReg {
			sh[imm>>4&3] = 4 + imm>>6
		} else {
			sh[imm>>4&3] = vecNoLane
		}
		for i := range sh {
			if imm>>i&1 != 0 {
				sh[i] = vecNoLane
			}
		}
		return sh, hasImm
	}
	return sh, false
}

func isYmmReg(a x86asm.Arg) bool {
	_, ymm, ok := vecIndex(a)
	return ok && ymm
}

// vecLiveBefore returns the parts live before inst when the parts in after are live after it.
// Only the VEX forms are listed (the games' compiler emits no other vector code). known is false
// for any other instruction that names a vector register or accesses the whole vector state.
func vecLiveBefore(inst x86asm.Inst, after VecParts) (before VecParts, known bool) {
	op := inst.Op
	switch op {
	case x86asm.VZEROUPPER, x86asm.VZEROALL: // the lifter leaves bits 127:0 as they are for VZEROALL too
		return after &^ vecYmms, true
	case x86asm.CALL, x86asm.LCALL, x86asm.SYSCALL, x86asm.SYSENTER, x86asm.INT,
		x86asm.FXSAVE, x86asm.FXSAVE64, x86asm.FXRSTOR, x86asm.FXRSTOR64,
		x86asm.XSAVE, x86asm.XSAVE64, x86asm.XSAVEOPT, x86asm.XSAVEOPT64, x86asm.XRSTOR, x86asm.XRSTOR64:
		return vecAll, false
	}
	d, dYmm, dVec := vecIndex(inst.Args[0])
	named := dVec
	for _, a := range inst.Args[1:] {
		if a == nil {
			break
		}
		if _, _, ok := vecIndex(a); ok {
			named = true
		}
	}
	if !named {
		if op == x86asm.VLDMXCSR || op == x86asm.VSTMXCSR || op.String()[0] != 'V' {
			return after, true
		}
		return vecAll, false
	}

	// The parts of the destination that are live, and the state without the destination, which
	// every VEX instruction with a vector register destination writes completely.
	mid, high, ymm := after>>(vecMid+d)&1 != 0, after>>(vecHigh+d)&1 != 0, after>>(vecYmm+d)&1 != 0
	rest := after &^ (1<<(vecMid+d) | 1<<(vecHigh+d) | 1<<(vecYmm+d))
	live := after
	if dVec {
		live = rest
	}
	// read marks parts of operand i as read.
	read := func(i int, m, h, y bool) {
		n, isY, ok := vecIndex(inst.Args[i])
		if !ok {
			return
		}
		if m {
			live |= 1 << (vecMid + n)
		}
		if h {
			live |= 1 << (vecHigh + n)
		}
		if y && isY {
			live |= 1 << (vecYmm + n)
		}
	}
	sources := func(m, h, y bool) {
		for i := 1; i < len(inst.Args) && inst.Args[i] != nil; i++ {
			read(i, m, h, y)
		}
	}
	isMem := func(i int) bool { _, ok := inst.Args[i].(x86asm.Mem); return ok }

	switch op {
	// Scalar single: the result is lane 0 of the sources and lanes 1-3 of the first.
	case x86asm.VADDSS, x86asm.VSUBSS, x86asm.VMULSS, x86asm.VDIVSS, x86asm.VMINSS, x86asm.VMAXSS,
		x86asm.VSQRTSS, x86asm.VRSQRTSS, x86asm.VRCPSS, x86asm.VROUNDSS, x86asm.VCMPSS, x86asm.VCVTSI2SS:
		read(1, mid, high, false)
		return live, true
	// Scalar double: 64-bit element 0 of the sources and element 1 of the first.
	case x86asm.VADDSD, x86asm.VSUBSD, x86asm.VMULSD, x86asm.VDIVSD, x86asm.VMINSD, x86asm.VMAXSD,
		x86asm.VSQRTSD, x86asm.VROUNDSD, x86asm.VCMPSD:
		read(1, true, high, false)
		read(2, true, false, false)
		return live, true
	case x86asm.VCVTSS2SD, x86asm.VCVTSI2SD:
		read(1, false, high, false)
		return live, true
	case x86asm.VCVTSD2SS:
		read(1, mid, high, false)
		read(2, true, false, false)
		return live, true

	case x86asm.VMOVSS, x86asm.VMOVSD:
		double := op == x86asm.VMOVSD
		switch {
		case !dVec && isMem(0): // store
			read(1, double, false, false)
			return live, true
		case dVec && isMem(1): // load, clears the rest
			return live, true
		case dVec && inst.Args[2] != nil:
			read(1, mid && !double, high, false)
			read(2, mid && double, false, false)
			return live, true
		}
		return vecAll, false
	case x86asm.VMOVD, x86asm.VMOVQ:
		// Between a register and a GPR or memory, or (VMOVQ) two registers: the rest is cleared.
		sources(op == x86asm.VMOVQ, false, false)
		return live, true

	case x86asm.VUCOMISS, x86asm.VCOMISS:
		return after, true
	case x86asm.VUCOMISD, x86asm.VCOMISD:
		live = after
		read(0, true, false, false)
		read(1, true, false, false)
		return live, true
	case x86asm.VCVTTSS2SI, x86asm.VCVTSS2SI:
		return after, true
	case x86asm.VCVTTSD2SI, x86asm.VCVTSD2SI:
		read(1, true, false, false)
		return live, true

	case x86asm.VMOVAPS, x86asm.VMOVUPS, x86asm.VMOVAPD, x86asm.VMOVUPD, x86asm.VMOVDQA, x86asm.VMOVDQU, x86asm.VLDDQU:
		if !dVec {
			read(1, true, true, true)
			return live, true
		}
		read(1, mid, high, ymm)
		return live, true

	// Lane by lane on 32-bit elements or smaller ones, or bit by bit.
	case x86asm.VXORPS, x86asm.VXORPD, x86asm.VPXOR:
		if inst.Args[1] == inst.Args[2] {
			return live, true // zero, whatever the register holds
		}
		sources(mid, high, ymm)
		return live, true
	case x86asm.VADDPS, x86asm.VSUBPS, x86asm.VMULPS, x86asm.VDIVPS, x86asm.VMINPS, x86asm.VMAXPS,
		x86asm.VSQRTPS, x86asm.VRSQRTPS, x86asm.VRCPPS, x86asm.VROUNDPS, x86asm.VCMPPS,
		x86asm.VANDPS, x86asm.VANDPD, x86asm.VANDNPS, x86asm.VANDNPD, x86asm.VORPS, x86asm.VORPD,
		x86asm.VPAND, x86asm.VPANDN, x86asm.VPOR,
		x86asm.VBLENDPS, x86asm.VBLENDVPS, x86asm.VPBLENDW, x86asm.VPBLENDVB,
		x86asm.VCVTDQ2PS, x86asm.VCVTPS2DQ, x86asm.VCVTTPS2DQ,
		x86asm.VPADDB, x86asm.VPADDW, x86asm.VPADDD, x86asm.VPSUBB, x86asm.VPSUBW, x86asm.VPSUBD, x86asm.VPMULLD,
		x86asm.VPCMPEQB, x86asm.VPCMPEQW, x86asm.VPCMPEQD, x86asm.VPCMPGTB, x86asm.VPCMPGTW, x86asm.VPCMPGTD,
		x86asm.VPMINSW, x86asm.VPMINSD, x86asm.VPMINUB, x86asm.VPMINUD,
		x86asm.VPMAXSW, x86asm.VPMAXSD, x86asm.VPMAXUB, x86asm.VPMAXUD:
		sources(mid, high, ymm)
		return live, true

	// Lane by lane on 64-bit elements: element 0 is bits 63:0.
	case x86asm.VADDPD, x86asm.VSUBPD, x86asm.VMULPD, x86asm.VDIVPD, x86asm.VMINPD, x86asm.VMAXPD,
		x86asm.VSQRTPD, x86asm.VROUNDPD, x86asm.VCMPPD, x86asm.VBLENDPD, x86asm.VBLENDVPD,
		x86asm.VPADDQ, x86asm.VPSUBQ, x86asm.VPMULUDQ, x86asm.VPCMPEQQ, x86asm.VPCMPGTQ:
		sources(true, high, ymm)
		return live, true

	case x86asm.VBROADCASTSS, x86asm.VBROADCASTSD, x86asm.VBROADCASTF128:
		if isMem(1) {
			return live, true
		}
		return vecAll, false

	case x86asm.VDPPS:
		// Bits 7:4 of the immediate select the lanes that are multiplied, in each half.
		imm, ok := inst.Args[3].(x86asm.Imm)
		if !ok {
			return vecAll, false
		}
		sources(imm&0x20 != 0, imm&0xc0 != 0, ymm)
		return live, true

	case x86asm.VINSERTF128:
		imm, ok := inst.Args[3].(x86asm.Imm)
		if !ok {
			return vecAll, false
		}
		if imm&1 != 0 { // the source becomes the upper half
			read(1, mid, high, false)
			read(2, ymm, ymm, false)
		} else {
			read(1, false, false, ymm)
			read(2, mid, high, false)
		}
		return live, true
	case x86asm.VEXTRACTF128:
		imm, ok := inst.Args[2].(x86asm.Imm)
		if !ok {
			return vecAll, false
		}
		if imm&1 != 0 {
			read(1, false, false, true)
		} else {
			read(1, true, true, false)
		}
		return live, true

	// Every lane of the sources counts as read.
	case x86asm.VMOVNTPS, x86asm.VMOVNTPD, x86asm.VMOVNTDQ, x86asm.VMOVNTDQA,
		x86asm.VMOVLPS, x86asm.VMOVHPS, x86asm.VMOVLPD, x86asm.VMOVHPD,
		x86asm.VMOVMSKPS, x86asm.VMOVMSKPD, x86asm.VPMOVMSKB, x86asm.VEXTRACTPS,
		x86asm.VPEXTRB, x86asm.VPEXTRW, x86asm.VPEXTRD, x86asm.VPEXTRQ,
		x86asm.VPINSRB, x86asm.VPINSRW, x86asm.VPINSRD, x86asm.VPINSRQ,
		x86asm.VPSLLDQ, x86asm.VPSRLDQ, x86asm.VPALIGNR, x86asm.VPSHUFB, x86asm.VPSHUFLW, x86asm.VPSHUFHW,
		x86asm.VPSLLW, x86asm.VPSLLD, x86asm.VPSLLQ, x86asm.VPSRLW, x86asm.VPSRLD, x86asm.VPSRLQ, x86asm.VPSRAW, x86asm.VPSRAD,
		x86asm.VPUNPCKLBW, x86asm.VPUNPCKLWD, x86asm.VPUNPCKHBW, x86asm.VPUNPCKHWD,
		x86asm.VPACKSSDW, x86asm.VPACKSSWB, x86asm.VPACKUSDW, x86asm.VPACKUSWB,
		x86asm.VPMOVZXBW, x86asm.VPMOVZXBD, x86asm.VPMOVZXWD, x86asm.VPMOVZXDQ, x86asm.VPMOVSXWD, x86asm.VPMOVSXDQ,
		x86asm.VCVTPS2PD, x86asm.VCVTPD2PS, x86asm.VCVTDQ2PD, x86asm.VCVTTPD2DQ,
		x86asm.VHADDPS, x86asm.VHADDPD, x86asm.VADDSUBPS, x86asm.VPHADDD, x86asm.VPSADBW, x86asm.VPERM2F128:
		sources(true, true, true)
		return live, true
	case x86asm.VPTEST:
		live = after
		read(0, true, true, true)
		read(1, true, true, true)
		return live, true
	}

	if sh, ok := shuffleOf(inst); ok {
		for i, l := range sh {
			if l == vecNoLane || i == 1 && !mid || i >= 2 && !high {
				continue
			}
			read(1+int(l>>2), l&3 == 1, l&3 >= 2, false)
		}
		if dYmm && ymm {
			sources(true, true, true)
		}
		return live, true
	}
	switch op {
	case x86asm.VPSHUFD, x86asm.VPERMILPS, x86asm.VPERMILPD, x86asm.VSHUFPD: // other forms
		sources(true, true, true)
		return live, true
	}
	return vecAll, false
}

// AnalyzeVecLiveness sets Instruction.VecDead for every instruction of fn (see the comment at the
// top of the file). Exported for the lifter's execution tests, which run it on their sequences.
func AnalyzeVecLiveness(fn *Function) {
	if fn == nil || len(fn.Blocks) == 0 {
		return
	}
	type info struct {
		succs []uint64
		open  bool // control can leave the function or go to an unknown place
		in    VecParts
	}
	infos := make(map[uint64]*info, len(fn.Blocks))
	for addr, b := range fn.Blocks {
		// Without a function test every branch out of fn is an unknown successor.
		s, u := blockSuccessors(fn, b, nil)
		if n := len(b.Insts); n > 0 && b.Insts[n-1].Inst.Op == x86asm.JMP {
			if _, direct := b.Insts[n-1].Inst.Args[0].(x86asm.Rel); !direct {
				// The lifter also dispatches to the targets of the function's other tables and,
				// for a target it does not know, through the runtime.
				u = true
			}
		}
		infos[addr] = &info{succs: s, open: u || len(s) == 0}
	}
	for changed := true; changed; {
		changed = false
		for i := len(fn.BlockOrder) - 1; i >= 0; i-- {
			addr := fn.BlockOrder[i]
			b, bi := fn.Blocks[addr], infos[addr]
			if b == nil || bi == nil {
				continue
			}
			var live VecParts
			if bi.open {
				live = vecAll
			}
			for _, s := range bi.succs {
				if si := infos[s]; si != nil {
					live |= si.in
				}
			}
			for k := len(b.Insts) - 1; k >= 0; k-- {
				in := &b.Insts[k]
				before, known := vecLiveBefore(in.Inst, live)
				in.VecDead = 0
				if known {
					in.VecDead = vecAll &^ live
				}
				live = before
			}
			if live != bi.in {
				bi.in = live
				changed = true
			}
		}
	}
}
