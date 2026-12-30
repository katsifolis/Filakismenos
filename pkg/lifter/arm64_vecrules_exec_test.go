package lifter

import (
	"encoding/hex"
	"fmt"
	"math/rand"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"

	"ps4-recomp/pkg/disasm"
)

// TestVecLivenessRules checks the rules of the vector liveness pass one instruction at a time.
// TestVecLivenessRandom meets a rule only when its sequence happens to need the lane in question
// and nothing else hides a difference; here every operation of the table runs with many operands,
// immediates and sets of parts that are live after it:
//
//   - reference: lowered without the pass, all registers as they are;
//   - lowered with the pass, garbage in every part the pass calls dead before the instruction.
//
// Lane 0 and the parts live after the instruction, the GPRs, NZCV and memory must be the same.
//
// The set of live parts comes from instructions after the tested one (never run) that overwrite
// registers or read some of their lanes.
func TestVecLivenessRules(t *testing.T) {
	if runtime.GOOS != "darwin" || runtime.GOARCH != "arm64" {
		t.Skip("needs an arm64 Mac (host lowering)")
	}
	if _, err := exec.LookPath("clang"); err != nil {
		t.Skip("clang not found")
	}
	dir := t.TempDir()
	if k := os.Getenv("EXEC_KEEP"); k != "" {
		dir = k
	}
	r := rand.New(rand.NewSource(20261225))
	decode := func(b []byte) disasm.Instruction {
		inst, err := disasm.Decode(b)
		if err != nil || inst.Len != len(b) {
			t.Fatalf("decode %s: %v", hex.EncodeToString(b), err)
		}
		return disasm.Instruction{Inst: inst}
	}
	// after returns code that leaves some parts of register n dead at its start.
	after := func(n int) []byte {
		x := byte(0xc1&0x7f | (^n>>3&1)<<7 | 1<<6 | (^n>>3&1)<<5) // map 0F; R and B extend n
		m := byte(0xc0 | n&7<<3 | n&7)
		switch r.Intn(6) {
		case 0:
			return []byte{0xc4, x, 0x78, 0x28, m} // VMOVAPS xn, xn: bits 255:128
		case 1:
			return []byte{0xc4, x, 0x7b, 0x12, m} // VMOVDDUP xn, xn: 255:64
		case 2:
			return []byte{0xc4, x, 0x7a, 0x12, m} // VMOVSLDUP xn, xn: 255:128 and 63:32
		case 3:
			return []byte{0xc4, x | 0x20, 0x7a, 0x10, byte(n&7<<3 | 7)} // VMOVSS xn, [rdi]: all
		case 4: // VSHUFPS xn, xn, xn, 0x40: 255:64 (the lanes are 0 and 1)
			return []byte{0xc4, x, byte(0x78 &^ (n << 3) & 0x7f), 0xc6, m, 0x40}
		}
		return nil // all live
	}

	l := NewArm64Lifter(nil)
	l.SetOutOfLine(true)
	var asm strings.Builder
	asm.WriteString(".text\n")
	table := ""
	var names []string
	var done []vexOp
	pc := uint64(0x10000)
	for _, o := range vexOps() {
		if slices.Contains(done, o) {
			continue
		}
		done = append(done, o)
		count := 40
		if o.flags&(vImm|vIs4) != 0 {
			count = 120
		}
		for k := 0; k < count; k++ {
			in := decode(o.encode(r, []int{2, 4, 16}[k%3], k%4 != 0))
			block := &disasm.BasicBlock{StartAddr: pc, Insts: []disasm.Instruction{decode([]byte{0x90}), in}}
			for n := 0; n < 16; n++ {
				if b := after(n); b != nil {
					block.Insts = append(block.Insts, decode(b))
				}
			}
			for i := range block.Insts {
				block.Insts[i].Address = pc
				pc += uint64(block.Insts[i].Inst.Len)
			}
			fn := &disasm.Function{EntryAddr: block.StartAddr, EndAddr: pc, UsesYmm: true,
				Blocks: map[uint64]*disasm.BasicBlock{block.StartAddr: block}, BlockOrder: []uint64{block.StartAddr}}
			disasm.AnalyzeVecLiveness(fn)
			deadBefore, in := block.Insts[0].VecDead, block.Insts[1]
			dead := in.VecDead
			id := len(names)
			text := ""
			for v := 0; v < 2; v++ {
				in.VecDead = []disasm.VecParts{0, dead}[v]
				lines, err := l.LiftInstructionToBuf(in, in.Address+uint64(in.Inst.Len), fn, nil)
				if err != nil {
					t.Fatal(err)
				}
				text = strings.Join(lines, "\n")
				if strings.Contains(text, "_recomp_unsupported") {
					t.Fatalf("not lifted: %v", in.Inst)
				}
				fmt.Fprintf(&asm, "_rule_%d_%d:\n    bl _rule_enter\n%s\n    b _rule_leave\n", id, v, text)
			}
			table += fmt.Sprintf(".quad _rule_%d_0, _rule_%d_1, 0x%x, 0x%x\n", id, id, uint64(deadBefore), uint64(dead))
			names = append(names, fmt.Sprintf("%s\ndead before %012x, after %012x\n%s", disasm.InstString(in.Inst), uint64(deadBefore), uint64(dead), text))
		}
	}

	// State: GPRs at 0, vector registers at 128, NZCV at 640, FPCR at 648, FS base at 656.
	enter, leave := "", ""
	for k, rg := range execRegs {
		enter += fmt.Sprintf("    ldr %s, [x17, #%d]\n", arm64RegMap[rg].X, 8*k)
		leave += fmt.Sprintf("    str %s, [x17, #%d]\n", arm64RegMap[rg].X, 8*k)
	}
	for n := 0; n < 32; n += 2 {
		enter += fmt.Sprintf("    ldp q%d, q%d, [x17, #%d]\n", n, n+1, 128+16*n)
		leave += fmt.Sprintf("    stp q%d, q%d, [x17, #%d]\n", n, n+1, 128+16*n)
	}
	save, restore := "", ""
	for k := 0; k < 5; k++ {
		save += fmt.Sprintf("    stp x%d, x%d, [sp, #%d]\n", 19+2*k, 20+2*k, 16+16*k)
		restore += fmt.Sprintf("    ldp x%d, x%d, [sp, #%d]\n", 19+2*k, 20+2*k, 16+16*k)
	}
	for k := 0; k < 4; k++ {
		save += fmt.Sprintf("    stp d%d, d%d, [sp, #%d]\n", 8+2*k, 9+2*k, 96+16*k)
		restore += fmt.Sprintf("    ldp d%d, d%d, [sp, #%d]\n", 8+2*k, 9+2*k, 96+16*k)
	}
	asm.WriteString(".globl _rule_call\n.p2align 2\n_rule_call:\n    stp x29, x30, [sp, #-192]!\n    mov x29, sp\n" + save +
		"    str x0, [sp, #160]\n    mrs x2, fpcr\n    str x2, [sp, #168]\n    br x1\n" +
		"_rule_enter:\n    mov x17, x0\n    ldr x2, [x17, #640]\n    msr nzcv, x2\n    ldr x2, [x17, #648]\n    msr fpcr, x2\n" +
		"    ldr x27, [x17, #656]\n    mov x28, #0\n" + enter + "    ret\n" +
		"_rule_leave:\n    ldr x17, [sp, #160]\n" + leave + "    mrs x2, nzcv\n    str x2, [x17, #640]\n    ldr x2, [sp, #168]\n    msr fpcr, x2\n" +
		restore + "    ldp x29, x30, [sp], #192\n    ret\n.data\n.p2align 3\n.globl _rules\n_rules:\n" + table)

	const nInput = 12
	input := make([]byte, nInput*(1024+0x800))
	vecSeqInputs(r, input)
	src := fmt.Sprintf(`#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
void rule_call(uint8_t *st, void (*f)(void));
extern struct { void (*f[2])(void); uint64_t dead_before, dead_after; } rules[];
static uint8_t in[%d][1024 + 0x800], st[2][664], mem[2][0x800];
// Copies the dead parts of the 16 registers from src to dst.
static void copy_dead(uint8_t *dst, const uint8_t *src, uint64_t dead) {
    for (int n = 0; n < 16; n++) {
        if (dead >> n & 1) memcpy(dst + 16 * n + 4, src + 16 * n + 4, 4);
        if (dead >> (16 + n) & 1) memcpy(dst + 16 * n + 8, src + 16 * n + 8, 8);
        if (dead >> (32 + n) & 1) memcpy(dst + 256 + 16 * n, src + 256 + 16 * n, 16);
    }
}
int main(int argc, char **argv) {
    uint8_t *m = mmap((void *)0x%xULL, 0x%x, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0);
    FILE *f = fopen(argv[1], "rb");
    if (m == MAP_FAILED || !f || fread(in, sizeof in, 1, f) != 1) return 2;
    int bad = 0;
    for (int i = 0; i < %d; i++) for (int k = 0; k < %d; k++) {
        int mode = (i + k) & 7;
        for (int v = 0; v < 2; v++) {
            memcpy(m + 0x400, in[k] + 1024, 0x800);
            uint8_t *ctx = m + 0x%x, *tcb = m + 0x%x;
            uint64_t p = (uint64_t)ctx; memcpy(tcb + 0x70, &p, 8);
            uint32_t mx = 0x1f80 | (mode & 3) << 13 | (mode >> 2) * 0x8040; memcpy(ctx + 0x2e8, &mx, 4);
            uint64_t *g = (uint64_t *)st[v];
            for (int r = 0; r < 16; r++) g[r] = in[k][8 * r] | (uint64_t)in[k][8 * r + 2] << (r * 3);
            g[4] = 0x%xULL; g[7] = (uint64_t)m + 0x400;
            memcpy(st[v] + 128, in[k], 512);
            if (v) copy_dead(st[v] + 128, in[k] + 512, rules[i].dead_before);
            g[80] = (uint64_t)(k & 15) << 28;
            g[81] = (uint64_t)((mode & 1) << 1 | (mode & 2) >> 1) << 22 | (uint64_t)(mode >> 2) << 24;
            g[82] = (uint64_t)tcb;
            rule_call(st[v], rules[i].f[v]);
            memcpy(mem[v], m + 0x400, 0x800);
        }
        copy_dead(st[1] + 128, st[0] + 128, rules[i].dead_after);
        if (memcmp(st[0], st[1], 664) || memcmp(mem[0], mem[1], 0x800)) {
            int o = 0; while (o < 664 && st[0][o] == st[1][o]) o++;
            printf("%%d: input %%d mode %%d state offset %%d\n", i, k, mode, o);
            bad++;
            break;
        }
    }
    return bad != 0;
}
`, nInput, execMemBase, execMapSize, len(names), nInput, execCtx-execMemBase, execTcb-execMemBase, execRSP)
	write := func(name string, b []byte) string {
		p := filepath.Join(dir, name)
		if err := os.WriteFile(p, b, 0o644); err != nil {
			t.Fatal(err)
		}
		return p
	}
	bin := filepath.Join(dir, "vecrules")
	if o, err := exec.Command("clang", "-arch", "arm64", "-O1", "-w", "-o", bin, write("vecrules.c", []byte(src)), write("vecrules_t.s", []byte(asm.String()))).CombinedOutput(); err != nil {
		t.Fatalf("clang: %v\n%.2000s", err, o)
	}
	o, err := exec.Command(bin, write("vecrules.in", input)).CombinedOutput()
	if err != nil {
		bad := strings.Split(strings.TrimSpace(string(o)), "\n")
		for i, ln := range bad {
			var k int
			if _, e := fmt.Sscanf(ln, "%d:", &k); e == nil && i < 5 {
				t.Errorf("%s\n%s", ln, names[k])
			}
		}
		t.Fatalf("%v: %d of %d", err, len(bad), len(names))
	}
	t.Logf("%d operations, %d cases", len(done), len(names))
}
