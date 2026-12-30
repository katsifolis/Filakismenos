package lifter

import (
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"math/rand"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"

	"ps4-recomp/pkg/disasm"

	"golang.org/x/arch/x86/x86asm"
)

// The vector liveness pass (pkg/disasm/vec_liveness.go) lets the lifter leave garbage in the
// parts of vector registers that nothing reads. TestVecLivenessRandom lifts random VEX and SSE
// sequences, a third of them with jumps and loops, three times: without the pass, with it, and with it plus code after every
// instruction that overwrites all parts the pass calls dead. All parts are live at the end of a
// sequence, so the complete vector state, the GPRs, NZCV and memory must be identical, bit for
// bit, in every rounding and flush-to-zero mode. All sides are ARM code: this compares
// lowerings with each other, not with x86 (the other execution tests do that).

// vexForm says which operand each field of a VEX instruction holds.
type vexForm uint8

const (
	formRVM  vexForm = iota // reg = dst, vvvv = src1, rm = src2
	formRM                  // reg = dst, rm = src
	formMR                  // rm = dst, reg = src
	formRVMr                // rm = dst, vvvv = src1, reg = src2 (VMOVSS/SD opcode 11)
	formGM                  // reg = GPR dst, rm = src
	formGMr                 // rm = GPR dst, reg = src
	formRVG                 // reg = dst, vvvv = src1, rm = GPR
	formRG                  // reg = dst, rm = GPR
	formVMI                 // vvvv = dst, rm = src, reg = opcode extension
	formNone                // no operands
)

const (
	vL       = 1 << iota // VEX.256 form exists
	vL1                  // only VEX.256
	vImm                 // imm8
	vIs4                 // register in imm8[7:4]
	vMem                 // rm may be memory
	vMemOnly             // rm must be memory
	vW                   // W may be 1 (64-bit GPR)
)

type vexOp struct {
	mm, pp, op uint8 // map (1: 0F, 2: 0F38, 3: 0F3A), prefix (0: none, 1: 66, 2: F3, 3: F2)
	form       vexForm
	flags      uint16
	ext        uint8 // formVMI
}

