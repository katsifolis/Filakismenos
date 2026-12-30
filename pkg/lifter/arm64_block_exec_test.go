package lifter

import (
	"encoding/hex"
	"fmt"
	"strings"
	"testing"

	"ps4-recomp/pkg/disasm"

	"golang.org/x/arch/x86/x86asm"
)

// Sequences whose accesses share a base register, at every position of the base in a 16-byte granule:
// FinishBlock shares their host address and alignment test.
func TestExecSharedAddresses(t *testing.T) {
	src := make([]byte, 0x90)
	for i := range src {
		src[i] = byte(0x81 + 13*i)
	}
	seqs := []struct {
		name string
		code string
	}{
		{"loads of one size", "8b07 8b5f04 448b4708 448b4f0c 448b5710 448b5f1c"},
		{"loads of all sizes", "488b07 0fb75f08 440fb6470a 448b4f0c 4c8b5710 4c8b5f18 0fbf5722"},
		{"stores of one size", "894f08 894f0c 894f10 894f04 894f14"},
		{"stores of all sizes", "48890f 48894f10 48894f08 894f18 66894f1c 884f1e 66894f21"},
		{"store, then load it", "48894f08 488b4708 48894710 488b5710 48895718"},
		{"offsets that differ modulo the size", "48894f08 488b470c 48894713 488b5718 8b5f0a 8b5f0e 8b5f11"},
		{"read-modify-writes", "014f08 834f0c01 48014f10 66014f18 fe471a ff4f08 48f75710"},
		{"base changed by ADD", "488b4708 4883c708 488b5f08 48894710 4883ef03 48894f10"},
		{"base changed by a 32-bit write in between", "488b4708 57 89ff 5b 4889df 48894f08"},
		{"base loaded over", "488b4708 48893e 4889f7 488b5f08 488b3e 48895f10"},
		{"load into the base", "488b4710 48893e 488b3e 488b4f18 48894f20"},
		{"index", "8b449608 8b5c960c 89449610 48ffc2 8b449608 89449614 488b7496f8"},
		{"index and base", "488b445708 488b5c5710 4889445718 48ffc2 488b445708"},
		{"LEA of the base", "488d5708 488b4708 488b1a 48895f18 48894a08 48894718"},
		{"displacements beyond LDAPUR", "488b4708 48894f80 48898700010000 488b9f00010000 48894f40 488b97f8000000"},
		{"vectors and pairs", "c5fa6f07 c5fa6f4f10 c5fa7f4720 c5fa7f4f30 488b4720 c5fa104f08 c5fa114f48 c5f97e4f40"},
		{"stack pairs", "4889442410 48894c2418 488b5c2418 4c8b442410 50 51 5a 5b 48895c2408 4889542400"},
		{"stack slot addressed twice", "4889e2 48890a 48894c2408 488b4208 488b1c24"},
	}
	var cases []execCase
	for _, s := range seqs {
		for d := uint64(0); d < 16; d++ {
			code := strings.Fields(s.code)
			for i, h := range code { // drop what does not decode as one instruction (a typing error)
				b, _ := hex.DecodeString(h)
				if in, err := disasm.Decode(b); err != nil || in.Len != len(b) {
					t.Fatalf("%s: instruction %d: %s: %v %v", s.name, i, h, in, err)
				}
			}
			cases = append(cases, execCase{
				name: fmt.Sprintf("%s, base at %d", s.name, d),
				code: code,
				regs: map[x86asm.Reg]uint64{x86asm.RDI: execMemBase + 0x100 + d, x86asm.RCX: 0x8123456789abcdef,
					x86asm.RAX: 0x1122334455667788, x86asm.RSI: execMemBase + 0x140, x86asm.RDX: 2},
				flags:   fCF,
				mem:     map[int][]byte{0x100: src},
				noFlags: strings.HasPrefix(s.name, "read-modify"),
			})
		}
	}
	runExecCases(t, cases)
}

// A write to a guest register stays even if the block overwrites it before a use: a fault in
// between shows the registers.
func TestBlockKeepsGuestWrites(t *testing.T) {
	c := execCase{name: "dead write", code: []string{"48c7c0feffffff", "488b0f", "b855555555"}}
	lines, _ := liftSeq(t, NewArm64Lifter(nil), c, 0x1000)
	requireInOrder(t, c.name, lines, "movn x19, #0x1, lsl #0", "orr w19, wzr, #0x55555555")
}

// The second access of a size needs no test of its own, one of another residue does.
func TestBlockSharesAlignmentTest(t *testing.T) {
	for _, tc := range []struct {
		code  string
		tests int
	}{
		{"488b4708 488b5f10", 1},
		{"488b4708 488b5f0c", 2},
		{"488b4708 4889fa 488b5a10", 1},
		{"488b4708 48ffc7 488b5f10", 2},
	} {
		l := NewArm64Lifter(nil)
		l.SetOutOfLine(true)
		lines, _ := liftSeq(t, l, execCase{name: tc.code, code: strings.Fields(tc.code)}, 0x1000)
		n := 0
		for _, s := range lines {
			if strings.HasPrefix(s, "    and x") && strings.HasSuffix(s, ", #7") {
				n++
			}
		}
		if n != tc.tests {
			t.Errorf("%s: %d alignment tests, want %d:\n%s", tc.code, n, tc.tests, strings.Join(lines, "\n"))
		}
	}
}

