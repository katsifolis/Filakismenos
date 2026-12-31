package lifter

import (
	"fmt"
	"math/bits"

	"ps4-recomp/pkg/disasm"
)

// Dispatch of an indirect jump to the blocks of its own function. A few targets are compared one
// after the other. More of them go through a table in the code, indexed by a hash of the guest
// address that has no collisions among the targets: one load, one compare, one BR, whatever the
// number of targets (the bytecode interpreter of a game jumps through 92 of them for every
// instruction). A guest address that is no target fails the compare, as it fell off the chain,
// and execution goes on after the dispatch. NZCV is neither read nor written.
const dispatchChainMax = 3

// dispatchHash returns k and an odd multiplier m so that uint32(off*m)>>(32-k) differs for all
// offsets, with the smallest k the search finds; ok is false when there is none up to 4096 slots.
func dispatchHash(offs []uint32) (k int, m uint32, ok bool) {
	for k = bits.Len(uint(len(offs) - 1)); k <= 12; k++ {
		used := make([]int, 1<<k)
		m = 0x9e3779b1
		for try := 1; try <= 2000; try++ {
			free := true
			for _, o := range offs {
				if i := o * m >> (32 - k); used[i] == try {
					free = false
					break
				} else {
					used[i] = try
				}
			}
			if free {
				return k, m, true
			}
			m = m*1664525 + 1013904223 | 1
		}
	}
	return 0, 0, false
}

// dispatchLocal branches to the block of fn at the guest address in reg (x0) if it is one of
// targets (distinct), and falls through if it is not. Scratch: x1, x2, x16, x17.
func dispatchLocal(fn *disasm.Function, at uint64, reg string, targets []uint64) (lines []string) {
	label := func(t uint64) string { return fmt.Sprintf("L_fn_0x%x_loc_0x%x", fn.EntryAddr, t) }
	base, near := targets[0], true
	for _, t := range targets {
		base = min(base, t)
	}
	offs := make([]uint32, len(targets))
	for i, t := range targets {
		offs[i] = uint32(t - base)
		near = near && t-base < 1<<31
	}
	var k int
	var m uint32
	table := len(targets) > dispatchChainMax && near
	if table {
		k, m, table = dispatchHash(offs)
	}
	if !table {
		for _, t := range targets {
			lines = append(lines, loadImm64("x16", t)...)
			lines = append(lines, fmt.Sprintf("    eor x16, x16, %s", reg), "    cbz x16, "+label(t))
		}
		return lines
	}
	miss := fmt.Sprintf("L_fn_0x%x_not_local_0x%x", fn.EntryAddr, at)
	tab := fmt.Sprintf("L_fn_0x%x_dispatch_0x%x", fn.EntryAddr, at)
	lines = append(lines, loadImm64("x16", base)...)
	lines = append(lines, fmt.Sprintf("    sub x16, %s, x16", reg)) // 64 bits: far addresses never match
	lines = append(lines, loadImm64("x17", uint64(m))...)
	lines = append(lines,
		"    mul w17, w16, w17",
		fmt.Sprintf("    lsr w17, w17, #%d", 32-k),
		"    adr x1, "+tab,
		"    add x1, x1, x17, lsl #3",
		"    ldpsw x17, x2, [x1]", // offset of the guest address, distance of its block from this entry
		"    eor x16, x16, x17",
		"    cbnz x16, "+miss,
		"    add x1, x1, x2",
		"    br x1",
		"    .p2align 3",
		"    .data_region jt32",
		tab+":")
	slots := make([]int, 1<<k)
	for i, o := range offs {
		slots[o*m>>(32-k)] = i + 1
	}
	for i, s := range slots {
		if s == 0 {
			lines = append(lines, fmt.Sprintf("    .long -1, %s-(%s+%d)", miss, tab, 8*i)) // also for base-1
			continue
		}
		lines = append(lines, fmt.Sprintf("    .long 0x%x, %s-(%s+%d)", offs[s-1], label(targets[s-1]), tab, 8*i))
	}
	return append(lines, "    .end_data_region", miss+":")
}