func vexOps() []vexOp {
	var out []vexOp
	add := func(mm, pp uint8, form vexForm, flags uint16, ops ...uint8) {
		for _, o := range ops {
			out = append(out, vexOp{mm: mm, pp: pp, op: o, form: form, flags: flags})
		}
	}
	// Scalar, several times: the game's code is mostly this.
	for i := 0; i < 4; i++ {
		add(1, 2, formRVM, vMem, 0x58, 0x5c, 0x59, 0x5e, 0x5d, 0x5f, 0x51, 0x5a)
		add(1, 3, formRVM, vMem, 0x58, 0x5c, 0x59, 0x5e, 0x5d, 0x5f, 0x51, 0x5a)
		add(1, 2, formRVM, vMem|vImm, 0xc2)
		add(1, 3, formRVM, vMem|vImm, 0xc2)
		add(1, 2, formRVG, vW, 0x2a)
		add(1, 3, formRVG, vW, 0x2a)
		add(1, 2, formRVM, 0, 0x10)
		add(1, 3, formRVM, 0, 0x10)
		add(1, 2, formRM, vMemOnly, 0x10)
		add(1, 3, formRM, vMemOnly, 0x10)
		add(1, 2, formMR, vMemOnly, 0x11)
		add(1, 3, formMR, vMemOnly, 0x11)
		add(1, 0, formRM, vL|vMem, 0x28)
		add(3, 1, formRVM, vMem|vImm, 0x0a, 0x0b, 0x21)
		add(1, 0, formRVM, vL|vMem|vImm, 0xc6)
		add(3, 1, formRVM, vL1|vMem|vImm, 0x18)
		add(3, 1, formMR, vL1|vMem|vImm, 0x19)
	}
	add(1, 2, formRVM, vMem, 0x52, 0x53)
	add(1, 2, formRVMr, 0, 0x11)
	add(1, 3, formRVMr, 0, 0x11)
	// Moves between registers, GPRs and memory; compares; conversions to integers.
	add(1, 1, formRG, vW, 0x6e)
	add(1, 1, formGMr, vW, 0x7e)
	add(1, 1, formRM, vMemOnly|vW, 0x6e)
	add(1, 1, formMR, vMemOnly|vW, 0x7e)
	add(1, 2, formRM, vMem, 0x7e)
	add(1, 1, formMR, vMem, 0xd6)
	add(1, 0, formRM, vMem, 0x2e, 0x2f)
	add(1, 1, formRM, vMem, 0x2e, 0x2f)
	add(1, 2, formGM, vMem|vW, 0x2c, 0x2d)
	add(1, 3, formGM, vMem|vW, 0x2c, 0x2d)
	add(1, 0, formRM, vL|vMem, 0x10)
	add(1, 1, formRM, vL|vMem, 0x10, 0x28, 0x6f)
	add(1, 2, formRM, vL|vMem, 0x6f)
	add(1, 3, formRM, vL|vMemOnly, 0xf0)
	add(1, 0, formMR, vL|vMem, 0x11, 0x29)
	add(1, 1, formMR, vL|vMem, 0x11, 0x29, 0x7f)
	add(1, 0, formMR, vL|vMemOnly, 0x2b)
	add(1, 1, formMR, vL|vMemOnly, 0xe7) // not 0x2b: VMOVNTPD is not lifted
	add(2, 1, formRM, vMemOnly, 0x2a)
	// Packed.
	add(1, 0, formRVM, vL|vMem, 0x54, 0x55, 0x56, 0x57, 0x58, 0x5c, 0x59, 0x5e, 0x5d, 0x5f, 0x14, 0x15)
	add(1, 1, formRVM, vL|vMem, 0x54, 0x55, 0x56, 0x57, 0x58, 0x5c, 0x59, 0x5e, 0x5d, 0x5f, 0x14, 0x15, 0x7c)
	add(1, 0, formRM, vL|vMem, 0x51, 0x52, 0x53, 0x5b)
	add(1, 1, formRM, vL|vMem, 0x51, 0x5b)
	add(1, 2, formRM, vL|vMem, 0x5b, 0x12, 0x16)
	add(1, 3, formRM, vL|vMem, 0x12)
	add(1, 0, formRVM, vL|vMem|vImm, 0xc2)
	add(1, 1, formRVM, vL|vMem|vImm, 0xc2, 0xc6)
	add(1, 1, formRVM, vMem, 0xdb, 0xdf, 0xeb, 0xef, 0xfc, 0xfd, 0xfe, 0xf8, 0xf9, 0xfa, 0x74, 0x75, 0x76,
		0x64, 0x65, 0x66, 0xea, 0xda, 0xee, 0xde, 0xd4, 0xfb, 0xf4, 0x60, 0x61, 0x62, 0x68, 0x69, 0x6a,
		0x6c, 0x6d, 0x6b, 0x63, 0x67, 0xf6, 0xf1, 0xf2, 0xf3, 0xd1, 0xd2, 0xd3, 0xe1, 0xe2)
	add(2, 1, formRVM, vMem, 0x40, 0x39, 0x3b, 0x3d, 0x3f, 0x29, 0x37, 0x00, 0x2b, 0x02)
	add(3, 1, formRVM, vL|vMem|vImm, 0x0c, 0x0d, 0x40)
	add(3, 1, formRVM, vMem|vImm, 0x0e, 0x0f)
	add(3, 1, formRVM, vL|vMem|vIs4, 0x4a, 0x4b)
	add(3, 1, formRVM, vMem|vIs4, 0x4c)
	add(3, 1, formRM, vL|vMem|vImm, 0x04, 0x05, 0x08, 0x09)
	add(2, 1, formRVM, vL|vMem, 0x0c) // not 0x0d: the lowering of VPERMILPD by register does not assemble
	add(1, 1, formRM, vMem|vImm, 0x70)
	add(1, 2, formRM, vMem|vImm, 0x70)
	add(1, 3, formRM, vMem|vImm, 0x70)
	add(1, 0, formRVM, 0, 0x12, 0x16) // VMOVHLPS, VMOVLHPS
	add(1, 0, formRVM, vMemOnly, 0x12, 0x16)
	add(1, 1, formRVM, vMemOnly, 0x12, 0x16)
	add(1, 0, formMR, vMemOnly, 0x13, 0x17)
	add(1, 1, formMR, vMemOnly, 0x13, 0x17)
	add(1, 0, formGM, vL, 0x50)
	add(1, 1, formGM, vL, 0x50)
	add(1, 1, formGM, 0, 0xd7)
	add(1, 1, formGM, vImm, 0xc5)
	add(3, 1, formGMr, vImm, 0x14, 0x15, 0x17)
	add(3, 1, formGMr, vImm|vW, 0x16)
	add(3, 1, formRVG, vImm, 0x20)
	add(3, 1, formRVG, vImm|vW, 0x22)
	add(1, 1, formRVG, vImm, 0xc4)
	add(2, 1, formRM, vMem, 0x30, 0x31, 0x33, 0x35, 0x23, 0x25)
	add(1, 0, formRM, vL|vMem, 0x5a)
	add(1, 1, formRM, vL, 0x5a, 0xe6)
	add(1, 2, formRM, vMem, 0xe6)
	add(1, 3, formRVM, vL|vMem, 0x7c, 0xd0)
	add(2, 1, formRM, vL|vMemOnly, 0x18)
	add(2, 1, formRM, vL1|vMemOnly, 0x19, 0x1a)
	add(3, 1, formRVM, vL1|vMem|vImm, 0x06)
	add(2, 1, formRM, vL|vMem, 0x17)
	for _, x := range [][2]uint8{{0x71, 2}, {0x71, 4}, {0x71, 6}, {0x72, 2}, {0x72, 4}, {0x72, 6}, {0x73, 2}, {0x73, 6}, {0x73, 3}, {0x73, 7}} {
		out = append(out, vexOp{mm: 1, pp: 1, op: x[0], form: formVMI, flags: vImm, ext: x[1]})
	}
	add(1, 0, formNone, 0, 0x77)
	return out
}

