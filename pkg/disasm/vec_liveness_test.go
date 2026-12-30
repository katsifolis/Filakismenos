package disasm

import (
	"encoding/hex"
	"strings"
	"testing"

	"golang.org/x/arch/x86/x86asm"
)

// vecFn builds a function from blocks of x86 code (hex, instructions separated by spaces), laid
// out one after the other from 0x1000 with the given addresses.
func vecFn(t *testing.T, blocks map[uint64]string) *Function {
	t.Helper()
	fn := &Function{EntryAddr: 0x1000, EndAddr: 0x2000, Blocks: map[uint64]*BasicBlock{}}
	for a := uint64(0x1000); a < 0x2000; a++ {
		code, ok := blocks[a]
		if !ok {
			continue
		}
		b := &BasicBlock{StartAddr: a}
		pc := a
		for _, h := range strings.Fields(code) {
			raw, err := hex.DecodeString(h)
			if err != nil {
				t.Fatal(err)
			}
			in, err := Decode(raw)
			if err != nil || in.Len != len(raw) {
				t.Fatalf("decode %s: %v (%d bytes), %v", h, in, in.Len, err)
			}
			b.Insts = append(b.Insts, Instruction{Address: pc, Inst: in})
			pc += uint64(in.Len)
		}
		fn.Blocks[a] = b
		fn.BlockOrder = append(fn.BlockOrder, a)
	}
	return fn
}

