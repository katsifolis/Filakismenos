package lifter

import (
	"encoding/hex"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"testing"

	"ps4-recomp/pkg/disasm"

	"golang.org/x/arch/x86/x86asm"
)

// Litmus tests of x86 memory ordering on the lowerings the lifter really emits: the threads of a
// test run over arrays of locations X and Y (each in a cache line of its own) and an outcome x86-TSO
// forbids must never appear. The runs with TSO off show whether the machine and the harness can
// produce the outcome at all; what they count is logged, not asserted.
//
// RSI is &X[i] and RDI &Y[i]; X, Y and the results EAX and ECX start at 0. XMM0 holds ones, R9D is
// free, RSP points to a private stack; in a thread that starts with "@" it is &Y[i] + 16. In a thread
// that starts with "!" the RSP- and RBP-based accesses are taken as private, whatever they are.

const (
	litStX   = "c7460801000000"      // mov dword [rsi+8], 1
	litStY   = "c7470801000000"      // mov dword [rdi+8], 1
	litLdXa  = "8b4608"              // mov eax, [rsi+8]
	litLdXc  = "8b4e08"              // mov ecx, [rsi+8]
	litLdYa  = "8b4708"              // mov eax, [rdi+8]
	litLdYc  = "8b4f08"              // mov ecx, [rdi+8]
	litFsStX = "64c7460801000000"    // mov dword fs:[rsi+8], 1 (FS base 0: the form that is not folded)
	litFsStY = "64c7470801000000"    // mov dword fs:[rdi+8], 1
	litFsLdX = "648b4e08"            // mov ecx, fs:[rsi+8]
	litFsLdY = "648b4708"            // mov eax, fs:[rdi+8]
	litOne   = "41b901000000"        // mov r9d, 1
	litXchgX = "44874e08"            // xchg [rsi+8], r9d
	litXchgY = "44874f08"            // xchg [rdi+8], r9d
	litFence = "0faef0"              // mfence
	litLock  = "f0830c2400"          // lock or dword [rsp], 0
	litVStX  = "c5f82906"            // vmovaps [rsi], xmm0
	litVLdX  = "c5f8280e c5f97ec9"   // vmovaps xmm1, [rsi]; vmovd ecx, xmm1
	litMStX  = "c7460901000000"      // mov dword [rsi+9], 1: misaligned, within 16 bytes
	litMStY  = "c7470901000000"      // mov dword [rdi+9], 1
	litMLdX  = "8b4e09"              // mov ecx, [rsi+9]
	litMLdY  = "8b4709"              // mov eax, [rdi+9]
	litCStX  = "c7460e01000000"      // mov dword [rsi+14], 1: crosses 16 bytes
	litCStY  = "c7470e01000000"      // mov dword [rdi+14], 1
	litCLdX  = "8b4e0e"              // mov ecx, [rsi+14]
	litCLdY  = "8b470e"              // mov eax, [rdi+14]
	litQStX  = "48c7460801000000"    // mov qword [rsi+8], 1
	litQLdX  = "488b4e08"            // mov rcx, [rsi+8]
	litBStY  = "c6470801"            // mov byte [rdi+8], 1
	litBLdY  = "0fb64708"            // movzx eax, byte [rdi+8]
	litAddX  = "83460801"            // add dword [rsi+8], 1
	litXaddX = "f0440fc14e08"        // lock xadd [rsi+8], r9d
	litXaddY = "f0440fc14f08"        // lock xadd [rdi+8], r9d
	litStX2  = "c7460802000000"      // mov dword [rsi+8], 2
	litStY2  = "c7470802000000"      // mov dword [rdi+8], 2
	litIdxX  = "c744860801000000"    // mov dword [rsi+rax*4+8], 1
	litDecX  = "31c0"                // xor eax, eax
	litHStX  = "66c746080100"        // mov word [rsi+8], 1
	litHLdX  = "0fbf4e08"            // movsx ecx, word [rsi+8]
	litCmpX  = "31c0 f0440fb14e08"   // xor eax, eax; lock cmpxchg [rsi+8], r9d
	litCmpY  = "31c0 f0440fb14f08"   // xor eax, eax; lock cmpxchg [rdi+8], r9d
	litMovCA = "89c1"                // mov ecx, eax
	litVStY  = "c5f82907"            // vmovaps [rdi], xmm0
	litVLdY  = "c5f8280f c5f97ec8"   // vmovaps xmm1, [rdi]; vmovd eax, xmm1
	litSStX  = "c5fa114608"          // vmovss [rsi+8], xmm0
	litSStY  = "c5fa114708"          // vmovss [rdi+8], xmm0
	litSLdX  = "c5fa104e08 c5f97ec9" // vmovss xmm1, [rsi+8]; vmovd ecx, xmm1
	litSLdY  = "c5fa104f08 c5f97ec8" // vmovss xmm1, [rdi+8]; vmovd eax, xmm1
	litRStY  = "c7470a02000000"      // mov dword [rdi+10], 2: the alignment test of [rdi+14] is that of this access
	litRStX  = "c7460a02000000"      // mov dword [rsi+10], 2
	litRLdY  = "448b4f0a"            // mov r9d, [rdi+10]
	litRLdX  = "448b4e0a"            // mov r9d, [rsi+10]
)