// encode returns the bytes of o with random operands from the low nreg vector registers.
// Memory operands are [RDI + disp32], 32-byte aligned; GPRs are RAX, RCX, RDX and RBX.
func (o vexOp) encode(r *rand.Rand, nreg int, ymm bool) []byte {
	v := func() int { return r.Intn(nreg) }
	g := func() int { return r.Intn(4) }
	reg, vvvv, rm := v(), 0, v()
	vec3 := v()
	mem := o.flags&vMemOnly != 0 || o.flags&vMem != 0 && r.Intn(3) == 0
	switch o.form {
	case formRVM, formRVMr:
		vvvv = vec3
		if !mem && r.Intn(6) == 0 {
			vvvv = rm // the same register twice (VXORPS x, x)
		}
	case formGM:
		reg = g()
	case formGMr, formRG:
		rm = g()
	case formRVG:
		vvvv, rm = vec3, g()
	case formVMI:
		vvvv, reg = vec3, int(o.ext)
	}
	l := 0
	if o.flags&vL1 != 0 || o.flags&vL != 0 && ymm && r.Intn(2) == 0 {
		l = 1
	}
	if o.form == formNone {
		if r.Intn(12) == 0 && ymm {
			l = 1 // VZEROALL
		}
		return []byte{0xc5, byte(0xf8 | l<<2), o.op}
	}
	w := 0
	if o.flags&vW != 0 {
		w = r.Intn(2)
	}
	b := []byte{0xc4, byte((^reg>>3&1)<<7 | 1<<6 | (^rm>>3&1)<<5 | int(o.mm)),
		byte(w<<7 | (^vvvv&15)<<3 | l<<2 | int(o.pp)), o.op}
	if mem {
		b[1] |= 1 << 5
		b = append(b, byte(0x80|reg&7<<3|7))
		b = binary.LittleEndian.AppendUint32(b, uint32(32*r.Intn(32)))
	} else {
		b = append(b, byte(0xc0|reg&7<<3|rm&7))
	}
	switch {
	case o.flags&vIs4 != 0:
		b = append(b, byte(v()<<4))
	case o.flags&vImm != 0:
		imm := byte(r.Intn(256))
		if o.op == 0xc2 {
			imm &= 31
		} else if o.form == formVMI || o.mm == 3 && (o.op == 0x0a || o.op == 0x0b || o.op == 0x08 || o.op == 0x09) {
			imm &= 15
		}
		b = append(b, imm)
	}
	return b
}