// 8- and 16-bit TEST and CMP: with SF and OF dead the short forms leave the other flags right.
func TestExecNarrowCompare(t *testing.T) {
	values := []uint64{0, 1, 0x7f, 0x80, 0x81, 0xff, 0x100, 0x4000, 0x7fff, 0x8000, 0x80ff, 0xffff, 0x123456789abcfe80, 0xffffffffffff0000}
	var cases []execCase
	add := func(code string, test bool) {
		for _, v := range values {
			mem := make([]byte, 8)
			for i := range mem {
				mem[i] = byte(v >> (8 * i))
			}
			for _, dead := range []bool{false, true} {
				c := execCase{name: fmt.Sprintf("%s of %#x, SF dead %v", code, v, dead), code: []string{code},
					regs:  map[x86asm.Reg]uint64{x86asm.RAX: v, x86asm.R9: v, x86asm.RDI: execMemBase + 0x103},
					flags: fCF | fOF | fSF, mem: map[int][]byte{0x103: mem}}
				if dead {
					c.cmpFlags = fCF | fZF
					if test {
						c.cmpFlags |= fOF
					}
					c.prep = func(_ int, in *disasm.Instruction) { in.SignDead, in.OverflowDead = true, !test }
				}
				cases = append(cases, c)
			}
		}
	}
	for _, imm := range []string{"00", "01", "04", "05", "7f", "80", "81", "c0", "ff"} {
		add("a8"+imm, true)          // test al, imm
		add("f6c4"+imm, true)        // test ah, imm
		add("41f6c1"+imm, true)      // test r9b, imm
		add("f607"+imm, true)        // test byte [rdi], imm
		add("66a9"+imm+"80", true)   // test ax, imm
		add("66a9"+imm+"00", true)   // test ax, imm
		add("66f707"+imm+"40", true) // test word [rdi], imm
		add("3c"+imm, false)         // cmp al, imm
		add("80fc"+imm, false)       // cmp ah, imm
		add("803f"+imm, false)       // cmp byte [rdi], imm
		add("663d"+imm+"80", false)  // cmp ax, imm
		add("66833f"+imm, false)     // cmp word [rdi], imm8
	}
	for _, c := range []string{"84c0", "84e4", "4584c9", "6685c0", "664585c9"} { // test r, r
		add(c, true)
	}
	runExecCases(t, cases)
}

// ADD, SUB and CMP of a negative immediate use the opposite operation, XOR of a register with
// itself needs no operand: result and flags as on x86.
func TestExecNegativeImmediates(t *testing.T) {
	var cases []execCase
	for _, v := range []uint64{0, 1, 31, 32, 33, 128, 0x7fffffff, 0x80000000, 0x8000001f, 0xffffffff, 0x7fffffffffffffff,
		0x8000000000000000, 0x8000000000000020, 0xffffffffffffffe0, 0xffffffffffffffff} {
		for _, code := range []string{"4883c0e0", "4883e8e0", "4883f8e0", "83c0e0", "83e8e0", "83f8e0", "4883e880", "4805fff0ffff", "4805 00f0ffff",
			"482d01f0ffff", "483d00000080", "0500000080", "2d00000080", "3d00000080", "4883c0ff", "83f8ff", "31c0", "4831c0", "8307e0", "48832fe0", "48833fe0"} {
			mem := make([]byte, 8)
			for i := range mem {
				mem[i] = byte(v >> (8 * i))
			}
			cases = append(cases, execCase{name: fmt.Sprintf("%s of %#x", code, v), code: []string{strings.ReplaceAll(code, " ", "")},
				regs:  map[x86asm.Reg]uint64{x86asm.RAX: v, x86asm.RDI: execMemBase + 0x108},
				flags: fCF | fOF | fSF, mem: map[int][]byte{0x108: mem}})
		}
	}
	runExecCases(t, cases)
}

// LEA of a RIP-relative address writes the constant to the register, also where it is a negative
// or a repeating number that loadImm64 builds with MOVN or ORR.
func TestRipRelativeLea(t *testing.T) {
	var cases []execCase
	for _, disp := range []string{"00000000", "f0eeffff", "00e0ffff", "55555555", "efefffff"} {
		cases = append(cases, execCase{name: "lea rax, [rip+" + disp + "]", code: []string{"488d05" + disp}},
			execCase{name: "lea eax, [rip+" + disp + "]", code: []string{"8d05" + disp}})
	}
	for _, c := range cases {
		b, _ := hex.DecodeString(c.code[0])
		in, err := disasm.Decode(b)
		if err != nil {
			t.Fatal(err)
		}
		pc := uint64(0x1000)
		want := pc + uint64(in.Len) + uint64(int64(int32(in.Args[1].(x86asm.Mem).Disp)))
		if in.Args[0] == x86asm.EAX {
			want &= 0xffffffff
		}
		lines, _ := liftSeq(t, NewArm64Lifter(nil), c, pc)
		if last := lines[len(lines)-1]; in.Args[0] == x86asm.EAX && last == "    mov w19, w16" {
			lines[len(lines)-1] = "    mov x19, x16"
			want = uint64(int64(int32(want)))
		}
		var r blockRun
		r.reset()
		for _, s := range lines {
			if strings.Contains(s, "//") {
				continue
			}
			a, ok := parseArmLine(s)
			if !ok {
				t.Fatalf("%s: cannot parse %q", c.name, s)
			}
			r.step(&a)
		}
		if v := r.val[19]; v.host || v.sym != 0 || v.off != want && uint32(v.off) != uint32(want) {
			t.Errorf("%s: %+v, want %#x:\n%s", c.name, v, want, strings.Join(lines, "\n"))
		}
	}
}
