package lifter

import (
	"strconv"
	"strings"
)

// dropDeadVecWrites removes vector writes without effect from the lowering of one instruction
// (lines[start:]):
//   - "mov vN.16b, vN.16b";
//   - the clear of a register that the next line loads as a scalar (a scalar load zeroes the
//     rest of the register);
//   - the clear of a VEX.128 destination's upper half that is dead after the instruction (bit n
//     of dead for vn; in a function without YMM code no upper half is live, see
//     fixUpperHalves), unless another line of the lowering names it.
func dropDeadVecWrites(lines []string, start int, dead uint32) []string {
	const clearReg, clearEnd = "    movi v", ".16b, #0"
	const move = "    mov v"
	out := start
	for i := start; i < len(lines); i++ {
		ln := lines[i]
		if strings.HasPrefix(ln, clearReg) && strings.HasSuffix(ln, clearEnd) {
			reg := ln[len(clearReg) : len(ln)-len(clearEnd)] // "3", or "U19" for an upper half
			if reg[0] == 'U' {
				if n, err := strconv.Atoi(reg[1:]); err == nil && dead>>n&1 != 0 && !namedElsewhere(lines, start, i, reg) {
					continue
				}
			} else if i+1 < len(lines) && loadsScalar(lines[i+1], reg) {
				continue
			}
		} else if strings.HasPrefix(ln, move) {
			if d, s, ok := strings.Cut(ln[len(move):], ".16b, v"); ok && strings.TrimSuffix(s, ".16b") == d {
				continue
			}
		}
		lines[out] = ln
		out++
	}
	return lines[:out]
}

// loadsScalar reports whether ln loads the scalar register s<reg> or d<reg>.
func loadsScalar(ln, reg string) bool {
	rest, ok := strings.CutPrefix(ln, "    ldr s")
	if !ok {
		rest, ok = strings.CutPrefix(ln, "    ldr d")
	}
	return ok && strings.HasPrefix(rest, reg) && strings.HasPrefix(rest[len(reg):], ", ")
}

// namedElsewhere reports whether a line of lines[start:] other than lines[self] names the
// upper half reg ("U19").
func namedElsewhere(lines []string, start, self int, reg string) bool {
	for i := start; i < len(lines); i++ {
		if i != self && strings.Contains(lines[i], reg) {
			return true
		}
	}
	return false
}