// sseSeqOps are legacy SSE forms (prefix, opcode), which keep the destination's upper half.
var sseSeqOps = []struct {
	pfx, op byte
	imm     bool
}{{0xf3, 0x58, false}, {0xf3, 0x59, false}, {0xf2, 0x5c, false}, {0xf3, 0x10, false}, {0xf2, 0x10, false},
	{0, 0x28, false}, {0, 0x57, false}, {0, 0x59, false}, {0, 0x14, false}, {0, 0xc6, true}, {0x66, 0x70, true},
	{0xf3, 0x51, false}, {0, 0x5d, false}, {0xf3, 0x5a, false}, {0xf2, 0x5a, false}}

func sseSeqInst(r *rand.Rand, nreg int) []byte {
	o := sseSeqOps[r.Intn(len(sseSeqOps))]
	reg, rm := r.Intn(nreg), r.Intn(nreg)
	var b []byte
	if o.pfx != 0 {
		b = append(b, o.pfx)
	}
	b = append(b, byte(0x40|reg>>3<<2|rm>>3), 0x0f, o.op, byte(0xc0|reg&7<<3|rm&7))
	if o.imm {
		b = append(b, byte(r.Intn(256)))
	}
	return b
}

// poisonDead returns code that overwrites every vector part dead after in (x17 is free between
// instructions).
func poisonDead(in *disasm.Instruction, ymmFn bool) []string {
	out := loadImm64("x17", 0x7fa5a5a5ffb00b1e)
	for n := 0; n < 16; n++ {
		x := x86asm.X0 + x86asm.Reg(n)
		if in.UpperDead(x, true) {
			out = append(out, fmt.Sprintf("    mov v%d.d[1], x17", n))
			if in.UpperDead(x, false) {
				out = append(out, fmt.Sprintf("    mov v%d.s[1], w17", n))
			}
		}
		if ymmFn && in.YmmDead()>>n&1 != 0 {
			out = append(out, fmt.Sprintf("    dup v%d.2d, x17", 16+n))
		}
	}
	return out
}

// vecSeqInputs are the values the vector registers and memory start with: lanes of ordinary
// numbers, integers, infinities, zeros, denormals, and quiet and signaling NaNs with payloads.
func vecSeqInputs(r *rand.Rand, b []byte) {
	special := []uint32{0, 0x80000000, 0x7f800000, 0xff800000, 1, 0x807fffff, 0x00400000, 0x7fc00000, 0xffc12345,
		0x7f812345, 0xffa00001, 0x4f000000, 0xcf000000, 0x4effffff, 0x5f000000, 0x7f7fffff, 0x00800000, 0xffffffff, 0x3f800000, 0xbf000000}
	for i := 0; i+8 <= len(b); i += 8 {
		switch r.Intn(6) {
		case 0:
			binary.LittleEndian.PutUint64(b[i:], r.Uint64())
		case 1: // double: exponent near 1, or special
			d := uint64(0x3f0+r.Intn(0x40))<<52 | r.Uint64()>>12 | uint64(r.Intn(2))<<63
			if r.Intn(3) == 0 {
				d = uint64(special[r.Intn(len(special))])<<32&0xfff80000_00000000 | uint64(r.Intn(2))
			}
			binary.LittleEndian.PutUint64(b[i:], d)
		default:
			for k := 0; k < 8; k += 4 {
				f := uint32(0x70+r.Intn(0x20))<<23 | r.Uint32()>>9 | uint32(r.Intn(2))<<31
				if r.Intn(3) == 0 {
					f = special[r.Intn(len(special))]
				}
				binary.LittleEndian.PutUint32(b[i+k:], f)
			}
		}
	}
}

