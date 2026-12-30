package lifter

import (
	"strings"
	"testing"
)

func TestExecShortConstants(t *testing.T) {
	cases := []execCase{{
		name: "MOVN, MOVN plus MOVK, logical masks, and 32-bit zero extension",
		code: []string{
			"48c7c0feffffff",       // mov rax, -2
			"48b93412ffff7856ffff", // movabs rcx, 0xffff5678ffff1234
			"48ba5555555555555555", // movabs rdx, 0x5555555555555555
			"48bbffffffffffffffff", // movabs rbx, -1
			"b855555555",           // mov eax, 0x55555555
			"bffffeffff",           // mov edi, 0xfffffeff
			"be00003412",           // mov esi, 0x12340000
		},
		flags: fCF | fOF | fSF,
	}}
	l := NewArm64Lifter(nil)
	lines, _ := liftSeq(t, l, cases[0], 0x1000)
	requireInOrder(t, cases[0].name, lines,
		"movn x19, #0x1, lsl #0", "movn x21, #0xedcb, lsl #0", "movk x21, #0x5678, lsl #32",
		"orr x22, xzr, #0x5555555555555555", "movn x20, #0, lsl #0",
		"orr w19, wzr, #0x55555555", "movn w24, #0x100, lsl #0", "movz w23, #0x1234, lsl #16")
	if strings.Count(strings.Join(lines, "\n"), "    movk ") != 1 {
		t.Fatal("unexpected wide-immediate patch")
	}
	runExecCases(t, cases)
}

func TestShortConstantsOrderedAddress(t *testing.T) {
	for _, value := range []uint64{0x12345678, 0xfffffffffffffffe, 0xffff5678ffff1234, 0x5555555555555555} {
		var c constReg
		for _, line := range loadImm64("x16", value) {
			c.step(line)
		}
		if !c.known || c.value != value {
			t.Errorf("tracked %#x as %#x (known %v)", value, c.value, c.known)
		}
	}
}
