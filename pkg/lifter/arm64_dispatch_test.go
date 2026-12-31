package lifter

import (
	"fmt"
	"math/rand"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"ps4-recomp/pkg/disasm"
)

// TestExecDispatchLocal runs the dispatch of an indirect jump for 1 to 400 targets, as a chain and through the table:
// every target reaches its own block, every other address (neighbours, the address before the lowest
// target, the same low 32 bits with other high ones, 2^31 away, random ones) falls through, and
// neither the flags nor any register but the scratch ones change.
func TestExecDispatchLocal(t *testing.T) {
	if runtime.GOOS != "darwin" || runtime.GOARCH != "arm64" {
		t.Skip("needs an arm64 Mac")
	}
	if _, err := exec.LookPath("clang"); err != nil {
		t.Skip("clang not found")
	}
	r := rand.New(rand.NewSource(1))
	var asm, tabs, list strings.Builder
	asm.WriteString(".text\n")
	hashed := 0
	for f, n := range []int{1, 2, 3, 4, 5, 7, 8, 9, 16, 17, 31, 64, 92, 93, 128, 200, 400} {
		fn := &disasm.Function{EntryAddr: uint64(0x400000 + f*0x100000)}
		if f%3 == 2 {
			fn.EntryAddr |= 0x9_0000_0000 // a module above 4 GB
		}
		seen := map[uint64]bool{}
		var targets []uint64
		for len(targets) < n {
			a := fn.EntryAddr + uint64(r.Intn(n*40+8))
			if !seen[a] {
				seen[a] = true
				targets = append(targets, a)
			}
		}
		lines := dispatchLocal(fn, fn.EntryAddr+1, "x0", targets)
		if strings.Contains(strings.Join(lines, "\n"), "br x1") {
			hashed++
		} else if n > dispatchChainMax && n <= 128 { // larger sets may have no collision-free hash
			t.Errorf("%d targets: no table", n)
		}
		for _, ln := range lines {
			if strings.Contains(ln, "nzcv") {
				t.Errorf("flags touched: %s", ln)
			}
		}
		// The host return address is kept in x30; a block returns its number, the fall-through -1.
		fmt.Fprintf(&asm, ".globl _disp%d\n.p2align 2\n_disp%d:\n%s\n    mov x0, #-1\n    ret\n", f, f, strings.Join(lines, "\n"))
		for i, a := range targets {
			fmt.Fprintf(&asm, "L_fn_0x%x_loc_0x%x:\n    mov x0, #%d\n    ret\n", fn.EntryAddr, a, i)
		}
		fmt.Fprintf(&list, "extern char disp%d[];\nstatic const uint64_t t%d[] = {", f, f)
		for _, a := range targets {
			fmt.Fprintf(&list, "0x%xULL,", a)
		}
		list.WriteString("};\n")
		fmt.Fprintf(&tabs, "{disp%d, t%d, %d},", f, f, n)
	}
	if hashed < 10 {
		t.Fatalf("only %d functions use the table", hashed)
	}
	asm.WriteString(`
// uint64_t call(fn, target, in[20], out[20]): x3-x15, x19-x25 and the flags from in, what they are afterwards to out
.globl _call
.p2align 2
_call:
    stp x29, x30, [sp, #-128]!
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    stp x25, x26, [sp, #64]
    stp x27, x28, [sp, #80]
    mov x26, x0
    mov x27, x3
    mov x0, x1
    ldr x1, [x2, #160]
    msr nzcv, x1
    ldp x3, x4, [x2]
    ldp x5, x6, [x2, #16]
    ldp x7, x8, [x2, #32]
    ldp x9, x10, [x2, #48]
    ldp x11, x12, [x2, #64]
    ldp x13, x14, [x2, #80]
    ldp x15, x19, [x2, #96]
    ldp x20, x21, [x2, #112]
    ldp x22, x23, [x2, #128]
    ldp x24, x25, [x2, #144]
    blr x26
    mrs x1, nzcv
    str x1, [x27, #160]
    stp x3, x4, [x27]
    stp x5, x6, [x27, #16]
    stp x7, x8, [x27, #32]
    stp x9, x10, [x27, #48]
    stp x11, x12, [x27, #64]
    stp x13, x14, [x27, #80]
    stp x15, x19, [x27, #96]
    stp x20, x21, [x27, #112]
    stp x22, x23, [x27, #128]
    stp x24, x25, [x27, #144]
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x23, x24, [sp, #48]
    ldp x25, x26, [sp, #64]
    ldp x27, x28, [sp, #80]
    ldp x29, x30, [sp], #128
    ret
`)
	driver := `#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
` + list.String() + `
static const struct { char *f; const uint64_t *t; int n; } F[] = {` + tabs.String() + `};
int64_t call(char *f, uint64_t target, const uint64_t *in, uint64_t *out);
static uint64_t rnd(void) { return (uint64_t)random() << 42 ^ (uint64_t)random() << 21 ^ (uint64_t)random(); }
static long tried;
static int one(int k, uint64_t a) {
  uint64_t in[21], out[21]; int64_t want = -1;
  for (int i = 0; i < 20; i++) in[i] = rnd();
  in[20] = (rnd() & 15) << 28;
  for (int i = 0; i < F[k].n; i++) if (F[k].t[i] == a) want = i;
  const int64_t got = call(F[k].f, a, in, out);
  tried++;
  if (got == want && !memcmp(in, out, sizeof in)) return 0;
  printf("%d targets, 0x%llx: block %lld, want %lld, registers %s\n", F[k].n, (unsigned long long)a, (long long)got, (long long)want, memcmp(in, out, sizeof in) ? "changed" : "kept");
  return 1;
}
int main(void) {
  int bad = 0;
  for (int k = 0; k < (int)(sizeof F / sizeof *F); k++) {
    uint64_t lo = ~0ULL;
    for (int i = 0; i < F[k].n; i++) if (F[k].t[i] < lo) lo = F[k].t[i];
    for (int i = 0; i < F[k].n; i++) {
      const uint64_t a = F[k].t[i];
      for (int d = -9; d < 10; d++) bad += one(k, a + d);
      for (int b = 31; b < 64; b++) bad += one(k, a ^ 1ULL << b);
    }
    for (int d = 1; d < 5000; d++) bad += one(k, lo - d);
    bad += one(k, 0) + one(k, ~0ULL) + one(k, lo + 0xffffffffULL) + one(k, lo + 0x80000000ULL) + one(k, lo - 0x80000000ULL);
    for (int i = 0; i < 200000; i++) bad += one(k, i & 1 ? rnd() : lo + rnd() % 20000);
    if (bad > 20) break;
  }
  printf("%ld jumps\n", tried);
  return bad != 0;
}
`
	dir := t.TempDir()
	for name, text := range map[string]string{"d.s": asm.String(), "main.c": driver} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	bin := filepath.Join(dir, "d")
	if o, err := exec.Command("clang", "-O1", "-o", bin, filepath.Join(dir, "main.c"), filepath.Join(dir, "d.s")).CombinedOutput(); err != nil {
		t.Fatalf("clang: %v\n%s", err, o)
	}
	o, err := exec.Command(bin).CombinedOutput()
	if err != nil {
		t.Fatalf("%v: %s", err, o)
	}
	t.Logf("%s", o)
}