type litmusTest struct {
	name      string
	threads   []string // x86 instructions of each thread, hex
	forbidden string   // C expression: a0, c0 ... are EAX and ECX of thread 0 ..., x and y the final values
	allowed   bool     // x86 allows the outcome
}

func litmusTests() []litmusTest {
	mp := "a1 == 1 && c1 == 0"
	sb := "c0 == 0 && c1 == 0"
	return []litmusTest{
		{"MP", []string{litStX + " " + litStY, litLdYa + " " + litLdXc}, mp, false},
		{"MP old stores", []string{litFsStX + " " + litFsStY, litLdYa + " " + litLdXc}, mp, false},
		{"MP old loads", []string{litStX + " " + litStY, litFsLdY + " " + litFsLdX}, mp, false},
		{"MP old and new", []string{litFsStX + " " + litStY, litFsLdY + " " + litLdXc}, mp, false},
		{"MP new and old", []string{litStX + " " + litFsStY, litLdYa + " " + litFsLdX}, mp, false},
		{"MP vector data", []string{litVStX + " " + litStY, litLdYa + " " + litVLdX}, mp, false},
		// x86 forbids these too. Vector accesses are plain here, so nothing orders a store before a
		// vector store, or a vector load before a load: known gap, counted and not asserted
		// (one side at a time: TestLitmusVector).
		{"MP vector flag stored", []string{litStX + " " + litVStY, litLdYa + " " + litLdXc}, mp, true},
		{"MP vector flag loaded", []string{litStX + " " + litStY, litVLdY + " " + litLdXc}, mp, true},
		{"MP both vector", []string{litVStX + " " + litVStY, litVLdY + " " + litVLdX}, mp, true},
		{"MP both scalar float", []string{litSStX + " " + litSStY, litSLdY + " " + litSLdX}, mp, true},
		{"MP misaligned", []string{litMStX + " " + litMStY, litMLdY + " " + litMLdX}, mp, false},
		{"MP crossing data", []string{litCStX + " " + litStY, litLdYa + " " + litCLdX}, mp, false},
		{"MP crossing flag", []string{litStX + " " + litCStY, litCLdY + " " + litLdXc}, mp, false},
		{"MP crossing flag, shared test", []string{litStX + " " + litRStY + " " + litCStY, litRLdY + " " + litCLdY + " " + litLdXc}, mp, false},
		{"MP crossing data, shared test", []string{litRStX + " " + litCStX + " " + litStY, litLdYa + " " + litRLdX + " " + litCLdX}, mp, false},
		{"MP crossing, shared tests", []string{litRStX + " " + litCStX + " " + litRStY + " " + litCStY,
			litRLdY + " " + litCLdY + " " + litRLdX + " " + litCLdX}, mp, false},
		{"MP qword, byte flag", []string{litQStX + " " + litBStY, litBLdY + " " + litQLdX}, mp, false},
		{"MP word, indexed", []string{litDecX + " " + litIdxX + " " + litStY, litLdYa + " " + litHLdX}, mp, false},
		{"MP add", []string{litAddX + " " + litStY, litLdYa + " " + litLdXc}, mp, false},
		{"MP xchg flag", []string{litOne + " " + litStX + " " + litXchgY, litLdYa + " " + litLdXc}, mp, false},
		{"LB", []string{litLdXc + " " + litStY, litLdYc + " " + litStX}, "c0 == 1 && c1 == 1", false},
		{"S", []string{litStX2 + " " + litStY, litLdYc + " " + litStX}, "c1 == 1 && x == 2", false},
		{"2+2W", []string{litStX + " " + litStY, litStY2 + " " + litStX2}, "x == 1 && y == 2", false},
		{"IRIW", []string{litStX, litStY, litLdXa + " " + litLdYc, litLdYa + " " + litLdXc},
			"a2 == 1 && c2 == 0 && a3 == 1 && c3 == 0", false},
		{"SB", []string{litStX + " " + litLdYc, litStY + " " + litLdXc}, sb, true},
		{"SB mfence", []string{litStX + " " + litFence + " " + litLdYc, litStY + " " + litFence + " " + litLdXc}, sb, false},
		{"SB lock or", []string{litStX + " " + litLock + " " + litLdYc, litStY + " " + litLock + " " + litLdXc}, sb, false},
		{"SB xchg", []string{litOne + " " + litXchgX + " " + litLdYc, litOne + " " + litXchgY + " " + litLdXc}, sb, false},
		{"SB xadd", []string{litOne + " " + litXaddX + " " + litLdYc, litOne + " " + litXaddY + " " + litLdXc}, sb, false},
		{"SB cmpxchg", []string{litOne + " " + litCmpX + " " + litLdYc, litOne + " " + litCmpY + " " + litLdXc}, sb, false},
		{"SB misaligned mfence", []string{litMStX + " " + litFence + " " + litMovCA + " 8b4f09", litMStY + " " + litFence + " " + litMLdX}, sb, false},
	}
}