// TestVecLivenessFlow checks what the pass concludes about X0 after the first instruction of a
// function: vaddss xmm0, xmm1, xmm2.
func TestVecLivenessFlow(t *testing.T) {
	const (
		addss  = "c5f258c2"   // vaddss xmm0, xmm1, xmm2
		mulss  = "c5fa59c3"   // vmulss xmm0, xmm0, xmm3 (keeps lanes 1-3 of xmm0)
		load   = "c5fa1007"   // vmovss xmm0, [rdi]
		store  = "c5fa1107"   // vmovss [rdi], xmm0
		storeP = "c5f81107"   // vmovups [rdi], xmm0
		storeY = "c5fc1107"   // vmovups [rdi], ymm0
		storeD = "c5fb1107"   // vmovsd [rdi], xmm0
		movapd = "c5f828c8"   // vmovaps xmm1, xmm0
		loadY  = "c5fc1007"   // vmovups ymm0, [rdi]
		vzu    = "c5f877"     // vzeroupper
		ret    = "c3"         //
		call   = "e800100000" // call far away
		ssemul = "f30f59c3"   // mulss xmm0, xmm3: not listed
		int41  = "cd41"
		int44  = "cd44"
		nop    = "90"
	)
	const none, full = "", "mid high ymm"
	cases := []struct {
		name   string
		blocks map[uint64]string
		tables map[uint64][]uint64
		dead   string // parts of X0 dead after the first instruction
	}{
		{"return", map[uint64]string{0x1000: addss + " " + ret}, nil, none},
		{"fall off the function", map[uint64]string{0x1000: addss}, nil, none},
		{"overwritten", map[uint64]string{0x1000: addss + " " + store + " " + load + " " + ret}, nil, full},
		{"double store reads bits 63:32", map[uint64]string{0x1000: addss + " " + storeD + " " + load + " " + ret}, nil, "high ymm"},
		{"packed store", map[uint64]string{0x1000: addss + " " + storeP + " " + load + " " + ret}, nil, "ymm"},
		{"YMM store", map[uint64]string{0x1000: addss + " " + storeY + " " + load + " " + ret}, nil, none},
		{"kept by a scalar operation", map[uint64]string{0x1000: addss + " " + mulss + " " + ret}, nil, "ymm"},
		{"copied to a register that is live", map[uint64]string{0x1000: addss + " " + movapd + " " + load + " " + ret}, nil, "ymm"},
		{"call", map[uint64]string{0x1000: addss + " " + call + " " + load + " " + ret}, nil, none},
		{"legacy SSE", map[uint64]string{0x1000: addss + " " + ssemul + " " + load + " " + ret}, nil, none},
		{"VZEROUPPER writes the upper half only", map[uint64]string{0x1000: addss + " " + vzu + " " + ret}, nil, "ymm"},
		{"debugger break falls through", map[uint64]string{0x1000: addss + " " + int41 + " " + load + " " + ret}, nil, none},
		{"INT", map[uint64]string{0x1000: addss + " " + int44}, nil, none},
		{"not a vector instruction", map[uint64]string{0x1000: addss + " " + nop + " " + loadY + " " + ret}, nil, full},
		// jne to 0x1010 (reads all of xmm0) over a path that does not read it.
		{"one of two paths reads", map[uint64]string{0x1000: addss + " 750a", 0x1006: load + " " + ret, 0x1010: storeP + " " + load + " " + ret}, nil, "ymm"},
		{"neither path reads", map[uint64]string{0x1000: addss + " 750a", 0x1006: load + " " + ret, 0x1010: store + " " + load + " " + ret}, nil, full},
		{"branch out of the function", map[uint64]string{0x1000: addss + " 750a", 0x1006: load + " " + ret}, nil, none},
		{"tail jump", map[uint64]string{0x1000: addss + " e900100000"}, nil, none},
		{"jump inside", map[uint64]string{0x1000: addss + " eb0a", 0x1010: load + " " + ret}, nil, full},
		// 0x1006 is a loop: it reads xmm0 in its second round only through the back edge.
		{"loop reads on the back edge", map[uint64]string{0x1000: addss + " eb00", 0x1006: load + " " + nop + " 75f9", 0x100d: storeP + " " + load + " " + ret}, nil, full},
		{"loop keeps it alive", map[uint64]string{0x1000: addss + " eb00", 0x1006: mulss + " 75fa", 0x100c: storeP + " " + load + " " + ret}, nil, "ymm"},
		// Indirect jumps: the lifter also dispatches to other tables' targets and the runtime.
		{"indirect jump", map[uint64]string{0x1000: addss + " ffe0", 0x1010: load + " " + ret}, nil, none},
		{"jump table", map[uint64]string{0x1000: addss + " ffe0", 0x1010: load + " " + ret},
			map[uint64][]uint64{0x1004: {0x1010}}, none},
	}
	for _, c := range cases {
		fn := vecFn(t, c.blocks)
		fn.JumpTables = c.tables
		AnalyzeVecLiveness(fn)
		in := &fn.Blocks[0x1000].Insts[0]
		var got []string
		if in.VecDead>>vecMid&1 != 0 {
			got = append(got, "mid")
		}
		if in.UpperDead(x86asm.X0, true) {
			got = append(got, "high")
		}
		if in.YmmDead()&1 != 0 {
			got = append(got, "ymm")
		}
		if g := strings.Join(got, " "); g != c.dead {
			t.Errorf("%s: dead %q, want %q", c.name, g, c.dead)
		}
		if in.UpperDead(x86asm.X0, false) != (strings.HasPrefix(c.dead, "mid high")) {
			t.Errorf("%s: UpperDead(X0, false) is wrong", c.name)
		}
	}
}

// TestVecLivenessUnknown: an instruction without a rule keeps everything alive before it, and
// nothing may be dropped at it.
func TestVecLivenessUnknown(t *testing.T) {
	for _, h := range []string{
		"f30f58c1",     // addss xmm0, xmm1
		"0f28c1",       // movaps xmm0, xmm1
		"c4e2712c07",   // vmaskmovps xmm0, xmm1, [rdi]
		"0fae07",       // fxsave [rdi]
		"0f05",         // syscall
		"ffd0",         // call rax
		"660f3a63c10c", // pcmpistri xmm0, xmm1, 12
	} {
		raw, _ := hex.DecodeString(h)
		in, err := Decode(raw)
		if err != nil {
			t.Fatalf("%s: %v", h, err)
		}
		if before, known := vecLiveBefore(in, 0); known || before != vecAll {
			t.Errorf("%v: before %#x, known %v", in, before, known)
		}
	}
}
