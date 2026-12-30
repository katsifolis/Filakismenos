package lifter

import (
	"strings"
	"testing"

	"ps4-recomp/pkg/disasm"

	"golang.org/x/arch/x86/x86asm"
)

// FallThrough continues a block whose next emitted block is not its successor, with the same
// no-fall-through set as disasm.blockSuccessors (INT 0x41 is a no-op and falls through).
func TestFallThrough(t *testing.T) {
	fn := &disasm.Function{EntryAddr: 0x1000, Blocks: map[uint64]*disasm.BasicBlock{0x1010: {StartAddr: 0x1010}}}
	l := NewArm64Lifter(map[uint64]bool{0x2000: true})
	inst := func(addr uint64, code ...byte) disasm.Instruction {
		in, err := x86asm.Decode(code, 64)
		if err != nil {
			t.Fatal(err)
		}
		return disasm.Instruction{Address: addr, Inst: in}
	}
	for _, c := range []struct {
		name    string
		last    disasm.Instruction
		next    uint64
		hasNext bool
		want    string // substring of the joined output, "" for no code
	}{
		{"next block is the successor", inst(0x100f, 0x90), 0x1010, true, ""},
		{"local successor behind another block", inst(0x100f, 0x90), 0x100c, true, "b L_fn_0x1000_loc_0x1010"},
		{"successor is a known function", inst(0x1fff, 0x90), 0, false, "b _fn_0x2000"},
		{"successor unknown", inst(0x2fff, 0x90), 0, false, "b _recomp_indirect_jump"},
		{"INT 0x41 falls through", inst(0x100e, 0xcd, 0x41), 0x100c, true, "b L_fn_0x1000_loc_0x1010"},
		{"INT 3 does not", inst(0x100e, 0xcd, 0x03), 0x100c, true, ""},
		{"HLT does not", inst(0x100f, 0xf4), 0x100c, true, ""},
		{"RET does not", inst(0x100f, 0xc3), 0x100c, true, ""},
		{"UD2 does not", inst(0x100e, 0x0f, 0x0b), 0x100c, true, ""},
		{"JMP does not", inst(0x100e, 0xeb, 0x00), 0x100c, true, ""},
	} {
		got := strings.Join(l.FallThrough(fn, c.last, c.next, c.hasNext), "\n")
		if c.want == "" && got != "" || c.want != "" && !strings.Contains(got, c.want) {
			t.Errorf("%s: got %q, want %q", c.name, got, c.want)
		}
	}
}

// A compare whose flags are dead still does its load, which can fault.
func TestDeadCompareKeepsItsLoad(t *testing.T) {
	for _, c := range []struct {
		code []byte
		want string
	}{
		{[]byte{0x83, 0x3f, 0x05}, "ldr wzr, [x28, x16]"},              // cmp dword [rdi], 5
		{[]byte{0x48, 0x3b, 0x47, 0x08}, "ldr xzr, [x28, x16]"},        // cmp rax, [rdi+8]
		{[]byte{0x84, 0x47, 0x08}, "ldrb wzr, [x28, x16]"},             // test [rdi+8], al
		{[]byte{0x66, 0x83, 0x7c, 0x24, 0x08, 0x05}, "ldrh wzr, [x28"}, // cmp word [rsp+8], 5
		{[]byte{0x48, 0x39, 0xc3}, ""},                                 // cmp rbx, rax
	} {
		in, err := x86asm.Decode(c.code, 64)
		if err != nil {
			t.Fatal(err)
		}
		l := NewArm64Lifter(nil)
		di := disasm.Instruction{Address: 0x1000, Inst: in, SkipFlags: true}
		alone, err := l.LiftInstructionToBuf(di, 0x1000+uint64(in.Len), nil, nil)
		if err != nil {
			t.Fatal(err)
		}
		lines, _ := l.LowerInstruction(di, 0x1000+uint64(in.Len), nil, nil)
		b := []Lowered{{Inst: di, NextPC: 0x1000 + uint64(in.Len), Lines: lines}}
		l.FinishBlock(b)
		op, _, _ := strings.Cut(c.want, ",")
		if a := strings.Join(alone[1:], "\n"); !strings.Contains(a, c.want) || c.want == "" && a != "" {
			t.Errorf("%v: got %q, want %q", in, a, c.want)
		}
		if a := strings.Join(b[0].Lines[1:], "\n"); !strings.Contains(strings.Replace(a, "ldur", "ldr", 1), op) || strings.Contains(a, "ldap") || c.want == "" && a != "" {
			t.Errorf("%v in a block: got %q, want %q", in, a, op)
		}
	}
}

// Flags leave a function in the block-boundary carry sense: after an addition or a logical operation
// C is inverted before a CALL, a RET and an indirect jump.
func TestCarrySenseAtCallAndRet(t *testing.T) {
	for _, exit := range [][]byte{{0xe8, 0, 0, 0, 0}, {0xff, 0xd0}, {0xc3}, {0xff, 0xe0}} {
		for _, c := range []struct {
			code []byte
			want int
		}{{[]byte{0x48, 0x01, 0xd8}, 1}, {[]byte{0x48, 0x85, 0xc0}, 1}, {[]byte{0x48, 0x39, 0xd8}, 0}} { // add, test, cmp
			l := NewArm64Lifter(nil)
			n, pc := 0, uint64(0x1000)
			for _, code := range [][]byte{c.code, exit} {
				in, err := x86asm.Decode(code, 64)
				if err != nil {
					t.Fatal(err)
				}
				lines, err := l.LiftInstructionToBuf(disasm.Instruction{Address: pc, Inst: in}, pc+uint64(in.Len), nil, nil)
				if err != nil {
					t.Fatal(err)
				}
				pc += uint64(in.Len)
				n += strings.Count(strings.Join(lines, "\n"), "cfinv")
			}
			if n != c.want {
				t.Errorf("% x, % x: %d inversions of C, want %d", c.code, exit, n, c.want)
			}
		}
	}
}