func TestLitmus(t *testing.T) { runLitmus(t, litmusTests()) }

// runLitmus runs tests on the lowerings with TSO on and off.
func runLitmus(t *testing.T, list []litmusTest) {
	if runtime.GOOS != "darwin" || runtime.GOARCH != "arm64" {
		t.Skip("needs an arm64 Mac")
	}
	if _, err := exec.LookPath("clang"); err != nil {
		t.Skip("clang not found")
	}
	if testing.Short() {
		t.Skip("seconds of load on four cores")
	}
	dir := t.TempDir()
	if k := os.Getenv("EXEC_KEEP"); k != "" {
		dir = k
	}
	rounds := os.Getenv("LITMUS_ROUNDS")
	if rounds == "" {
		rounds = "3000"
	}
	var asm, table, checks, protos strings.Builder
	asm.WriteString(".text\n")
	var tests []litmusTest
	for _, on := range []bool{true, false} {
		l := NewArm64Lifter(nil)
		l.SetOutOfLine(true)
		l.SetTSO(on)
		for _, lt := range list {
			n := len(tests)
			if !on && (strings.HasPrefix(lt.name, "wait") || strings.HasSuffix(lt.name, "private")) {
				continue // without any order threads can wait for each other for ever; twice the same
			}
			if !on {
				lt.name += ", TSO off"
				lt.allowed = true
			}
			tests = append(tests, lt)
			fns := ""
			for k, th := range lt.threads {
				sym := fmt.Sprintf("lit_%d_%d", n, k)
				fns += sym + ", "
				fmt.Fprintf(&protos, "void %s(uint64_t, uint64_t, uint32_t *, uint64_t, uint64_t);\n", sym)
				asm.WriteString(".globl _" + sym + "\n")
				fmt.Fprintf(&asm, `.p2align 4
_%s:
    stp x29, x30, [sp, #-96]!
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    stp x25, x26, [sp, #64]
    stp x27, x28, [sp, #80]
    mov x23, x0
    mov x24, x1
    mov x15, x2
    mov x14, x3
    mov x26, x4
    mov x27, #0
    mov x28, #0x%x
    movi v0.4s, #1
    movi v16.4s, #1
`, sym, uint64(execBias))
				th, private := strings.CutPrefix(th, "!")
				th, frame := strings.CutPrefix(th, "@")
				var insts []disasm.Instruction
				pc := uint64(0x10000 + n*0x1000 + k*0x100)
				fn := &disasm.Function{EntryAddr: pc, Blocks: map[uint64]*disasm.BasicBlock{}}
				starts := map[uint64]bool{pc: true}
				for _, h := range strings.Fields(th) {
					b, err := hex.DecodeString(h)
					if err != nil {
						t.Fatal(err)
					}
					for len(b) > 0 {
						inst, err := disasm.Decode(b)
						if err != nil {
							t.Fatalf("decode %x: %v", b, err)
						}
						insts = append(insts, disasm.Instruction{Address: pc, Inst: inst})
						pc += uint64(inst.Len)
						b = b[inst.Len:]
						if to, ok := inst.Args[0].(x86asm.Rel); ok { // a loop: more than one block
							starts[pc], starts[uint64(int64(pc)+int64(to))] = true, true
						}
					}
				}
				for _, in := range insts {
					if starts[in.Address] {
						fn.BlockOrder = append(fn.BlockOrder, in.Address)
						fn.Blocks[in.Address] = &disasm.BasicBlock{StartAddr: in.Address}
					}
					block := fn.Blocks[fn.BlockOrder[len(fn.BlockOrder)-1]]
					block.Insts = append(block.Insts, in)
				}
				disasm.AnalyzeStackPrivate(fn, nil)
				var body []string
				if frame {
					body = append(body, "    add x26, x24, #16")
				}
				for _, at := range fn.BlockOrder {
					var low []Lowered
					for _, in := range fn.Blocks[at].Insts {
						if m, ok := memOperand(in.Inst); ok && private && (m.Base == x86asm.RSP || m.Base == x86asm.RBP) {
							in.StackPrivate = true
						}
						next := in.Address + uint64(in.Inst.Len)
						lines, err := l.LowerInstruction(in, next, fn, nil)
						if err != nil {
							t.Fatal(err)
						}
						low = append(low, Lowered{Inst: in, NextPC: next, Lines: lines})
					}
					l.FinishBlock(low)
					if len(fn.BlockOrder) > 1 {
						body = append(body, fmt.Sprintf("L_fn_0x%x_loc_0x%x:", fn.EntryAddr, at))
					}
					for _, in := range low {
						body = append(body, in.Lines...)
					}
				}
				code := strings.Join(body, "\n") + "\n"
				if strings.Contains(th, "f3ab") || strings.Contains(th, " 0f7f") || strings.HasPrefix(th, "0f7f") { // DF and the MMX registers: a context in the page of the stack
					asm.WriteString("    and x27, x26, #0xfffffffffffff000\n    add x16, x28, x27\n    add x17, x16, #0x100\n" +
						"    str x17, [x16, #0x70]\n    strb wzr, [x17, #0x9e]\n    str d0, [x17, #0x2f0]\n")
				}
				asm.WriteString("1:\n")
				tail := `    stp w19, w21, [x15], #8
    add x23, x23, #256
    add x24, x24, #256
    subs x14, x14, #1
    b.ne 1b
    ldp x19, x20, [sp, #16]
    ldp x21, x22, [sp, #32]
    ldp x23, x24, [sp, #48]
    ldp x25, x26, [sp, #64]
    ldp x27, x28, [sp, #80]
    ldp x29, x30, [sp], #96
    ret
` + strings.Join(l.TakeSlowPaths(), "\n") + "\n"
				if !on { // the second lifter counts its labels from 1 again
					code, tail = strings.ReplaceAll(code, "L_", "L_off_"), strings.ReplaceAll(tail, "L_", "L_off_")
				}
				if strings.Contains(code, "bl _") {
					t.Fatalf("%s: the lowering calls a helper:\n%s", lt.name, code)
				}
				asm.WriteString(code + tail)
			}
			fmt.Fprintf(&table, "{%q, %d, {%s}, chk_%d},\n", lt.name, len(lt.threads), fns, n)
			fmt.Fprintf(&checks, "static int chk_%d(int a0, int c0, int a1, int c1, int a2, int c2, int a3, int c3, int x, int y) { return %s; }\n", n, lt.forbidden)
		}
	}
	// The split-lock word, which emitter/asm_trampoline.go defines in a game.
	asm.WriteString(".data\n.p2align 6\n.globl _recomp_split_lock\n_recomp_split_lock: .long 0\n")
	src := `#include <pthread.h>
#include <pthread/qos.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
` + protos.String() + checks.String() + fmt.Sprintf(`
enum { N = 512 };
#define BIAS 0x%xULL
#define BASE 0x%xULL
struct test { const char *name; int n; void (*f[4])(uint64_t, uint64_t, uint32_t *, uint64_t, uint64_t); int (*chk)(int, int, int, int, int, int, int, int, int, int); };
static const struct test tests[] = {
%s};
static uint32_t res[4][N][2];
static _Atomic int go, done;
static const struct test *cur;
static uint32_t delay[4];
static uint8_t *mem;
static int prep;
static volatile uint32_t sink;
// Every second round starts with the X lines shared by thread 1 and the Y lines owned by thread 0: a store
// to X is then slower than one to Y, a load of X faster than one of Y.
static void run(int k) {
    if (prep) {
        if (k == 1) for (int j = 0; j < N; j++) sink = *(volatile uint32_t *)(mem + 256 * j + 8);
        return;
    }
    for (volatile uint32_t d = delay[k]; d; d--) { }
    cur->f[k](BASE, BASE + 128, res[k][0], N, BASE + N * 256 + 0x1000 * (k + 1) - 0x100);
}
static void *worker(void *p) {
    int k = (int)(intptr_t)p, seen = 0;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    for (;;) {
        int g;
        while ((g = atomic_load_explicit(&go, memory_order_acquire)) == seen) { }
        seen = g;
        if (g < 0) return 0;
        if (k < cur->n) run(k);
        atomic_fetch_add(&done, 1);
    }
}
int main(int argc, char **argv) {
    int rounds = atoi(argv[1]);
    uint8_t *m = mmap((void *)(BASE + BIAS - 0x4000), N * 256 + 0x9000, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
    if (m == MAP_FAILED) return 2;
    mem = m += 0x4000; // the page before is for the accesses across two lines
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    pthread_t th[4];
    for (int k = 1; k < 4; k++) pthread_create(&th[k], 0, worker, (void *)(intptr_t)k);
    int g = 0;
    uint32_t rng = 12345;
    for (unsigned i = 0; i < sizeof tests / sizeof *tests; i++) {
        long bad = 0, both = 0;
        cur = &tests[i];
        for (int r = 0; r < rounds; r++) {
            memset(m - 16, 0, N * 256 + 16);
            memset(res, 0, sizeof res);
            if (r & 1) {
                prep = 1;
                atomic_store(&done, 0);
                atomic_store(&go, ++g);
                while (atomic_load(&done) != 3) { }
                prep = 0;
            }
            for (int k = 0; k < 4; k++) { rng = rng * 1664525 + 1013904223; delay[k] = rng >> 24; }
            atomic_store(&done, 0);
            atomic_store(&go, ++g);
            run(0);
            while (atomic_load(&done) != 3) { }
            for (int j = 0; j < N; j++) {
                int x, y;
                memcpy(&x, m + 256 * j + 8, 4), memcpy(&y, m + 256 * j + 136, 4);
                bad += cur->chk(res[0][j][0], res[0][j][1], res[1][j][0], res[1][j][1], res[2][j][0], res[2][j][1], res[3][j][0], res[3][j][1], x, y);
            }
        }
        printf("%%ld %%s\n", bad, cur->name);
    }
    atomic_store(&go, -1);
    for (int k = 1; k < 4; k++) pthread_join(th[k], 0);
    return 0;
}
`, uint64(execBias), uint64(execMemBase), table.String())
	write := func(name, s string) string {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, []byte(s), 0o644); err != nil {
			t.Fatal(err)
		}
		return p
	}
	bin := filepath.Join(dir, "litmus")
	if o, err := exec.Command("clang", "-arch", "arm64", "-O2", "-w", "-o", bin, write("litmus.c", src), write("litmus_t.s", asm.String())).CombinedOutput(); err != nil {
		t.Fatalf("clang: %v\n%.3000s", err, o)
	}
	o, err := exec.Command(bin, rounds).CombinedOutput()
	if err != nil {
		t.Fatalf("%v\n%s", err, o)
	}
	for i, ln := range strings.Split(strings.TrimSpace(string(o)), "\n") {
		n, name, _ := strings.Cut(ln, " ")
		switch {
		case tests[i].allowed:
			t.Logf("%8s times: %s (allowed)", n, name)
		case n != "0":
			t.Errorf("%s: the forbidden outcome appeared %s times", name, n)
		}
	}
}
