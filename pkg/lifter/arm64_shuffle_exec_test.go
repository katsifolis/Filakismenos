package lifter

import (
	"encoding/binary"
	"encoding/hex"
	"fmt"
	"slices"
	"testing"

	"golang.org/x/arch/x86/x86asm"
)

// Every immediate of the shuffles, with the destination apart from and equal to each source.
// Each result is stored; the sources are stored at the end.
func TestExecShuffles(t *testing.T) {
	forms := []struct {
		name string
		op   string // encoding up to the immediate
		dst  int    // destination register
		ymm  bool
		imms int
	}{
		{"pshufd xmm0, xmm1", "660f70c1", 0, false, 256},
		{"pshufd xmm1, xmm1", "660f70c9", 1, false, 256},
		{"vpshufd xmm0, xmm1", "c5f970c1", 0, false, 256},
		{"vpshufd ymm0, ymm1", "c5fd70c1", 0, true, 256},
		{"vpshufd ymm1, ymm1", "c5fd70c9", 1, true, 256},
		{"shufps xmm1, xmm2", "0fc6ca", 1, false, 256},
		{"shufps xmm1, xmm1", "0fc6c9", 1, false, 256},
		{"vshufps xmm0, xmm1, xmm2", "c5f0c6c2", 0, false, 256},
		{"vshufps xmm1, xmm1, xmm2", "c5f0c6ca", 1, false, 256},
		{"vshufps xmm2, xmm1, xmm2", "c5f0c6d2", 2, false, 256},
		{"vshufps xmm0, xmm1, xmm1", "c5f0c6c1", 0, false, 256},
		{"vshufps ymm0, ymm1, ymm2", "c5f4c6c2", 0, true, 256},
		{"vshufps ymm1, ymm1, ymm2", "c5f4c6ca", 1, true, 256},
		{"vshufps ymm2, ymm1, ymm2", "c5f4c6d2", 2, true, 256},
		{"vpermilps xmm0, xmm1", "c4e37904c1", 0, false, 256},
		{"vpermilps xmm1, xmm1", "c4e37904c9", 1, false, 256},
		{"vpermilps ymm0, ymm1", "c4e37d04c1", 0, true, 256},
		{"vpermilps ymm1, ymm1", "c4e37d04c9", 1, true, 256},
		{"shufpd xmm1, xmm2", "660fc6ca", 1, false, 4},
		{"shufpd xmm1, xmm1", "660fc6c9", 1, false, 4},
		{"vshufpd xmm0, xmm1, xmm2", "c5f1c6c2", 0, false, 4},
		{"vshufpd xmm2, xmm1, xmm2", "c5f1c6d2", 2, false, 4},
		{"vshufpd ymm0, ymm1, ymm2", "c5f5c6c2", 0, true, 16},
		{"vshufpd ymm1, ymm1, ymm2", "c5f5c6ca", 1, true, 16},
		{"vshufpd ymm2, ymm1, ymm2", "c5f5c6d2", 2, true, 16},
		{"vpermilpd xmm0, xmm1", "c4e37905c1", 0, false, 4},
		{"vpermilpd xmm1, xmm1", "c4e37905c9", 1, false, 4},
		{"vpermilpd ymm0, ymm1", "c4e37d05c1", 0, true, 16},
		{"vpermilpd ymm1, ymm1", "c4e37d05c9", 1, true, 16},
	}
	const perCase = 64
	src := make([]byte, 0x60)
	for i := range src {
		src[i] = byte(i*7 + 3)
	}
	// [rax+disp32] moves of xmm<r> or ymm<r>
	move := func(load, ymm bool, r, off int) string {
		op := "11"
		if load {
			op = "10"
		}
		prefix := "0f"
		if ymm {
			prefix = "c5fc"
		}
		var disp [4]byte
		binary.LittleEndian.PutUint32(disp[:], uint32(off))
		return fmt.Sprintf("%s%s%02x%s", prefix, op, 0x80|r<<3, hex.EncodeToString(disp[:]))
	}
	var cases []execCase
	for _, f := range forms {
		for first := 0; first < f.imms; first += perCase {
			var code []string
			for imm := first; imm < min(first+perCase, f.imms); imm++ {
				for r := 0; r < 3; r++ {
					code = append(code, move(true, f.ymm, r, r*0x20))
				}
				code = append(code, fmt.Sprintf("%s%02x", f.op, imm), move(false, f.ymm, f.dst, 0x100+(imm-first)*0x20))
			}
			for r := 0; r < 3; r++ {
				code = append(code, move(false, f.ymm, r, 0x80+r*0x20))
			}
			cases = append(cases, execCase{
				name: fmt.Sprintf("%s, %d..", f.name, first),
				code: code,
				regs: map[x86asm.Reg]uint64{x86asm.RAX: execMemBase},
				mem:  map[int][]byte{0: src},
			})
		}
	}
	runExecCases(t, cases)
}

// Shuffles that game code uses most take one or two instructions.
func TestShuffleLength(t *testing.T) {
	for _, tc := range []struct {
		a, b string
		imm  uint8
		want int
	}{
		{"v1", "v1", 0x00, 1}, {"v1", "v1", 0x55, 1}, {"v1", "v1", 0xaa, 1}, {"v1", "v1", 0xff, 1},
		{"v1", "v1", 0x4e, 1}, {"v1", "v1", 0x39, 1}, {"v1", "v1", 0x93, 1}, {"v1", "v1", 0xb1, 1},
		{"v1", "v1", 0x1b, 2}, {"v1", "v1", 0xc9, 3}, {"v1", "v2", 0x44, 1}, {"v1", "v2", 0xee, 1},
		{"v1", "v2", 0x88, 1}, {"v1", "v2", 0xdd, 1}, {"v1", "v2", 0x4e, 1}, {"v1", "v2", 0xe4, 2},
	} {
		if got := appendShuffle(nil, "v0", tc.a, tc.b, shuffleImm4(tc.imm)); len(got) > tc.want {
			t.Errorf("%s, %s, %#x: %d instructions, want at most %d: %q", tc.a, tc.b, tc.imm, len(got), tc.want, got)
		}
	}
}

// A clear is dropped only where nothing can read it.
func TestDropDeadVecWrites(t *testing.T) {
	contains := func(insts [][]string, s string) bool {
		for _, lines := range insts {
			if slices.Contains(lines, s) {
				return true
			}
		}
		return false
	}
	const addps = "c5f058c2" // vaddps xmm0, xmm1, xmm2
	const upper = "    movi v16.16b, #0"
	if l := liftBlockIn(t, false, addps); contains(l, upper) {
		t.Errorf("function without YMM code clears an upper half: %q", l)
	}
	if l := liftBlockIn(t, true, addps); !contains(l, upper) {
		t.Errorf("function with YMM code does not clear the upper half: %q", l)
	}
	if l := liftBlockIn(t, true, "c5fa1008"); contains(l, "    movi v1.16b, #0") { // vmovss xmm1, [rax]
		t.Errorf("scalar load clears its register first: %q", l)
	}
}
