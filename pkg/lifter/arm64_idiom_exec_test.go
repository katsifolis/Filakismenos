package lifter

import (
	"encoding/binary"
	"fmt"
	"math"
	"testing"

	"ps4-recomp/pkg/disasm"
)

// The short forms the liveness facts of the disasm pass allow, against x86: the sign of a float
// (MOVMSKPS/PD, AND 1; SignBitOnly) and a float compare whose PF nothing reads (OverflowDead).
func TestExecSignBitAndCompare(t *testing.T) {
	at := func(v ...uint64) map[int][]byte {
		b := make([]byte, 0, 32)
		for _, x := range v {
			b = binary.LittleEndian.AppendUint64(b, x)
		}
		return map[int][]byte{execRSP - execMemBase: b}
	}
	f32 := []uint32{0, 1 << 31, 0x3f800000, 0xbf800000, 0x7f800000, 0xff800000, 0x7fc00000, 0xffc00000, 0x7f800001, 0xff800001, 1, 0x80000001, 0x7f7fffff, 0xff7fffff}
	f64 := []float64{0, math.Copysign(0, -1), 1, -1, math.Inf(1), math.Inf(-1), math.NaN(), math.Copysign(math.NaN(), -1), 5e-324, -5e-324}
	var cases []execCase
	mask := func(i int, in *disasm.Instruction) { in.SignBitOnly = i == 1 }
	for _, f := range []struct {
		name string
		code []string
	}{
		{"vmovmskps edx", []string{"c5f8100c24", "c5f850d1", "83e201"}},
		{"movmskps edx", []string{"0f100c24", "0f50d1", "83e201"}},
		{"vmovmskps r9d", []string{"c5f8100c24", "c57850c9", "4183e101"}},
		{"vmovmskpd edx", []string{"c5f8100c24", "c5f950d1", "83e201"}},
		{"movmskpd edx", []string{"0f100c24", "660f50d1", "83e201"}},
	} {
		for k, v := range f32 { // the other lanes have the other sign
			o := uint64(^v)
			cases = append(cases, execCase{name: fmt.Sprintf("%s %08x", f.name, v), code: f.code, prep: mask, mem: at(uint64(v)|o<<32, o|o<<32), cmpFlags: fCF | fZF | fSF})
			if k < len(f64) {
				b := math.Float64bits(f64[k])
				cases = append(cases, execCase{name: fmt.Sprintf("%s %016x", f.name, b), code: f.code, prep: mask, mem: at(b, ^b), cmpFlags: fCF | fZF | fSF})
			}
		}
	}
	dead := func(i int, in *disasm.Instruction) { in.OverflowDead = i == 2 }
	for _, a := range f32 {
		for _, b := range f32 {
			cases = append(cases, execCase{name: fmt.Sprintf("vucomiss %08x %08x", a, b), code: []string{"c5f8100c24", "c5f810542410", "c5f82eca"}, prep: dead,
				mem: at(uint64(a), 0, uint64(b), 0), cmpFlags: fCF | fZF | fSF})
		}
	}
	for _, a := range f64 {
		for _, b := range f64 {
			cases = append(cases, execCase{name: fmt.Sprintf("ucomisd %g %g", a, b), code: []string{"0f100c24", "0f10542410", "660f2eca"}, prep: dead,
				mem: at(math.Float64bits(a), 0, math.Float64bits(b), 0), cmpFlags: fCF | fZF | fSF})
		}
	}
	runExecCases(t, cases)
}
