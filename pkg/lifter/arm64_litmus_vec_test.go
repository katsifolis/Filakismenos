// SPDX-License-Identifier: GPL-2.0-or-later

package lifter

import (
	"fmt"
	"testing"
)

// Memory order of the vector, MMX and string accesses, one side of MP at a time: the other thread uses
// scalar accesses, which are ordered, so an outcome x86 forbids is the fault of the pair that is named.
// RSI, RDI, the results and the registers are those of litmusTests.

// vecAccess is one kind of access: a store of ones to X and to Y; loads of X to XMM1 and of Y to XMM2,
// lane is the word of the register that comes from the location of the scalar accesses.
type vecAccess struct {
	name, stX, stY, ldX, ldY string
	lane                     int
}

const litSF = "0faef8" // sfence

// getA is vpextrd eax, xmm2, lane; getC is vpextrd ecx, xmm1, lane.
func (a vecAccess) getA() string { return fmt.Sprintf("c4e37916d0%02x", a.lane) }
func (a vecAccess) getC() string { return fmt.Sprintf("c4e37916c9%02x", a.lane) }

func vecAccesses() []vecAccess {
	return []vecAccess{
		{"movaps", "c5f82906", "c5f82907", "c5f8280e", "c5f82817", 2},
		{"movss", "c5fa114608", "c5fa114708", "c5fa104e08", "c5fa105708", 0},
		{"movq", "c5f9d64608", "c5f9d64708", "c5fa7e4e08", "c5fa7e5708", 0},
		{"movups across 16 bytes", "c5f8114604", "c5f8114704", "c5f8104e04", "c5f8105704", 1},
		{"movups across two lines", "c5f81146fc", "c5f81147fc", "c5f8104efc", "c5f81057fc", 3},
		{"ymm movaps", "c5fc2906", "c5fc2907", "c5fc280e", "c5fc2817", 2},
		{"movntps", "0f2b06", "0f2b07", "", "", 0},
		{"rep stosd", "4989fa 488d7e08 b801000000 b901000000 f3ab 4c89d7", "4989fa 488d7f08 b801000000 b901000000 f3ab 4c89d7", "", "", 0},
		{"mmx movq", "0f7f4608", "0f7f4708", "", "", 0},
	}
}

func vecLitmusTests() []litmusTest {
	mp := "a1 == 1 && c1 == 0"
	rd, wr := litLdYa+" "+litLdXc, litStX+" "+litStY
	var r []litmusTest
	for _, a := range vecAccesses() {
		r = append(r,
			litmusTest{"store " + a.name + ", store scalar", []string{a.stX + " " + litStY, rd}, mp, false},
			litmusTest{"store scalar, store " + a.name, []string{litStX + " " + a.stY, rd}, mp, true},
			litmusTest{"store " + a.name + " twice", []string{a.stX + " " + a.stY, rd}, mp, true})
		if a.ldX != "" {
			r = append(r,
				litmusTest{"load scalar, load " + a.name, []string{wr, litLdYa + " " + a.ldX + " " + a.getC()}, mp, false},
				litmusTest{"load " + a.name + ", load scalar", []string{wr, a.ldY + " " + litLdXc + " " + a.getA()}, mp, true},
				litmusTest{"load " + a.name + " twice", []string{wr, a.ldY + " " + a.ldX + " " + a.getA() + " " + a.getC()}, mp, true},
				litmusTest{"LB " + a.name, []string{a.ldX + " " + a.stY + " " + a.getC(), a.ldY + " " + a.stX + " " + a.getA()}, "c0 == 1 && a1 == 1", true})
		}
	}
	nt := vecAccesses()[6]
	return append(r,
		litmusTest{"store movntps, sfence, store scalar", []string{nt.stX + " " + litSF + " " + litStY, rd}, mp, false},
		litmusTest{"store movntps, sfence, store movss", []string{nt.stX + " " + litSF + " " + vecAccesses()[1].stY, rd}, mp, false})
}

func TestLitmusVector(t *testing.T) { runLitmus(t, vecLitmusTests()) }
