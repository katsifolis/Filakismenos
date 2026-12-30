// SPDX-License-Identifier: GPL-2.0-or-later

package disasm

import (
	"testing"

	"golang.org/x/arch/x86/x86asm"
)

// TestStackPrivate checks the decision for every RSP- or RBP-based access of a function, in the order
// of the addresses: p for private, S for one that other threads may take part in.
func TestStackPrivate(t *testing.T) {
	const (
		enter  = "55 4889e5 4883ec40 " // push rbp; mov rbp, rsp; sub rsp, 64
		leave  = " c9 c3"              // leave; ret
		load   = "8b45f8"              // mov eax, [rbp-8]
		store  = "8945f0"              // mov [rbp-16], eax
		loadS  = "8b4c2408"            // mov ecx, [rsp+8]
		loadX  = "8b448de0"            // mov eax, [rbp+rcx*4-32]
		arg    = "8b4510"              // mov eax, [rbp+16]: the first argument on the stack
		leaRdi = "488d7df8"            // lea rdi, [rbp-8]
		leaRax = "488d45f8"            // lea rax, [rbp-8]
		leaRcx = "488d4de0"            // lea rcx, [rbp-32]
		stRax  = "488906"              // mov [rsi], rax
		call   = "e800100000"
		test   = "85c0"
	)
	cases := []struct {
		name   string
		blocks map[uint64]string
		tables map[uint64][]uint64
		pads   []uint64
		want   string
	}{
		{"no address taken", map[uint64]string{0x1000: enter + load + " " + call + " " + store + " " + loadS + " " + loadX + leave}, nil, nil, "pppp"},
		{"without a frame pointer", map[uint64]string{0x1000: "4883ec48 " + loadS + " 53 " + loadS + " 5b 4883c448 c3"}, nil, nil, "pp"},
		{"argument of a call", map[uint64]string{0x1000: enter + store + " " + leaRdi + " " + load + " " + call + " " + load + " " + loadS + leave}, nil, nil, "ppSS"},
		{"callee-saved over a call", map[uint64]string{0x1000: enter + "488d5df8 " + call + " " + load + leave}, nil, nil, "S"},
		{"stored", map[uint64]string{0x1000: enter + load + " " + leaRax + " " + stRax + " " + load + leave}, nil, nil, "pS"},
		{"computed and stored", map[uint64]string{0x1000: enter + leaRcx + " 4801c8 " + load + " 488d4c0104 48890e " + load + leave}, nil, nil, "pS"},
		{"the stack pointer stored", map[uint64]string{0x1000: enter + load + " 488926 " + load + leave}, nil, nil, "pS"},
		{"the frame pointer copied and pushed", map[uint64]string{0x1000: enter + "4889e9 " + load + " 51 " + load + leave}, nil, nil, "pS"},
		{"through a vector register", map[uint64]string{0x1000: enter + leaRax + " c4e1f96ec0 " + load + leave}, nil, nil, "S"},
		{"exchanged", map[uint64]string{0x1000: enter + leaRax + " 488706 " + load + leave}, nil, nil, "S"},
		{"system call", map[uint64]string{0x1000: enter + leaRdi + " 0f05 " + load + leave}, nil, nil, "S"},
		{"unknown instruction", map[uint64]string{0x1000: enter + leaRax + " 480fc8 " + load + leave}, nil, nil, "S"},
		{"only walked through", map[uint64]string{0x1000: enter + leaRcx, 0x100c: "8b01 4883c104 4839d1 75f5", 0x1017: load + " 31c9 " + call + " " + load + leave}, nil, nil, "pp"},
		{"overwritten before the call", map[uint64]string{0x1000: enter + leaRdi + " 8b3f " + call + " " + load + leave}, nil, nil, "p"},
		{"address dead after a call", map[uint64]string{0x1000: enter + leaRcx + " 31c9 " + call + " " + call + " " + load + leave}, nil, nil, "p"},
		// The waiting loop of the game: a counter in the frame, its address handed over before.
		{"waiting loop", map[uint64]string{0x1000: enter + "c745f804000000 " + leaRax + " " + stRax + " eb05",
			0x101a: call, 0x101f: load + " " + test + " 75f4", 0x1026: store + leave}, nil, nil, "pSS"},
		{"shared on one path only", map[uint64]string{0x1000: enter + load + " " + test + " 7407", 0x100f: leaRax + " " + stRax, 0x1016: load + leave}, nil, nil, "pS"},
		{"shared in the round before", map[uint64]string{0x1000: enter[:len(enter)-1], 0x1008: load + " " + leaRax + " " + stRax + " 75f4", 0x1014: "c9 c3"}, nil, nil, "S"},
		{"stack argument", map[uint64]string{0x1000: enter + arg + leave}, nil, nil, "S"},
		{"RBP is a pointer", map[uint64]string{0x1000: "55 488b2f " + load + " 5d c3"}, nil, nil, "S"},
		{"RBP is the caller's", map[uint64]string{0x1000: load + " c3"}, nil, nil, "S"},
		{"RBP after the frame", map[uint64]string{0x1000: enter + load + " 4883c440 5d " + load + " c3"}, nil, nil, "pS"},
		{"RBP inside the frame", map[uint64]string{0x1000: "55 4881ec80000000 488d6c2440 " + load + " 4881c480000000 5d c3"}, nil, nil, "p"},
		{"RBP changed by 32 bits", map[uint64]string{0x1000: enter + "89ed " + load + leave}, nil, nil, "S"},
		{"another frame above RSP", map[uint64]string{0x1000: loadS + " c3"}, nil, nil, "S"},
		{"aligned", map[uint64]string{0x1000: "55 4889e5 4883e4e0 4883ec40 " + loadS + " " + load + leave}, nil, nil, "pp"},
		{"allocated", map[uint64]string{0x1000: enter + "4829cc " + loadS + " " + load + " 488d65d8 " + loadS + leave}, nil, nil, "Spp"},
		{"another stack", map[uint64]string{0x1000: enter + "4889fc " + loadS + " " + load + leave}, nil, nil, "Sp"},
		{"thread local", map[uint64]string{0x1000: enter + "648b45f8" + leave}, nil, nil, "S"},
		{"index holds an address", map[uint64]string{0x1000: enter + leaRcx + " " + loadX + leave}, nil, nil, "S"},
		{"not reached", map[uint64]string{0x1000: enter + "c9 c3", 0x1010: load + " c3"}, nil, nil, "S"},
		{"jump table", map[uint64]string{0x1000: enter + "ffe0", 0x1010: load + leave}, map[uint64][]uint64{0x1008: {0x1010}}, nil, "p"},
		{"another jump's table", map[uint64]string{0x1000: enter + leaRax + " " + stRax + " ffe0", 0x1010: load + leave, 0x1020: enter + "ffe0"},
			map[uint64][]uint64{0x1028: {0x1010}}, nil, "S"},
		{"jump without a table", map[uint64]string{0x1000: enter + leaRax + " " + stRax + " ffe0", 0x1011: load + leave}, nil, nil, "S"},
		{"tail call without a table", map[uint64]string{0x1000: enter + test + " 7403", 0x100c: "c9 ffe0", 0x100f: load + leave}, nil, nil, "p"},
		{"landing pad", map[uint64]string{0x1000: enter + load + leave, 0x1010: load + leave}, nil, []uint64{0x1010}, "pS"},
	}
	for _, c := range cases {
		fn := vecFn(t, c.blocks)
		fn.JumpTables = c.tables
		AnalyzeStackPrivate(fn, c.pads)
		got := ""
		for _, a := range fn.BlockOrder {
			for _, in := range fn.Blocks[a].Insts {
				for _, arg := range in.Inst.Args {
					if m, ok := arg.(x86asm.Mem); ok && (m.Base == x86asm.RSP || m.Base == x86asm.RBP) && in.Inst.Op != x86asm.LEA {
						got += map[bool]string{true: "p", false: "S"}[in.StackPrivate]
					}
				}
			}
		}
		if got != c.want {
			t.Errorf("%s: %s, want %s", c.name, got, c.want)
		}
	}
}
