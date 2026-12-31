package disasm

import "golang.org/x/arch/x86/x86asm"

// markSignBits sets SignBitOnly on every MOVMSKPS/PD r32 whose result is first read by an
// AND r32, 1 of the same block. That AND overwrites the register, so bits 1 and up of the mask are
// never seen and the lifter needs the sign of lane 0 alone (compilers take the sign of a float
// this way). Between the two only instructions from a list are allowed, all with explicit
// operands, and none that names the register in any width.
func markSignBits(fn *Function) {
	for _, b := range fn.Blocks {
		for i := range b.Insts {
			in := &b.Insts[i]
			switch in.Inst.Op {
			case x86asm.MOVMSKPS, x86asm.VMOVMSKPS, x86asm.MOVMSKPD, x86asm.VMOVMSKPD:
			default:
				continue
			}
			in.SignBitOnly = false
			dst, ok := in.Inst.Args[0].(x86asm.Reg)
			if !ok || gprNumber(dst) < 0 {
				continue
			}
			for _, next := range b.Insts[i+1:] {
				n := next.Inst
				if r, ok := n.Args[0].(x86asm.Reg); ok && n.Op == x86asm.AND && r >= x86asm.EAX && r <= x86asm.R15L && gprNumber(r) == gprNumber(dst) {
					imm, ok := n.Args[1].(x86asm.Imm)
					in.SignBitOnly = ok && imm == 1
					break
				}
				if !explicitOnly(n.Op) || namesGPR(n, gprNumber(dst)) {
					break
				}
			}
		}
	}
}

// explicitOnly: instructions that read and write general registers only through their operands.
func explicitOnly(op x86asm.Op) bool {
	switch op {
	case x86asm.MOVMSKPS, x86asm.VMOVMSKPS, x86asm.MOVMSKPD, x86asm.VMOVMSKPD, x86asm.AND, x86asm.MOV, x86asm.LEA,
		x86asm.MOVSS, x86asm.VMOVSS, x86asm.MOVAPS, x86asm.VMOVAPS, x86asm.MOVUPS, x86asm.VMOVUPS:
		return true
	}
	return false
}

// namesGPR reports whether an operand of inst is general register n (0 to 15) in any width, or an address with it.
func namesGPR(inst x86asm.Inst, n int) bool {
	for _, a := range inst.Args {
		switch v := a.(type) {
		case x86asm.Reg:
			if gprNumber(v) == n {
				return true
			}
		case x86asm.Mem:
			if gprNumber(v.Base) == n || gprNumber(v.Index) == n {
				return true
			}
		}
	}
	return false
}

// gprNumber is the number of a general register in any width (AH to BH: 0 to 3), or -1.
func gprNumber(r x86asm.Reg) int {
	switch {
	case r >= x86asm.AL && r <= x86asm.BL:
		return int(r - x86asm.AL)
	case r >= x86asm.AH && r <= x86asm.BH:
		return int(r - x86asm.AH)
	case r >= x86asm.SPB && r <= x86asm.R15B:
		return int(r-x86asm.SPB) + 4
	case r >= x86asm.AX && r <= x86asm.R15W:
		return int(r - x86asm.AX)
	case r >= x86asm.EAX && r <= x86asm.R15L:
		return int(r - x86asm.EAX)
	case r >= x86asm.RAX && r <= x86asm.R15:
		return int(r - x86asm.RAX)
	}
	return -1
}
