//go:build darwin && arm64

package emitter

import (
	"bytes"
	"math/rand"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"testing"

	"ps4-recomp/pkg/disasm"
	"ps4-recomp/pkg/elfloader"
	"ps4-recomp/pkg/lifter"
)

// The branch of a 2-byte ordered access to its slow path is a TBNZ (32 KB). The table of an indirect
// jump can be that large by itself (4096 slots for 250 targets at uneven distances), so the slow
// paths have to come before it. Guest function:
//
//	0x40: movzx eax, word [rdi] ; test eax, eax ; 250 times (je +0, some NOPs) ; jne end ; jmp rdi
//	end:  mov eax, 0x1234 ; ret
//
// RDI is the address of end.
func TestSlowPathsBeforeLargeDispatchTable(t *testing.T) {
	if _, err := exec.LookPath("clang"); err != nil {
		t.Skip("clang not found")
	}
	code := []byte{0x0f, 0xb7, 0x07, 0x85, 0xc0}
	r := rand.New(rand.NewSource(1))
	for range 250 {
		code = append(code, 0x74, 0x00)
		code = append(code, bytes.Repeat([]byte{0x0f, 0x1f, 0x80, 0, 0, 0, 0}, r.Intn(5))...)
		code = append(code, bytes.Repeat([]byte{0x90}, r.Intn(4))...)
	}
	code = append(code, 0x75, 2, 0xff, 0xe7)
	end := 0x40 + len(code)
	code = append(code, 0xb8, 0x34, 0x12, 0, 0, 0xc3)
	img := make([]byte, 0x2000)
	copy(img[0x40:], code)
	loaded := &elfloader.LoadedELF{
		MemoryImage:  img,
		ExecRanges:   []elfloader.AddrRange{{Start: 0, End: uint64(len(img))}},
		SymbolByAddr: map[uint64]elfloader.Symbol{},
		SymbolByName: map[string]elfloader.Symbol{},
	}
	d, err := disasm.NewDisassembler(loaded)
	if err != nil {
		t.Fatal(err)
	}
	em := newTestAsmEmitter(loaded, d, lifter.NewArm64Lifter(map[uint64]bool{0x40: true}))
	dir := t.TempDir()
	asm := filepath.Join(dir, "code_000.s")
	if err := em.emitSingleAsmChunk(d, asm, 0, []uint64{0x40}, 8); err != nil {
		t.Fatal(err)
	}
	src, err := os.ReadFile(asm)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(src), "tbnz") || strings.Count(string(src), "    .long ") < 4096 {
		t.Fatalf("not the case this test is about: %d table lines", strings.Count(string(src), "    .long "))
	}
	for name, text := range map[string]string{
		"driver.c": overlapDriver,
		"thunk.s":  overlapThunk + ".globl _recomp_indirect_jump\n_recomp_indirect_jump:\n    brk #1\n",
	} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(text), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	bin := filepath.Join(dir, "reach")
	if out, err := exec.Command("clang", "-target", "arm64-apple-darwin", "-o", bin, filepath.Join(dir, "driver.c"),
		filepath.Join(dir, "thunk.s"), asm).CombinedOutput(); err != nil {
		t.Fatalf("clang: %v\n%.600s", err, out)
	}
	out, err := exec.Command(bin, strconv.Itoa(end)).CombinedOutput()
	if got := strings.TrimSpace(string(out)); err != nil || got != "1234" {
		t.Fatalf("rax = %s (%v), want 1234", got, err)
	}
}