// flowSeq cuts a sequence into blocks that end in forward jumps, conditional on the flags the
// sequence happens to have or not, and in loops. R8D, which the sequences do not use, counts down
// from 3 over all loops, so every path ends. It returns the instructions and the index of the
// first one of every block.
func flowSeq(t *testing.T, r *rand.Rand, seq []disasm.Instruction) (out []disasm.Instruction, starts []int) {
	n := 4 + r.Intn(4)
	enc := make([][][]byte, n) // the jump (last) and what goes before it, per block
	target := make([]int, n)
	for b := 0; b < n-1; b++ {
		target[b] = b + 1 + r.Intn(n-b-1)
		switch r.Intn(5) {
		case 0, 1:
			target[b] = r.Intn(b + 1)
			enc[b] = [][]byte{{0x41, 0xff, 0xc8}, {0x0f, 0x8f, 0, 0, 0, 0}} // DEC R8D; JG
		case 2:
			if b > 0 {
				enc[b] = [][]byte{{0xe9, 0, 0, 0, 0}}
				break
			}
			fallthrough
		default:
			enc[b] = [][]byte{{0x0f, byte(0x80 + r.Intn(16)), 0, 0, 0, 0}}
		}
	}
	decode := func(b []byte) disasm.Instruction {
		inst, err := disasm.Decode(b)
		if err != nil || inst.Len != len(b) {
			t.Fatalf("decode %s: %v", hex.EncodeToString(b), err)
		}
		return disasm.Instruction{Inst: inst}
	}
	for pass := 0; pass < 2; pass++ { // the second one knows where the blocks start
		at, pos := make([]int, 0, n), 0
		old := starts
		first := out
		out, starts = nil, nil
		add := func(in disasm.Instruction) {
			out = append(out, in)
			pos += in.Inst.Len
		}
		add(decode([]byte{0x41, 0xb8, 3, 0, 0, 0})) // MOV R8D, 3: block 0 of the function
		for b := 0; b < n; b++ {
			starts, at = append(starts, len(out)), append(at, pos)
			for _, in := range seq[b*len(seq)/n : (b+1)*len(seq)/n] {
				add(in)
			}
			for k, e := range enc[b] {
				if k == len(enc[b])-1 && pass == 1 {
					to := 0
					for _, in := range first[:old[target[b]]] {
						to += in.Inst.Len
					}
					binary.LittleEndian.PutUint32(e[len(e)-4:], uint32(to-pos-len(e)))
				}
				add(decode(e))
			}
		}
	}
	return out, append([]int{0}, starts...)
}

