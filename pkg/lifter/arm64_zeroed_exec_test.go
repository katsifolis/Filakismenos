package lifter

import (
	"encoding/binary"
	"fmt"
	"math"
	"math/rand"
	"testing"

	"golang.org/x/arch/x86/x86asm"
)

// VEX.128 instructions between a load and a store of all 16 YMM registers, against x86: a scratch
// register of the lowering may be the upper half of the destination (zeroedLast), and every other
// upper half must survive.
func TestExecZeroedUpperHalfAsScratch(t *testing.T) {
	r := rand.New(rand.NewSource(7))
	all := func(op byte, disp int) (code []string) { // vmovups ymm<i>, [rsi+disp+32*i] (10) or back (11)
		for i := range 16 {
			v := byte(0xfc)
			if i > 7 {
				v = 0x7c
			}
			code = append(code, fmt.Sprintf("c5%02x%02x%02x%x", v, op, 0x86|(i&7)<<3, binary.LittleEndian.AppendUint32(nil, uint32(disp+32*i))))
		}
		return code
	}
	var cases []execCase
	for _, in := range []struct{ name, hex string }{
		{"vaddps xmm2, xmm2, [rsi]", "c5e85816"},
		{"vmulps xmm2, xmm0, [rsi]", "c5f85916"},
		{"vaddps xmm9, xmm3, [rsi+16]", "c560584e10"},
		{"vaddps xmm14, xmm14, [rsi]", "c5085836"},
		{"vmulss xmm1, xmm3, [rsi+4]", "c5e2594e04"},
		{"vmulss xmm1, xmm3, xmm4", "c5e259cc"},
		{"vsubss xmm2, xmm2, xmm5", "c5ea5cd5"},
		{"vdivss xmm2, xmm5, xmm2", "c5d25ed2"},
		{"vmaxps xmm1, xmm2, [rsi]", "c5e85f0e"},
		{"vminss xmm1, xmm2, [rsi]", "c5ea5d0e"},
		{"vsqrtss xmm1, xmm2, xmm3", "c5ea51cb"},
		{"vblendvps xmm1, xmm2, xmm3, xmm4", "c4e3694acb40"},
		{"vpshufd xmm1, xmm2, 0x1b", "c5f970ca1b"},
		{"vdpps xmm1, xmm2, xmm3, 0x7f", "c4e36940cb7f"},
		{"vinsertf128 ymm1, ymm2, xmm3, 1", "c4e36d18cb01"},
		{"vxorps xmm1, xmm2, [rsi]", "c5e8570e"},
		{"vpmulld xmm1, xmm2, xmm3", "c4e26940cb"},
		{"vhaddps xmm1, xmm2, xmm3", "c5eb7ccb"},
		{"vpblendvb xmm1, xmm2, xmm3, xmm4", "c4e3694ccb40"},
		{"vshufps xmm1, xmm2, [rsi], 0x4e", "c5e8c60e4e"},
		{"vinsertps xmm0, xmm1, xmm2, 0x10", "c4e37121c210"},
		{"vinsertps xmm1, xmm1, xmm1, 0x9c", "c4e37121c99c"},
		// the cleared upper half is a source as well: no scratch register there
		{"vcvttpd2dq xmm1, ymm1", "c5fde6c9"},
		{"vcvtpd2ps xmm1, ymm1", "c5fd5ac9"},
		{"vextractf128 xmm1, ymm1, 1", "c4e37d19c901"},
		// MOVD and MOVQ clear the rest of the register
		{"vmovd xmm1, edx", "c5f96eca"},
		{"vmovq xmm1, rdx", "c4e1f96eca"},
		{"movd xmm1, edx", "660f6eca"},
		{"movq xmm1, rdx", "66480f6eca"},
		{"vmovd xmm1, [rsi]", "c5f96e0e"},
		{"vmovq xmm1, [rsi]", "c5fa7e0e"},
		{"movd xmm1, [rsi]", "660f6e0e"},
		{"movq xmm1, [rsi]", "f30f7e0e"},
		{"vmovq xmm1, xmm2", "c5fa7eca"},
		{"movq xmm1, xmm2", "f30f7eca"},
		{"vmovq xmm1, xmm1", "c5fa7ec9"},
	} {
		for n := range 8 {
			b := make([]byte, 0, 512)
			for range 128 {
				f := math.Float32bits(float32(math.Abs(r.NormFloat64()) * 100))
				if n&1 != 0 {
					f ^= uint32(r.Intn(2)) << 31
				}
				if in.hex == "c5ea51cb" {
					f &^= 1 << 31
				}
				b = binary.LittleEndian.AppendUint32(b, f)
			}
			code := append(append(all(0x10, 0), in.hex), all(0x11, 0x400)...)
			cases = append(cases, execCase{name: fmt.Sprintf("%s #%d", in.name, n), code: code, regs: map[x86asm.Reg]uint64{x86asm.RSI: execMemBase, x86asm.RDX: r.Uint64()}, mem: map[int][]byte{0: b}})
		}
	}
	runExecCases(t, cases)
}
