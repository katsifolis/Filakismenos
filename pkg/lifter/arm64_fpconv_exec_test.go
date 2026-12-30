package lifter

import (
	"encoding/binary"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"golang.org/x/arch/x86/x86asm"
)

// TestFloatHelpersReference runs fpToIntX86, packedFpToInt32X86, flushDenormals4s and x86MinMax
// against their definition in C, for every 509th of the 2^32 float bit patterns (and doubles
// made from them), in every rounding and flush-to-zero mode.
func TestFloatHelpersReference(t *testing.T) {
	if runtime.GOOS != "darwin" || runtime.GOARCH != "arm64" {
		t.Skip("needs an arm64 Mac (host lowering)")
	}
	if _, err := exec.LookPath("clang"); err != nil {
		t.Skip("clang not found")
	}
	var s strings.Builder
	fn := func(name string, body ...string) {
		fmt.Fprintf(&s, ".globl _%s\n.p2align 2\n_%s:\n%s\n    ret\n", name, name, strings.Join(body, "\n"))
	}
	s.WriteString(".text\n")
	for _, dst := range []string{"w0", "x0"} {
		for _, src := range []string{"s0", "d0"} {
			fn("trunc_"+dst[:1]+src[:1], fpToIntX86(dst, src, true)...)
			fn("round_"+dst[:1]+src[:1], fpToIntX86(dst, src, false)...)
		}
	}
	fn("ptrunc", packedFpToInt32X86("v0", "v0", true)...) // destination = source
	fn("pround", packedFpToInt32X86("v0", "v0", false)...)
	fn("flush", flushDenormals4s("v0", "v0")...)
	for i, isMax := range []bool{false, true} { // a = v0, b = v1; the result in v0
		fn(fmt.Sprintf("mm_a%d", i), x86MinMax(isMax, ".4s", "v0", "v0", "v1")...)
		fn(fmt.Sprintf("mm_b%d", i), append(x86MinMax(isMax, ".4s", "v1", "v0", "v1"), "    mov v0.16b, v1.16b")...)
		fn(fmt.Sprintf("mm_d%d", i), append(x86MinMax(isMax, ".4s", "v2", "v0", "v1"), "    mov v0.16b, v2.16b")...)
		fn(fmt.Sprintf("mm_s%d", i), x86MinMax(isMax, "s", "v0", "v0", "v1")...)
	}
	const c = `#include <arm_neon.h>
#include <math.h>
#include <stdio.h>
#include <string.h>
#include <stdint.h>
int trunc_ws(float), round_ws(float), trunc_wd(double), round_wd(double);
long trunc_xs(float), round_xs(float), trunc_xd(double), round_xd(double);
int32x4_t ptrunc(float32x4_t), pround(float32x4_t);
uint32x4_t flush(float32x4_t);
typedef uint32x4_t mm(float32x4_t, float32x4_t);
mm mm_a0, mm_b0, mm_d0, mm_s0, mm_a1, mm_b1, mm_d1, mm_s1;
static int r32(double d) { return d >= -0x1p31 && d < 0x1p31 ? (int)d : INT32_MIN; }
static long r64(double d) { return d >= -0x1p63 && d < 0x1p63 ? (long)d : INT64_MIN; }
static int bad;
#define CHECK(name, got, want) do { if ((got) != (want) && bad++ < 9) printf("%s(%08x) mode %d: %llx, want %llx\n", name, x, m, (long long)(got), (long long)(want)); } while (0)
int main(void) {
    for (int m = 0; m < 8; m++) {
        __asm__ volatile("msr fpcr, %0" :: "r"((uint64_t)(m & 3) << 22 | (uint64_t)(m >> 2) << 24));
        uint32_t prev = 0;
        for (uint64_t k = 0; k < 1ull << 32; k += 509) {
            uint32_t x = k, y = k % 3 ? prev * 7 : k % 2 ? x : x ^ 0x80000000; prev = x;
            float f, g; memcpy(&f, &x, 4); memcpy(&g, &y, 4);
            uint64_t dx = (uint64_t)x << 32 | (x >> 9 & 1 ? 0xffffffff : x * 3);
            if (k % 4 == 1) dx = 0x41dfffffff000000 + (x >> 6) | (uint64_t)(x & 1) << 63; /* around 2^31 */
            double d; memcpy(&d, &dx, 8);
            CHECK("trunc_ws", trunc_ws(f), r32(truncf(f)));
            CHECK("round_ws", round_ws(f), r32(rintf(f)));
            CHECK("trunc_xs", trunc_xs(f), r64(truncf(f)));
            CHECK("round_xs", round_xs(f), r64(rintf(f)));
            CHECK("trunc_wd", trunc_wd(d), r32(trunc(d)));
            CHECK("round_wd", round_wd(d), r32(rint(d)));
            CHECK("trunc_xd", trunc_xd(d), r64(trunc(d)));
            CHECK("round_xd", round_xd(d), r64(rint(d)));
            float32x4_t v = {f, g, -f, f};
            int32x4_t t = ptrunc(v), r = pround(v);
            CHECK("ptrunc 0", t[0], r32(truncf(f))); CHECK("ptrunc 1", t[1], r32(truncf(g))); CHECK("ptrunc 2", t[2], r32(truncf(-f)));
            CHECK("pround 0", r[0], r32(rintf(f))); CHECK("pround 1", r[1], r32(rintf(g))); CHECK("pround 2", r[2], r32(rintf(-f)));
            uint32x4_t z = flush(v);
            CHECK("flush", z[0], x & 0x7f800000 ? x : x & 0x80000000); CHECK("flush 1", z[1], y & 0x7f800000 ? y : y & 0x80000000);
            float32x4_t b = {g, f, g, 0};
            uint32x4_t w = vreinterpretq_u32_f32(b), u = vreinterpretq_u32_f32(v);
            for (int i = 0; i < 4; i++) {
                uint32_t lo = v[i] < b[i] ? u[i] : w[i], hi = v[i] > b[i] ? u[i] : w[i];
                CHECK("min d=a", mm_a0(v, b)[i], lo); CHECK("min d=b", mm_b0(v, b)[i], lo); CHECK("min", mm_d0(v, b)[i], lo);
                CHECK("max d=a", mm_a1(v, b)[i], hi); CHECK("max d=b", mm_b1(v, b)[i], hi); CHECK("max", mm_d1(v, b)[i], hi);
                if (i == 0) { CHECK("min scalar", mm_s0(v, b)[0], lo); CHECK("max scalar", mm_s1(v, b)[0], hi); }
            }
        }
    }
    return bad != 0;
}
`
	dir := t.TempDir()
	write := func(name, text string) string {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
		return p
	}
	bin := filepath.Join(dir, "conv")
	// -fno-fast-math and no contraction are the defaults; rint reads the rounding mode of FPCR.
	if o, err := exec.Command("clang", "-arch", "arm64", "-O1", "-frounding-math", "-w", "-o", bin, write("conv.c", c), write("conv.s", s.String())).CombinedOutput(); err != nil {
		t.Fatalf("clang: %v\n%s", err, o)
	}
	if o, err := exec.Command(bin).CombinedOutput(); err != nil {
		t.Fatalf("%v\n%s", err, o)
	}
}