func TestVecLivenessRandom(t *testing.T) {
	if runtime.GOOS != "darwin" || runtime.GOARCH != "arm64" {
		t.Skip("needs an arm64 Mac (host lowering)")
	}
	if _, err := exec.LookPath("clang"); err != nil {
		t.Skip("clang not found")
	}
	const nSeq, seqLen, nInput = 400, 28, 12
	dir := t.TempDir()
	if k := os.Getenv("EXEC_KEEP"); k != "" {
		dir = k
	}
	r := rand.New(rand.NewSource(20261224))
	ops := vexOps()
	l := NewArm64Lifter(nil)
	l.SetOutOfLine(true)

	var asm strings.Builder
	asm.WriteString(".text\n")
	texts := make([]string, nSeq)
	seen := map[x86asm.Op]int{}
	dead, parts := 0, 0
	pc := uint64(0x10000)
	for i := 0; i < nSeq; i++ {
		ymm := i%2 == 0
		nreg := []int{3, 5, 9, 16}[i/2%4]
		var insts []disasm.Instruction
		usesYmm := false
		for len(insts) < seqLen {
			var b []byte
			if i%5 == 4 && r.Intn(4) == 0 {
				b = sseSeqInst(r, nreg)
			} else {
				o := ops[r.Intn(len(ops))]
				if !ymm && o.flags&vL1 != 0 {
					continue
				}
				b = o.encode(r, nreg, ymm)
			}
			inst, err := disasm.Decode(b)
			if err != nil {
				t.Fatalf("decode %s: %v", hex.EncodeToString(b), err)
			}
			if inst.Len != len(b) {
				t.Fatalf("decode %s: %v, %d bytes", hex.EncodeToString(b), inst, inst.Len)
			}
			for _, a := range inst.Args {
				if x, ok := a.(x86asm.Reg); ok && x >= x86asm.Y0 && x <= x86asm.Y15 {
					usesYmm = true
				}
			}
			seen[inst.Op]++
			texts[i] += fmt.Sprintf("  %s\n", disasm.InstString(inst))
			insts = append(insts, disasm.Instruction{Inst: inst})
		}
		starts := []int{0}
		if i%3 == 2 {
			insts, starts = flowSeq(t, r, insts)
			texts[i] = ""
			for k, in := range insts {
				if slices.Contains(starts, k) {
					texts[i] += "block:\n"
				}
				texts[i] += fmt.Sprintf("  %s\n", disasm.InstString(in.Inst))
			}
		}
		for variant := 0; variant < 3; variant++ {
			pc = (pc + 0xfff) &^ 0xfff
			fn := &disasm.Function{EntryAddr: pc, UsesYmm: usesYmm, Blocks: map[uint64]*disasm.BasicBlock{}}
			var block *disasm.BasicBlock
			for k, in := range insts {
				if slices.Contains(starts, k) {
					block = &disasm.BasicBlock{StartAddr: pc}
					fn.Blocks[pc], fn.BlockOrder = block, append(fn.BlockOrder, pc)
				}
				in.Address = pc
				block.Insts = append(block.Insts, in)
				pc += uint64(in.Inst.Len)
			}
			fn.EndAddr = pc
			if variant > 0 {
				disasm.AnalyzeVecLiveness(fn)
			}
			fmt.Fprintf(&asm, ".globl _seq_%d_%d\n.p2align 2\n_seq_%d_%d:\n    bl _seq_enter\n", i, variant, i, variant)
			for _, addr := range fn.BlockOrder {
				block := fn.Blocks[addr]
				l.ResetFlags()
				asm.WriteString(localLabel(fn, addr) + ":\n")
				for k := range block.Insts {
					in := &block.Insts[k]
					jump := in.Inst.Op == x86asm.JMP || IsJcc(in.Inst.Op)
					if variant == 2 && jump { // before the jump, which touches no vector register: on both ways
						asm.WriteString(strings.Join(poisonDead(in, usesYmm), "\n") + "\n")
					}
					lines, err := l.LiftInstructionToBuf(*in, in.Address+uint64(in.Inst.Len), fn, nil)
					if err != nil {
						t.Fatal(err)
					}
					for _, ln := range lines {
						if strings.Contains(ln, "_recomp_unsupported") {
							t.Errorf("not lifted: %v", in.Inst)
						}
						asm.WriteString(ln + "\n")
					}
					if variant == 1 {
						for n := 0; n < 16; n++ {
							x := x86asm.X0 + x86asm.Reg(n)
							parts++
							if in.UpperDead(x, true) {
								dead++
							}
						}
					}
					if variant == 2 && !jump {
						asm.WriteString(strings.Join(poisonDead(in, usesYmm), "\n") + "\n")
					}
				}
				if last := block.Insts[len(block.Insts)-1]; last.Inst.Op != x86asm.JMP {
					for _, ln := range l.EndBlock(last) {
						asm.WriteString(ln + "\n")
					}
				}
			}
			asm.WriteString("    b _seq_leave\n")
			for _, ln := range l.TakeSlowPaths() {
				asm.WriteString(ln + "\n")
			}
		}
	}
	for _, o := range ops { // the pass must know every VEX operation of the table
		inst, err := disasm.Decode(o.encode(r, 4, true))
		if err != nil || seen[inst.Op] == 0 {
			t.Errorf("%v (%#v) is in no sequence (%v)", inst, o, err)
		}
	}
	t.Logf("%d operations; bits 127:64 dead in %d %% of the registers", len(seen), 100*dead/parts)

	// _seq_enter: x0 = state (GPRs 0-127, vector registers 128-639, NZCV 640, FPCR 648, FS base
	// 656); _seq_leave writes it back and returns to the caller of the sequence.
	enter, leave := "", ""
	for k, rg := range execRegs {
		enter += fmt.Sprintf("    ldr %s, [x17, #%d]\n", arm64RegMap[rg].X, 8*k)
		leave += fmt.Sprintf("    str %s, [x17, #%d]\n", arm64RegMap[rg].X, 8*k)
	}
	for n := 0; n < 32; n += 2 {
		enter += fmt.Sprintf("    ldp q%d, q%d, [x17, #%d]\n", n, n+1, 128+16*n)
		leave += fmt.Sprintf("    stp q%d, q%d, [x17, #%d]\n", n, n+1, 128+16*n)
	}
	s := asm.String() + ".globl _seq_call\n.p2align 2\n_seq_call:\n    stp x29, x30, [sp, #-192]!\n    mov x29, sp\n" +
		"    stp x19, x20, [sp, #16]\n    stp x21, x22, [sp, #32]\n    stp x23, x24, [sp, #48]\n" +
		"    stp x25, x26, [sp, #64]\n    stp x27, x28, [sp, #80]\n    stp d8, d9, [sp, #96]\n    stp d10, d11, [sp, #112]\n" +
		"    stp d12, d13, [sp, #128]\n    stp d14, d15, [sp, #144]\n    str x0, [sp, #160]\n    mrs x2, fpcr\n    str x2, [sp, #168]\n    br x1\n" +
		"_seq_enter:\n    mov x17, x0\n    ldr x2, [x17, #640]\n    msr nzcv, x2\n    ldr x2, [x17, #648]\n    msr fpcr, x2\n" +
		"    ldr x27, [x17, #656]\n    mov x28, #0\n" + enter + "    ret\n" +
		"_seq_leave:\n    ldr x17, [sp, #160]\n" + leave + "    mrs x2, nzcv\n    str x2, [x17, #640]\n    ldr x2, [sp, #168]\n    msr fpcr, x2\n" +
		"    ldp x19, x20, [sp, #16]\n    ldp x21, x22, [sp, #32]\n    ldp x23, x24, [sp, #48]\n" +
		"    ldp x25, x26, [sp, #64]\n    ldp x27, x28, [sp, #80]\n    ldp d8, d9, [sp, #96]\n    ldp d10, d11, [sp, #112]\n" +
		"    ldp d12, d13, [sp, #128]\n    ldp d14, d15, [sp, #144]\n    ldp x29, x30, [sp], #192\n    ret\n"

	input := make([]byte, nInput*(512+0x800))
	vecSeqInputs(r, input)

	var c strings.Builder
	c.WriteString("#include <stdint.h>\n#include <stdio.h>\n#include <string.h>\n#include <sys/mman.h>\nvoid seq_call(uint8_t *st, void (*f)(void));\n")
	table := ""
	for i := 0; i < nSeq; i++ {
		fmt.Fprintf(&c, "void seq_%d_0(void), seq_%d_1(void), seq_%d_2(void);\n", i, i, i)
		table += fmt.Sprintf("{seq_%d_0, seq_%d_1, seq_%d_2},\n", i, i, i)
	}
	fmt.Fprintf(&c, `static void (*fns[][3])(void) = {%s};
static uint8_t in[%d][%d], st[3][664], mem[3][0x800];
int main(int argc, char **argv) {
    uint8_t *m = mmap((void *)0x%xULL, 0x%x, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
    FILE *f = fopen(argv[1], "rb");
    if (m == MAP_FAILED || !f || fread(in, sizeof in, 1, f) != 1) return 2;
    int bad = 0;
    for (int i = 0; i < %d; i++) for (int k = 0; k < %d; k++) for (int mode = 0; mode < 8; mode++) {
        for (int v = 0; v < 3; v++) {
            memset(m, 0, 0x%x);
            memcpy(m + 0x400, in[k] + 512, 0x800);
            uint8_t *ctx = m + 0x%x, *tcb = m + 0x%x;
            uint64_t p = (uint64_t)ctx; memcpy(tcb + 0x70, &p, 8);
            uint32_t mx = 0x1f80 | (mode & 3) << 13 | (mode >> 2) * 0x8040; memcpy(ctx + 0x2e8, &mx, 4);
            uint64_t *g = (uint64_t *)st[v];
            for (int r = 0; r < 16; r++) g[r] = in[k][8 * r] | (uint64_t)in[k][8 * r + 2] << (r * 3);
            g[4] = 0x%xULL; g[7] = 0x%xULL;
            memcpy(st[v] + 128, in[k], 512);
            g[80] = 0; g[81] = (uint64_t)((mode & 1) << 1 | (mode & 2) >> 1) << 22 | (uint64_t)(mode >> 2) << 24;
            g[82] = (uint64_t)tcb;
            seq_call(st[v], fns[i][v]);
            memcpy(mem[v], m + 0x400, 0x800);
            if (!ymm[i]) memset(st[v] + 128 + 256, 0, 256);
            if (v && (memcmp(st[0], st[v], 664) || memcmp(mem[0], mem[v], 0x800))) {
                int o = 0; while (o < 664 && st[0][o] == st[v][o]) o++;
                if (bad++ < 5) printf("BAD seq %%d variant %%d input %%d mode %%d state offset %%d\n", i, v, k, mode, o);
            }
        }
    }
    return bad != 0;
}
`, table, nInput, 512+0x800, execMemBase, execMapSize, nSeq, nInput, execMapSize, execCtx-execMemBase, execTcb-execMemBase,
		execRSP, execMemBase+0x400)
	ymmList := "static const uint8_t ymm[] = {"
	for i := range texts {
		if strings.Contains(texts[i], " Y") {
			ymmList += "1,"
		} else {
			ymmList += "0,"
		}
	}
	src := strings.Replace(c.String(), "int main(", ymmList+"};\nint main(", 1)

	write := func(name string, b []byte) string {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, b, 0o644); err != nil {
			t.Fatal(err)
		}
		return p
	}
	bin := filepath.Join(dir, "vecdead")
	if o, err := exec.Command("clang", "-arch", "arm64", "-O1", "-w", "-o", bin, write("vecdead.c", []byte(src)), write("vecdead.s", []byte(s))).CombinedOutput(); err != nil {
		t.Fatalf("clang: %v\n%s", err, o)
	}
	o, err := exec.Command(bin, write("vecdead.in", input)).CombinedOutput()
	if err != nil {
		msg := string(o)
		var i int
		if _, e := fmt.Sscanf(msg, "BAD seq %d", &i); e == nil {
			msg += texts[i]
		}
		t.Fatalf("%v\n%s", err, msg)
	}
}