// TestExecFloatMinMaxMask compares the VEX forms of MIN/MAX (all ways the destination can be a
// source), MOVMSKPS and the scalar conversions to integers with x86.
func TestExecFloatMinMaxMask(t *testing.T) {
	special := []uint32{0, 0x80000000, 0x7f800000, 0xff800000, 1, 0x807fffff, 0x7fc00001, 0xffc12345, 0x7f812345,
		0x4f000000, 0xcf000000, 0x4effffff, 0xcf000001, 0x5f000000, 0xdf000000, 0x3f800000, 0xbfc00000, 0x40200000}
	block := func(k int) []byte { // 32 bytes: 8 floats
		var b []byte
		for i := 0; i < 8; i++ {
			b = binary.LittleEndian.AppendUint32(b, special[(k+i*5)%len(special)])
		}
		return b
	}
	var cases []execCase
	for k := range special {
		for _, c := range []struct {
			name string
			code []string
		}{
			// Y0 = [rdi], Y1 = [rdi+0x20]; results at [rdi+0x40] and up.
			{"vminps d=a", []string{"c5fc5dc1", "c5fc114740"}},
			{"vminps d=b", []string{"c5fc5dc9", "c5fc114f40"}},
			{"vmaxps", []string{"c5fc5fd1", "c5fc115740"}},
			{"vmaxps mem", []string{"c5fc5f5720", "c5fc115740"}},
			{"vmaxpd d=a", []string{"c5fd5fc1", "c5fc114740"}},
			{"vminss d=a", []string{"c5fa5dc1", "c5f8114740"}},
			{"vmaxss d=b", []string{"c5fa5fc9", "c5f8114f40"}},
			{"vminsd", []string{"c5fb5dd1", "c5f8115740"}},
			{"vmovmskps xmm", []string{"c5f850c0", "c5f850c9"}},
			{"vmovmskps ymm", []string{"c5fc50c0", "c5fc50c9"}},
			{"vcvttss2si", []string{"c5fa2cc0", "c4e1fa2cc8"}},
			{"vcvtss2si", []string{"c5fa2dc0", "c4e1fa2dc8"}},
			{"vcvttsd2si", []string{"c5fb2cc0", "c4e1fb2cc8"}},
			{"vcvtsd2si mem", []string{"c5fb2d07", "c4e1fb2d4f20"}},
			{"vcvttps2dq", []string{"c5fe5bd0", "c5fc115740"}},
			{"vcvtps2dq", []string{"c5fd5bd0", "c5fc115740"}},
			{"vcmpss d=b", []string{"c5fac2c901", "c5f8114f40"}},
			{"vcmpsd d=a", []string{"c5fbc2c104", "c5f8114740"}},
			{"vcvtsi2ss", []string{"c5f22a5704", "c5f8115740"}},
		} {
			cases = append(cases, execCase{name: fmt.Sprintf("%s %d", c.name, k),
				code: append([]string{"c5fc1007", "c5fc104f20"}, c.code...),
				regs: map[x86asm.Reg]uint64{x86asm.RDI: execMemBase + 0x100},
				mem:  map[int][]byte{0x100: block(k), 0x120: block(k + 7)}})
		}
	}
	runExecCases(t, cases)
}
